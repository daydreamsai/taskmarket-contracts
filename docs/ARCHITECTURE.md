# TaskMarket Contract Architecture

Developer reference for non-obvious technical decisions in the Diamond proxy and facet design.

---

## Diamond Proxy (EIP-2535)

TaskMarket uses the Diamond proxy pattern. The proxy address is permanent — it is what gets
deployed on-chain, listed in the UI, and what users interact with. Logic is split across
seventeen facet contracts, each under the EIP-170 24,576-byte limit. Facets are upgradeable
individually via `diamondCut` without redeploying the proxy.

All calls enter through `Diamond.fallback()`, which looks up the target facet address in
`LibDiamond.DiamondStorage` using the 4-byte selector, then delegates via `delegatecall`.
All facets execute in the Diamond's storage context, sharing `AppStorage`.

---

## Facets

At rev035 a fresh diamond routes 202 selectors to seventeen facets. The lists below are the steady-state selector
sets in `evm/script/lib/FacetSelectors.sol`, the single source both `DiamondDeploy` and every
`script/upgrades/RevNNNUpgrade` step read, so a diamond upgraded through every revision routes exactly
what a fresh deploy routes (`test/DiamondSelectorParity.t.sol`). A function a facet defines but the list
omits is not routed. When a revision moves a selector between facets, the selector keeps its signature.

