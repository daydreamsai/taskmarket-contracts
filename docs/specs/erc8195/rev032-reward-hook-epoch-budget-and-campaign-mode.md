# Rev032 -- The fixed DREAMS reward hook and epoch budget go live, and campaign mode

## Status

Implemented and deployed on 2026-12-07 on Base (8453), Tempo (4217), Base Sepolia (84532) and
Tempo Moderato (42431); each diamond reads `diamondVersion()` 32. It follows rev031. On Base the
reward hook proxy was upgraded in place and its EpochBudget switched to the new budget (deployed in
block 67330777, switched in block 67335322); Base Sepolia's EpochBudget is switched too. Changes 1 and 2 deploy
contract code that rev031 built and tested but did not deploy: the `TaskTokenRewardHookV2`
implementation with rev031 changes 10, 12 and 31, and the `EpochBudget` with rev031 change 25.
Neither changes the diamond or `AppStorage`. Both concern only chains where the DREAMS reward hook is
live (Base and Base Sepolia); DREAMS does not exist on Tempo. Change 3, campaign mode, is the facet
cut this revision carries (`Rev032Upgrade`), on every chain; it appends three fields to `AppStorage`.
Changes 4 to 7 are not part of the rev032 cut: they are a hook-only upgrade made after rev032 went live.

| Chain                | CampaignFacet                                | `maxCampaignBatch()` | Reward hook (V2 proxy)                                                      |
| -------------------- | -------------------------------------------- | -------------------- | --------------------------------------------------------------------------- |
| Base 8453            | `0x85c5e9eB662133f4D1FD6625AAc60D391ae3cE56` | 250                  | Upgraded in place; EpochBudget `0xAFA6408e8F59CCC6bC08963c3B367669dF7Db0Bd` |
| Tempo 4217           | `0x777f42F367f23cAd65993d8d3b996E06b9A003fF` | 80                   | None (DREAMS does not exist on Tempo)                                       |
| Base Sepolia 84532   | `0xF0890Bb690594066AcCc67E7d99DBF040ff75735` | 250                  | EpochBudget `0x38a0882bABBca17129cC91a979fc42a104A391eE`                    |
| Tempo Moderato 42431 | `0x38a0882bABBca17129cC91a979fc42a104A391eE` | 80                   | None                                                                        |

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

### 3. Campaign mode (`CampaignFacet`)

**What it is.** A campaign is a task of mode `TMP.mode.campaign` (`TMP_CAMPAIGN`) that pays a fixed
net unit price to each qualifying entrant out of one draining budget. Settlement is not terminal:
the task stays Open while entries arrive and are paid, until the budget falls below one unit, the
requester closes it, or it expires. Two campaign types ship: Open pays any entrant; Proven pays only
an entrant whose on-chain record meets the requester's thresholds.

**Price and fee.** The requester names a net `unitPrice`, which is what each paid entrant receives.
At creation the facet computes `fee = ceil(unitPrice * feeBps / 10000)` from the fee snapshotted on
the task and stores `unitGross = unitPrice + fee`. Both are fixed for the campaign's life: a later
change to the default fee does not reprice it. At 750 bps a 0.10 USDC unit costs 0.1075 USDC.
Creation reverts `UnitPriceTooLow` below 0.10 USDC (`LibCampaign.MIN_UNIT_PRICE`, 100000 at six
decimals; rev033 makes the minimum an owner-set parameter that reads 0.10 until the owner sets it).

**Budget.** The budget is `task.reward`; there is no separate remaining-budget field. Creation
reverts `BudgetNotWholeUnits` unless `reward % unitGross == 0`, top-ups add whole units and each
paid entry takes one `unitGross`, so the budget is always a whole number of units and the last unit
leaves exactly zero. The most entries a campaign can pay is `reward / unitGross`; there is no other
ceiling.

