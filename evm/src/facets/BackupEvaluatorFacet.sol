// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { LibAppStorage, AppStorage } from "../libraries/LibAppStorage.sol";
import { LibBackupEvaluator } from "../libraries/LibBackupEvaluator.sol";
import { LibDiamond } from "../libraries/LibDiamond.sol";
import { LibEscrow } from "../libraries/LibEscrow.sol";
import { LibGuards } from "../libraries/LibGuards.sol";
import { LibHooks } from "../libraries/LibHooks.sol";
import { LibHooksV2 } from "../libraries/LibHooksV2.sol";
import { LibProject } from "../libraries/LibProject.sol";
import { LibReview } from "../libraries/LibReview.sol";
import { LibSettlement } from "../libraries/LibSettlement.sol";
import { LibTerms } from "../libraries/LibTerms.sol";
import { ITMPBackupEvaluator } from "../interfaces/ITMPBackupEvaluator.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";
import { ITMPEvaluator } from "../interfaces/ITMPEvaluator.sol";
import { ITMPProject } from "../interfaces/ITMPProject.sol";
import { TMP_BOUNTY, TMP_BENCHMARK, TMP_CLAIM, TMP_PITCH, TMP_AUCTION } from "../interfaces/ITMPModes.sol";

/// @title BackupEvaluatorFacet -- rev035: a task's backup evaluator takes the seat once when its
///        evaluator times out
contract BackupEvaluatorFacet is ITMPBackupEvaluator {
    uint8 private constant NO_BACKUP = 0;
    uint8 private constant PROMOTED = 1;
    uint8 private constant PASSED_OVER = 2;

    /// @inheritdoc ITMPBackupEvaluator
    function setBackupEvaluator(bytes32 taskId, address backup, uint16 feeBps) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);

        address requester = LibGuards._effectiveSender(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        LibGuards._requireRequester(s, taskId, requester);
        // Workers see the backup and its fee before they commit, so it freezes with the other terms.
        LibTerms.requireTermsOpen(s, taskId, task);
        if (s.reservedWorkers[taskId] != address(0) && block.timestamp <= LibTerms.acceptBy(s, taskId)) {
            revert ITMPCore.ReservationPending();
        }
        // Bidders priced their bids against the backup and its fee, as updateTask's reward.
        if (task.mode == TMP_AUCTION && s.taskBids[taskId].length != 0) revert ITMPCore.BidsExist();
        ITMPCore.TaskEvaluatorConfig storage cfg = s.taskEvaluatorConfigs[taskId];
        if (cfg.evaluator == address(0)) revert BackupEvaluatorNeedsEvaluator();

        if (backup == address(0)) {
            if (feeBps != 0) revert BackupEvaluatorFeeWithoutBackup();
            delete s.backupEvaluators[taskId];
        } else {
            // Clearing stays open with the switch off, so a stored backup can be removed before it is on.
            if (!s.backupEvaluatorEnabled) revert BackupEvaluatorDisabled();
            // The backup may judge the task, so a hook that vetoes a new evaluator vetoes it too.
            // Promotion runs no hook: a hook must never block a timeout.
            LibHooks._before(s, taskId, LibHooksV2.A_ASSIGN_EVALUATOR, backup, bytes32(0));
            if (backup == cfg.evaluator) revert BackupEvaluatorIsEvaluator();
            if (LibProject.isActingParty(s, taskId, backup)) revert BackupEvaluatorIsActingParty();
            if (backup == cfg.disputeResolver) revert BackupEvaluatorIsDisputeResolver();
            if (feeBps > 10000) revert ITMPCore.FeeBpsTooHigh();
            s.backupEvaluators[taskId] = BackupEvaluator({ backup: backup, feeBps: feeBps });
        }
        emit BackupEvaluatorSet(taskId, backup, feeBps);
        LibGuards._nonReentrantAfter(s);
    }

    /// @inheritdoc ITMPBackupEvaluator
    function getBackupEvaluator(bytes32 taskId) external view returns (address backup, uint16 feeBps, uint256 forfeit) {
        AppStorage storage s = LibAppStorage.appStorage();
        BackupEvaluator storage b = s.backupEvaluators[taskId];
        return (b.backup, b.feeBps, s.backupForfeits[taskId]);
    }

    /// @inheritdoc ITMPBackupEvaluator
    function backupEvaluatorEnabled() external view returns (bool) {
        return LibAppStorage.appStorage().backupEvaluatorEnabled;
    }

    /// @inheritdoc ITMPBackupEvaluator
    function setBackupEvaluatorEnabled(bool enabled) external {
        LibDiamond.enforceIsContractOwner();
        LibAppStorage.appStorage().backupEvaluatorEnabled = enabled;
        emit BackupEvaluatorEnabledSet(enabled);
    }

    /// @inheritdoc ITMPBackupEvaluator
    /// @dev Runs inside evaluatorTimeout, which holds the reentrancy lock.
    function settleEvaluatorTimeout(bytes32 taskId) external {
        if (msg.sender != address(this)) revert ITMPProject.NotDiamond();
        AppStorage storage s = LibAppStorage.appStorage();
        ITMPCore.Task storage task = s.tasks[taskId];
        LibHooksV2.snap(taskId, uint8(task.status));
        uint256 balanceBefore = LibEscrow.balance(s);
        address timedOut = s.taskEvaluatorConfigs[taskId].evaluator;
        _requireTimedOut(s, taskId, task, timedOut);
        _settle(s, taskId, task, timedOut);
        LibEscrow.release(s, taskId, balanceBefore);
        LibHooks._onEvaluatorForfeit(s, taskId, timedOut);
    }

    /// @dev Permissionless: once the evaluation window has passed anyone, including the worker, may
    ///      time out the evaluator, so a requester cannot leave a delivered task stuck in Review.
    ///      Rev030: a Bounty or Benchmark never enters Review, so it times out from Open (or
    ///      PendingApproval) once it has live submissions and its evaluation deadline has passed.
    function _requireTimedOut(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task, address timedOut)
        private
    {
        bytes4 mode = task.mode;
        if (
            (mode == TMP_BOUNTY || mode == TMP_BENCHMARK)
                && (task.status == ITMPCore.TaskStatus.Open || task.status == ITMPCore.TaskStatus.PendingApproval)
        ) {
            if (timedOut == address(0)) revert ITMPCore.NotInReviewState();
            if (s.taskActiveSubmissionCount[taskId] == 0) revert ITMPCore.NoActiveSubmissions();
            if (block.timestamp <= LibReview.submissionsDeadline(s, taskId, task)) {
                revert ITMPCore.EvaluationWindowNotExpired();
            }
            // The requester's decision window runs from the timeout: decisionLapsed reads
            // max(expiryTime, decisionStartAt), and the timeout is after expiryTime.
            s.taskClocks[taskId].decisionStartAt = uint64(block.timestamp);
        } else {
            if (task.status != ITMPCore.TaskStatus.Review) revert ITMPCore.NotInReviewState();
            if (block.timestamp <= s.phaseDeadline[taskId]) revert ITMPCore.EvaluationWindowNotExpired();
        }
    }

    /// @dev Forfeits the evaluator's stake, then promotes the backup or returns the task to the requester.
    function _settle(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task, address timedOut) private {
        ITMPCore.TaskEvaluatorConfig storage evalCfg = s.taskEvaluatorConfigs[taskId];
        uint256 forfeited = evalCfg.evaluatorStake;
        evalCfg.evaluatorStake = 0;

        uint8 outcome = _promote(s, taskId, task, evalCfg, timedOut, forfeited);
        if (outcome == PROMOTED) return;

        evalCfg.evaluator = address(0);
        // A promoted backup's seat ends here; a later evaluator's fee base must include the whole reward.
        delete s.backupForfeits[taskId];
        bytes4 mode = task.mode;
        if ((mode == TMP_CLAIM || mode == TMP_PITCH || mode == TMP_AUCTION) && task.deliverable != bytes32(0)) {
            // A delivered single-payee task goes back under the requester's review window from now,
            // so the requester cannot time out the evaluator and refund at expiry over the work.
            task.status = mode == TMP_PITCH ? ITMPCore.TaskStatus.WorkerSelected : ITMPCore.TaskStatus.Claimed;
            ITMPCore.TaskClock storage clock = s.taskClocks[taskId];
            clock.deliveredAt = uint64(block.timestamp);
            clock.revisionDueAt = 0;
        } else {
            task.status = ITMPCore.TaskStatus.PendingApproval;
        }
        if (forfeited > 0) {
            // A requester who named a backup gets the forfeit back when the backup cannot take the seat.
            if (outcome == PASSED_OVER) {
                if (!LibProject.payRequester(s, taskId, forfeited)) revert ITMPCore.RefundFailed();
            } else {
                s.totalFeesCollected += forfeited;
                if (!s.usdcToken.transfer(s.feeRecipient, forfeited)) revert ITMPCore.ForfeitTransferFailed();
            }
        }
        emit ITMPEvaluator.EvaluatorTimedOut(taskId, timedOut, forfeited);
        // Rev028: the evaluator's forfeited stake joins the task's running forfeited total.
        LibSettlement.add(taskId, LibSettlement.FORFEITED, forfeited);
    }

    /// @dev Seats the backup when the switch is on and a backup is set. The forfeited stake stays in
    ///      escrow: it moves from the evaluator stake into the reward (and an auction's accepted
    ///      price, its fee and award base), so the task's escrowed total is unchanged, the backup's
    ///      verdict divides it, and every requester refund path returns it. backupForfeits keeps it
    ///      out of the evaluator fee's base. Returns NO_BACKUP when there is nothing to promote, and
    ///      PASSED_OVER, changing nothing but the cleared backup, when the backup cannot take the seat.
    function _promote(
        AppStorage storage s,
        bytes32 taskId,
        ITMPCore.Task storage task,
        ITMPCore.TaskEvaluatorConfig storage evalCfg,
        address timedOut,
        uint256 forfeited
    ) private returns (uint8) {
        if (!s.backupEvaluatorEnabled) return NO_BACKUP;
        BackupEvaluator memory b = s.backupEvaluators[taskId];
        if (b.backup == address(0)) return NO_BACKUP;
        delete s.backupEvaluators[taskId];

        bytes4 mode = task.mode;
        bool contest = mode == TMP_BOUNTY || mode == TMP_BENCHMARK;
        // A contest's evaluation deadline runs from decisionStartAt, which evaluatorTimeout set to now.
        uint256 deadline = block.timestamp + evalCfg.evaluationWindow;
        uint8 reason = 0;
        if (!contest && LibProject.boundDeadline(s, taskId, deadline) < deadline) {
            reason = LibBackupEvaluator.PASSED_OVER_DEADLINE;
        } else if (_works(s, taskId, task, contest, b.backup) || LibProject.isActingParty(s, taskId, b.backup)) {
            // Whoever works on or acts for a task cannot judge it. The setter refused an acting
            // party; a worker or a new project owner can arrive after it.
            reason = LibBackupEvaluator.PASSED_OVER_CONFLICT;
        }
        if (reason != 0) {
            emit BackupEvaluatorPassedOver(taskId, b.backup, reason);
            return PASSED_OVER;
        }

        evalCfg.evaluator = b.backup;
        evalCfg.evaluatorFeeBps = b.feeBps;
        if (forfeited > 0) {
            task.reward += forfeited;
            if (mode == TMP_AUCTION) task.stakeAmount += forfeited;
            s.backupForfeits[taskId] = forfeited;
        }
        if (!contest) {
            s.phaseDeadline[taskId] = deadline;
            LibProject.extendExpiry(s, taskId, deadline);
        }
        emit ITMPEvaluator.EvaluatorTimedOut(taskId, timedOut, forfeited);
        emit BackupEvaluatorPromoted(taskId, timedOut, b.backup, deadline);
        return PROMOTED;
    }

    /// @dev Whether `who` has submitted to a contest, or holds a single-payee task.
    function _works(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task, bool contest, address who)
        private
        view
        returns (bool)
    {
        if (contest) return s.taskSubmissionHashes[taskId][who].length != 0;
        return who == task.worker;
    }
}