| Facet                  | Role                                                       | Functions                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| ---------------------- | ---------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `DiamondCutFacet`      | EIP-2535 upgrade                                           | `diamondCut`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `DiamondLoupeFacet`    | EIP-2535 introspection and ERC-165                         | `facets`, `facetFunctionSelectors`, `facetAddresses`, `facetAddress`, `supportsInterface`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `AdminFacet`           | Owner, pause, forwarders, fees and per-chain parameters    | `paused`, `pause`, `unpause`, `transferOwnership`, `acceptOwnership`, `owner`, `pendingOwner`, `addForwarder`, `removeForwarder`, `isTrustedForwarder`, `setDefaultFeeBps`, `setFeeRecipient`, `setReputationRegistry`, `diamondVersion`, `setDiamondVersion`, `minAppealWindowSecs`, `setMinAppealWindowSecs`, `minFeedbackGas`, `setMinFeedbackGas`, `setTermsBounds`, `setTaskLimits`, `taskLimits`, `minEvaluationWindowSecs`, `setMinEvaluationWindowSecs`, `setIdentityRegistry`, `identityRegistry`, `sweepSurplus`, `backfillLiabilities`, `completeLiabilities`, `hookGasStipend`, `setHookGasStipend`, `maxSubmissionWinners`, `setMaxSubmissionWinners`                                                                                         |
| `CoreFacet`            | Task creation and update                                   | `createTask` (three overloads), `updateTask`, and the constants `BOUNTY`, `CLAIM`, `PITCH`, `BENCHMARK`, `AUCTION`, `AUCTION_DUTCH`, `AUCTION_ENGLISH`, `AUCTION_REVERSE_DUTCH`, `AUCTION_REVERSE_ENGLISH`, `MAX_BIDS_PER_TASK`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `WorkerFacet`          | Claims, selection, pitches, proofs and deliveries          | `claimTask` (two overloads), `selectWorker`, `submitPitch`, `submitProof`, `submitWork`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| `AuctionFacet`         | Bids and winner selection                                  | `submitBid`, `selectLowestBidder`, `acceptAuction`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `AcceptanceFacet`      | Acceptance and payout                                      | `acceptSubmission`, `acceptSubmissions`, `settleLapsedReview`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `EvaluatorFacet`       | Evaluator assignment, verdicts, appeals and timeouts       | `assignEvaluator`, `evaluate`, `appeal`, `finalizeVerdict`, `resolveDispute`, `evaluatorTimeout`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `BackupEvaluatorFacet` | Backup evaluator (rev035)                                  | `setBackupEvaluator`, `getBackupEvaluator`, `backupEvaluatorEnabled`, `setBackupEvaluatorEnabled`, `settleEvaluatorTimeout`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `SettlementFacet`      | Review loop, rejections, release, cancellation and refunds | `rejectDelivery`, `requestRevision`, `releaseClaim`, `rejectSubmission`, `forfeitAndReopen`, `cancelTask`, `refundExpired`, `declineReservation`, `requesterTimeout`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| `RatingFacet`          | Ratings and worker stats                                   | `rateTask`, `getCredibility`, `getAverageRating`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `FeedbackFacet`        | Reputation feedback values and agent binding               | `setFeedbackValue`, `feedbackValue`, `requesterAgentOf`, `workerAgentOf`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `RegistryFacet`        | Read-only protocol views                                   | `getTask`, `getWorkerStats`, `requesterNonce`, `getTaskState`, `getTaskContext`, `getTaskVerdict`, `evaluatorFor`, `taskMode`, `defaultFeeBps`, `feeRecipient`, `totalFeesCollected`, `feeForTask`, `reputationRegistry`, `getTaskEvaluatorConfig`, `getTaskAuctionConfig`, `getTaskMetadata`, `getTaskPitchConfig`, `getBids`, `usdcToken`, `taskPitchHashes`, `taskProofHashes`, `taskSubmissionHashes`, `hasWorkerRated`, `stakeForfeit`, `taskSubmissionHashExists`, `taskActiveSubmissionCount`, `taskHasSubmissions`, `taskRejectedWorkers`, `getTaskHooks`, `totalLiabilities`, `escrowRecord`, `liabilitiesInitialised`, `getTaskTerms`, `getTaskClock`, `termsBounds`, `getReservation`, `isSettling`, `MAX_SUBMISSION_WINNERS`, `reviewDeadline` |
| `ProjectFacet`         | Projects, grants and the funding pool                      | `createProject`, `projectPoolId`, `closeProject`, `createProjectTask`, `getProject`, `projectOf`, `taskCreatedBy`, `projectTaskCount`, `projectTasks`, `projectCount`, `grantOperator`, `acceptGrant`, `revokeOperator`, `getGrant`, `taskOperator`, `drawTopUp`, `initFundingPool`, `fundingPool`, `fund`, `claim`, `refundProjectTask`, `raiseGrantCap`, `lowerGrantCap`, `setGrantLimits`, `getGrantLimits`, `proposeProjectOwner`, `cancelProjectOwner`, `acceptProjectOwner`, `extendProject`, `pendingProjectOwner`                                                                                                                                                                                                                                  |
| `HookDispatchFacet`    | Hook dispatch, called by the diamond on itself             | `hookAttach`, `hookReadManifest`, `hookBefore`, `hookObserve`, `hookAcceptV2`, `hookSettle`, `hookCall`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| `HooksV2Facet`         | Hook views, defaults and participant hook calls            | `getTaskHooksV2`, `getTaskHookVersion`, `getTaskSettlement`, `getDefaultHooksV2`, `hookCapabilityGas`, `maxHookFeeBps`, `hookCallSeq`, `setDefaultHooksV2`, `setHookCapabilityGas`, `setMaxHookFeeBps`, `withActionData`, `callTaskHook`, `taskCallerRoles`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `CampaignFacet`        | Campaign mode                                              | `createCampaign`, `enterCampaign`, `settleCampaign`, `rejectCampaignEntries`, `setCampaignPaused`, `setCampaignSettler`, `topUpCampaign`, `closeCampaign`, `finishCampaign`, `getCampaign`, `getCampaignEntry`, `campaignUnitsLeft`, `MAX_CAMPAIGN_BATCH`, `maxCampaignBatch`, `setMaxCampaignBatch`, `claimCampaignRefund`, `campaignRefundOwed`, `campaignRefundsParked`, `campaignSettlerWeakenedAt`, `campaignMinUnitPrice`, `setCampaignMinUnitPrice`                                                                                                                                                                                                                                                                                                 |

The hook functions `hookAttach` to `hookCall` are internal to the diamond: `HookDispatchFacet` guards
each with `onlySelf`, so other facets reach it by calling the diamond's own address.

---

## AppStorage

All state is unified in `AppStorage`, a struct stored at a deterministic slot:

```solidity
bytes32 constant APPSTORAGE_SLOT = keccak256("taskmarket.appstorage.v1");
```

Every facet accesses it via `LibAppStorage.appStorage()`. The struct is defined in
`src/libraries/LibAppStorage.sol`.

