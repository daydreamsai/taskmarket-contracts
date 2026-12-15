# Rev034 -- An evaluator can request a revision

## Status

Implemented and live on Base Sepolia (84532) and Tempo Moderato (42431) since 2026-12-15; each of
those diamonds reads `diamondVersion()` 34. Not deployed on any mainnet yet: Base (8453) and Tempo
(4217) read 33. These facts come from on-chain reads on 2026-12-15. Rev034 is one facet cut: it replaces `SettlementFacet`, `WorkerFacet`,
`EvaluatorFacet`, `CampaignFacet` and `RegistryFacet` and adds no selector and no `AppStorage` field.

## Motivation

A Claim, Pitch or Auction task without an evaluator has a review loop. The requester can send a
delivery back with `requestRevision` up to `maxRevisions` times, and the worker resubmits before
`revisionDueAt`.

A task with an evaluator has no review loop. `requestRevision` reverts `UseEvaluate`, and the
evaluator's only move is `evaluate`, which is one-shot: it records the verdict, returns the
evaluator's stake and moves the task to Appealing. A delivery that is close but not right can only be
accepted as it is or rejected, and a rejection costs the worker the task and the requester a new one.

Rev034 gives the evaluator of record the same send-back the requester has on a task without one.

## Changes

### 1. `requestRevision` by the evaluator of record

**Rule.** On a Claim, Pitch or Auction task with an evaluator, `requestRevision(taskId)` is open to
the evaluator of record and to no one else:

| Check                                                                       | Revert                       |
| --------------------------------------------------------------------------- | ---------------------------- |
| The caller (`_effectiveSender`) is `taskEvaluatorConfigs[taskId].evaluator` | `NotEvaluator`               |
| The caller is not an acting party of the task (as in `evaluate`)            | `EvaluatorCannotBeRequester` |
| The task is in `Review` with a deliverable                                  | `WrongStatusForEvaluation`   |
| `block.timestamp <= phaseDeadline[taskId]`                                  | `EvaluationWindowClosed`     |
| No revision is open (`LibReview.revisionOpen` is false)                     | `RevisionOpen`               |
| `revisionsUsed < maxRevisions`, the same count the requester path reads     | `RevisionsExhausted`         |
| The task's expiry, once extended, reaches `revisionDueAt`                   | `RevisionsExhausted`         |
| The project end, if any, holds `revisionDueAt + evaluationWindow`           | `ReviewWindowShortened`      |

On success:

- `revisionDueAt = block.timestamp + LibReview.reviewWindow(terms)`, which is `reviewWindowSecs` or
  the 72-hour default;
- `revisionsUsed` goes up by one;
- `phaseDeadline[taskId] = revisionDueAt + evaluationWindow`;
- the task's expiry is extended to the new `phaseDeadline` (`LibProject.extendExpiry`);
- the status stays `Review` and `deliveredAt` stays zero;
- `RevisionRequested(taskId, task.worker, revisionsUsed)` is emitted, unchanged. On a task with an
  evaluator only the evaluator can call it, so the event names the evaluator as the sender of the
  request.

Nothing moves money. The evaluator's stake stays locked, and no fee is paid or forfeited.

`maxRevisions` is read as on the requester path: `terms.maxRevisions == 0` means
`DEFAULT_MAX_REVISIONS` (2), and any other value `v` allows `v - 1` requests. One count,
`revisionsUsed`, serves both paths. A task that loses its evaluator to `evaluatorTimeout` keeps the
count it had, so the requester cannot send the work back more times than the terms allow.

**What does not change.**

- The requester still gets `UseEvaluate` from `requestRevision`, `acceptSubmission`, `rejectDelivery`
  and `settleLapsedReview` on a task with an evaluator.
- A task without an evaluator keeps the rev025 review loop exactly as it is.
- A council or panel acts through its evaluator of record. Rev034 adds no per-member path.
- Bounty and Benchmark tasks have no revision request. They revert `InvalidMode` as today.

### 2. `submitWork` accepts the resubmission in `Review`

**Rule.** The worker of a Claim, Pitch or Auction task with an evaluator may call `submitWork` while
the task is in `Review` and a revision is open. The existing checks still apply: the worker is
`task.worker`, the task is not expired, the deliverable is not zero, and the submit hooks run.

The resubmission:

- replaces `task.deliverable`;
- clears `revisionDueAt`;
- sets `phaseDeadline[taskId] = block.timestamp + evaluationWindow` and extends the expiry to it.

The task stays in `Review`. That deadline is never later than the one the request set, because the
resubmission comes before `revisionDueAt`. The project-end check therefore cannot newly fail. The
`ReviewWindowShortened` check stays as written.

