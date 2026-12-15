# Rev035 -- A task's backup evaluator takes the seat once when its evaluator times out

## Status

Implemented and live on all four chains on 2026-12-15: Base Sepolia (84532), Tempo Moderato (42431),
Base (8453) and Tempo (4217). Each diamond reads `diamondVersion()` 35. Rev035 is one facet cut: it
replaces `EvaluatorFacet` and adds `BackupEvaluatorFacet`. `AppStorage` gains three fields at its end.
The owner's switch (`backupEvaluatorEnabled()`) was turned on for Base Sepolia (84532) and Tempo
Moderato (42431) on 2026-12-15, and reads off on Base (8453) and Tempo (4217), where no task behaves
differently until the owner turns it on.

## Motivation

After the evaluator's deadline anyone may call `evaluatorTimeout`. It forfeits the evaluator's stake
to `feeRecipient`, clears the evaluator, and hands the task to the requester:

- a Bounty or Benchmark moves to `PendingApproval` and the requester's decision window starts;
- a delivered Claim, Pitch or Auction returns to the requester's review window.

Nothing can replace the evaluator. `assignEvaluator` needs an `Open` task with no evaluator, and the
terms freeze at the first live submission. So a silent evaluator hands every decision to a requester
who has already seen the entries, and on a contest the requester can then refund over all of them.

Rev035 lets the requester name one backup evaluator, with its own fee, while the terms are open. The
backup takes the seat once, on the evaluator's timeout, with a whole fresh evaluation window. The
timed-out evaluator's forfeited stake goes to the workers the backup's verdict awards, or back to the
requester, never to `feeRecipient`.

## Changes

### 1. `setBackupEvaluator(taskId, backup, feeBps)`

A new facet, `BackupEvaluatorFacet`, holds the setter. It sets the task's backup and its fee, or
clears both when `backup` is zero. It is relayed by the trusted forwarder with no payment, like
`assignEvaluator`.

| Check (in order)                                                           | Revert                             |
| -------------------------------------------------------------------------- | ---------------------------------- |
| The call comes through a trusted forwarder with no payment                 | `NotTrustedForwarder`              |
| The diamond is not paused                                                  | `EnforcedPause`                    |
| The caller may act as the task's requester (`LibGuards._requireRequester`) | `NotRequester`                     |
| The terms are open (`LibTerms.requireTermsOpen`)                           | `TermsFrozen`                      |
| No reservation is pending, as for `assignEvaluator`                        | `ReservationPending`               |
| An Auction has no bids yet, as for `updateTask`                            | `BidsExist`                        |
| The task has an evaluator                                                  | `BackupEvaluatorNeedsEvaluator`    |
| Clearing: `feeBps` is zero                                                 | `BackupEvaluatorFeeWithoutBackup`  |
| Setting: the owner's switch is on                                          | `BackupEvaluatorDisabled`          |
| Setting: the task's V2 hooks accept the backup as a new evaluator          | `HookRejected`                     |
| Setting: the backup is not the evaluator                                   | `BackupEvaluatorIsEvaluator`       |
| Setting: the backup is not an acting party (`LibProject.isActingParty`)    | `BackupEvaluatorIsActingParty`     |
| Setting: the backup is not the dispute resolver                            | `BackupEvaluatorIsDisputeResolver` |
| Setting: `feeBps <= 10000`                                                 | `FeeBpsTooHigh`                    |

On success it stores `{backup, feeBps}` and emits `BackupEvaluatorSet(taskId, backup, feeBps)`.

Clearing works with the switch off, so a requester can remove a stored backup before the owner turns
the switch on. Bidders price their bids against the backup and its fee, so an Auction's backup is
fixed once a bid exists, as its reward is.

Setting a backup runs the same V2 before-hook as `assignEvaluator`:
`LibHooks._before(s, taskId, A_ASSIGN_EVALUATOR, backup, 0)`, with the backup as the evaluator,
after the switch check and before the backup's own checks and the write. A backup may judge the
task, so a hook that freezes the evaluator, such as a sponsored task's hook while its sponsorship is active, refuses a backup too.
Clearing a backup runs no hook. The promotion runs none either: a hook must never block a timeout,
and the setter's veto has already covered the backup who takes the seat.

The terms freeze the backup with everything else, so a worker sees the backup and its fee before
committing. A task with an evaluator needs a mode that takes one, so the evaluator check covers the
mode. The backup posts no stake, as no evaluator does. Any address may be the backup: the contract
has no EOA, code-size or signature check on it, and a contract wallet can rule through the forwarder
and receive its fee as a plain token transfer.

`assignEvaluator` gains the reverse check: it reverts `BackupEvaluatorIsEvaluator` when the new
evaluator equals the stored backup.