**Adding new state**: append to the END of the struct. Never insert between existing fields.
No `__gap` is needed: the struct lives at a fixed `keccak256` slot and appending is always
safe. New fields zero-initialise by default; use lazy-init in the facet function body if a
non-zero default is needed.

## Shared Libraries

Facets share internal helpers through libraries in `src/libraries/`:

- `LibGuards` -- forwarder, pause and reentrancy guards, effective-sender resolution and the
  reported-payment checks
- `LibHooks`, `LibHooksV2` -- hook resolution, capability bits, hook context and bounded hook dispatch
- `LibTaskMarket` -- evaluator configuration, appeal window and feedback gas helpers
- `LibTaskCreation`, `LibTaskLimits` -- the one task-creation path and the per-chain tag and hook limits
- `LibTerms`, `LibReview` -- task terms and their defaults, the review window and revision clock
- `LibAwards`, `LibPayout`, `LibSettlement` -- the award rules a verdict, ruling or hook result must
  meet, award transfers, and the per-task settlement record
- `LibEscrow` -- booked liabilities per task and the solvency check
- `LibProject` -- acting parties, expiry extension and what a project task draws from its pool
- `LibCampaign`, `LibFeedback` -- campaign constants and reads, and the only caller of the reputation registry
- `LibRevision` -- `CURRENT_REVISION`, the version a fresh deploy stamps

---

## Task Struct Split

The `Task` struct in `ITMPCore` has 12 fields. This is a hard ceiling, not a style preference.

### Why

`forge coverage` forcibly disables `via_ir` and the Solidity optimizer to generate accurate
source mappings. Without `via_ir`, the legacy ABI encoder puts every field of a returned struct
on the Yul stack simultaneously. The Yul stack limit is 16 slots. A struct with N fields
needs N + 2 slots (N values + `headStart` + `RET`). At 12 fields that is 14 slots — safely
under the limit. At 13 or more fields coverage compilation fails with
`Stack too deep. Try compiling with --via-ir`.

The design follows the Uniswap V4 / Aave split-by-concern pattern: a lean core struct for
fields used on every execution path; extension fields in separate mappings keyed by `taskId`.
A monolithic struct with all task fields would exceed the stack limit and make `forge coverage`
unusable.

### What lives where

| Mapping                | Getter                     | Fields                                                                                                          | When non-zero                              |
| ---------------------- | -------------------------- | --------------------------------------------------------------------------------------------------------------- | ------------------------------------------ |
| `tasks`                | `getTask()`                | id, requester, worker, status, mode, reward, expiryTime, stakeAmount, feeBps, deliverable, rating, hookContract | always                                     |
| `taskMetadata`         | `getTaskMetadata()`        | createdAt, claimedAt, contentHash, contentURI                                                                   | always (set at creation)                   |
| `taskPitchConfigs`     | `getTaskPitchConfig()`     | pitchDeadline                                                                                                   | PITCH mode only                            |
| `taskAuctionConfigs`   | `getTaskAuctionConfig()`   | bidDeadline, maxPrice, auctionSubtype, lowestBidder, lowestBidPrice                                             | AUCTION mode only                          |
| `taskEvaluatorConfigs` | `getTaskEvaluatorConfig()` | evaluator, evaluatorStake, evaluatorFeeBps, evaluationWindow, appealWindow, disputeResolver                     | evaluator assigned                         |
| `taskTerms`            | `getTaskTerms()`           | review, decision, reopen, resolution and accept windows, stake terms, reject outcome and fee, `maxRevisions`    | always (set at creation)                   |
| `taskClocks`           | `getTaskClock()`           | deliveredAt, decisionStartAt, revisionsUsed, revisionDueAt                                                      | single-payee delivery, revision or timeout |
| `backupEvaluators`     | `getBackupEvaluator()`     | returns (backup, feeBps, forfeit); the forfeit is read from `backupForfeits`                                    | a backup is set (rev035)                   |

### Rule for new fields

Do not add fields to the core `Task` struct. New task-related fields go into an existing
extension mapping if they fit the same concern, or into a new mapping appended to `AppStorage`
if they represent a new concern.

---

## phaseDeadline Dual Purpose

`phaseDeadline[taskId]` has two distinct meanings depending on task state:

