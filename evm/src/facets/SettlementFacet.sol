// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { LibAppStorage, AppStorage } from "../libraries/LibAppStorage.sol";
import { LibGuards } from "../libraries/LibGuards.sol";
import { LibProject } from "../libraries/LibProject.sol";
import { LibEscrow } from "../libraries/LibEscrow.sol";
import { LibHooks } from "../libraries/LibHooks.sol";
import { LibHooksV2 } from "../libraries/LibHooksV2.sol";
import { ITMPHookV2 } from "../interfaces/ITMPHookV2.sol";
import { LibSettlement } from "../libraries/LibSettlement.sol";
import { LibTaskMarket } from "../libraries/LibTaskMarket.sol";
import { LibReview } from "../libraries/LibReview.sol";
import { LibTerms } from "../libraries/LibTerms.sol";
import { LibFeedback } from "../libraries/LibFeedback.sol";
import { LibCampaign } from "../libraries/LibCampaign.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";
import { ITMPCampaign } from "../interfaces/ITMPCampaign.sol";
import { ITMPEvaluator } from "../interfaces/ITMPEvaluator.sol";
import {
    TMP_BOUNTY,
    TMP_CLAIM,
    TMP_PITCH,
    TMP_BENCHMARK,
    TMP_AUCTION,
    TMP_CAMPAIGN
} from "../interfaces/ITMPModes.sol";