**Creation.** `createCampaign(config, hookConfig, content, terms, params)` is the only way to create
a campaign; `createTask` keeps refusing the mode (`InvalidMode`). It is relayed by a trusted forwarder
that reports the reward as its payment, and goes through the same task creation as every other
mode (`LibTaskCreation.recordCampaign` and `attachAndBook`), with three differences: a campaign has
no evaluator, no reserved worker and no project; `config` must leave the pitch and bid deadlines and
the auction subtype at zero (`InvalidCampaignParams`); and a transforming hook, including one that
takes a hook fee (capability bit 26 or 27), is refused (`CampaignHookNotAllowed`), since a campaign
settlement has no awards for it to rewrite. `params` carries the type, the settler, the unit price,
the settler's allowance and the Proven thresholds. An Open campaign must leave both thresholds at
zero; a Proven one must set at least one, with `minAvgRating` at most 1000.

**Terms.** A campaign's terms are fixed from creation: `LibTerms.requireTermsOpen` reverts
`TermsFrozen` for a campaign, so `updateTask` and `assignEvaluator` refuse it. Its budget grows only
through `topUpCampaign(taskId, units)`, which the requester may call before expiry and while the
campaign is not closing, with a forwarded payment of exactly `units * unitGross`. Nothing lowers the
budget except settlement and the close refunds. The only term a campaign reads is
`decisionWindowSecs` (zero means the seven-day default), which sets both settle graces below.

**Entering.** `enterCampaign(taskId, entryHash, payout)` records one entry per worker. It is not
`submitWork` (which now reverts `InvalidMode` for a campaign): it never touches
`taskActiveSubmissionCount`, so entries never block `refundExpired`. It is forwarder-relayed only,
so the platform's admission control and rate limits gate entries, and the worker is the forwarder's
authenticated sender. It refuses the requester (and, on a project task, anyone who acts for it) and
the settler (`InvalidWorker`), a second entry (`AlreadyEntered`), a zero or diamond payout
(`InvalidPayout`), a zero `entryHash` (`EmptyDeliverable`), a paused diamond, an expired task
(`TaskIsExpired`: entering closes at expiry) and a closing campaign (`CampaignIsClosing`). On a
Proven campaign it reverts `NotQualified` for a worker below the thresholds, so the worker learns at
once; the binding check is at settle. The payout address is part of the call the worker signed and
is bound to the entry; settlement pays only that address. The `beforeSubmitWork` hooks run, and an
observer sees the `SubmitWork` action. Each entry adds one to the campaign's pending count.

**Who settles.** `settleCampaign(taskId, workers[])` and `rejectCampaignEntries(taskId, workers[])`
accept two callers, both resolved through `_effectiveSender`, so either may call directly or through
the forwarder: the task's requester (checked by `_requireRequester`) and the task's `settler`. The
settler is named at creation and is a dedicated platform key, not the relayer; the backend names it
by default on an Open campaign and leaves it zero on a Proven one, so only the requester settles
there. `setCampaignSettler(taskId, settler, allowance)` is requester-only and allowed while the campaign is
open and not closing (`CampaignIsClosing`): zero revokes the settler, and the settler may never be the requester or
a worker with an entry (`InvalidSettler`). `allowance` caps the payouts the settler may make, in
units (zero means no cap); its count starts again from zero each time the settler is set. A
compromised settler can pay only workers who signed their own entry, once each, at the frozen
price, to the payout address bound at entry, out of the task's budget and within the allowance.

**Settling a batch.** Each batch first checks, and reverts on: a task that does not exist, is not a
campaign (`NotACampaignTask`) or is not Open; a caller that is neither the settler nor acts for the
requester (`NotRequester`); a paused campaign (`CampaignIsPaused`, settle only); an empty batch
(`EmptyBatch`); a batch over the cap (`BatchTooLarge`); an address named twice anywhere in the batch
(`DuplicateInBatch`, checked with transient marks that are cleared again before the batch runs); and
a batch after the settle grace (`SettleGraceOver`). It then walks the batch in order. While the
budget holds at least one unit, each entry is either paid or skipped with
`CampaignEntrySkipped(reason)`:

| Reason               | When                                                                         |
| -------------------- | ---------------------------------------------------------------------------- |
| `NotEntered`         | the worker never entered                                                     |
| `AlreadyPaid`        | the entry was paid before                                                    |
| `Rejected`           | the entry was rejected                                                       |
| `NotQualified`       | a Proven campaign, and the worker's record is below a threshold now          |
| `AllowanceExhausted` | the settler is calling and has made its allowance of payouts                 |
| `TransferFailed`     | the USDC transfer reverted or returned false (for example, a blocked payout) |