### 2. Promotion inside `evaluatorTimeout`

`evaluatorTimeout` keeps its pause, payment and reentrancy guards. Under its lock it makes one call
to the diamond itself, `settleEvaluatorTimeout(taskId)`, served by `BackupEvaluatorFacet` and
refused (`NotDiamond`) for any other caller. That call runs the timeout's old checks, then forfeits
the stake and either promotes the backup or runs the timeout's old path, then releases the escrow
and runs the forfeit hooks, all moved out of `EvaluatorFacet` unchanged, in the same order and with
the same errors and events. The move keeps `EvaluatorFacet` within the EIP-170 code size limit.

The backup is promoted when the switch is on and a backup is stored. The stored backup is cleared
either way. It is passed over, and `BackupEvaluatorPassedOver(taskId, backup, reason)` is emitted,
in two cases:

| Reason | Case                                                                                        |
| ------ | ------------------------------------------------------------------------------------------- |
| 1      | A Claim, Pitch or Auction in a project whose end cannot hold `now + evaluationWindow`       |
| 2      | The backup submitted to the contest, holds the single-payee task, or became an acting party |

A passed-over task takes the old path, the requester decides, except that the forfeited stake goes
back to the requester (`LibProject.payRequester`, so a project task's pool) instead of `feeRecipient`:
a requester who named a backup never pays the platform for an evaluator who did not show. Whoever judges a task cannot work on
it or act for it, and the setter cannot foresee a later claim, entry or ownership transfer, so the
check runs again at promotion.

On promotion:

- `EvaluatorTimedOut(taskId, timedOut, forfeited)` is emitted, unchanged;
- the evaluator becomes the backup, and `evaluatorFeeBps` becomes the backup's fee;
- the evaluator stake is zero, and the forfeited amount stays in escrow (change 3);
- a Bounty or Benchmark keeps its status. `evaluatorTimeout` already set `decisionStartAt` to now,
  so the backup's deadline is `now + evaluationWindow`;
- a Claim, Pitch or Auction stays in `Review`, with `phaseDeadline = now + evaluationWindow` and the
  expiry extended to it (`LibProject.extendExpiry`);
- `revisionsUsed` carries over unchanged. Under rev034 a timeout cannot fire while a revision is
  open, so the backup never inherits one;
- `BackupEvaluatorPromoted(taskId, timedOut, backup, newDeadline)` is emitted.

The task does not go to the requester. `requesterTimeout` stays shut while the task has an
evaluator, and `refundExpired` still reverts `DeliveryPending` or `SubmissionsExist`.

If the backup times out in turn, the stored backup is empty and the old path runs: its stake is
zero, nothing goes to `feeRecipient`, and the requester decides. Promotion happens once.
`backupForfeits` is cleared then, as the promoted backup's seat ends: `F` stays in the reward, and a
task the requester reopens and gives a new evaluator has that evaluator's fee on the whole reward.
Every other way the backup's seat ends (its rejection, the task's expiry) is terminal, and
`assignEvaluator` needs an empty seat on an `Open` task, so no stale `backupForfeits` reaches a later
evaluator's fee base.

With the switch off, a stored backup is ignored and kept, and the timeout behaves exactly as before
rev035.

### 3. The forfeited stake goes to the workers or back to the requester

At promotion the forfeited stake `F` moves from the evaluator stake into the task's `reward`, and on
an Auction into its accepted price (`stakeAmount`), the base the verdict divides. `backupForfeits`
records `F`.