- **Review state**: holds the evaluation deadline. Set by `submitWork` when the task
  transitions to `Review`. Read by `evaluatorTimeout` to check whether the evaluator has
  missed their window. While the evaluator has a revision request open (rev034) it holds
  `revisionDueAt + evaluationWindow` instead, and the worker's resubmission resets it to
  `now + evaluationWindow`.
- **Appealing state**: holds the appeal deadline. Overwritten by `evaluate()` when the task
  transitions to `Appealing`. Read by `appeal()` (must be before deadline) and
  `finalizeVerdict()` (must be at or after deadline).

A dispute reuses it a third time: `appeal` records the dispute resolver's resolution deadline in it, which
`refundExpired` waits for before it lapses a `Disputed` task. This reuse avoids a separate AppStorage field. The invariant is safe because a task can only
be in one of these states at a time.

---

## PGTR-Only Mutating Functions

User-facing task-flow functions call `LibGuards._requireForwarder(s)`. Direct calls from
EOAs or non-registered contracts will revert. The following functions are explicitly exempt
and may be called without a PGTR forwarder:

- `refundExpired` — fund-recovery invariant; callable once a task expires (a Bounty or Benchmark with live
  submissions waits for its decision window; see `requesterTimeout`)
- `finalizeVerdict` — permissionless after appeal window closes
- `evaluatorTimeout` — permissionless once the evaluation window has passed (rev027; earlier revisions
  required the forwarder). At rev035 it settles through the diamond's own call to
  `settleEvaluatorTimeout`, which no other caller may make
- `requesterTimeout` — permissionless once a Bounty or Benchmark's decision window lapses with live
  submissions; refunds the requester (rev027)
- `settleLapsedReview` — permissionless once a review window lapses
- `finishCampaign` — permissionless once a campaign's close window has passed
- `claimCampaignRefund` — permissionless; pays only the requester a refund the token refused was parked for
- `closeCampaign`, `settleCampaign`, `rejectCampaignEntries`, `setCampaignPaused`, `setCampaignSettler` —
  read the caller from the forwarder when one relays the call, and otherwise from `msg.sender`, so the
  campaign's settler can act directly; they accept no relayed payment
- `resolveDispute` — callable by the designated dispute resolver address only
- All `AdminFacet` functions — owner-only via `LibDiamond.enforceIsContractOwner`
- `diamondCut` — owner-only

`LibGuards._effectiveSender(s)` returns `IPGTRForwarder(msg.sender).pgtrSender()` when
the caller is a trusted forwarder, otherwise `msg.sender`. The `msg.sender` branch is
unreachable for PGTR-gated functions in normal operation but is retained as a defensive
fallback for the exempt paths above.

`claimTask` also calls `LibGuards._requireStakePayment(stakeAmount)`, which reverts
`StakePaymentMismatch` unless the forwarder's `pgtrPaymentAmount()` equals the stake. A
forwarder that does not implement `pgtrPaymentAmount()` is refused, even for a zero stake. Calls that
fund a task (`createTask`, `topUpCampaign`, an evaluator stake) revert `ForwardedPaymentMismatch` unless the forwarder
reports exactly the amount they expect, and calls that take no payment revert it when the forwarder
reports one (`_requireForwarderNoPayment`, `_requireNoRelayedPayment`).

`requestRevision`, `rejectDelivery`, `submitWork` and the other actor-bound review calls are
forwarder-relayed: the diamond reads the requester, worker or evaluator from `pgtrSender()`. None of
them is exempt.

---

## Fund Recovery Invariant

`refundExpired()` is explicitly exempt from all hook checks and is callable by anyone once a task
has expired, except where submitted work must be judged first. Since rev025, a Bounty or Benchmark
without an evaluator that holds live submissions reverts `SubmissionsExist` while the decision
window is open and `DecisionWindowLapsed` after it. The permissionless exits for those cases are
`requesterTimeout` (an abandoned task: refunds the requester and records a negative requester
signal), `evaluatorTimeout`, `finalizeVerdict` and `settleLapsedReview`. None of them reads the
caller, so none depends on the relayer. The design rule is: any code path that extends
`expiryTime` must ensure the extension only covers the duration of active work (evaluation window,
appeal window), and only while funds are legitimately locked. No hook, evaluator, or dispute
resolver may block escrowed funds from leaving through one of these exits after all deadlines have
passed.

