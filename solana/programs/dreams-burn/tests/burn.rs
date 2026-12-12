#![allow(clippy::result_large_err)]

use anchor_lang::prelude::Pubkey;
use anchor_lang::{AnchorDeserialize, Discriminator, InstructionData, ToAccountMetas};
use dreams_burn::{
    accounts, instruction, DreamsBurnError, DreamsBurned, BURN_AUTHORITY_SEED, DREAMS_MINT, ID,
};
use litesvm::types::{FailedTransactionMetadata, TransactionMetadata};
use litesvm::LiteSVM;
use solana_instruction::Instruction;
use solana_keypair::Keypair;
use solana_message::Message;
use solana_program_pack::Pack;
use solana_signer::Signer;
use solana_transaction::Transaction;
use spl_associated_token_account_interface::address::get_associated_token_address_with_program_id;
use spl_associated_token_account_interface::instruction::create_associated_token_account;
use spl_token_interface::state::{Account as TokenAccountState, Mint as MintState};

const PROGRAM_SO: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../target/deploy/dreams_burn.so"
);
const TOKEN: Pubkey = spl_token_interface::ID;
const DECIMALS: u8 = 6;

struct Env {
    svm: LiteSVM,
    payer: Keypair,
    last: Option<TransactionMetadata>,
}

impl Env {
    /// A cluster with the program and a DREAMS mint at the canonical address, whose mint
    /// authority is the payer so tests can stand in for the Hyperlane release.
    fn new() -> Self {
        let mut svm = LiteSVM::new();
        svm.add_program_from_file(ID, PROGRAM_SO).unwrap();
        let payer = Keypair::new();
        svm.airdrop(&payer.pubkey(), 100_000_000_000).unwrap();
        let mut env = Env {
            svm,
            payer,
            last: None,
        };
        let scratch = env.create_mint();
        let account = env.svm.get_account(&scratch).unwrap();
        env.svm.set_account(DREAMS_MINT, account).unwrap();
        env
    }

    fn send(
        &mut self,
        ixs: &[Instruction],
        signers: &[&Keypair],
    ) -> Result<(), FailedTransactionMetadata> {
        self.svm.expire_blockhash();
        let mut all: Vec<&Keypair> = vec![&self.payer];
        all.extend_from_slice(signers);
        let msg = Message::new(ixs, Some(&self.payer.pubkey()));
        let tx = Transaction::new(&all, msg, self.svm.latest_blockhash());
        self.last = Some(self.svm.send_transaction(tx)?);
        Ok(())
    }

    fn create_mint(&mut self) -> Pubkey {
        let mint = Keypair::new();
        let lamports = self.svm.minimum_balance_for_rent_exemption(MintState::LEN);
        let ixs = [
            create_account_ix(
                &self.payer.pubkey(),
                &mint.pubkey(),
                lamports,
                MintState::LEN,
            ),
            spl_token_interface::instruction::initialize_mint2(
                &TOKEN,
                &mint.pubkey(),
                &self.payer.pubkey(),
                None,
                DECIMALS,
            )
            .unwrap(),
        ];
        self.send(&ixs, &[&mint]).expect("create mint");
        mint.pubkey()
    }

    /// Creates `owner`'s associated token account if needed and mints `amount` into it.
    fn mint_to(&mut self, mint: &Pubkey, owner: &Pubkey, amount: u64) -> Pubkey {
        let ata = get_associated_token_address_with_program_id(owner, mint, &TOKEN);
        let mut ixs = Vec::new();
        if self.svm.get_account(&ata).is_none() {
            ixs.push(create_associated_token_account(
                &self.payer.pubkey(),
                owner,
                mint,
                &TOKEN,
            ));
        }
        if amount > 0 {
            ixs.push(
                spl_token_interface::instruction::mint_to(
                    &TOKEN,
                    mint,
                    &ata,
                    &self.payer.pubkey(),
                    &[],
                    amount,
                )
                .unwrap(),
            );
        }
        self.send(&ixs, &[]).expect("mint to");
        ata
    }

    fn balance(&self, account: &Pubkey) -> u64 {
        TokenAccountState::unpack(&self.svm.get_account(account).unwrap().data)
            .unwrap()
            .amount
    }

    fn supply(&self, mint: &Pubkey) -> u64 {
        MintState::unpack(&self.svm.get_account(mint).unwrap().data)
            .unwrap()
            .supply
    }

    /// Calls `burn` from a fresh keypair that holds nothing but fee lamports.
    fn burn(&mut self, mint: &Pubkey, vault: &Pubkey) -> Result<(), FailedTransactionMetadata> {
        let caller = Keypair::new();
        self.svm.airdrop(&caller.pubkey(), 1_000_000_000).unwrap();
        self.svm.expire_blockhash();
        let ix = burn_ix(mint, vault);
        let msg = Message::new(&[ix], Some(&caller.pubkey()));
        let tx = Transaction::new(&[&caller], msg, self.svm.latest_blockhash());
        self.last = Some(self.svm.send_transaction(tx)?);
        Ok(())
    }

    fn events(&self) -> Vec<DreamsBurned> {
        let prefix: Vec<u8> = anchor_lang::event::EVENT_IX_TAG_LE
            .iter()
            .chain(DreamsBurned::DISCRIMINATOR.iter())
            .copied()
            .collect();
        self.last
            .as_ref()
            .unwrap()
            .inner_instructions
            .iter()
            .flatten()
            .filter_map(|inner| {
                let data = &inner.instruction.data;
                data.starts_with(&prefix)
                    .then(|| DreamsBurned::deserialize(&mut &data[prefix.len()..]).unwrap())
            })
            .collect()
    }
}