A paid entry is marked paid before its transfer and takes `unitGross` from the budget. A failed
transfer leaves the entry unpaid and the budget untouched, so the entry can be settled later. When
the budget falls below one unit the batch stops: the affordable prefix is paid and the rest of the
batch is left as it was, with no event. Because every repeat is a skip, a relayer that replays a
batch moves nothing. After the loop the batch makes one fee transfer of `paid * fee` to the fee
recipient (a failure reverts the batch), adds what it paid to the settlement tallies, emits
`CampaignBatchSettled(taskId, paid, rewardLeft, settledCount)`, a snapshot of the budget left and the
entries paid so far, and ends with `LibEscrow.release(s, taskId, balanceBefore)`. Escrow therefore
checks every batch: `EscrowOverdrawn` reverts any batch that moved more out of the diamond than it
took from `task.reward`.

**Rejecting.** `rejectCampaignEntries` makes the same checks except the pause: rejection is allowed
while settlement is paused, and the allowance does not apply to it. Each entered, unpaid and
unrejected worker is recorded in `taskRejectedWorkers` and `SubmissionRejected` is emitted; any other
worker is skipped as `NotEntered`, `AlreadyPaid` or `Rejected`. A rejected worker cannot enter again.
No hook runs per rejection.

**Pending count.** Each entry adds one; each settle or reject of an entered worker subtracts one.

**Proven thresholds.** A Proven campaign stores `minCompletedTasks` and `minAvgRating`. A worker
qualifies when its `WorkerStats.completedTasks` is at least `minCompletedTasks` and, when
`minAvgRating` is nonzero, it has at least one rating and `totalStars * 10 / ratedTasks` is at least
`minAvgRating`. That is the 0-1000 scale `getAverageRating` returns: each rating is 0-100, so 800
means a mean rating of 80. (`ITMPCore`'s `WorkerStats` comment had documented a scale of 100; it is
corrected to match `getAverageRating`.) A worker with no ratings fails any nonzero rating minimum.
The check runs at settle, from the record as it is then; the check at entry only fails fast.

**Pause.** `setCampaignPaused(taskId, paused)` is requester-only. While paused, settle batches
revert; entering, rejecting, closing and top-ups still work. A closing campaign cannot be paused
(`CampaignIsClosing`); unpausing it is allowed.

**Close and its hold-back.** `closeCampaign(taskId)` is requester-only and allowed until the settle
grace after expiry. It ends entry at once and refunds the budget except one unit for each pending
entry, at most the units left. With nothing held the campaign ends now. Otherwise the held units
stay in `task.reward`, and settlement and rejection of the pending entries stay open until
`closingUntil`: the close plus `decisionWindowSecs`, or the settle grace after expiry if that is
sooner. `CampaignClosed(taskId, refunded, held, settleUntil)` reports it. The campaign ends as soon as
no pending entry is left; otherwise, once `closingUntil` has passed, anyone may call
`finishCampaign(taskId)`, which refunds what is left. `campaignUnitsLeft` reads zero while closing,
since the held units are open to no new entry.

