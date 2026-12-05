# Rev032 -- The fixed DREAMS reward hook and epoch budget go live, and campaign mode

## Status

Implemented; not deployed on any chain. It follows rev031. Changes 1 and 2 deploy contract code that
rev031 built and tested but did not deploy: the `TaskTokenRewardHookV2` implementation with rev031
changes 10, 12 and 31, and the `EpochBudget` with rev031 change 25. Neither changes the diamond or
`AppStorage`. Both concern only chains where the DREAMS reward hook is live (Base and Base Sepolia);
DREAMS does not exist on Tempo. Campaign mode, the facet change this revision's cut carries, is
added to this document by the change that builds it.

## Motivation

Rev031 fixed four findings in the DREAMS reward contracts and kept them out of its rollout. The live
contracts still have each problem:

- fresh wallet pairs, which the wallet-age ramp credits nothing, can reserve the whole epoch budget
  at claim (rev031 change 10);
- a Bounty or Benchmark payout to such wallets spends epoch budget it credits nothing from (rev031
  change 12);
- a requester-accepted Bounty's bonus is lost when `afterComplete` fails, since `recoverReserve` finds
  no verdict to pay from (rev031 change 31);
- raising the epoch duration after an epoch lapsed unrolled revives that epoch's usage (rev031
  change 25). Until the fixed budget is live, the owner must not raise the duration after a lapse.

Rev032 ships them with its cut.

## Changes

### 1. The rev031 `TaskTokenRewardHookV2` implementation goes live (upgraded in place)

**What ships.** The live hook proxy is upgraded in place, through UUPS, to the implementation
carrying rev031 changes 10, 12 and 31. Their behaviour, sizes and tests are described in the rev031
document; nothing in the hook's code changes in rev032.

