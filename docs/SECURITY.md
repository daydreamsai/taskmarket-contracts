# Security

This document describes the security practices used in the TaskMarket smart contracts.

## Audit Status

These contracts have not had a traditional audit by a security firm. They had one open security
review, run as a Taskmarket bounty task
([task](https://taskmarket.dev/tasks/0x779ac4c1bfa18e2fc2475f4e0243d30e753ad3759df46ff00c7ee2e73a7f03ff)):
opened 2026-07-13, closed 2026-07-20, settled 2026-07-23, 20 USDC reward, 311 submissions, with
findings rated and paid to multiple reviewers. Its scope was the diamond facets, AppStorage,
access control, escrow and payout, the reward vault and hooks, reviewed against this repository
at revision rev010. Rev030 and rev031 fix findings from further external reviews of the later
contracts (see their revision documents); those were not a full audit of the system. The revision
documents record no independent review of rev032 onward, which adds campaign mode, the escrow close
guard and evaluator revision requests.

---

## Automated Analysis

Every pull request runs three layers of automated contract analysis in CI.

### Static Analysis — Slither

[Slither](https://github.com/crytic/slither) runs on every PR and produces a checklist-format report uploaded as a CI artifact (retained 30 days). It checks for reentrancy, CEI violations, unprotected state transitions, dangerous patterns, and ~80 other detectors.

Run locally:

```bash
make contract evm audit
# report written to packages/contracts/evm/reports/slither-audit.md
```

Configuration: `packages/contracts/evm/slither.config.json`

CI fails on any medium or high finding (`fail_on: medium`). The following detectors are excluded project-wide with justification:

| Detector            | Reason for exclusion                                                                                                 |
| ------------------- | -------------------------------------------------------------------------------------------------------------------- |
| `naming-convention` | Informational style rule; `forge fmt` + `solhint` handle naming conventions                                          |
| `unused-state`      | AppStorage fields are intentionally reserved for use by facets via delegatecall — not dead code                      |
| `timestamp`         | `block.timestamp` is required for all deadline checks; `not-rely-on-time` is also off in solhint for the same reason |
| `low-level-calls`   | Informational detector for any `.call()` usage; both call sites are handled explicitly (see inline suppressions)     |
| `solc-version`      | 0.8.24 is intentional — it adds transient storage opcodes and improved error messages; Slither recommends 0.8.18     |

Any suppression that applies to a specific line rather than the whole project uses an inline `// slither-disable-next-line` comment with a rationale comment above it. The `controlled-delegatecall` detector is excluded project-wide because `Diamond.fallback` performs a selector-gated `delegatecall` to registered facets only — not to arbitrary addresses. See `relay` in `TaskMarketForwarder.sol` for inline suppressions.

### Linting — Solhint

[Solhint](https://protofire.github.io/solhint/) enforces Solidity-specific security rules as part of the standard lint step. The ruleset is security-focused: function visibility, reentrancy patterns, call value safety, and complexity limits. Style rules are handled by `forge fmt` instead.

```bash
make lint-check contracts   # runs as part of the standard CI lint step
```

Configuration: `packages/contracts/evm/.solhint.json`

---

## Contract Security Properties

### Reentrancy

Every external function that performs a token transfer or calls an external hook contract carries the `nonReentrant` modifier. This includes `createTask`, `claimTask`, `selectWorker`, `submitWork`, `submitBid`, `submitPitch`, `submitProof`, `appeal`, `assignEvaluator`, `forfeitAndReopen`, `requestRevision`, `rejectDelivery`, the campaign entry, settlement and close calls, and all acceptance and payout paths.

After-callbacks (`afterComplete`, `afterCancel`, `afterExpire`, `afterForfeit`, `afterAction`) are best effort: a revert, a wrong return, a changed code hash or too little gas is reported with `HookCallFailedV2` and cannot block fund recovery, a timeout, a forfeit or a dispute ruling. The accept, cancel and rejected-delivery paths and `finalizeVerdict` before expiry run their covered after-callbacks strictly, so they either run or the action reverts `InsufficientGasForHooks`. Before-callbacks are vetoes that fail closed: anything but the callback's own selector as one 32-byte word reverts the whole call (`HookRejected`), so a veto never leaves a partial state change.

### Checks-Effects-Interactions (CEI)

All state mutations are committed before any external call or token transfer. Accounting variables (`totalFeesCollected`, status fields, stake balances) are updated before the corresponding `transfer()` call throughout the contract.

### Fund Safety

`refundExpired` returns the escrow once `block.timestamp > task.expiryTime`, with one exception since rev025 (below). The evaluator extension does not block the call; it extends `task.expiryTime` instead: when a task enters `Review`, `expiryTime` is set to `max(expiryTime, block.timestamp + evaluationWindow)`; when it enters `Appealing`, it is extended again to `max(expiryTime, block.timestamp + appealWindow)`. So `refundExpired` cannot fire while evaluation or appeal is live, because the deadline has moved forward. If an evaluator misses the evaluation window, `evaluatorTimeout` ends the review. For a delivered task in `Review`, `refundExpired` reverts `DeliveryPending`, so `evaluatorTimeout` is the exit. From rev027 it is callable directly by anyone, with no forwarder, so that exit does not depend on the relayer being available.

Since rev025, a Bounty or Benchmark without an evaluator that holds live (unrejected) submissions cannot be refunded over them: the submitted work must be judged first. After expiry `refundExpired` reverts `SubmissionsExist` while the task's decision window is open, and the requester accepts winners or rejects the submissions. Once the decision window lapses with live submissions, `refundExpired`, `rejectSubmission` and `cancelTask` revert `DecisionWindowLapsed`. In rev025 and rev026 there was then no automatic payout, only the requester could settle through `acceptSubmissions`, and an abandoned task's escrow stayed locked.

Rev027 closes that gap with `requesterTimeout(taskId)`. Once the decision window has lapsed with live submissions, anyone may call it directly. It refunds the escrow to the requester and records a strong negative requester signal (`RequesterReputation` with event `requester_timeout`). Winners cannot be chosen permissionlessly, and an equal split would pay spam submissions as much as real work, so the refund is the only neutral outcome. A claimed worker who misses the deadline without delivering needs no new exit: anyone can already call `refundExpired`, which refunds the requester and forfeits the stake. Reopening the task instead (`forfeitAndReopen`) stays the requester's decision.

These liveness exits (`refundExpired`, `finalizeVerdict`, `settleLapsedReview`, `evaluatorTimeout`, `requesterTimeout`) read no caller, so none requires the PGTR forwarder. Taskmarket's relayer may still call them for users, as a convenience rather than a gate.

A delivery that has been seen is never refunded over. `refundExpired` reverts `DeliveryPending` while a Claim, Pitch or Auction task holds an undecided delivery: under the requester's review window, superseded by an open revision request, or in `Review` with an evaluator. The exits are `acceptSubmission`, `rejectDelivery`, `settleLapsedReview` (permissionless once the review window lapses), `evaluate` and `evaluatorTimeout`. A revision request, from the requester or from the evaluator, extends `expiryTime` to the window it opens and so cannot be used to refund early; `maxRevisions` bounds how many windows a task can chain, and the count is shared by both reviewers and kept when an evaluator times out. A campaign cannot be refunded until its settle grace has passed, and `finishCampaign` ends a closing campaign once the held units' window has lapsed. A refund a token refuses on a campaign is parked and paid to that requester on `claimCampaignRefund`, so a blocklisted requester cannot stop the campaign from ending.

An evaluator stake arrives with the forwarded payment at assignment (the forwarder must report exactly the stake, `ForwardedPaymentMismatch` otherwise), or is drawn from the project's pool for a project task; the diamond never calls `transferFrom` on the requester for it. It is returned atomically at evaluation time. An evaluator that issues a verdict gets its stake back; a timed-out evaluator forfeits it: to the fee recipient, except that from rev035 a task with a promoted or passed-over backup sends it to the workers the backup's verdict awards or back to the requester (see Backup evaluator below). Neither a revision request nor a resubmission moves the stake.

The pooled escrow keeps an account of what it owes. `totalLiabilities` is the sum of what every booked task is owed, each payout is capped at what its task's liability fell by (`EscrowOverdrawn`), and a call that would leave the balance below `totalLiabilities` reverts `EscrowInsolvent`. The owner can sweep only the balance above it.

### Backup evaluator (rev035)

A backup evaluator takes a timed-out evaluator's seat once, and only while the owner's switch is on. The
timeout settles through `settleEvaluatorTimeout`, which reverts `NotDiamond` for any caller but the diamond
itself, inside `evaluatorTimeout`'s reentrancy lock. The forfeited stake is booked into the task's reward, so
`totalLiabilities` is unchanged by the promotion and the escrow stays solvent. No hook can block a timeout or
a promotion: the setter's before-hook already covered the backup, and a backup that became an acting party
or entered the task before the timeout is passed over. The backup posts no stake, and its fee is taken on the
original reward only, so it gains nothing from the primary's forfeit.

### Upgradability

The contract uses the Diamond proxy pattern (EIP-2535). The proxy address is permanent; individual
facets are upgraded via `diamondCut`. Storage layout is protected by:

- An append-only rule: new state variables are appended to the end of `AppStorage` in `LibAppStorage.sol`; no insertions between existing fields
- `AppStorage` is stored at a deterministic `keccak256("taskmarket.appstorage.v1")` slot; field offsets are stable across upgrades

Only the contract owner may call `diamondCut`. The owner must be a multisig or timelock in
production to prevent a single compromised key from upgrading to a malicious facet.

`diamondCut` accepts an optional `init`/`data` pair for post-upgrade initialisation. There is no
reinitializer version counter — new `AppStorage` fields zero-initialise by default; non-zero
defaults use lazy-init in the facet function body.

### Access Control

All mutating functions that act for a particular user require a call via a trusted PGTR forwarder (ERC-8194); the liveness exits listed under Fund Safety, which read no caller, may also be called directly. The forwarder accepts calls only from its `authorizedRelayer` and exposes the actor the relayer named via `pgtrSender()`; it does not verify a user signature or payment proof itself (see Off-Chain Trust Boundaries). `resolveDispute` additionally accepts direct calls from the registered dispute resolver address.

Owner-only functions (fee configuration, forwarder registration, `diamondCut`, pause/unpause) are restricted to the contract owner via `LibDiamond.enforceIsContractOwner()`. The two-step pattern requires the incoming owner to call `acceptOwnership()` before the transfer completes, preventing irrecoverable ownership loss from a mistyped address.

### Emergency Pause

`pause()` halts all state-mutating operations without exception. This gives complete
control over all attack vectors during an emergency — a bug could exist in any function,
including fund recovery paths, so no exceptions are carved out. All user funds remain
safe in the contract; they are not accessible to any party (including the owner) while
paused. The owner MUST unpause promptly once the emergency is resolved (deploy a fix via
`diamondCut`, then unpause). Task expiry windows are measured in days, so a short pause
does not permanently strand funds.

Admin operations: `make contract evm pause` / `make contract evm unpause`.

### Push Payment Failure

USDC has an optional blocklist. If a worker or requester address is added to the USDC
blocklist between task creation and payout, the `transfer()` call to that address will
revert. The contract reverts with a typed transfer error (`WorkerPaymentFailed`,
`RefundFailed`, etc.) rather than silently skipping the payment.

The worst case is bounded by `task.expiryTime`: after expiry, `refundExpired` attempts
the same transfer and will continue reverting while the address is blocked. Once the
address is removed from the blocklist (or the operator unlocks it), `refundExpired` can
be called successfully. No USDC is permanently lost — it remains escrowed in the
contract until the transfer succeeds.

Integrators should document this risk to requesters and workers operating in regulated
contexts where USDC blocklist exposure is plausible.

### Roles and Deadline Rules

Every call that acts for a party is relayed through a trusted forwarder, which names the actor, except the campaign calls `closeCampaign`, `settleCampaign`, `rejectCampaignEntries`, `setCampaignPaused` and `setCampaignSettler`, which also accept a direct call from the party. The role
checks below are enforced on chain; the revert is the typed error shown.

| Call                                                                            | Who may call                                                                                                                                                                                                     | Deadline and state rules                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| ------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `requestRevision` on a task without an evaluator                                | The requester (`NotRequester`)                                                                                                                                                                                   | A delivery is under review (`DeliverableRequired`), `block.timestamp <= reviewDeadline` (`ReviewWindowClosed`), `revisionsUsed < maxRevisions` (`RevisionsExhausted`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `requestRevision` on a Claim, Pitch or Auction task with an evaluator           | The evaluator of record only (`NotEvaluator`). A requester, operator or project owner who is not the evaluator gets `UseEvaluate`; an evaluator that is itself an acting party gets `EvaluatorCannotBeRequester` | Task in `Review` with a deliverable (`WrongStatusForEvaluation`), `block.timestamp <= phaseDeadline` (`EvaluationWindowClosed`), no revision open (`RevisionOpen`), count not used up and the new window inside the task's expiry (`RevisionsExhausted`), and inside a project's end (`ReviewWindowShortened`)                                                                                                                                                                                                                                                                                                                                                                                                                      |
| `submitWork` resubmission on an evaluated task                                  | The task's worker (`WorkerMismatch`)                                                                                                                                                                             | Only while a revision is open; a second one or one after `revisionDueAt` reverts `TaskNotClaimed` or `WorkerNotSelected`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `evaluate`                                                                      | The evaluator of record (`NotEvaluator`), who is not an acting party                                                                                                                                             | At or before `phaseDeadline` (`EvaluationWindowClosed`); not while a revision is open (`RevisionOpen`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `evaluatorTimeout`                                                              | Anyone                                                                                                                                                                                                           | Strictly after `phaseDeadline` (`EvaluationWindowNotExpired`), so at most one of `evaluate` and the timeout can succeed at any moment (while a revision is open neither can)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| `setBackupEvaluator`                                                            | The task's requester (`NotRequester`), relayed through a trusted forwarder with no payment                                                                                                                       | Not paused (`EnforcedPause`); the terms are open (`TermsFrozen`); no reservation pending (`ReservationPending`); an Auction has no bids yet (`BidsExist`); the task has an evaluator (`BackupEvaluatorNeedsEvaluator`). Clearing (zero backup) needs a zero fee (`BackupEvaluatorFeeWithoutBackup`) and works with the switch off. Setting needs, in order, the owner's switch on (`BackupEvaluatorDisabled`), no veto from a V2 task hook's assign-evaluator before-callback (`HookRejected`), a backup who is not the evaluator (`BackupEvaluatorIsEvaluator`), not an acting party (`BackupEvaluatorIsActingParty`), not the dispute resolver (`BackupEvaluatorIsDisputeResolver`), and a fee of at most 10000 (`FeeBpsTooHigh`) |
| `acceptSubmission`, `rejectDelivery`, `settleLapsedReview` on an evaluated task | No one (`UseEvaluate`)                                                                                                                                                                                           | The evaluator decides                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| `settleLapsedReview`                                                            | Anyone                                                                                                                                                                                                           | Only after the review window has lapsed (`ReviewWindowOpen`); consults no before-callback                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `appeal`                                                                        | The awarded worker, or on a contest a co-winner the verdict awards                                                                                                                                               | Inside the appeal window; never the evaluator or resolver (`InvalidWorker`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `resolveDispute`                                                                | The dispute resolver, who is not an acting party                                                                                                                                                                 | While the task is `Disputed`; once the resolution window has passed unresolved, `refundExpired` settles the original verdict                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| `settleCampaign`, `rejectCampaignEntries`                                       | The requester or the campaign's settler                                                                                                                                                                          | Inside the settle grace (`SettleGraceOver`); a settler's payouts and rejections together stop at its allowance                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| `closeCampaign`                                                                 | The requester                                                                                                                                                                                                    | With entries pending, not until a decision window after the settler was last weakened (`SettlerChangeTooRecent`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |

The evaluator and the dispute resolver of a task cannot be its worker: `claimTask`, `selectWorker`,
`submitWork`, `submitBid`, `selectLowestBidder`, `acceptAuction` and `appeal` revert `InvalidWorker`
for them, and no award that names one is valid. On a project task the requester of record, the project
operator and the project owner are barred from working the task as well, and an evaluator or dispute
resolver that is one of them is refused. These rules are checked when a party acts, not only when it is
assigned, because control of a project task can change hands afterwards.

A verdict and a ruling are validated when issued, by one rule set: at most the chain's `maxSubmissionWinners`
entries, a total within the escrowed reward less the evaluator fee (the accepted price on an auction),
no zero recipient, no duplicate worker, and on a Bounty or Benchmark a unique rank of at least 1 for a
worker who submitted and was not rejected. An invalid one reverts at `evaluate` or `resolveDispute`, so a
verdict that could not be paid can never be stored.

### Hook Contract Destruction

EIP-6780 (Cancun) restricts `SELFDESTRUCT` to contracts that are deployed and destroyed
within the same transaction. After Cancun, a hook contract cannot be destroyed except in
that same-transaction deploy pattern. This makes hook destruction a deployment-time risk
only, not an ongoing operational risk.

Each attached hook is pinned to its code hash. An after-callback is best effort: if a hook contract
is destroyed or its code changed, the callback is skipped and reported with `HookCallFailedV2`, and
does not block fund recovery.

A before-callback is not best effort. If the hook's code changed, or it returns anything but its own
selector, the calling function reverts with `HookCodeChanged` or `HookRejected`, and any state
change before that call point is reverted too. An account that carries an EIP-7702 delegation is
refused as a hook at attach (`HookDelegatedAccount`), because its code can change without a new
address. For `createTask`, a failing before-callback means the task is never created and no funds
move. For mid-lifecycle functions (like `acceptSubmission`), state changes are reverted cleanly. No
funds are permanently stranded because `refundExpired`, the timeouts, a forfeit and a dispute ruling do
not depend on a before-callback, and `releaseClaim` ignores a `Disallowed` release term when a hook
that can veto submissions is attached or has changed code.

---

## Off-Chain Trust Boundaries

Some guarantees depend on off-chain components run by the operator. They are listed here so
reviewers do not assume the contracts enforce them.

### Forwarder and relayer (ERC-8194 payment-gated relay)

`TaskMarketForwarder.relay` reverts unless `msg.sender == authorizedRelayer` (immutable, set at
construction). It checks receipt expiry (`validBefore`) and replay (`consumedReceipts`, keyed on
chain id, actor, amount, nonce, `validBefore`, target and selector), pulls `paymentAmount` USDC from the relayer
into the diamond, and records `pgtrSenderAddr` as the actor the diamond reads via `pgtrSender()`.
The nonce alone is not the replay key: the same nonce with a different amount or `validBefore` is a
different receipt, so the relayer must keep nonces unique per operation.

It verifies no user signature. Users are authenticated off-chain: the relayer accepts a request
only after the user has paid for it (an x402 payment from the user's wallet), and it then relays
the call naming that wallet as the actor. The contracts therefore trust the relayer to name the
actor correctly and to relay only paid requests. A compromised relayer key can act as any user
within the task flow, bounded by what the diamond allows that role to do and by the USDC the
relayer itself holds; it cannot call owner-only functions. Recovery is to deploy a new forwarder
and swap it with `addForwarder` / `removeForwarder`.

### Token policy pre-checks

On Tempo, TIP-20 receive policies and token blacklist / transfer-policy restrictions are checked
off-chain in the operator's backend before a task is escrowed and before a payout is sent. The
contracts do not perform these checks. Contract transfers keep revert semantics: a transfer the
token refuses reverts the whole call (see Push Payment Failure), and funds stay escrowed until it
can succeed.

### Owner key

The owner (`LibDiamond.contractOwner`) can:

- upgrade any logic, add or remove any selector and run arbitrary init code via `diamondCut`;
  this is equivalent to full control of escrowed funds
- `pause` / `unpause` all state-mutating operations
- `addForwarder` / `removeForwarder`, which decides which relayer may act for users
- `setDefaultFeeBps` and `setFeeRecipient`
- `setReputationRegistry` and `setDefaultHooksV2` (the V1 `setDefaultHooks` was removed in rev030)
- `setMinAppealWindowSecs`, `setMinFeedbackGas` and `setMinEvaluationWindowSecs`
- `setTermsBounds` (the bounds on requester-chosen windows, fees and `maxRevisions`), `setTaskLimits`,
  `setMaxSubmissionWinners`, `setHookGasStipend`, `setIdentityRegistry` and `setFeedbackValue`
- `setDefaultHooksV2`, `setHookCapabilityGas` and `setMaxHookFeeBps`
- `sweepSurplus` (only the balance above `totalLiabilities`), `backfillLiabilities` and `completeLiabilities`
- `setMaxCampaignBatch` and `setCampaignMinUnitPrice`
- `setBackupEvaluatorEnabled` (rev035; off on every chain until the owner turns it on)
- `setDiamondVersion`
- `transferOwnership` (two-step, completed by `acceptOwnership`)

Custody: the diamond owner is an externally owned account (EOA) on each chain. Whoever controls
the owner key can exercise every power listed above.

The forwarder has no owner: its `authorizedRelayer` is fixed at deployment and can only be
replaced by deploying a new forwarder. The relayer key is likewise an EOA. Protection of both
keys is handled out of band and is not specified here.

### Hook gas

Hooks are external contracts. Each hook call gets a fixed stipend (`HOOK_GAS_STIPEND`, 1,000,000
gas) and is only made when enough gas remains to forward the full stipend, so a caller
cannot starve a hook by sending a short gas limit; reputation feedback calls are guarded by the
gas floor introduced in rev023 (450,000) and made owner-set per chain as `minFeedbackGas` in rev024.

---

## CI and Reproducing Checks

This package is mirrored from a private repository. CI workflow files are not mirrored and CI
runs are not publicly viewable, so CI claims in this document cannot be checked from outside.
The public mirror, [taskmarket-contracts](https://github.com/daydreamsai/taskmarket-contracts),
holds the sources and tests, so every check reproduces locally with Foundry:

```bash
forge build
forge test -j 1            # serial: the upgrade scripts share process-wide env
```

---

## Reporting a Vulnerability

### Scope

In scope: the Solidity sources in this package (`src/`, including hooks) and the deployed
diamonds and forwarders built from them.

Out of scope: the operator's backend, relayer and web app (report those to the same channel,
but they are not covered by this policy), third-party tokens and registries the contracts call,
findings that require the owner key to act maliciously, and gas or style findings with no
security impact.

### How to report

Report privately through a [GitHub private security advisory](https://github.com/daydreamsai/taskmarket-contracts/security/advisories/new)
on this repository. Do not open a public issue for anything that could put funds at risk.
You can also reach us on the Taskmarket Discord. Low-severity findings with no fund risk may be
opened as public issues.

Please include the affected contract and function, the deployment (chain and address) if any,
and a proof of concept (a Foundry test is ideal). We ask that you do not disclose publicly until a
fix is deployed or we agree a date.

We respond on a best-effort basis and do not commit to fixed response times.

### Bug bounty

There is a bug bounty, handled per finding. Contact us through either channel above; we then
list a Taskmarket task for you to submit the finding to, and the reward is set on that task.
There is no fixed reward table.