When an evaluator is assigned and `submitWork` is called, `expiryTime` is extended to
`max(expiryTime, block.timestamp + evaluationWindow)` so that `refundExpired` cannot fire
while the submission is under active assessment. A revision request extends it again (to
`revisionDueAt`, or on an evaluated task to `revisionDueAt + evaluationWindow`), and so does the
worker's resubmission, through `LibProject.extendExpiry`, which emits `TaskExpiryExtended` and holds a
project task to its project's latest expiry.

`refundExpired` reverts rather than refund over work that has been seen:

- `DeliveryPending` while a Claim, Pitch or Auction task holds an undecided delivery, whether it is under
  the requester's review, superseded by an open revision, or in `Review` with an evaluator;
- `SubmissionsExist`, then `DecisionWindowLapsed`, for a Bounty or Benchmark with live submissions;
- `AppealWindowStillOpen` or `DisputeWindowStillOpen` while a verdict can still be appealed or ruled on,
  after which it settles the verdict as `finalizeVerdict` does;
- `TaskNotYetExpired` for a campaign until the settle grace has passed.

Each case has a permissionless exit (`settleLapsedReview`, `evaluatorTimeout`, `requesterTimeout`,
`finalizeVerdict`, `finishCampaign`), so none depends on the requester or the relayer acting.

---

## Review Loop

A Claim, Pitch or Auction delivery is not final when `submitWork` records it. `TaskClock`
(`getTaskClock`) holds the clock: `deliveredAt` (when the delivery under the requester's review landed),
`revisionsUsed`, `revisionDueAt` (the resubmission deadline of an open revision request) and
`decisionStartAt` (a Bounty or Benchmark decision window's start). Two reviewers use it:

- **No evaluator.** The requester has `reviewWindowSecs` (72 hours by default) to `acceptSubmission`,
  `rejectDelivery` or `requestRevision`. `settleLapsedReview` pays the worker once the window lapses.
  `reviewDeadline(taskId)` reads the end of the window.
- **Evaluator of record (rev034).** `requestRevision` is open to the evaluator, and to no one else, while
  the task is in `Review` with a deliverable, inside the evaluation deadline and with no revision open.
  The requester gets `UseEvaluate` from every review call. `reviewDeadline` reads 0 on an evaluated task.

Both reviewers draw on one `revisionsUsed` count against the task's `maxRevisions` term (stored plus one,
so 0 means the default of 2; kept across an evaluator timeout). A request sets `revisionDueAt` to
`now + reviewWindowSecs`, emits `RevisionRequested(taskId, worker, revisionsUsed)` and extends the expiry,
and the worker may call `submitWork` until `revisionDueAt`. On an evaluated task the request also moves
`phaseDeadline` to `revisionDueAt + evaluationWindow`, the task stays in `Review` so that
`refundExpired` keeps reverting `DeliveryPending`, and `evaluate` reverts `RevisionOpen` until the worker
resubmits or `revisionDueAt` passes. No request moves money: the evaluator's stake stays locked.

Rolling a diamond back across rev034 while an evaluator revision is open strands that task: its
`phaseDeadline` sits past `revisionDueAt` and the older `WorkerFacet` refuses the resubmission. Roll back
only while none is open.

### Backup evaluator (rev035)

While a task's terms are open its requester may name one backup evaluator with its own fee
(`setBackupEvaluator`). When the evaluator times out, `evaluatorTimeout` promotes the backup once, with a
whole fresh evaluation window, only if the owner's switch (`backupEvaluatorEnabled`) is on and the backup
is still eligible. With the switch off the timeout behaves as before rev035. A stored backup that is no
longer eligible is passed over, the requester decides, and the forfeited stake goes back to the requester.
On a promotion the timed-out evaluator's forfeited stake goes to the workers the backup's verdict awards,
or back to the requester, and not to the fee recipient. The stake moves into the task's reward and stays booked in
`totalLiabilities`, and the backup's fee is taken on the original reward only (`backupForfeits` is left out
of the fee base). `AppStorage` gained three fields at its end for this, and the switch reads off on every
chain until the owner turns it on.

---

## Escrow Accounting

