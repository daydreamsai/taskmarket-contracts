//! Burn-only sink for DREAMS. The Base burn forwarder bridges deposited DREAMS over the Hyperlane
//! warp route to the associated token account of this program's burn authority, and anyone may
//! then call `burn`, which burns everything that account holds with `BurnChecked`.
//!
//! There is one instruction and no state: no admin, no config, no pause and no transfer or close
//! path. The burn authority is a PDA only this program can sign for, and the program signs for it
//! only to burn. After deployment the program's upgrade authority is removed (`--final`), so
//! nothing can add another path later.

use anchor_lang::prelude::*;
use anchor_spl::token_interface::{burn_checked, BurnChecked, Mint, TokenAccount, TokenInterface};

// Placeholder id with no keypair anywhere; the deploy task generates the real one outside the repo.
declare_id!("DREAMSburn1111111111111111111111111111111111");

/// The canonical DREAMS mint on Solana mainnet (SPL Token, 6 decimals).
pub const DREAMS_MINT: Pubkey = pubkey!("GMzuntWYJLpNuCizrSR7ZXggiMdDzTNiEmSNHHunpump");

/// Seed of the burn authority PDA: `["burn", mint]`. Its associated token account for the mint is
/// the recipient the Base forwarder bridges to.
pub const BURN_AUTHORITY_SEED: &[u8] = b"burn";

#[program]
pub mod dreams_burn {
    use super::*;

    /// Burns the whole balance of a token account the burn authority owns. Permissionless: the
    /// caller only pays the transaction fee.
    pub fn burn(ctx: Context<Burn>) -> Result<()> {
        let amount = ctx.accounts.vault.amount;
        require!(amount > 0, DreamsBurnError::NothingToBurn);
        let mint_key = ctx.accounts.mint.key();
        let seeds: &[&[u8]] = &[
            BURN_AUTHORITY_SEED,
            mint_key.as_ref(),
            &[ctx.bumps.burn_authority],
        ];
        burn_checked(
            CpiContext::new_with_signer(
                ctx.accounts.token_program.key(),
                BurnChecked {
                    mint: ctx.accounts.mint.to_account_info(),
                    from: ctx.accounts.vault.to_account_info(),
                    authority: ctx.accounts.burn_authority.to_account_info(),
                },
                &[seeds],
            ),
            amount,
            ctx.accounts.mint.decimals,
        )?;
        ctx.accounts.mint.reload()?;
        emit_cpi!(DreamsBurned {
            mint: mint_key,
            vault: ctx.accounts.vault.key(),
            amount,
            supply_after: ctx.accounts.mint.supply,
        });
        Ok(())
    }
}

#[event_cpi]
#[derive(Accounts)]
pub struct Burn<'info> {
    #[cfg_attr(not(feature = "any-mint"), account(mut, address = DREAMS_MINT @ DreamsBurnError::WrongMint, mint::token_program = token_program))]
    #[cfg_attr(feature = "any-mint", account(mut, mint::token_program = token_program))]
    pub mint: InterfaceAccount<'info, Mint>,
    /// CHECK: a PDA with no data; it only signs the burn.
    #[account(seeds = [BURN_AUTHORITY_SEED, mint.key().as_ref()], bump)]
    pub burn_authority: UncheckedAccount<'info>,
    #[account(
        mut,
        token::mint = mint,
        token::authority = burn_authority,
        token::token_program = token_program,
    )]
    pub vault: InterfaceAccount<'info, TokenAccount>,
    pub token_program: Interface<'info, TokenInterface>,
}

#[event]
pub struct DreamsBurned {
    pub mint: Pubkey,
    pub vault: Pubkey,
    pub amount: u64,
    pub supply_after: u64,
}

#[error_code]
pub enum DreamsBurnError {
    #[msg("The vault holds nothing to burn")]
    NothingToBurn,
    #[msg("Only the canonical DREAMS mint is burned")]
    WrongMint,
}
