# Sponsored Tasks on Solana

Anchor program for Sponsored Task vaults on Solana. It mirrors the EVM vault: reserve per task,
install a Merkle root of awards, workers claim with a proof.

## Toolchain

Pinned in `toolchain.env` (read by `make contract solana ...`), `rust-toolchain.toml` and
`Anchor.toml`:

| Tool                                  | Version |
| ------------------------------------- | ------- |
| Rust                                  | 1.97.1  |
| Anchor CLI and `anchor-lang`          | 1.2.1   |
| Agave (Solana CLI and platform tools) | 4.3.2   |

Install into your home directory:

```sh
sh -c "$(curl -sSfL https://release.anza.xyz/v4.3.2/install)"
cargo install --git https://github.com/solana-foundation/anchor avm --locked
avm install 1.2.1 && avm use 1.2.1
```

## Program

Accounts, all program-derived:

| Account         | Seeds                                                | Holds                                                                                                                                                                                     |
| --------------- | ---------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Config`        | `"config"`                                           | admin, pending admin, settler set and threshold, pause flag, fee bps and recipient, claim delay, cluster id                                                                               |
| `Vault`         | `"vault", mint, sponsor, vault_id (u64 LE)`          | sponsor, mint, token program, token account, status, epoch, totals (funded, reserved, settled, claimed, withdrawn, defaulted reserved and claimable), managers                            |
| `Reservation`   | `"task", vault, task_chain_id (u64 LE), task_id`     | epoch, task chain commitment nonce, deadline, manager, amount, state, award root, leaf count, settled total, fee total, claim count, claimed total, fee claimed, settle time, claim delay |
| `ClaimReceipt`  | `"claim", reservation, leaf_index (u32 LE)`          | exists once the leaf is paid; the double-claim guard                                                                                                                                      |
| `PayoutBinding` | `"payout", task_chain_id (u64 LE), agent (20 bytes)` | the agent's Solana payout address, the binding's nonce, and a settler-attested payout pending until its claim delay has passed                                                            |

The vault's tokens sit in the associated token account owned by the `Vault` PDA. A manager is a
Base or Tempo task creator, `(chain_id, evm_address)`, with a lifetime allowance.

| Instruction            | Signer                    | Paused  | Notes                                                                                                                                                                                                                                                                                                                  |
| ---------------------- | ------------------------- | ------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `init_config`          | program upgrade authority | -       | once; names the admin (never the zero key), settlers and the cluster id (never zero)                                                                                                                                                                                                                                   |
| `set_admin`            | admin                     | open    | proposes a new admin key; zero cancels                                                                                                                                                                                                                                                                                 |
| `accept_admin`         | proposed admin            | open    | completes the rotation `set_admin` proposed                                                                                                                                                                                                                                                                            |
| `set_fee`              | admin                     | open    | sets the fee basis points and the fee recipient                                                                                                                                                                                                                                                                        |
| `set_settlers`         | admin                     | open    | replaces the settler set and threshold                                                                                                                                                                                                                                                                                 |
| `pause`                | admin                     | open    | sets or clears the pause flag                                                                                                                                                                                                                                                                                          |
| `set_claim_delay`      | admin                     | open    | sets the seconds claims wait after `settle` (default 86400, one day; never zero); a settlement keeps the delay it was installed with                                                                                                                                                                                   |
| `create_vault`         | sponsor                   | blocked | SPL Token or Token-2022; rejects transfer-fee, transfer-hook, permanent-delegate, non-transferable and confidential-transfer mints                                                                                                                                                                                     |
| `fund`                 | anyone                    | open    | `transfer_checked`, then checks the vault received the exact amount                                                                                                                                                                                                                                                    |
| `set_managers`         | sponsor                   | open    | allowance never below reserved plus spent; a full list replaces an inactive manager with nothing reserved                                                                                                                                                                                                              |
| `reserve`              | settler threshold         | blocked | the manager's chain must be the task's chain; bounded by the manager allowance the sponsor set and the available balance                                                                                                                                                                                               |
| `release`              | settler threshold         | open    | returns a reservation to the vault; repeating it is a no-op                                                                                                                                                                                                                                                            |
| `extend_deadline`      | settler threshold         | blocked | moves a reserved reservation's deadline later, for a task whose expiry the task chain extended; only forward and into the future                                                                                                                                                                                       |
| `release_expired`      | anyone                    | open    | returns an unsettled reservation to the vault once its deadline has passed (`ReservationNotExpired` before); same bookkeeping and `TaskReleased` event as `release`                                                                                                                                                    |
| `settle`               | settler threshold         | blocked | installs the award root, net total and fee of a reserved task; the rest of the reservation returns to the vault; a second settle fails                                                                                                                                                                                 |
| `claim`                | anyone (relayer)          | blocked | pays an award leaf, proven against the settled root, to the worker's `PayoutBinding` address; creates the leaf's `ClaimReceipt`                                                                                                                                                                                        |
| `claim_fee`            | config fee recipient      | blocked | pays a settled reservation's fee to any token account of the mint, once                                                                                                                                                                                                                                                |
| `revoke_settlement`    | admin                     | open    | resets a settled reservation with no claims to reserved, clears its root and restores the manager's allowance, and fails unless the vault and the manager's cap still back the restored reservation; touches only that reservation, so it needs no pause                                                               |
| `emergency_exit`       | sponsor                   | open    | takes the whole balance, defaults open reservations and unclaimed awards by advancing the epoch, and closes the vault                                                                                                                                                                                                  |
| `sweep_exited`         | sponsor                   | open    | sends tokens that reach an exited vault's token account after the exit to the sponsor's token account; `VaultNotExited` before the exit                                                                                                                                                                                |
| `bind_payout`          | anyone (relayer)          | open    | creates or replaces a `PayoutBinding` from the agent's EIP-712 signature, checked with `secp256k1_recover`; a replacement needs a higher nonce below `u64::MAX`; the signature carries a deadline and the cluster id from `Config`                                                                                     |
| `bind_payout_attested` | settler threshold         | open    | the same binding for a contract-wallet agent, attested by the settlers after they verify its ERC-1271 signature; nonce is the current one plus one; the payout is held pending and used by `claim` only one claim delay later; an earlier attested payout that is already effective becomes the binding's payout first |

Settler signatures are passed as signer accounts after the named accounts. Every state change
emits an event through `emit_cpi!`. Settlement, claims and the award leaf format are in
`../docs/specs/sponsored-tasks/settlement.md`.

The payout binding's EIP-712 typed data is in
`../docs/specs/sponsored-tasks/payout-binding.md`.

## DREAMS burn program

`programs/dreams-burn` is a burn-only sink for DREAMS. The Base `DreamsBurnForwarder`
(`../evm/src/dreams-burn/`) takes DREAMS deposits against burn intents and, at most once a week,
lets anyone bridge its whole balance over the DREAMS Hyperlane warp route to the burn authority
below. The route releases it to that authority's associated token account, and anyone can then
burn it.

| Account          | Seeds                                        | Holds                                               |
| ---------------- | -------------------------------------------- | --------------------------------------------------- |
| `burn_authority` | `"burn", mint`                               | nothing; a PDA that only signs burns                |
| vault            | associated token account of `burn_authority` | the bridged DREAMS, burned whole by the next `burn` |

| Instruction | Signer | Notes                                                                                                                                                                      |
| ----------- | ------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `burn`      | none   | `BurnChecked` of the vault's whole balance on the canonical DREAMS mint (`GMzuntWYJLpNuCizrSR7ZXggiMdDzTNiEmSNHHunpump`); `NothingToBurn` when empty; emits `DreamsBurned` |

The program has no state, no admin, no pause and no transfer or close path, and signs for the
burn authority only to burn. The `any-mint` feature lifts the mint pin for localnet and devnet
builds only. Its upgrade authority is removed after deployment, so nothing can add another path.
`scripts/deploy.sh` deploys only `sponsored_tasks` today. For testnet simulation,
`scripts/deploy-dreams-burn-devnet.sh <devnet|localnet>` builds an `any-mint` copy with the
devnet program id in a scratch directory and deploys it; it refuses `mainnet-beta` and any RPC
whose genesis hash is mainnet's.

## Commands

```sh
make contract solana build   # anchor build: program .so and IDL under target/
make contract solana test    # build, then LiteSVM tests (cargo test)
make contract solana lint    # cargo fmt --check and clippy -D warnings
make contract solana idl-check  # build, then diff target/idl against the committed idl/
```

Tests run the built program in LiteSVM, with no validator and no network.

CI runs all four in the `quality-solana` job (merge queue, pushes to `main`, or PRs opted into
`full-ci`) when this directory changes. After
changing an instruction or account, copy `target/idl/*.json` into `idl/` and commit it, then run
`make solana-client` to regenerate the typed client generated from that IDL and commit it too.

## Deploy, upgrade and verify

Every deploy, upgrade and verification uses a verifiable build (`anchor build --verifiable`, in
Anchor's pinned Docker image), so the bytes on chain can be rebuilt from the public source.
`scripts/deploy.sh` holds the steps; the make targets wrap it.

```sh
make contract solana deploy devnet          # first deploy at SOLANA_PROGRAM_KEYPAIR's address
make contract solana buffer devnet          # write the build to a buffer for an upgrade
make contract solana upgrade devnet <buffer>  # upgrade from the buffer (deployer is the authority)
make contract solana verify devnet          # compare the deployed program with the build
```

- `deploy` and `upgrade` accept `localnet` and `devnet` only. On `mainnet-beta`, `buffer` writes the
  build and hands the buffer to `SOLANA_UPGRADE_AUTHORITY` (the multisig, required there); the
  multisig executes the upgrade, then `verify` checks it.
- Deploy the program fresh. Accounts created before 2026-11-05 cannot be read by the current
  program: `Config` and `Reservation` gained fields appended at their ends, and an older account is
  too short to decode. Do not upgrade a deployment that holds older accounts in place; deploy at a
  new program id and run `init_config` there (it also sets the `cluster_id` payout bindings are
  salted with).
- `deploy` refuses a program keypair whose address differs from `declare_id!`. Set the real program
  id in `declare_id!` and `Anchor.toml` in a reviewed change before the first deploy.
- `verify` is read-only: it compares `solana-verify get-executable-hash` of the build with
  `solana-verify get-program-hash` of the deployed program.
- `DRY_RUN=1` builds and prints each chain-writing command instead of running it.
- `SOLANA_RPC_URL` overrides the cluster's public endpoint; `SOLANA_PROGRAM_ID` overrides the
  `declare_id!` address for `upgrade` and `verify`.

## Keys

No keypair is committed. `declare_id!` holds a placeholder id; deployer, settler and relayer keys
come from the environment at deploy time. The deploy targets read `SOLANA_DEPLOYER_KEYPAIR` (fee
payer and upgrade authority) and `SOLANA_PROGRAM_KEYPAIR` (program id, first deploy only) as paths
to keypair files outside the repository, and refuse a path inside it.