All tasks share one token balance. `LibEscrow` keeps `totalLiabilities` and a booked amount per task
(`escrowRecord`), re-derived from the task's state after every funding call (`book`) and every payout
(`release`). `release` caps what left the diamond at what the task's liability fell by
(`EscrowOverdrawn`), and both revert `EscrowInsolvent` if the balance is below `totalLiabilities`. A task
that predates the accounting is untracked until the owner backfills it (`backfillLiabilities`,
`completeLiabilities`), and the owner can only sweep a balance above `totalLiabilities` (`sweepSurplus`).

---

## Campaign Mode

`CampaignFacet` serves a sixth mode, `TMP_CAMPAIGN`, that pays a fixed unit price to many entrants from
one budget. `createTask` refuses it and a campaign refuses `submitWork` and `cancelTask`; it ends through
`closeCampaign` and `finishCampaign`. The close holds back one unit per pending entry, and while entries
are pending it waits a decision window after the settler was last weakened, so the settler the held
units wait for is the one of record. A refund the token refuses is parked and pushed with
`claimCampaignRefund`, so a blocklisted requester cannot stop the campaign from ending.

---

## Hooks

A task attaches hooks at creation (`HookDispatchFacet.hookAttach`) and pins each to its code hash.
Before-callbacks are vetoes that revert the action; after-callbacks are best effort and never block
`refundExpired`, a timeout, a forfeit or a dispute ruling, except on the accept, cancel,
rejected-delivery and pre-expiry `finalizeVerdict` paths, which run them strictly. A hook that declares
the award or fee capability can rewrite a vetoable acceptance, and `LibAwards` checks the result by the
same rules as a verdict. `callTaskHook` lets a participant call a hook that accepts the caller's
roles, computed from current task state. Tasks created before the V2 cut have `getTaskHookVersion() == 0`
and no hooks.

---

## Upgrade Mechanism

Upgrades use `diamondCut(FacetCut[], address init, bytes calldata data)`:

- `Add`: register new selectors pointing to a new facet address
- `Replace`: reroute existing selectors to a new facet implementation
- `Remove`: unregister selectors (calls to them revert)

Only the contract owner may call `diamondCut`. Post-upgrade initialisation, if needed, is
passed as the `init`/`data` arguments. There is no reinitializer pattern — new AppStorage
fields zero-initialise by default.

---

## Ownership

Ownership lives in `LibDiamond.DiamondStorage` (separate from `AppStorage`). Two-step transfer:

- `AdminFacet.transferOwnership(address)` — sets `pendingOwner`
- `AdminFacet.acceptOwnership()` — promotes `pendingOwner` to `contractOwner`

`LibDiamond.enforceIsContractOwner()` is called by `DiamondCutFacet` and `AdminFacet`.

The full list of owner powers and the current custody of the owner key are in `SECURITY.md`
under Off-Chain Trust Boundaries.

---

## Trust Boundaries

The contracts rely on three off-chain parties; `SECURITY.md` states each in full.

- **Relayer:** `TaskMarketForwarder.relay` accepts calls only from its immutable
  `authorizedRelayer` and verifies no user signature. Users are authenticated off-chain by paying
  for the request (ERC-8194 payment-gated relay); the diamond trusts the actor the relayer names.
- **Operator backend:** Tempo receive-policy and token blacklist / transfer-policy checks run
  off-chain before escrow and payout. On chain, a refused transfer reverts.
- **Owner:** controls upgrades, pause, forwarders, fees, hooks and gas minimums.

---

## ReentrancyGuard

The reentrancy guard uses `AppStorage.reentrancyStatus` directly (not OpenZeppelin's
`ReentrancyGuard`) because all facets run via `delegatecall` into the Diamond's storage.
`LibGuards._nonReentrantBefore` and `_nonReentrantAfter` wrap every state-mutating
function body.

---

## CEI Pattern

All mutating functions follow Checks-Effects-Interactions: state is fully committed before
any external call (USDC transfers, hook callbacks, reputation registry calls). After-callbacks
(`afterComplete`, `afterCancel`, `afterExpire`, `afterForfeit`, `afterAction`) are notifications: they
are called after state is committed and payments are sent. Before-callbacks gate an action and are
called before its payments, and a veto reverts the whole call, so no partial state outlives it.