In any other case `submitWork` on a task in `Review` still reverts as today: `TaskNotClaimed` for
Claim and `WorkerNotSelected` for Pitch or Auction. That covers a task with no revision open and a
revision that has lapsed. A second resubmission is refused the same way: the first one clears
`revisionDueAt`, so no revision is open.

### 3. `evaluate` waits for the resubmission or the lapse

**Rule.** `evaluate` on a task in `Review` reverts `RevisionOpen` while a revision is open. The
evaluator judges the resubmission, or the superseded delivery once `revisionDueAt` has passed with no
resubmission. Its deadline is the `phaseDeadline` that change 1 or change 2 set. After that deadline
`evaluatorTimeout` applies as today.

`evaluatorTimeout` needs no new check while a revision is open. `phaseDeadline` is then
`revisionDueAt + evaluationWindow`, which is later than `revisionDueAt`, so the timeout's own
deadline check refuses it.

`refundExpired` needs no new check either. While a revision is open, and after it lapses, the task is
in `Review` with `task.deliverable` still set, so its existing guard reverts `DeliveryPending`. The
request also extends the expiry to the new `phaseDeadline`. This is why the task stays in `Review`.

If the task went back to `Claimed` or `WorkerSelected` while it still had an evaluator, neither guard
would hold. The single-payee guard needs no evaluator, and the evaluator guard needs `Review`. A lapse
would then refund the requester over the delivered work.

A lapse needs no transaction to return the delivery to the evaluator. The request already set
`phaseDeadline = revisionDueAt + evaluationWindow`, so the evaluator has a whole window from the
lapse.

When the timeout does fire after a lapse, the delivered single-payee branch returns the task to the
requester's review window from now (rev030), as today. That branch also clears `revisionDueAt`.

### 4. The pending `CampaignFacet` change

The cut carries the `CampaignFacet` change merged after rev033. The settler-room check returns early
once the cap is used up, so it has no always-false branch. Behaviour is unchanged. The rev033 tests
and `test_CloseGuard_ResettingAnExhaustedCapIsNotAWeakening` cover it.

### 5. `reviewDeadline` reads zero on a task with an evaluator

`RegistryFacet.reviewDeadline(taskId)` returns 0 while the task has an evaluator. Without this, a
lapsed evaluator revision would make it return `revisionDueAt + reviewWindow`, the requester path's
deadline, which means nothing on an evaluated task. Before rev034 it read 0 there, since
`deliveredAt` is never set on an evaluated task. After `evaluatorTimeout` clears the evaluator it
reads the requester's review window as today.

## What is cut

| Component                                                                            | Rev034                                       |
| ------------------------------------------------------------------------------------ | -------------------------------------------- |
| `SettlementFacet`, `WorkerFacet`, `EvaluatorFacet`, `CampaignFacet`, `RegistryFacet` | Replaced, each with its current selector set |
| Other facets                                                                         | Unchanged                                    |
| Hooks and vaults                                                                     | Unchanged                                    |

## Storage and layout

No change. The request uses fields that already exist: `TaskClock.revisionDueAt`,
`TaskClock.revisionsUsed` and `phaseDeadline`. `appstorage-layout.snapshot.json` is unchanged.

A later revision that appends fields, such as a backup evaluator, appends them after the last field
on `main` when it is built. Rev034 claims no position. If rev034 turns out to need a field after all,
that field goes after the last field on `main` at implementation, and the storage-layout check proves
the order.

No policy value is added. The windows come from the task's terms (`reviewWindowSecs`, `maxRevisions`)
and the evaluator config (`evaluationWindow`). The defaults are the existing `LibTerms` defaults.

## API changes

- Error `RevisionOpen()` is added to `ITMPCore`.
- `requestRevision(bytes32)` changes behaviour on a task with an evaluator (change 1). It keeps its
  selector and its facet.
- `submitWork` and `evaluate` change behaviour as in changes 2 and 3.
- No selector is added, changed or removed, and no event changes.

The rev025 note on `getTaskClock` still describes the fields: `revisionDueAt` is the deadline of an
open revision request on either path. `deliveredAt` stays zero on a task with an evaluator.

## Sizes

`SettlementFacet` measured 23,617 bytes of runtime code at rev033, against a limit of 24,576. CI's
size check measures the evaluator branch.

If the branch does not fit, the shared checks move into a `LibReview` helper that `evaluate` also
uses. If it still does not fit, `requestRevision` moves to `EvaluatorFacet` with both branches (a
Replace of its one selector), and this section records the move.

## Upgrade

On every chain, `make upgrade <chain> rev034` runs `Rev034Upgrade`. On a diamond at rev033 it:

1. pauses the diamond;
2. Replaces the five facets' selectors with the new facets;
3. sets `diamondVersion` to 34;
4. unpauses.

The runbook sets `FORGE_KEEP_PAUSED=true` so the verify reads run while paused. The step refuses a
diamond not at rev033. It refuses a paused diamond unless `FORGE_RESUME_PAUSED=true`. A rerun at
rev034 sends no cut. On Tempo each Replace is its own transaction, as at rev031 to rev033.

Live tasks with an evaluator gain the request at the cut. A task in `Review` at the cut has
`revisionDueAt` zero, so `evaluate` and `evaluatorTimeout` behave as before until the evaluator
sends the work back.

**Rollback.** Routing the rev033 facets back would leave any task with an open evaluator revision in
`Review`. Its `phaseDeadline` would sit past `revisionDueAt`, and rev033's `submitWork` would refuse
the worker's resubmission. Roll back only while no evaluator revision is open (an indexer read).
Otherwise fix forward.

## Tests

- `evm/test/Rev034EvaluatorRevision.t.sol` covers changes 1 to 3 for Claim, Pitch and Auction:
  - **Request checks.** The evaluator requests and the deadlines move as written. These are refused:
    - the requester (`UseEvaluate`), the worker and a stranger (`NotEvaluator`);
    - an evaluator that became an acting party;
    - a request outside `Review`, after the evaluation deadline, while a revision is open, once
      `maxRevisions` are used (default and set terms), and when the project end cannot hold the new
      deadline.
  - **Resubmission.** The worker resubmits in `Review` and gets a fresh deadline. These are refused:
    - a second resubmission;
    - a resubmission after the lapse;
    - a resubmission by anyone but the worker.
  - **Refunds.** `refundExpired` cannot refund past the original expiry while a revision is open
    (the request extended the expiry, so it reverts `TaskNotYetExpired`), and reverts
    `DeliveryPending` past the extended expiry after the lapse and after the resubmission. The test
    is `test_RefundExpired_BlockedDuringAndAfterEvaluatorRevision`.
  - **Evaluate.** `evaluate` is refused while the revision is open. It accepts and rejects the
    resubmission, and it judges the superseded delivery after a lapse.
  - **Timeout.** `evaluatorTimeout` is refused until `revisionDueAt + evaluationWindow` and fires
    after it.
  - **Terminal states.** Each is reached after at least one evaluator revision: accepted, rejected,
    appealed and resolved, and timed out.
  - **Shared count.** After a timeout the requester's own request reads the shared count. The escrow
    balance equals `totalLiabilities` throughout.
- `evm/test/Rev034Upgrade.t.sol` checks the upgrade:
  - the cut replaces the five facets and keeps every other route;
  - it refuses a diamond not at rev033;
  - it refuses a paused diamond unless the override is set;
  - a rerun sends no cut;
  - every Tempo entry stays under the transaction cap.

  `DiamondSelectorParity` walks a diamond through every step to rev034.

- The rev025 and rev030 review suites pass unchanged, except any test that asserts
  `UseEvaluate` for a non-requester caller on a task with an evaluator, which now asserts the request's
  own checks.
- The smoke path `make smoke evaluator-revision` covers a local stack:
  - every role: requester, worker, evaluator and a stranger;
  - every terminal state;
  - the refusals above, with the status polled after each call.

## Affected files

| File (under `packages/contracts/`)                                              | Change                                            |
| ------------------------------------------------------------------------------- | ------------------------------------------------- |
| `evm/src/facets/SettlementFacet.sol`                                            | Evaluator branch of `requestRevision` (1)         |
| `evm/src/facets/WorkerFacet.sol`                                                | Resubmission in `Review` (2)                      |
| `evm/src/facets/EvaluatorFacet.sol`                                             | `evaluate` refuses while a revision is open (3)   |
| `evm/src/facets/CampaignFacet.sol`                                              | The pending settler-room change (4)               |
| `evm/src/facets/RegistryFacet.sol`                                              | `reviewDeadline` reads zero with an evaluator (5) |
| `evm/src/libraries/LibReview.sol`                                               | Shared helpers, if the size check needs them      |
| `evm/src/interfaces/ITMPCore.sol`                                               | `RevisionOpen`                                    |
| `evm/src/libraries/LibRevision.sol`                                             | `CURRENT_REVISION` 34                             |
| `evm/script/upgrades/Rev034Upgrade.s.sol`                                       | New                                               |
| `evm/abi/TaskMarket.json`, `evm/abi/generated/TaskMarket.ts`                    | `RevisionOpen`                                    |
| `evm/test/Rev034*.t.sol`, `evm/test/DiamondSelectorParity.t.sol`, review suites | Tests                                             |