The close also clears a pause, emitting `CampaignPaused(taskId, false)`, and while closing the
requester can neither pause settlement nor change or revoke the settler. The hold-back covers the
settler as it is at the close: each pending entry is either paid by that settler during the grace or
turned down by a rejection that is on-chain and visible (`SubmissionRejected`). In rev032 the
settler is fixed only from the close, so a requester can revoke the settler or cut its allowance
just before closing; the pending entries are then neither paid nor visibly rejected, and
`finishCampaign` refunds the held units. Rev033 closes that gap: `closeCampaign` waits one decision
window after the settler was last replaced, revoked or capped lower while entries are pending (see
the rev033 document). It does not guarantee
payment: the requester may still reject entries during the grace, and an entry the settler skips
(a Proven worker below the thresholds, a failed transfer, the settler's allowance spent) stays
pending and its unit is refunded by `finishCampaign`. On a campaign with no settler, the Proven
default, only the requester settles, so there the hold-back only delays the refund until
`closingUntil`. `cancelTask` refuses a campaign (`InvalidMode`), since it would refund without the hold-back.

**How a campaign ends.**

- The budget falls below one unit after a batch: Accepted. Whole units leave nothing to refund.
- A close with nothing held, a closing campaign whose last pending entry is settled or rejected, or
  `finishCampaign`: the rest of the budget is refunded; Accepted when any entry was paid, otherwise
  Cancelled.
- Expiry: entering closes at `expiryTime`; settling and rejecting stay open until
  `expiryTime + decisionWindowSecs`, and `refundExpired` reverts `TaskNotYetExpired` until then. After
  it, `refundExpired` refunds the budget and the task is Expired.

An ending in the facet emits `CampaignEnded(taskId, status, refunded)`, writes the settlement record
and runs the after-callbacks as any exit does (best effort): `afterComplete` with an empty verdict
when Accepted, `afterCancel` when Cancelled; `refundExpired` runs `afterExpire`. Settled entries are
final: nothing reverses or claws back a payout.

**Settlement record.** Each batch and each close refund adds what it moved to the task's running
settlement totals (`LibSettlement.forfeit`, which carries any non-terminal transition), and the end
adds the last transition, so the record covers the whole campaign: `workerPaid` is the net paid to
entrants, `protocolFee` the fees and `requesterRefund` every refund. `awardCount` stays zero; the
paid count is the campaign's `settledCount`.

**Reputation.** A campaign payout sends no ERC-8004 feedback, sets no `taskAwarded` and does not
increment `completedTasks`, so an entry cannot be rated (`rateTask` reverts `NotAwarded`) and
campaign payouts never build a track record; otherwise a sybil could buy a Proven record for 0.1075
USDC an entry. The requester gets one feedback write when the campaign ends having paid any entry,
whichever way it ends: the `completed` event key, to the requester's bound agent, with tag2
`tmp.mode.campaign`. A campaign that paid nothing sends none.

**The existing paths.** Every other entry point refuses a campaign task: `submitWork` (`InvalidMode`),
`claimTask`, `releaseClaim` and `forfeitAndReopen` (`NotAClaimTask`), `submitPitch` and `selectWorker`
(`NotAPitchTask`), `submitProof` (`NotABenchmarkTask`), `submitBid` and `acceptAuction`
(`NotAnAuctionTask`), `acceptSubmission` (`SubmissionNotFound`: a campaign records no submission),
`acceptSubmissions` (`MultiSubmissionOnlyForBountyBenchmark`), `rejectSubmission`, `requesterTimeout`,
`rejectDelivery`, `requestRevision` and `settleLapsedReview` (`InvalidMode`), `evaluate`
(`NotEvaluator`: a campaign has no evaluator), `evaluatorTimeout` (`NotInReviewState`),
`declineReservation` (`NotReserved`), `cancelTask` (`InvalidMode`) and `updateTask` and
`assignEvaluator` (`TermsFrozen`). `LibReview`'s single-payee and decision-lapse checks name their
modes, so a campaign is neither.

**Batch bound.** A batch may name at most `maxCampaignBatch()` workers: the owner-set per-chain cap
(`setMaxCampaignBatch`, 1 to `MAX_CAMPAIGN_BATCH`, emitting `MaxCampaignBatchUpdated`), or
`MAX_CAMPAIGN_BATCH` while it is unset. `MAX_CAMPAIGN_BATCH` is 250 and the Tempo cap
(`CampaignBatchCap.TEMPO_MAX_CAMPAIGN_BATCH`, set by the deploy and the upgrade on 4217 and 42431) is
80, from `evm/test/CampaignGas.t.sol` compiled with solc 0.8.24 via-IR. The test settles a Proven
campaign whose entrants all have payout addresses holding no USDC, as the first call of a fresh
transaction, so every slot is cold and every payout writes a new balance slot:

| Batch                                                                           | Settle gas | Base transaction (estimate) | Tempo transaction (estimate) |
| ------------------------------------------------------------------------------- | ---------- | --------------------------- | ---------------------------- |
| 250, all paid                                                                   | 11,892,066 | 12,191,066                  | 69,691,066                   |
| 250, 1 in 20 each not entered, rejected and below the Proven minimum (211 paid) | 10,400,701 | 10,699,701                  | 59,229,701                   |
| 80, all paid                                                                    | 3,941,028  | 4,152,988                   | 22,552,988                   |

A paid entry costs 45,966 gas at the margin (from a 40-entry and a 160-entry batch). The transaction
estimate adds the 21k base, 512 gas of calldata per address and 150k for the forwarder's signature
check and call. Tempo charges about 250k for a new storage slot against 20k on Base, so its column
adds 230k per paid entry. The relay ceilings are 16M on Base and 28M on Tempo. A full batch of 250
uses 76% of Base's and a full batch of 80 about 81% of Tempo's, which leaves room for the batch that
ends a campaign, whose requester feedback and after-callbacks add to it, and for USDC's own transfer
costing more than the test token's. The Tempo figure is an estimate from the slot price; the
campaign smoke test checks it against receipts on the local Tempo stack.

**Events.** `CampaignCreated`, `CampaignEntered`, `CampaignEntrySettled`, `CampaignEntrySkipped`,
`CampaignBatchSettled`, `SubmissionRejected` (existing), `CampaignPaused`, `CampaignSettlerSet`,
`CampaignToppedUp`, `CampaignClosed`, `CampaignEnded` and `MaxCampaignBatchUpdated`. No
`TaskCompleted` is emitted per entry.

## Hook-only upgrade after rev032 went live

Found by a security review of the whole revision, after rev032 went live on Base and Tempo mainnet
(2026-12-07). These changes are not part of the rev032 cut. The diamond is unchanged: there is no
facet cut and no `diamondVersion` bump. Changes 4, 6 and 7 ship by upgrading the reward hook proxy
(`TaskTokenRewardHookV2`, UUPS) to a new implementation; change 5 is in the `RedeployEpochBudget`
script. None touches `AppStorage` or the hook's `HookStorage`, and the hook upgrade needs no
initializer.

### 4. A recovered completion is sized as of the settlement

**Defect.** Some completion paths call `afterComplete` best effort and skip it when the transaction
has too little gas for the hook's budget: `finalizeVerdict` after expiry, `resolveDispute`,
`settleLapsedReview` and campaign settlement. The sender picks the gas limit, so the diamond can
settle a task while the reward hook is skipped. `recoverReserve` is permissionless with no time
limit, and it sized the bonus with the wallets' ages read at recovery. A fresh requester and worker
could settle a Bounty now with the hook skipped, then recover weeks later at a full age multiplier:
past the zero-age rule and the age ramp, with epoch budget spent on a pair that would have been
paid nothing.

**Fix.** For a task now Accepted, `recoverReserve` reads the diamond's settlement record
(`getTaskSettlement`, written by every terminal transition since rev028, so for a terminal Accepted
task at its acceptance) and computes the age multipliers and the zero-multiplier check as of its
`settledAt`, for both the unreserved Bounty and
Benchmark path and a reservation an unpaid acceptance left held. The recovery then credits what the
skipped `afterComplete` would have credited at settlement time. Without a readable acceptance time an
unreserved bonus is refused (`SettlementTimeUnknown(taskId)`, the task stays recoverable) and a held
reservation is released rather than paid; `block.timestamp` is never used for a recovered bonus. The
rate, bonus % and epoch budget are still those at recovery.

### 5. The epoch budget switch is verified against the chain on both ownership paths

**Defect.** `RedeployEpochBudget` read the old budget's `globalUsed()` before its broadcast, and its
checks after the broadcast read simulated state, so the carry-over guard held only in simulation. A
claim mined before the switch (or before a Safe executes it) consumes old-budget capacity the new
budget never sees, so the epoch of the switch could emit up to the global cap again.

**Fix.** The verify run, a separate run against the chain once the switch is mined (with
`FORGE_EPOCH_BUDGET_V2_OLD` and `FORGE_EPOCH_BUDGET_V2_NEW`), is required on both paths: the script
says so and prints both addresses after a switch it makes itself as well as after printing the Safe
call. The verify run reads the old budget's `globalUsed()`, which is exact once the hook has
switched. When it is above zero it prints the amount and the global cap to set, and fails until the
new budget's global cap is at most the old cap less that amount. Once the old budget's epoch ends its
usage reads zero and the verify run accepts the lowered cap or the old one (see below for when to
restore it); a new global cap above the old one always fails. The other copied settings must still match.

The two budgets' epochs do not align: each starts at its own deployment, so the old epoch's end
falls inside one of the new budget's epochs. Keep the lowered global cap until the new budget's epoch
that contains the old epoch's end has rolled over, not just until the old budget's `globalUsed()`
reads zero. Per-worker and per-requester usage carries across the switch the same way: what a
wallet consumed on the old budget this epoch does not count against its caps on the new one. An on-chain bound on the switch
(`setEpochBudget(new, maxCarried)`) was not added: the verify run covers both paths without an ABI
change.

### 6. `setEpochBudget` and `setDiamond` refuse an address that cannot serve the hook

**Defect.** Both accepted any address. A budget with no code makes `beforeClaim` revert for every
zero-age pair and every Bounty `afterComplete` revert.

**Fix.** Both revert `NotAContract(address)` for an address with no code, and `setEpochBudget`
reverts `EpochBudgetHookMismatch(hook)` unless the budget's `hook()` is the hook proxy, so the new
budget's `setHook` comes first. `initialize` is unchanged.

### 7. A banned wallet or a zero split share counts as a zero multiplier

**Defect.** The rev031 zero-age gate looked only at age. An aged requester that is banned, or that
gets no share because `workerSplitBps` is 10000 (or an aged worker at a split of 0), is credited
nothing, yet it let a fresh counterpart's Bounty payout spend epoch budget and move vault tokens,
and a reservation skip the zero-age share.

**Fix.** The gate treats a side as a zero multiplier when its wallet is banned or its split share is
zero, as `_creditWithSplit` already credits it. Every wallet's credited amount is unchanged; only
budget and vault tokens that would have been credited to no one are no longer spent. A reservation
for such a pair is limited by the zero-age reservation share, as for two zero-age wallets.

## What is cut, upgraded in place and redeployed

| Component                  | Rev032                                                                                                  |
| -------------------------- | ------------------------------------------------------------------------------------------------------- |
| Diamond facets             | `CampaignFacet` added; Core, Evaluator, Settlement, Worker replaced                                     |
| `TaskTokenRewardHookV2`    | Upgraded in place through its UUPS proxy (change 1; again, after rev032 went live, for changes 4, 6, 7) |
| `LibWithdrawAuthorization` | Deployed once, linked into the hook implementation (change 1)                                           |
| `EpochBudget`              | Redeployed; the hook is switched to it; the old one kept (change 2)                                     |
| `RewardVault`              | Unchanged                                                                                               |
| Backend config             | `DREAMS_EPOCH_BUDGET_V2_ADDRESS_<chainId>` and its seed block                                           |
| Hook registry manifest     | The reward hook's implementation and source commit                                                      |

## Storage and layout

- `AppStorage` (change 3) gains three fields at its end, after `maxSubmissionWinners`, in this
  order: `campaigns` (`mapping(bytes32 => ITMPCampaign.Campaign)`, two slots per campaign: settler,
  type, paused, `minAvgRating`, `minCompletedTasks` and the pending count; then `unitPrice`,
  `unitGross` (both `uint48`), `settledCount`, `settlerAllowance`, `settlerPaid` and `closingUntil`),
  `campaignEntries` (`mapping(bytes32 => mapping(address => ITMPCampaign.CampaignEntry))`, one slot
  per entry: the payout address and the entry state) and `maxCampaignBatch` (`uint16`, zero meaning
  unset). `appstorage-layout.snapshot.json` is refreshed with them. Changes 1 and 2 leave it as it is.
- `TaskTokenRewardHookV2`: the two rev031 fields appended to `HookStorage` (change 1). No other field
  moves. Changes 4, 6 and 7 add no field.
- `EpochBudget`: a new deployment with the same layout; no state carries over (change 2).

## API changes

None from changes 1 and 2 beyond those listed in rev031 for the hook (`setZeroAgeReserveShareBps`,
`zeroAgeReserveShareBps`, `DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS`) and the budget (no ABI change).
Changes 4 and 6 add the hook errors `SettlementTimeUnknown(bytes32)`, `NotAContract(address)` and
`EpochBudgetHookMismatch(address)`; no selector changes.

Change 3 adds `ITMPCampaign`, served by `CampaignFacet`: `createCampaign`, `enterCampaign`,
`settleCampaign`, `rejectCampaignEntries`, `setCampaignPaused`, `setCampaignSettler`,
`topUpCampaign`, `closeCampaign`, `finishCampaign`, the views `getCampaign`, `getCampaignEntry`,
`campaignUnitsLeft`, `MAX_CAMPAIGN_BATCH` and `maxCampaignBatch`, and the owner's
`setMaxCampaignBatch`, with the events and errors listed in change 3. `TMP_CAMPAIGN` is added to
`ITMPModes`. No existing selector changes.

## Upgrade

On every chain, the campaign cut first: `make upgrade <chain> rev032` runs `Rev032Upgrade`. On a
diamond at rev031 it pauses the diamond, Adds `CampaignFacet` with all fifteen of its selectors,
Replaces `CoreFacet`, `EvaluatorFacet`, `SettlementFacet` and `WorkerFacet` with their whole
selector sets, sets the campaign batch cap to 80 on Tempo, sets `diamondVersion` to 32 and unpauses
(`FORGE_KEEP_PAUSED=true` leaves it paused). On Tempo each entry is its own transaction, as at
rev031. The other facets keep their routes: none of their paths reaches a campaign task, and
appending to `AppStorage` moves nothing they read. The step is resumable: a rerun skips the Add once
`createCampaign` is routed, re-sends the Replace entries only on Tempo before the version is bumped,
and sets the cap only when it differs. A fresh deploy routes `CampaignFacet` and stamps 32.

Then, per chain where the reward hook is live:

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
- `evm/test/TaskTokenRewardHookV2.t.sol` (changes 4, 6, 7): a fresh pair settles a Bounty with a
  50 USDC evaluator award after expiry at the least gas that settles, so the hook is skipped, and
  `recoverReserve` nine weeks later credits nothing and spends no budget, as a full-gas settlement
  does; an aged pair recovers its full bonus; a recovery without a readable settlement time is
  refused; a banned aged requester, or one with a zero share, beside a fresh worker spends no budget
  or vault tokens, while an aged requester with a share still does; `setEpochBudget` refuses an
  address with no code and a budget serving another hook, and `setDiamond` an address with no code.
  `evm/test/DeployHooksV2Scripts.t.sol` (change 5): on both ownership paths, usage the old budget
  took after the pre-broadcast check fails the verify run until the new global cap is lowered by it,
  passes once lowered and once the old epoch ends with the cap restored, and a cap above the old one
  fails.
- The behaviour of the code these changes deploy is tested as listed in rev031 (changes 10, 12, 25
  and 31).
- `evm/test/Campaign.t.sol` (change 3): creation (the snapshotted gross, the rounded-up fee, every
  creation revert, `createTask` refusing the mode, transforming and hook-fee hooks refused), entry
  (the signed payout, no submission counted, every entry revert, the Proven fail-fast,
  `beforeSubmitWork`), settlement by the settler and by the requester through the forwarder, the
  Proven thresholds at settle on the 0-1000 scale and with no ratings, every skip reason, a replay
  moving nothing, a blocked payout skipped and paid later, the allowance, every structural revert
  (including a duplicate in a tail the budget never reaches, and two batches in one transaction),
  pause, budget exhaustion settling the prefix, a fuzzed check that exhaustion leaves no dust, a
  repeat worker, reject then settle, settler revocation and replacement, the pause and the settler
  fixed while closing and a pause cleared by the close, units left reading zero while closing,
  close with and without
  pending entries (settled, rejected, held past the units left, through the grace to
  `finishCampaign`, after expiry), expiry with the settle grace and `refundExpired` (with the default
  window too), top-ups after the first entry, terms frozen, every existing path refusing a campaign,
  the settlement record across batches and `afterComplete`, the requester's one completed feedback,
  the batch cap setter, and the diamond pause.
- `evm/test/CampaignSolvency.t.sol`: a fuzzed sequence of entries, settles, rejects, top-ups, pauses,
  closes, time and ends keeps the diamond's balance equal to `totalLiabilities`, which equals what the
  open tasks hold; a Bounty beside the campaign keeps its escrow; every funded unit is paid, held or
  refunded; and the campaign can always be ended. A payout address that re-enters through a token
  callback is locked out (`ReentrancyGuardReentrantCall`), and one that reverts the transfer is
  skipped as `TransferFailed` with nothing taken.
- `evm/test/CampaignGas.t.sol`: the batch bound above.
- `evm/test/Rev032Upgrade.t.sol`: the cut lands the campaign selectors on one new facet, replaces the
  four facets, keeps every other route, sets the Tempo cap through the split cut, refuses a diamond
  not at rev031, and a rerun sends no cut. `DiamondSelectorParity` walks a diamond through every step
  to rev032, and `FacetSelectors.t.sol` checks the campaign selectors collide with no other facet's.

## Affected files

| File (under `packages/contracts/`)                                    | Change                                                                                                                              |
| --------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| `evm/script/DeployHooksV2.s.sol`                                      | `UpgradeRewardHookV2` resume and read-back (1); `RedeployEpochBudget` boundary check, resume and read-back (2), on-chain verify (5) |
| `evm/test/DeployHooksV2Scripts.t.sol`                                 | Script tests (1, 2, 5)                                                                                                              |
| `evm/src/hooks/TaskTokenRewardHookV2.sol`                             | Recovery at the settlement time (4); setter checks (6); the zero-multiplier gate (7)                                                |
| `evm/test/TaskTokenRewardHookV2.t.sol`                                | Hook tests (4, 6, 7)                                                                                                                |
| `evm/src/facets/CampaignFacet.sol`                                    | New (3)                                                                                                                             |
| `evm/src/interfaces/ITMPCampaign.sol`                                 | New (3)                                                                                                                             |
| `evm/src/libraries/LibCampaign.sol`                                   | New: minimum price, batch ceiling and cap, settle grace, Proven check (3)                                                           |
| `evm/src/interfaces/ITMPModes.sol`                                    | `TMP_CAMPAIGN` (3)                                                                                                                  |
| `evm/src/libraries/LibAppStorage.sol`                                 | Three appended fields (3)                                                                                                           |
| `evm/src/libraries/LibTaskCreation.sol`                               | `recordCampaign` and `attachAndBook`; the mode check takes the campaign arm only from them (3)                                      |
| `evm/src/libraries/LibTerms.sol`                                      | `requireTermsOpen` refuses a campaign; its status check reads one bit mask (3)                                                      |
| `evm/src/libraries/LibFeedback.sol`                                   | `tmp.mode.campaign` tag (3)                                                                                                         |
| `evm/src/facets/SettlementFacet.sol`                                  | `cancelTask` refuses a campaign; `refundExpired` waits for its settle grace and sends its feedback (3)                              |
| `evm/src/facets/WorkerFacet.sol`                                      | `submitWork` refuses any mode it does not handle (3)                                                                                |
| `evm/src/interfaces/ITMPCore.sol`                                     | `WorkerStats` rating scale comment (3)                                                                                              |
| `evm/src/libraries/LibRevision.sol`                                   | `CURRENT_REVISION` 32 (3)                                                                                                           |
| `evm/script/upgrades/Rev032Upgrade.s.sol`                             | New (3)                                                                                                                             |
| `evm/script/lib/CampaignBatchCap.sol`                                 | New: the Tempo cap (3)                                                                                                              |
| `evm/script/DiamondDeploy.s.sol`, `evm/script/lib/FacetSelectors.sol` | `CampaignFacet` and the Tempo cap on a fresh deploy (3)                                                                             |
| `evm/test/Campaign*.t.sol`, `evm/test/Rev032Upgrade.t.sol`            | Tests (3)                                                                                                                           |