/// @title SettlementFacet -- rev025 settlement terms and the settlement calls that read them
/// @notice Holds the per-task settlement terms surface (normalization of pre-rev025 tasks and the
///         terms views) and the settlement calls: rejectSubmission, forfeitAndReopen, cancelTask
///         and refundExpired. Task creation, including the createTask overload taking TaskTerms,
///         stays on CoreFacet; the owner-only bounds setter stays on AdminFacet.
contract SettlementFacet {
    // Private: CoreFacet already serves the public mode getters through the Diamond.
    bytes4 private constant BOUNTY = TMP_BOUNTY;
    bytes4 private constant CLAIM = TMP_CLAIM;
    bytes4 private constant PITCH = TMP_PITCH;
    bytes4 private constant BENCHMARK = TMP_BENCHMARK;
    bytes4 private constant AUCTION = TMP_AUCTION;
    bytes4 private constant CAMPAIGN = TMP_CAMPAIGN;

    // -------------------------------------------------------------------------
    // Terms
    // -------------------------------------------------------------------------

    // -------------------------------------------------------------------------
    // Settlement calls
    // -------------------------------------------------------------------------

    /// @notice Reject a submission from a worker on a bounty or benchmark task.
    ///         The requester is the authenticated actor (pgtrSender).
    ///         Costs the standard relay fee as anti-spam. Once all active submissions
    ///         are rejected, cancelTask becomes available. Rev030: reverts EvaluatorDecides while
    ///         the task has an evaluator; the evaluator decides the contest, and only its timeout
    ///         (which clears the evaluator) hands the decision back to the requester.
    function rejectSubmission(bytes32 taskId, address worker) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);

        address requester = LibGuards._effectiveSender(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        LibGuards._requireRequester(s, taskId, requester);
        if (task.mode != BOUNTY && task.mode != BENCHMARK) revert ITMPCore.InvalidMode();
        if (task.status != ITMPCore.TaskStatus.Open && task.status != ITMPCore.TaskStatus.PendingApproval) {
            revert ITMPCore.TaskNotOpen();
        }
        // Rev030: with an evaluator the evaluator has the final word on the contest, so the
        // requester cannot reject its way to cancelTask. The evaluator timeout clears the evaluator,
        // after which the requester may reject again.
        if (s.taskEvaluatorConfigs[taskId].evaluator != address(0)) revert ITMPCore.EvaluatorDecides();
        if (s.taskRejectedWorkers[taskId][worker]) revert ITMPCore.SubmissionAlreadyRejected();
        if (s.taskActiveSubmissionCount[taskId] == 0) revert ITMPCore.NoActiveSubmissions();
        LibReview.requireDecisionOpen(s, taskId, task);
        LibHooks._before(s, taskId, LibHooksV2.A_REJECT_SUBMISSION, worker, bytes32(0));

        s.taskRejectedWorkers[taskId][worker] = true;
        // Decrement by the worker's full submission count so that workers who submitted
        // multiple times don't leave a phantom count that blocks cancelTask/refundExpired.
        // A worker with zero recorded submissions has nothing to decrement -- crediting a
        // decrement for them would let a requester phantom-clear this guard against a
        // real, still-live submission from a different worker.
        uint256 workerCount = s.taskSubmissionHashes[taskId][worker].length;
        if (workerCount > 0) {
            uint256 active = s.taskActiveSubmissionCount[taskId];
            s.taskActiveSubmissionCount[taskId] = active > workerCount ? active - workerCount : 0;
        }

        emit ITMPCore.SubmissionRejected(taskId, worker);
        LibHooks._observe(s, taskId, LibHooksV2.A_REJECT_SUBMISSION, true);
        LibGuards._nonReentrantAfter(s);
    }

    /// @notice Forfeit worker's stake and reopen Claim task.
    ///         The requester is the authenticated actor (pgtrSender).
    function forfeitAndReopen(bytes32 taskId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);
        _snap(taskId, s);
        uint256 balanceBefore = LibEscrow.balance(s);

        address requester = LibGuards._effectiveSender(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        LibGuards._requireRequester(s, taskId, requester);
        if (task.mode != CLAIM) revert ITMPCore.NotAClaimTask();
        if (task.status != ITMPCore.TaskStatus.Claimed) revert ITMPCore.TaskNotClaimed();
        if (task.deliverable != bytes32(0)) revert ITMPCore.DeliveryPending();
        if (block.timestamp <= task.expiryTime) revert ITMPCore.TaskNotYetExpired();
        // Rev027: a task with a reserved worker never reopens. The forfeit ends it exactly as
        // refundExpired would: the stake is forfeited and the reward refunded.
        if (s.reservedWorkers[taskId] != address(0)) {
            _refundExpiredNormal(taskId, task, s, 0);
            LibEscrow.release(s, taskId, balanceBefore);
            LibGuards._nonReentrantAfter(s);
            return;
        }

        uint256 forfeited = task.stakeAmount;
        address forfeiter = task.worker;
        s.stakeForfeit[taskId] = forfeited;
        // Rev028: the worker who forfeited is barred from re-claiming, as after releaseClaim and
        // rejectDelivery, so a forfeit cannot be undone by claiming the reopened task again.
        s.taskRejectedWorkers[taskId][forfeiter] = true;

        task.status = ITMPCore.TaskStatus.Open;
        task.worker = address(0);
        task.stakeAmount = 0;
        s.taskMetadata[taskId].claimedAt = 0;
        LibTerms.extendOnReopen(s, taskId);
        if (forfeited > 0) LibTerms.payWorkerPenalty(s, taskId, forfeited);

        if (forfeited > 0) emit ITMPCore.StakeForfeited(taskId, forfeiter, forfeited);
        emit ITMPCore.TaskReopened(taskId);

        LibHooks._onForfeitHooks(taskId, forfeiter, s);
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @notice Rev027: permissionless exit for a Bounty or Benchmark without an evaluator whose
    ///         decision window lapsed with live submissions. Winners cannot be chosen
    ///         permissionlessly, so the neutral outcome is a refund of the escrow to the
    ///         requester, with the strongest negative requester signal (RequesterReputation
    ///         event_ "requester_timeout", carrying the live submission count). It reads no
    ///         caller, so it does not require the PGTR forwarder. Bypasses the reward hooks
    ///         except onExpire, which cannot block it.
    function requesterTimeout(bytes32 taskId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);
        _snap(taskId, s);
        uint256 balanceBefore = LibEscrow.balance(s);

        ITMPCore.Task storage task = s.tasks[taskId];
        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        if (task.mode != BOUNTY && task.mode != BENCHMARK) revert ITMPCore.InvalidMode();
        if (task.status != ITMPCore.TaskStatus.Open && task.status != ITMPCore.TaskStatus.PendingApproval) {
            revert ITMPCore.TaskNotOpen();
        }
        if (s.taskActiveSubmissionCount[taskId] == 0) revert ITMPCore.NoActiveSubmissions();
        if (!LibReview.decisionLapsed(s, taskId, task)) revert ITMPCore.DecisionWindowNotLapsed();

        uint32 live = uint32(s.taskActiveSubmissionCount[taskId]);
        uint256 refundAmount = task.reward;
        task.status = ITMPCore.TaskStatus.Expired;
        task.reward = 0;
        if (!LibProject.payRequester(s, taskId, refundAmount)) revert ITMPCore.RefundFailed();

        emit ITMPCore.TaskExpired(taskId, task.requester, refundAmount);
        emit ITMPCore.RequesterReputation(
            taskId, task.requester, LibFeedback.REQUESTER_TIMEOUT, refundAmount, live, false
        );
        LibFeedback.requester(s, taskId, task.requester, 0, LibFeedback.REQUESTER_TIMEOUT, task.mode);

        // NORMATIVE: onExpire MUST NOT block fund recovery. Always try-catch (dispatchAfterHooks).
        LibHooks._onExpireHooks(taskId, s);
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @notice The claimed worker gives up a Claim task before delivery and expiry. The stake
    ///         penalty is zero through the grace period, then rises linearly to the full stake at
    ///         expiry; the rest of the stake returns to the worker and the task reopens.
    function releaseClaim(bytes32 taskId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);
        _snap(taskId, s);
        uint256 balanceBefore = LibEscrow.balance(s);

        address worker = LibGuards._effectiveSender(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        if (task.mode != CLAIM) revert ITMPCore.NotAClaimTask();
        if (task.status != ITMPCore.TaskStatus.Claimed) revert ITMPCore.TaskNotClaimed();
        if (worker != task.worker) revert ITMPCore.NotWorker();
        if (block.timestamp >= task.expiryTime) revert ITMPCore.TaskIsExpired();
        if (task.deliverable != bytes32(0)) revert ITMPCore.DeliverableAlreadySet();
        ITMPCore.TaskTerms storage t = LibTerms.terms(s, taskId);
        // A task whose hooks can veto the delivery cannot lock its worker in: the worker would be unable
        // to deliver or leave and would forfeit the stake at expiry. Only a hook that can actually
        // veto submitWork lifts Disallowed; a task with no such hook keeps its term.
        // Rev030: a worker that became an acting party (it accepted the project's ownership mid-claim)
        // can no longer submit, so it may always leave, without penalty.
        bool actingParty = LibProject.isActingParty(s, taskId, worker);
        if (!actingParty && t.releaseAllowed == ITMPCore.ReleaseAllowed.Disallowed && !_canVetoSubmit(s, taskId)) {
            revert ITMPCore.ReleaseNotAllowed();
        }

        uint256 stake = task.stakeAmount;
        uint256 penalty = actingParty
            ? 0
            : _releasePenalty(stake, s.taskMetadata[taskId].claimedAt, task.expiryTime, t.releaseGraceBps);
        uint256 returned = stake - penalty;

        // Rev027: a task with a reserved worker never reopens. The hand-back settles the stake as
        // for any claim, then ends the task and refunds the requester.
        if (s.reservedWorkers[taskId] != address(0)) {
            task.stakeAmount = 0;
            if (penalty > 0) LibTerms.payWorkerPenalty(s, taskId, penalty);
            if (returned > 0 && !s.usdcToken.transfer(worker, returned)) revert ITMPCore.StakeReturnFailed();
            emit ITMPCore.ClaimReleased(taskId, worker, penalty, returned);
            _endReserved(taskId, task, s);
            LibEscrow.release(s, taskId, balanceBefore);
            LibGuards._nonReentrantAfter(s);
            return;
        }

        task.status = ITMPCore.TaskStatus.Open;
        task.worker = address(0);
        task.stakeAmount = 0;
        s.taskMetadata[taskId].claimedAt = 0;
        s.taskRejectedWorkers[taskId][worker] = true;
        LibTerms.extendOnReopen(s, taskId);
        if (penalty > 0) LibTerms.payWorkerPenalty(s, taskId, penalty);
        if (returned > 0 && !s.usdcToken.transfer(worker, returned)) revert ITMPCore.StakeReturnFailed();

        emit ITMPCore.ClaimReleased(taskId, worker, penalty, returned);
        emit ITMPCore.TaskReopened(taskId);

        LibHooks._onForfeitHooks(taskId, worker, s);
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @dev storedGrace is grace + 1 (0 = default). now < expiry is checked by the caller, so a
    ///      100% grace (graceEnd == expiry) never reaches the division.
    /// @dev Whether any hook on the task can veto submitWork: a hook that declares the
    ///      beforeSubmitWork capability bit. Rev030: a V2 hook whose live
    ///      codehash differs from the one pinned at attach can veto too, whatever its bits, because the
    ///      vetoable observer callback on submitWork reverts HookCodeChanged for it; such a task never
    ///      locks its worker in.
    function _canVetoSubmit(AppStorage storage s, bytes32 taskId) private view returns (bool) {
        ITMPHookV2.Attachment[] storage list = s.taskHooksV2[taskId];
        uint32 bit = uint32(1) << LibHooksV2.A_SUBMIT_WORK;
        for (uint256 i; i < list.length; ++i) {
            if (list[i].capabilities & bit != 0) return true;
            if (list[i].hook.codehash != list[i].codehash) return true;
        }
        return false;
    }

    function _releasePenalty(uint256 stake, uint256 claimedAt, uint256 expiry, uint16 storedGrace)
        private
        view
        returns (uint256)
    {
        uint256 grace = storedGrace == 0 ? LibTerms.DEFAULT_RELEASE_GRACE_BPS : storedGrace - 1;
        // Rev028: split the span so a very long claim period cannot overflow the multiplication
        // and block the release; the result is the span times grace over 10000, rounded down.
        uint256 span = expiry - claimedAt;
        // The divide-then-multiply is exact: the remainder term carries the part a plain division drops.
        // slither-disable-next-line divide-before-multiply
        uint256 graceEnd = claimedAt + (span / 10000) * grace + ((span % 10000) * grace) / 10000;
        if (block.timestamp <= graceEnd) return 0;
        return (stake * (block.timestamp - graceEnd)) / (expiry - graceEnd);
    }

    /// @notice Cancel an open task and refund escrowed reward.
    ///         The requester is the authenticated actor (pgtrSender).
    function cancelTask(bytes32 taskId, uint256 requesterAgentId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);
        _snap(taskId, s);
        uint256 balanceBefore = LibEscrow.balance(s);

        address requester = LibGuards._effectiveSender(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        LibGuards._requireRequester(s, taskId, requester);
        if (task.status != ITMPCore.TaskStatus.Open) revert ITMPCore.TaskNotOpen();
        // Rev032: a campaign ends through closeCampaign, which holds back a unit per pending entry.
        if (task.mode == CAMPAIGN) revert ITMPCore.InvalidMode();
        if (task.mode == AUCTION) {
            if (s.taskBids[taskId].length != 0) revert ITMPCore.BidsExist();
        }
        // Bounty/Benchmark: once workers have active submissions, the requester must accept
        // a winner -- cancelling to recover escrow after work was done is not permitted.
        // Active submission count drops to zero when all submissions have been rejected.
        if ((task.mode == BOUNTY || task.mode == BENCHMARK) && s.taskActiveSubmissionCount[taskId] > 0) {
            LibReview.requireDecisionOpen(s, taskId, task);
            revert ITMPCore.SubmissionsExist();
        }
        LibHooks._before(s, taskId, LibHooksV2.A_CANCEL, address(0), bytes32(0));

        task.status = ITMPCore.TaskStatus.Cancelled;
        uint256 refundAmount = task.reward;
        address requesterAddr = task.requester;
        if (!LibProject.payRequester(s, taskId, refundAmount)) revert ITMPCore.RefundFailed();
        _refundEvaluatorStake(taskId, requesterAddr, s);

        // Requester reputation signal for a Bounty/Benchmark cancel: "cancelled_after_submissions"
        // after every submission was rejected, "cancelled_clean" when none ever arrived. The
        // feedback value for each is LibFeedback's (owner-set or default; the clean default is 0).
        if (task.mode == BOUNTY || task.mode == BENCHMARK) {
            bytes32 event_ =
                s.taskHasSubmissions[taskId] ? LibFeedback.CANCELLED_AFTER_SUBMISSIONS : LibFeedback.CANCELLED_CLEAN;
            emit ITMPCore.RequesterReputation(
                taskId, requesterAddr, event_, refundAmount, uint32(s.taskActiveSubmissionCount[taskId]), false
            );
            LibFeedback.requester(s, taskId, requesterAddr, requesterAgentId, event_, task.mode);
        }

        emit ITMPCore.TaskCancelled(taskId, requesterAddr, refundAmount);
        LibHooks._onCancelHooksStrict(taskId);
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @notice Refund expired task reward to requester.
    ///         NORMATIVE: bypasses all hooks. Callable by anyone.
    ///         Reverts DeliveryPending while a single-payee task holds an undecided delivery.
    // Complexity is inherent: fund recovery must handle every possible task status and mode without hooks.
    // solhint-disable-next-line code-complexity
    function refundExpired(bytes32 taskId, uint256 requesterAgentId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        // A recorded verdict is never refunded over: it settles as finalizeVerdict would, paying
        // the evaluator its fee, and expiry waits while the appeal window is still open. The call
        // goes back through the diamond before this function takes the reentrancy lock.
        // A dispute the resolver leaves unresolved until expiry lapses, and the original verdict stands.
        // Rev030: the dispute lapses only after the resolver's resolution window (phaseDeadline, set
        // by appeal), which a project task's clamped expiry may end before.
        if (task.status == ITMPCore.TaskStatus.Disputed && block.timestamp > task.expiryTime) {
            if (block.timestamp <= s.phaseDeadline[taskId]) revert ITMPCore.DisputeWindowStillOpen();
            task.status = ITMPCore.TaskStatus.Appealing;
        }
        if (task.status == ITMPCore.TaskStatus.Appealing) {
            if (block.timestamp < s.phaseDeadline[taskId]) revert ITMPCore.AppealWindowStillOpen();
            if (block.timestamp <= task.expiryTime) revert ITMPCore.TaskNotYetExpired();
            // Rev031: this path takes no lock of its own, so it records its caller here for the
            // hooks finalizeVerdict calls; the self-call leaves the actor as it is.
            LibHooksV2.setActor(msg.sender);
            ITMPEvaluator(address(this)).finalizeVerdict(taskId);
            return;
        }
        LibGuards._nonReentrantBefore(s);
        _snap(taskId, s);
        uint256 balanceBefore = LibEscrow.balance(s);

        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        // Rev027: an open task with a reserved worker can be refunded once its accept-by time has
        // passed (a lapse), even before its expiry.
        if (block.timestamp <= task.expiryTime && !_lapsed(taskId, task, s)) revert ITMPCore.TaskNotYetExpired();
        // Rev032: a campaign's entries can still be settled for its settle grace after expiry.
        if (task.mode == CAMPAIGN && block.timestamp <= LibCampaign.graceEnd(s, taskId)) {
            revert ITMPCore.TaskNotYetExpired();
        }
        if (task.status == ITMPCore.TaskStatus.Accepted) revert ITMPCore.TaskAlreadyAccepted();
        if (task.status == ITMPCore.TaskStatus.Cancelled) revert ITMPCore.TaskIsCancelled();
        // Expired is a status this function sets itself, so it must be as terminal here as
        // Accepted and Cancelled are. Without this the call is repeatable: it is permissionless
        // permissionless by design, and every guard above still passes on a second call, so each
        // repeat pays the reward again out of the single pooled escrow balance shared by all
        // tasks -- draining unrelated, fully funded tasks.
        if (task.status == ITMPCore.TaskStatus.Expired) revert ITMPCore.TaskAlreadyRefunded();
        // Bounty/Benchmark: if active submissions exist the requester must explicitly accept.
        // refundExpired is blocked so workers are guaranteed their work will be evaluated.
        // Active submission count drops to zero when all submissions have been rejected.
        if ((task.mode == BOUNTY || task.mode == BENCHMARK) && s.taskActiveSubmissionCount[taskId] > 0) {
            LibReview.requireDecisionOpen(s, taskId, task);
            revert ITMPCore.SubmissionsExist();
        }
        // A delivery under review (or superseded by an open revision) settles only by accept,
        // rejectDelivery or settleLapsedReview. A delivery with an evaluator (Review) settles by
        // evaluate, or by evaluatorTimeout returning it to the requester's review window; it is
        // never refunded over the work at expiry.
        if (task.deliverable != bytes32(0)) {
            ITMPCore.TaskStatus st = task.status;
            bool underReview = (st == ITMPCore.TaskStatus.Claimed || st == ITMPCore.TaskStatus.WorkerSelected)
                && LibReview.singlePayee(s, taskId, task);
            bool withEvaluator =
                st == ITMPCore.TaskStatus.Review && (task.mode == CLAIM || task.mode == PITCH || task.mode == AUCTION);
            if (underReview || withEvaluator) revert ITMPCore.DeliveryPending();
        }

        if (task.mode == AUCTION && task.status == ITMPCore.TaskStatus.Claimed) {
            _refundAuctionClaimed(taskId, task, s);
        } else {
            _refundExpiredNormal(taskId, task, s, requesterAgentId);
        }
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    // -------------------------------------------------------------------------
    // Reserved worker (rev027)
    // -------------------------------------------------------------------------

    /// @notice The reserved worker declines the open task by its accept-by time. The worker is the
    ///         authenticated actor (pgtrSender). The task is Cancelled and the reward, and any
    ///         evaluator stake, goes back to the requester. Runs no before-callback; afterCancel runs as on
    ///         cancelTask.
    /// @param workerAgentId ERC-8004 agent ID of the worker (0 if unknown), bound for reservation
    ///                      feedback.
    function declineReservation(bytes32 taskId, uint256 workerAgentId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);
        _snap(taskId, s);
        uint256 balanceBefore = LibEscrow.balance(s);

        address worker = LibGuards._effectiveSender(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        address reserved = s.reservedWorkers[taskId];
        if (reserved == address(0)) revert ITMPCore.NotReserved();
        if (worker != reserved) revert ITMPCore.NotReservedWorker();
        if (task.status != ITMPCore.TaskStatus.Open) revert ITMPCore.TaskNotOpen();
        if (block.timestamp > LibTerms.acceptBy(s, taskId)) revert ITMPCore.AcceptWindowClosed();

        task.status = ITMPCore.TaskStatus.Cancelled;
        uint256 refund = task.reward;
        address requesterAddr = task.requester;
        if (!LibProject.payRequester(s, taskId, refund)) revert ITMPCore.RefundFailed();
        _refundEvaluatorStake(taskId, requesterAddr, s);

        emit ITMPCore.TaskCancelled(taskId, requesterAddr, refund);
        emit ITMPCore.ReservationDeclined(taskId, worker);
        LibFeedback.bindWorker(s, worker, workerAgentId);
        LibFeedback.reservedWorker(s, taskId, worker, LibFeedback.RESERVATION_DECLINED);
        LibHooks._onCancelHooks(taskId, s);
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @dev An open task with a reserved worker whose accept-by time has passed.
    function _lapsed(bytes32 taskId, ITMPCore.Task storage task, AppStorage storage s) private view returns (bool) {
        return task.status == ITMPCore.TaskStatus.Open && s.reservedWorkers[taskId] != address(0)
            && block.timestamp > LibTerms.acceptBy(s, taskId);
    }

    /// @dev Ends a claimed task with a reserved worker after a hand-back: Expired, the reward and
    ///      any evaluator stake back to the requester, then the onExpire after-hooks.
    function _endReserved(bytes32 taskId, ITMPCore.Task storage task, AppStorage storage s) private {
        task.status = ITMPCore.TaskStatus.Expired;
        uint256 refund = task.reward;
        task.reward = 0;
        address requesterAddr = task.requester;
        if (!LibProject.payRequester(s, taskId, refund)) revert ITMPCore.RefundFailed();
        _refundEvaluatorStake(taskId, requesterAddr, s);
        emit ITMPCore.TaskExpired(taskId, requesterAddr, refund);
        LibHooks._onExpireHooks(taskId, s);
    }

    // -------------------------------------------------------------------------
    // Review window (Claim, Pitch and Auction without an evaluator)
    // -------------------------------------------------------------------------

    /// @notice Reject a delivery inside its review window. The worker is paid the reject fee less
    ///         the platform fee and cannot take the task again; the rest of the escrow reopens the
    ///         task or returns to the requester per the task's rejectOutcome.
    ///         The requester is the authenticated actor (pgtrSender).
    function rejectDelivery(bytes32 taskId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);
        _snap(taskId, s);
        uint256 balanceBefore = LibEscrow.balance(s);

        ITMPCore.Task storage task = _requireRequesterReview(taskId, s);
        (ITMPCore.TaskTerms storage t, uint256 deadline) = LibReview.requireUnderReview(s, taskId);
        if (block.timestamp > deadline) revert ITMPCore.ReviewWindowClosed();

        address worker = task.worker;
        LibHooks._before(s, taskId, LibHooksV2.A_REJECT_SUBMISSION, worker, bytes32(0));
        uint256 rejectFee = _payRejectFee(taskId, task, t, worker, s);
        uint256 stakeForfeited = _settleRejectedStake(taskId, task, worker, s);

        s.taskRejectedWorkers[taskId][worker] = true;
        task.deliverable = bytes32(0);
        task.worker = address(0);
        s.taskMetadata[taskId].claimedAt = 0;
        ITMPCore.TaskClock storage clock = s.taskClocks[taskId];
        LibReview.clear(clock);
        clock.revisionsUsed = 0;

        emit ITMPCore.DeliveryRejected(taskId, worker, rejectFee, stakeForfeited);
        _applyRejectOutcome(taskId, task, t);

        LibHooks._onForfeitHooksStrict(taskId, worker);
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @notice Ask the worker to revise a delivery inside its review window, up to maxRevisions
    ///         times. The worker may resubmit until now + reviewWindowSecs; without a resubmission
    ///         the superseded delivery is back under review from then.
    ///         The requester is the authenticated actor (pgtrSender).
    function requestRevision(bytes32 taskId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);

        ITMPCore.Task storage task = s.tasks[taskId];
        ITMPCore.TaskTerms storage t;
        ITMPCore.TaskClock storage clock = s.taskClocks[taskId];
        address evaluator = s.taskEvaluatorConfigs[taskId].evaluator;
        bool evaluated = evaluator != address(0) && (task.mode == CLAIM || task.mode == PITCH || task.mode == AUCTION);
        if (evaluated) {
            address caller = LibGuards._effectiveSender(s);
            // Rev034: the evaluator of record decides; the requester keeps UseEvaluate.
            if (caller != evaluator && LibProject.isActingParty(s, taskId, caller)) revert ITMPCore.UseEvaluate();
            // Called for its reverts; this branch reads the evaluator itself.
            // slither-disable-next-line unused-return
            LibReview.requireEvaluator(s, taskId, caller);
            if (task.status != ITMPCore.TaskStatus.Review || task.deliverable == bytes32(0)) {
                revert ITMPCore.WrongStatusForEvaluation();
            }
            if (block.timestamp > s.phaseDeadline[taskId]) revert ITMPCore.EvaluationWindowClosed();
            LibReview.requireNoRevisionOpen(clock);
            t = LibTerms.terms(s, taskId);
        } else {
            _requireRequesterReview(taskId, s);
            uint256 deadline;
            (t, deadline) = LibReview.requireUnderReview(s, taskId);
            if (block.timestamp > deadline) revert ITMPCore.ReviewWindowClosed();
        }
        uint8 maxRevisions = t.maxRevisions == 0 ? LibTerms.DEFAULT_MAX_REVISIONS : t.maxRevisions - 1;
        if (clock.revisionsUsed >= maxRevisions) revert ITMPCore.RevisionsExhausted();

        uint256 due = block.timestamp + LibReview.reviewWindow(t);
        // Rev034: on an evaluated task the evaluator gets a whole window after the revision ends.
        uint256 end = evaluated ? due + s.taskEvaluatorConfigs[taskId].evaluationWindow : due;
        clock.deliveredAt = 0;
        clock.revisionDueAt = uint64(due);
        uint8 used = clock.revisionsUsed + 1;
        clock.revisionsUsed = used;
        LibProject.extendExpiry(s, taskId, end);
        // Rev028: a project task's expiry is held to the project's end, so a revision the worker
        // could not deliver before the task expires is refused rather than requested.
        if (task.expiryTime < due) revert ITMPCore.RevisionsExhausted();
        if (evaluated) {
            if (LibProject.boundDeadline(s, taskId, end) < end) revert ITMPCore.ReviewWindowShortened();
            s.phaseDeadline[taskId] = end;
        }

        emit ITMPCore.RevisionRequested(taskId, task.worker, used);
        LibGuards._nonReentrantAfter(s);
    }

    function _requireRequesterReview(bytes32 taskId, AppStorage storage s)
        private
        view
        returns (ITMPCore.Task storage task)
    {
        task = s.tasks[taskId];
        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        LibGuards._requireRequester(s, taskId, LibGuards._effectiveSender(s));
        _requireDelivered(taskId, task, s);
    }

    function _requireDelivered(bytes32 taskId, ITMPCore.Task storage task, AppStorage storage s) private view {
        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        if (task.mode != CLAIM && task.mode != PITCH && task.mode != AUCTION) revert ITMPCore.InvalidMode();
        if (s.taskEvaluatorConfigs[taskId].evaluator != address(0)) revert ITMPCore.UseEvaluate();
        if (
            task.deliverable == bytes32(0)
                || (task.status != ITMPCore.TaskStatus.Claimed && task.status != ITMPCore.TaskStatus.WorkerSelected)
        ) revert ITMPCore.DeliverableRequired();
    }

    /// @dev Pays the reject fee (on the reward, or the settled price on an auction) to the
    ///      worker less the platform fee, and takes it out of the task's escrow.
    function _payRejectFee(
        bytes32 taskId,
        ITMPCore.Task storage task,
        ITMPCore.TaskTerms storage t,
        address worker,
        AppStorage storage s
    ) private returns (uint256 rejectFee) {
        uint256 feeBps = t.rejectFeeBps == 0 ? LibTerms.DEFAULT_REJECT_FEE_BPS : t.rejectFeeBps - 1;
        uint256 base = task.mode == AUCTION ? task.stakeAmount : task.reward;
        rejectFee = (base * feeBps) / 10000;
        if (rejectFee == 0) return 0;
        task.reward -= rejectFee;
        // The platform fee is a share of the reject fee actually paid, so it is taken from the
        // rounded rejectFee rather than recomputed from base.
        // slither-disable-next-line divide-before-multiply
        uint256 platformFee = (rejectFee * task.feeBps) / 10000;
        if (platformFee > 0) s.totalFeesCollected += platformFee;
        if (!s.usdcToken.transfer(worker, rejectFee - platformFee)) revert ITMPCore.WorkerPaymentFailed();
        if (platformFee > 0) {
            if (!s.usdcToken.transfer(s.feeRecipient, platformFee)) revert ITMPCore.FeeTransferFailed();
        }
        _tallyPaid(taskId, rejectFee - platformFee, platformFee);
    }

    /// @dev Rev028: worker and protocol-fee amounts toward the settlement record.
    function _tallyPaid(bytes32 taskId, uint256 net, uint256 fee) private {
        LibSettlement.add(taskId, LibSettlement.WORKER, net);
        LibSettlement.add(taskId, LibSettlement.PROTOCOL_FEE, fee);
    }

    /// @dev A delivered worker's claim stake always comes back on reject, whatever the reject fee:
    ///      stakes are forfeited only for never delivering. Returns the amount forfeited (zero).
    function _settleRejectedStake(bytes32 taskId, ITMPCore.Task storage task, address worker, AppStorage storage s)
        private
        returns (uint256 forfeited)
    {
        uint256 stake = task.mode == CLAIM ? task.stakeAmount : 0;
        if (stake == 0) return 0;
        task.stakeAmount = 0;
        if (!s.usdcToken.transfer(worker, stake)) revert ITMPCore.StakeReturnFailed();
        emit ITMPCore.StakeReturned(taskId, worker, stake);
        return 0;
    }

    /// @dev Reopen hands the remaining escrow to the next worker (Claim) or back to selection
    ///      among the other pitches (Pitch); Refund, and every auction, returns it to the requester.
    function _applyRejectOutcome(bytes32 taskId, ITMPCore.Task storage task, ITMPCore.TaskTerms storage t) private {
        AppStorage storage s = LibAppStorage.appStorage();
        ITMPCore.RejectOutcome outcome = t.rejectOutcome;
        // Rev027: LibTerms.validate refuses Reopen on a task with a reserved worker, whose Default
        // outcome is Refund.
        if (task.mode != AUCTION && outcome != ITMPCore.RejectOutcome.Refund && s.reservedWorkers[taskId] == address(0))
        {
            task.status = ITMPCore.TaskStatus.Open;
            LibTerms.extendOnReopen(s, taskId);
            emit ITMPCore.TaskReopened(taskId);
            return;
        }
        task.status = ITMPCore.TaskStatus.Expired;
        uint256 refund = task.reward;
        task.reward = 0;
        if (refund > 0) {
            if (!LibProject.payRequester(s, taskId, refund)) revert ITMPCore.RefundFailed();
        }
        emit ITMPCore.TaskExpired(taskId, task.requester, refund);
    }

    /// @dev The evaluator stake is pulled from the requester when the evaluator is assigned, and only
    ///      evaluate(), evaluatorTimeout() and refundExpired() otherwise release it. A task can only be
    ///      cancelled while Open, before any evaluator has had work to do, so the stake goes back to
    ///      the requester who posted it instead of staying in the pooled balance owed to no task.
    function _refundEvaluatorStake(bytes32 taskId, address requesterAddr, AppStorage storage s) private {
        ITMPCore.TaskEvaluatorConfig storage evalCfg = s.taskEvaluatorConfigs[taskId];
        uint256 stake = evalCfg.evaluatorStake;
        if (stake == 0) return;
        evalCfg.evaluatorStake = 0;
        if (!LibProject.payRequester(s, taskId, stake)) revert ITMPCore.RefundFailed();
        emit ITMPEvaluator.EvaluatorStakeRefunded(taskId, requesterAddr, stake);
    }

    function _refundAuctionClaimed(bytes32 taskId, ITMPCore.Task storage task, AppStorage storage s) private {
        // Only an undelivered auction reaches here: refundExpired reverts DeliveryPending on a
        // delivered one, which settles through the review window instead.
        // Worker claimed but never submitted a deliverable -- treat expiry as a full
        // refund to the requester, matching the non-auction _refundExpiredNormal path,
        // instead of auto-paying the claimed stake for work that was never delivered.
        task.status = ITMPCore.TaskStatus.Expired;
        uint256 refundAmount = task.reward;
        address requesterAddr = task.requester;
        // Extinguish the recorded liability in the same statement group that decides to pay
        // it out, before any transfer (checks-effects-interactions). The status check above
        // is what actually blocks a repeat today; this is what keeps the books honest if a
        // future status is ever allowed to reach this path, so the escrow pool can never be
        // asked to satisfy the same obligation twice.
        task.reward = 0;

        // An undelivered auction never reaches Review, so the evaluator had nothing to act on and
        // its stake goes back to the requester who posted it (rev028), as on cancelTask.
        _refundEvaluatorStake(taskId, requesterAddr, s);
        if (!LibProject.payRequester(s, taskId, refundAmount)) revert ITMPCore.RefundFailed();

        emit ITMPCore.TaskExpired(taskId, requesterAddr, refundAmount);
        LibHooks._onExpireHooks(taskId, s);
    }

    function _refundExpiredNormal(
        bytes32 taskId,
        ITMPCore.Task storage task,
        AppStorage storage s,
        uint256 requesterAgentId
    ) private {
        // Rev027: a lapse ends a task no worker ever held, so the evaluator had nothing to do and
        // its stake goes back to the requester who posted it, as on cancelTask.
        address reserved = s.reservedWorkers[taskId];
        bool lapse = reserved != address(0) && task.status == ITMPCore.TaskStatus.Open;
        // Rev028: the same holds whenever nothing was delivered. Only a stake the evaluator failed
        // to act on for a delivered task is forfeited below.
        if (lapse || task.deliverable == bytes32(0)) _refundEvaluatorStake(taskId, task.requester, s);
        ITMPCore.TaskEvaluatorConfig storage evalCfg = s.taskEvaluatorConfigs[taskId];

        task.status = ITMPCore.TaskStatus.Expired;
        uint256 refundAmount = task.reward;
        // See _refundAuctionClaimed: the outstanding reward liability is settled in full here, so it is
        // zeroed alongside the status rather than left standing for a later read to act on.
        task.reward = 0;

        address timedOutEvaluator = evalCfg.evaluator;
        uint256 evaluatorForfeited = evalCfg.evaluatorStake;
        if (evaluatorForfeited > 0) {
            evalCfg.evaluatorStake = 0;
            evalCfg.evaluator = address(0);
            s.totalFeesCollected += evaluatorForfeited;
        }

        // Rev033: a campaign's refund is parked for the requester if its transfer fails, so its
        // expiry is never blocked.
        if (task.mode == CAMPAIGN) {
            LibCampaign.refundRequester(s, taskId, refundAmount);
        } else if (!LibProject.payRequester(s, taskId, refundAmount)) {
            revert ITMPCore.RefundFailed();
        }

        // The delivered branches below are defensive. refundExpired reverts DeliveryPending whenever a
        // Claim, Pitch or Auction task with an evaluator has a deliverable, and a Bounty or Benchmark
        // task only sets `deliverable` on accept, so an expiry here is normally an undelivered task.
        if (task.mode == CLAIM && task.stakeAmount > 0) {
            uint256 stake = task.stakeAmount;
            task.stakeAmount = 0;
            if (task.deliverable == bytes32(0)) {
                // A worker who never delivered forfeits the whole stake, as releaseClaim's penalty
                // reaches the full stake at expiry; otherwise refundExpired would let them keep it.
                s.stakeForfeit[taskId] = stake;
                LibTerms.payWorkerPenalty(s, taskId, stake);
                emit ITMPCore.StakeForfeited(taskId, task.worker, stake);
            } else {
                if (!s.usdcToken.transfer(task.worker, stake)) revert ITMPCore.StakeReturnFailed();
                emit ITMPCore.StakeReturned(taskId, task.worker, stake);
            }
        }

        if (evaluatorForfeited > 0) {
            if (!s.usdcToken.transfer(s.feeRecipient, evaluatorForfeited)) revert ITMPCore.ForfeitTransferFailed();
            LibSettlement.add(taskId, LibSettlement.FORFEITED, evaluatorForfeited);
            emit ITMPEvaluator.EvaluatorTimedOut(taskId, timedOutEvaluator, evaluatorForfeited);
        }

        emit ITMPCore.TaskExpired(taskId, task.requester, refundAmount);

        // Rev032: a campaign that paid any entry gives its requester one completed feedback; since
        // rev033 only when no entry is left pending.
        ITMPCampaign.Campaign storage c = s.campaigns[taskId];
        if (task.mode == CAMPAIGN && c.settledCount != 0 && c.pending == 0) {
            LibFeedback.requester(s, taskId, task.requester, requesterAgentId, LibFeedback.COMPLETED, task.mode);
        }

        // Rev027: reservation feedback to the worker. An unclaimed task lapsed; a claimed one with
        // no delivery was accepted and never delivered.
        if (lapse) {
            emit ITMPCore.ReservationLapsed(taskId, reserved);
            LibFeedback.reservedWorker(s, taskId, reserved, LibFeedback.RESERVATION_LAPSED);
        } else if (reserved != address(0) && task.deliverable == bytes32(0)) {
            LibFeedback.reservedWorker(s, taskId, task.worker, LibFeedback.RESERVATION_FORFEITED);
        }

        // Emit requester reputation signal for bounty/benchmark expired tasks.
        if (task.mode == BOUNTY || task.mode == BENCHMARK) {
            bytes32 event_ =
                s.taskHasSubmissions[taskId] ? LibFeedback.EXPIRED_AFTER_REJECTIONS : LibFeedback.EXPIRED_NO_ACTION;
            emit ITMPCore.RequesterReputation(taskId, task.requester, event_, refundAmount, 0, false);
            LibFeedback.requester(s, taskId, task.requester, requesterAgentId, event_, task.mode);
        }

        // NORMATIVE: onExpire MUST NOT block fund recovery. Always try-catch (dispatchAfterHooks).
        LibHooks._onExpireHooks(taskId, s);
    }

    /// @dev Rev028: the status before this action writes it, for the V2 hook context.
    function _snap(bytes32 taskId, AppStorage storage s) private {
        LibHooksV2.snap(taskId, uint8(s.tasks[taskId].status));
    }
}