fn create_account_ix(payer: &Pubkey, account: &Pubkey, lamports: u64, space: usize) -> Instruction {
    // The system program's CreateAccount: tag 0, lamports, space, owner.
    let mut data = vec![0, 0, 0, 0];
    data.extend_from_slice(&lamports.to_le_bytes());
    data.extend_from_slice(&(space as u64).to_le_bytes());
    data.extend_from_slice(TOKEN.as_ref());
    Instruction {
        program_id: Pubkey::default(),
        accounts: vec![
            anchor_lang::prelude::AccountMeta::new(*payer, true),
            anchor_lang::prelude::AccountMeta::new(*account, true),
        ],
        data,
    }
}

fn burn_authority(mint: &Pubkey) -> Pubkey {
    Pubkey::find_program_address(&[BURN_AUTHORITY_SEED, mint.as_ref()], &ID).0
}

fn burn_ix(mint: &Pubkey, vault: &Pubkey) -> Instruction {
    Instruction {
        program_id: ID,
        accounts: accounts::Burn {
            mint: *mint,
            burn_authority: burn_authority(mint),
            vault: *vault,
            token_program: TOKEN,
            event_authority: Pubkey::find_program_address(&[b"__event_authority"], &ID).0,
            program: ID,
        }
        .to_account_metas(None),
        data: instruction::Burn {}.data(),
    }
}

fn assert_error(result: Result<(), FailedTransactionMetadata>, expected: u32) {
    let err = result.expect_err("transaction should fail");
    let text = format!("{:?}", err.err);
    assert!(
        text.contains(&format!("Custom({expected})")),
        "expected Custom({expected}), got {text}\nlogs: {:#?}",
        err.meta.logs
    );
}

fn code(e: DreamsBurnError) -> u32 {
    e as u32 + anchor_lang::error::ERROR_CODE_OFFSET
}

#[test]
fn anyone_burns_the_whole_vault_balance() {
    let mut env = Env::new();
    let authority = burn_authority(&DREAMS_MINT);
    let vault = env.mint_to(&DREAMS_MINT, &authority, 1_234_567);
    // Someone else's DREAMS is part of the supply and must survive the burn.
    let holder = Keypair::new().pubkey();
    env.mint_to(&DREAMS_MINT, &holder, 10_000_000);
    assert_eq!(env.supply(&DREAMS_MINT), 11_234_567);

    env.burn(&DREAMS_MINT, &vault).expect("burn");

    assert_eq!(env.balance(&vault), 0);
    assert_eq!(env.supply(&DREAMS_MINT), 10_000_000);
    let events = env.events();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].mint, DREAMS_MINT);
    assert_eq!(events[0].vault, vault);
    assert_eq!(events[0].amount, 1_234_567);
    assert_eq!(events[0].supply_after, 10_000_000);
}

#[test]
fn burns_again_after_the_next_bridge_release() {
    let mut env = Env::new();
    let authority = burn_authority(&DREAMS_MINT);
    let vault = env.mint_to(&DREAMS_MINT, &authority, 500);
    env.burn(&DREAMS_MINT, &vault).expect("first burn");
    env.mint_to(&DREAMS_MINT, &authority, 700);
    env.burn(&DREAMS_MINT, &vault).expect("second burn");
    assert_eq!(env.balance(&vault), 0);
    assert_eq!(env.supply(&DREAMS_MINT), 0);
    assert_eq!(env.events()[0].amount, 700);
}

#[test]
fn an_empty_vault_has_nothing_to_burn() {
    let mut env = Env::new();
    let vault = env.mint_to(&DREAMS_MINT, &burn_authority(&DREAMS_MINT), 0);
    assert_error(
        env.burn(&DREAMS_MINT, &vault),
        code(DreamsBurnError::NothingToBurn),
    );
}

/// The program signs only for its own authority's accounts: it cannot burn a balance someone
/// else owns, even when the caller names it as the vault.
#[test]
fn cannot_burn_an_account_the_burn_authority_does_not_own() {
    let mut env = Env::new();
    let holder = Keypair::new().pubkey();
    let theirs = env.mint_to(&DREAMS_MINT, &holder, 5_000);
    assert!(env.burn(&DREAMS_MINT, &theirs).is_err());
    assert_eq!(env.balance(&theirs), 5_000);
}

#[test]
fn burns_only_the_canonical_mint() {
    let mut env = Env::new();
    let other = env.create_mint();
    let vault = env.mint_to(&other, &burn_authority(&other), 5_000);
    assert_error(env.burn(&other, &vault), code(DreamsBurnError::WrongMint));
    assert_eq!(env.balance(&vault), 5_000);
}

/// Burn-only at the interface: the program exposes exactly one instruction and no accounts, so
/// there is no admin, config, transfer, withdraw or close path to call.
#[test]
fn the_interface_is_one_burn_instruction_and_no_state() {
    let idl: serde_json::Value =
        serde_json::from_str(include_str!("../../../idl/dreams_burn.json")).unwrap();
    let names: Vec<&str> = idl["instructions"]
        .as_array()
        .unwrap()
        .iter()
        .map(|ix| ix["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["burn"]);
    assert!(idl
        .get("accounts")
        .is_none_or(|a| a.as_array().unwrap().is_empty()));
    let signers: Vec<&str> = idl["instructions"][0]["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|account| account["signer"].as_bool() == Some(true))
        .map(|account| account["name"].as_str().unwrap())
        .collect();
    assert!(signers.is_empty(), "burn needs no signer: {signers:?}");
}