**Why in place.** The proxy is what everything points at: the diamond's default V2 hooks list, the
attachment on every task (pinned by the proxy's codehash, which an upgrade does not change), the
`RewardVault`'s and `EpochBudget`'s `hook`, and every in-flight `RewardState`, claimable balance and
withdrawal nonce in the proxy's storage. A new proxy would strand all of them.

**Storage.** Rev031 appended two fields to the end of the hook's fixed-slot `HookStorage`:
`zeroAgeShareBpsPlusOne` and `keptAwards`. Nothing is inserted or reordered. Both start at zero:
the zero-age share reads as its default (`DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS`, 1000), and a task
accepted before the upgrade has no kept awards and recovers as before. The upgrade needs no
initializer (`upgradeToAndCall(implementation, "")`).

**Linking.** The implementation calls the external library `LibWithdrawAuthorization` (rev031 change
31). `forge script` deploys the library in its own transaction and links it; verifying the
implementation on an explorer needs the library address (`--libraries`).

**Re-pointing.** None on chain: no contract stores the implementation address except the proxy's
ERC-1967 slot. The vault, the budget, the diamond's default hooks and the backend's
`DREAMS_HOOK_V2_ADDRESS_<chainId>` all name the proxy and stay as they are. The ABI was regenerated
in rev031. Off chain, the hook registry manifest for the proxy records the implementation address,
the source commit and the gas estimates, and is regenerated for the new implementation.

**Effect on tasks in flight.** The zero-age share gates reservations made after the upgrade; a
reservation already held keeps its budget. A zero-age Bounty or Benchmark winner paid after the
upgrade spends no budget. Kept awards are stored only by a `beforeAccept` that runs after the
upgrade.

**Script.** `DeployHooksV2.s.sol:UpgradeRewardHookV2` deploys the implementation and, when the key
owns the hook, upgrades the proxy; when a Safe owns it, it prints the `upgradeToAndCall` call. For
rev032 it is safe to rerun:

- Before it deploys, it prints the wiring hash: the hash of the hook's owner, vault, budget, diamond,
  token, relayer, rate, bonus and worker split. `FORGE_REWARD_HOOK_V2_WIRING` passes it back; when
  set, the live wiring must match it.
- When the proxy already runs this build, it deploys nothing and only verifies: the implementation
  slot, and the live wiring against `FORGE_REWARD_HOOK_V2_WIRING`, which a verify requires. The
  implementation has an immutable (the UUPS self address), so its code cannot be compared with the
  build's; the build is recognised by the rev031 zero-age share getter, which no earlier build has.
  A verify after a Safe executed the upgrade so checks the wiring recorded before it, not the state
  after it.
- `FORGE_REWARD_HOOK_V2_IMPLEMENTATION` names an implementation an earlier run deployed and is
  waiting for the owner. The script then deploys nothing; it refuses an address with no code or
  without the zero-age share getter.
- After an upgrade it applies, it reads back the implementation slot and checks the wiring against
  the hash it read before the upgrade.

Forge deploys the linked `LibWithdrawAuthorization` on every run with `--broadcast`, a verify
included, so a verify runs without `--broadcast`.

### 2. The rev031 `EpochBudget` is deployed and the reward hook switched to it

**What ships.** A new `EpochBudget` with the live budget's duration, caps and owner, serving the
same hook, with rev031 change 25 (`setEpochDuration` rolls a lapsed epoch under the old duration
first). `EpochBudget` is not upgradeable, so the fix needs a new contract.

**Re-pointing.** On chain, one write: the hook owner's `TaskTokenRewardHookV2.setEpochBudget(new)`.
The new budget's `hook` is set to the hook proxy at deployment. Nothing else on chain names the
budget: the vault does not, the diamond does not, and the hook pins the budget each reservation was
made against (`reserveDependencies`, since rev028). The old budget keeps `hook` pointing at the
proxy, so a reservation pinned to it is still released there, against the epoch it was consumed in.
Bounty and Benchmark payouts, `recoverReserve` and new reservations use the new budget. Off chain:
the backend's `DREAMS_EPOCH_BUDGET_V2_ADDRESS_<chainId>` and its seed block, and the published
address tables.

**State does not carry over.** `EpochBudget` has no setter for its usage, its epoch counter or the
epoch's start, and only the hook can consume, so the old budget's state cannot be copied. The new
budget starts at epoch 1 with no usage, and its first epoch starts at its deployment. Three
consequences:

- What the current epoch already consumed on the old budget (global, per worker, per requester)
  does not count against the new caps. Switching just after an epoch boundary of the old budget,
  when its current-epoch usage reads zero, loses nothing: that usage would have reset anyway.
- The per-task totals (`taskUsage`, for the lifetime `maxUsdPerTask` cap) stay on the old budget. A
  task that consumed on the old budget is measured from zero on the new one.
- Later epoch boundaries fall at multiples of the duration from the new budget's deployment, not
  the old schedule.

The safe cut-over is therefore just after an epoch boundary, with the switch made promptly after
the deployment. Pausing the hook is not needed: the old budget keeps serving until the switch, and
the new one serves from it.

A reservation the rev028 migration seeded, before rev030 pinned seeded reservations, has no pinned
budget and releases against the hook's current budget. On the new budget such a release changes
nothing unless the epoch it recorded equals the new budget's current one, and then it lowers that
epoch's usage by the reservation's amount at most.

**Script.** `DeployHooksV2.s.sol:RedeployEpochBudget`, from rev031, deploys the copy and switches
the hook when the key owns it, or prints the `setEpochBudget` call for the owner. For rev032:

- A switch it makes itself is refused while the old budget's current epoch has global usage
  (`globalUsed() != 0`), unless `FORGE_EPOCH_BUDGET_ALLOW_CARRYOVER` is true. For a Safe-owned hook it
  prints that usage and the instruction to execute just after a boundary.
- It is safe to rerun from the same commit and build. The switch counts as made when the hook uses
  `FORGE_EPOCH_BUDGET_V2_NEW`, a budget other than `FORGE_EPOCH_BUDGET_V2_OLD`, or a budget whose
  code, with the CBOR metadata stripped, is this build's (the budget has no immutables). The
  explicit addresses hold across builds; the code comparison does not hold across compilers. Then
  it only verifies, and needs `FORGE_EPOCH_BUDGET_V2_OLD`, the budget the hook used before: the live
  budget's hook, owner, duration and four caps must match the old budget's, the old budget must
  still serve the hook, and a `FORGE_EPOCH_BUDGET_V2_NEW` that is set must be the live budget.
- `FORGE_EPOCH_BUDGET_V2_NEW` reuses a budget an earlier run deployed and is waiting for the owner,
  instead of deploying another; it must be this build and match the live budget.
- After a deployment or switch it reads back the new budget's hook, owner, duration and four caps
  against the live budget, that the old budget still serves the hook, and, when it switched, that the
  hook uses the new budget.

## Campaign mode (added by the campaign facet change)

Placeholder. The change that builds campaign mode adds its numbered change here, with its facet
cut, storage and API sections and its `Rev032Upgrade` step. Until it lands, rev032 has no facet
cut, and `LibRevision.CURRENT_REVISION` stays 31.

## What is cut, upgraded in place and redeployed

| Component                  | Rev032                                                              |
| -------------------------- | ------------------------------------------------------------------- |
| Diamond facets             | Campaign mode (to be added); none for changes 1 and 2               |
| `TaskTokenRewardHookV2`    | Upgraded in place through its UUPS proxy (change 1)                 |
| `LibWithdrawAuthorization` | Deployed once, linked into the hook implementation (change 1)       |
| `EpochBudget`              | Redeployed; the hook is switched to it; the old one kept (change 2) |
| `RewardVault`              | Unchanged                                                           |
| Backend config             | `DREAMS_EPOCH_BUDGET_V2_ADDRESS_<chainId>` and its seed block       |
| Hook registry manifest     | The reward hook's implementation and source commit                  |

## Storage and layout

- `AppStorage`: unchanged by changes 1 and 2.
- `TaskTokenRewardHookV2`: the two rev031 fields appended to `HookStorage` (change 1). No other field
  moves.
- `EpochBudget`: a new deployment with the same layout; no state carries over (change 2).

## API changes

None from changes 1 and 2 beyond those listed in rev031 for the hook (`setZeroAgeReserveShareBps`,
`zeroAgeReserveShareBps`, `DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS`) and the budget (no ABI change).

## Upgrade

Per chain where the reward hook is live, after the rev032 cut (until campaign mode lands, a diamond
at rev031 is enough; `UpgradeRewardHookV2` refuses one below rev030):

1. Upgrade the reward hook in place: `DeployHooksV2.s.sol:UpgradeRewardHookV2` with
   `FORGE_REWARD_HOOK_V2_ADDRESS`. A Safe-owned hook gets the printed `upgradeToAndCall`; rerun
   without `--broadcast`, with `FORGE_REWARD_HOOK_V2_IMPLEMENTATION` and the printed
   `FORGE_REWARD_HOOK_V2_WIRING`, once it executes, to verify.
2. Just after an epoch boundary of the live budget, deploy the new budget and switch the hook:
   `DeployHooksV2.s.sol:RedeployEpochBudget` with `FORGE_REWARD_HOOK_V2_ADDRESS`. A Safe-owned hook
   gets the printed `setEpochBudget`, executed while the old budget's `globalUsed()` still reads
   zero; rerun with `FORGE_EPOCH_BUDGET_V2_NEW` and `FORGE_EPOCH_BUDGET_V2_OLD` once it executes, to
   verify.
3. Point the backend's `DREAMS_EPOCH_BUDGET_V2_ADDRESS_<chainId>` at the new budget, regenerate the
   hook registry manifest, and update the published addresses.

The two steps are independent; step 2 waits for an epoch boundary, so it usually follows step 1.

## Tests

- `evm/test/DeployHooksV2Scripts.t.sol`: with the key owning the hook, the upgrade applies, keeps
  the proxy codehash, wiring and default-hook attachment, and refuses a wiring hash that differs; a
  rerun, with or without the implementation, sends nothing and needs the wiring hash. Under a Safe,
  a rerun with the pending implementation deploys nothing and verifies once the owner applies it, a
  verify fails when the wiring changed from the hash recorded before the upgrade, and an address
  that is not a rev031 build, or has no code, is refused. The budget switch is refused while the old
  budget's epoch has usage and made at the boundary, leaving the old budget serving the hook; a
  rerun sends nothing, needs the old budget and fails when a cap differs from it; a budget whose
  code differs only in metadata is this build, and once the hook moved off the old budget a rerun
  verifies even when the code comparison fails; the carryover override switches mid-epoch and
  leaves that usage on the old budget; under a Safe a rerun reuses the pending budget, one whose caps
  differ is refused, a rerun after the owner switches only verifies, and one naming another budget
  is refused.
- The behaviour of the code these changes deploy is tested as listed in rev031 (changes 10, 12, 25
  and 31).

## Affected files

| File (under `packages/contracts/`)    | Change                                                                                                         |
| ------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| `evm/script/DeployHooksV2.s.sol`      | `UpgradeRewardHookV2` resume and read-back (1); `RedeployEpochBudget` boundary check, resume and read-back (2) |
| `evm/test/DeployHooksV2Scripts.t.sol` | Script tests (1, 2)                                                                                            |