- **Escrow.** `LibEscrow.owed` is `reward + evaluatorStake` (plus a Claim worker's stake), so the
  task's booked liability is unchanged and stays counted in `totalLiabilities` until paid. No facet
  but `EvaluatorFacet` changes code.
- **The fee.** `LibTaskMarket._evaluatorFee` leaves `backupForfeits` out of its base, so the backup's
  fee is on the original reward (or price) only. A backup therefore gains nothing from the primary's
  forfeit.
- **The award budget.** The budget a verdict may award is `base - fee`, which now holds `F`. An award
  of the whole budget pays `F` to the workers it names, and the platform fee is taken on it as on any
  award. What a verdict leaves unawarded goes back to the requester, as it always has.
- **A rejection.** `_finalizeReject` refunds `reward - fee`, which holds `F`.
- **The backup's own timeout and expiry.** Every requester path refunds or pays `reward`, which holds
  `F`: `requesterTimeout`, `refundExpired`, and the requester's acceptance or rejection.

Once a backup is promoted, `F` is never forfeited to `feeRecipient`: it is treated like reward
money, so only the platform fee on an awarded part reaches `feeRecipient`.

A V2 hook that computes its own payout pool from `reward` and `evaluatorFeeBps` sees a pool smaller
than the budget by `F * feeBps / 10000` after a promotion. It can only award less than the budget,
and the rest goes back to the requester.

### 4. The owner's switch

`setBackupEvaluatorEnabled(bool)` is owner only and emits `BackupEvaluatorEnabledSet(enabled)`.
`backupEvaluatorEnabled()` reads it. It is storage, off on a diamond upgraded into rev035 and on a
fresh deploy, so the cut can be verified before any task uses it.

## What is cut

| Component              | Rev035                                 |
| ---------------------- | -------------------------------------- |
| `EvaluatorFacet`       | Replaced with its current selector set |
| `BackupEvaluatorFacet` | Added (five selectors)                 |
| Other facets           | Unchanged                              |
| Hooks and vaults       | Unchanged                              |

## Storage and layout

Three fields are appended after `campaignMinUnitPrice`, the last field before rev035:

```solidity
mapping(bytes32 => ITMPBackupEvaluator.BackupEvaluator) backupEvaluators; // {address backup; uint16 feeBps}
mapping(bytes32 => uint256) backupForfeits;
bool backupEvaluatorEnabled;
```

`TaskEvaluatorConfig` is unchanged. `appstorage-layout.snapshot.json` records the three fields, and
the storage-layout check proves the order. No policy value is a constant: the backup's fee comes from
the setter, and the switch is owner-set storage.

## API changes

- `ITMPBackupEvaluator` is added: the `BackupEvaluator` struct, the four events, the six errors and
  the five functions below.
- Functions: `setBackupEvaluator(bytes32,address,uint16)`, `getBackupEvaluator(bytes32)` (backup,
  fee, forfeit), `backupEvaluatorEnabled()`, `setBackupEvaluatorEnabled(bool)` and
  `settleEvaluatorTimeout(bytes32)` (the diamond's own call).
- Events: `BackupEvaluatorSet`, `BackupEvaluatorPromoted`, `BackupEvaluatorPassedOver`,
  `BackupEvaluatorEnabledSet`.
- Errors: `BackupEvaluatorDisabled`, `BackupEvaluatorNeedsEvaluator`, `BackupEvaluatorIsEvaluator`,
  `BackupEvaluatorIsActingParty`, `BackupEvaluatorIsDisputeResolver`,
  `BackupEvaluatorFeeWithoutBackup`.
- `evaluatorTimeout`, `assignEvaluator` and the evaluator fee change behaviour as in changes 1 to 3.
  `EvaluatorTimedOut` keeps its shape. No selector changes or is removed.

## Sizes

`EvaluatorFacet` measured 24,536 of 24,576 bytes of runtime code at rev034 (solc via-IR). Rev035 did
not grow it, so the timeout's settlement moved out:

- removed from `EvaluatorFacet`: the stake forfeit, the status branch for the delivered single-payee
  modes and the rest, the transfer to `feeRecipient` with its fee accounting, the
  `EvaluatorTimedOut` emit and the settlement record's forfeit;
- added to `EvaluatorFacet`: one call to the diamond itself, the `assignEvaluator` reverse check, and
  one storage read in the fee's base.

The code removed is larger than the code added. The size check on the cut measured the solc runtime
code at 23,233 bytes for `EvaluatorFacet` and 9,524 bytes for `BackupEvaluatorFacet`, both under the
24,576-byte limit. `SettlementFacet` is not touched.

## Upgrade

On every chain, `make upgrade <chain> rev035` runs `Rev035Upgrade`. On a diamond at rev034 it:

1. pauses the diamond;
2. Replaces `EvaluatorFacet`'s selectors with the new facet and Adds `BackupEvaluatorFacet`;
3. sets `diamondVersion` to 35;
4. unpauses.

The step refuses a diamond not at rev034, and a paused diamond unless `FORGE_RESUME_PAUSED=true`.
`FORGE_KEEP_PAUSED=true` leaves it paused for the verify reads. A rerun sends only the entries not
yet on the diamond with this build's code: the Replace when `EvaluatorFacet` runs other code, the Add
when the backup selectors are unrouted, a Replace of them when they route to other code. A rerun at
rev035 sends no cut and never pauses a live diamond, and a resume unpauses a diamond that was kept
paused. On Tempo each entry is its own transaction.

The switch stays off after the cut. The owner turns it on with `setBackupEvaluatorEnabled(true)`
once the cut is verified, on each chain separately.

Live tasks cannot set a backup once their terms are frozen, so their timeouts behave as before.

**Rollback.** Routing the rev034 `EvaluatorFacet` back and removing the new facet's selectors leaves
promoted tasks with the backup as their evaluator and `F` in their reward. The rev034 fee would then
include `F` in its base. Roll back only while no task has been promoted (`BackupEvaluatorPromoted`
in the indexer), or turn the switch off and fix forward.

## Tests

- `evm/test/Rev035BackupEvaluator.t.sol`:
  - **Switch.** Owner only, emits, off on a fresh diamond; off refuses the setter and leaves a stored
    backup ignored at the timeout, with the forfeit to `feeRecipient` as before; a backup set with
    the switch on, then the switch off, can still be cleared.
  - **Setter.** Set, clear and the events; a contract wallet and the fee bounds; every refusal in the
    table above; frozen once a contest has an entry or a single-payee task is taken, and once an
    Auction has a bid; paused.
  - **Reverse check.** `assignEvaluator` refuses the stored backup.
  - **Hooks.** Setting runs the assign-evaluator before-hook once, with the backup; a vetoing hook
    refuses it; clearing and the promotion run no hook, so a vetoing hook blocks neither.
  - **Diamond-only call.** `settleEvaluatorTimeout` refuses any caller but the diamond.
  - **Contests.** Bounty and Benchmark: promotion with its events and fresh deadline, the
    requester's timeout shut, the old evaluator refused, an over-budget award refused, the whole
    budget paid to the workers with the backup's fee on the reward only; an unawarded forfeit back
    to the requester; the backup's own timeout once only, then `requesterTimeout` refunding the
    reward and the forfeit; a backup that entered passed over, with the forfeit to the requester.
  - **Single payee.** Claim, Pitch and Auction: promotion in `Review` with the expiry extended, the
    window boundary, the worker paid the forfeit, an Auction's unused cap back; a rejection refunding
    the forfeit; an overturned verdict refunding the backup's fee; the backup's own timeout returning
    the task to the requester; a backup holding the task passed over, with the forfeit to the
    requester; no backup, no change; the promoted backup requesting a rev034 revision.
  - **Reopen.** Claim and Pitch: the backup's own timeout clears `backupForfeits`; the requester
    rejects and the task reopens, with or without `updateTask` lowering the reward below `F`; a new
    evaluator's fee is on the whole reward, and its own timeout forfeits to `feeRecipient` as before.
  - **Projects.** A project end that cannot hold the window passes the backup over; one that can
    promotes it with the expiry extended; a backup that became the project owner is passed over; the
    setter refuses the project owner as backup and the former requester as caller; the backup's own
    timeout returns the task to the requester.
  - The escrow balance equals `totalLiabilities` after every step.
- `evm/test/Rev035Upgrade.t.sol` checks the upgrade:
  - the cut replaces `EvaluatorFacet`, adds the new facet and keeps every other route;
  - the Tempo split cut lands the same routing;
  - a rerun after only the Add or only the Replace sends the rest;
  - a backup facet routed to other code is Replaced;
  - it refuses a diamond not at rev034 and a paused diamond unless resuming;
  - a rerun sends no cut and never pauses; a resume unpauses a kept-paused diamond;
  - the switch stays off;
  - every Tempo entry stays under the transaction cap.

  `DiamondSelectorParity` walks a diamond through every step to rev035.

- The smoke path `make smoke backup-evaluator` covers a local stack: every role (requester, worker,
  evaluator, backup, resolver, a stranger and the owner), every terminal state after a promotion,
  the setter's refusals, and the status polled after each call.

## Affected files

| File (under `packages/contracts/`)                                    | Change                                    |
| --------------------------------------------------------------------- | ----------------------------------------- |
| `evm/src/facets/BackupEvaluatorFacet.sol`                             | New (1, 2, 3, 4)                          |
| `evm/src/facets/EvaluatorFacet.sol`                                   | Timeout settles through the new facet (2) |
| `evm/src/libraries/LibBackupEvaluator.sol`                            | New: the diamond's own call               |
| `evm/src/libraries/LibTaskMarket.sol`                                 | The fee leaves out the forfeit (3)        |
| `evm/src/libraries/LibAppStorage.sol`                                 | Three appended fields                     |
| `evm/src/interfaces/ITMPBackupEvaluator.sol`                          | New                                       |
| `evm/src/libraries/LibRevision.sol`                                   | `CURRENT_REVISION` 35                     |
| `evm/script/upgrades/Rev035Upgrade.s.sol`                             | New                                       |
| `evm/script/lib/FacetSelectors.sol`, `evm/script/DiamondDeploy.s.sol` | The new facet                             |
| `evm/abi/TaskMarket.json`, `evm/abi/generated/TaskMarket.ts`          | The new functions, events and errors      |
| `evm/appstorage-layout.snapshot.json`                                 | The three fields                          |
| `evm/test/Rev035*.t.sol` and the deploy and parity tests              | Tests                                     |
