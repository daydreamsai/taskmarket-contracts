// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { AppStorage } from "./LibAppStorage.sol";
import { LibTerms } from "./LibTerms.sol";
import { LibProject } from "./LibProject.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";
import { TMP_CLAIM, TMP_PITCH, TMP_AUCTION, TMP_BOUNTY, TMP_BENCHMARK } from "../interfaces/ITMPModes.sol";

/// @title LibReview -- rev025 review window of a single-payee delivery
/// @dev A Claim, Pitch or Auction task without an evaluator holds an undecided delivery from
///      submitWork until accept, rejectDelivery or settleLapsedReview. A revision request
///      supersedes it until `revisionDueAt`; with no resubmission by then, the superseded delivery
///      is back under review with a window starting at `revisionDueAt`.
library LibReview {
    /// @notice Whether the task settles through the review window.
    function singlePayee(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task)
        internal
        view
        returns (bool)
    {
        bytes4 mode = task.mode;
        return (mode == TMP_CLAIM || mode == TMP_PITCH || mode == TMP_AUCTION)
            && s.taskEvaluatorConfigs[taskId].evaluator == address(0);
    }

    function reviewWindow(ITMPCore.TaskTerms memory t) internal pure returns (uint256) {
        return t.reviewWindowSecs == 0 ? LibTerms.DEFAULT_REVIEW_WINDOW_SECS : t.reviewWindowSecs;
    }

    /// @notice Start of the current review window, or zero when no delivery is under review
    ///         (none recorded, or a revision is still open for resubmission).
    function reviewStart(ITMPCore.TaskClock storage c) internal view returns (uint256) {
        if (c.deliveredAt != 0) return c.deliveredAt;
        uint256 due = c.revisionDueAt;
        if (due != 0 && block.timestamp > due) return due;
        return 0;
    }

    /// @notice Whether a revision request is open and the worker may still resubmit.
    function revisionOpen(ITMPCore.TaskClock storage c) internal view returns (bool) {
        uint256 due = c.revisionDueAt;
        return due != 0 && block.timestamp <= due;
    }

    /// @notice Rev034: revert RevisionOpen while the worker may still resubmit.
    function requireNoRevisionOpen(ITMPCore.TaskClock storage c) internal view {
        if (revisionOpen(c)) revert ITMPCore.RevisionOpen();
    }

    /// @notice Rev034: revert unless `who` is the task's evaluator of record and not an acting party.
    function requireEvaluator(AppStorage storage s, bytes32 taskId, address who)
        internal
        view
        returns (ITMPCore.TaskEvaluatorConfig storage cfg)
    {
        cfg = s.taskEvaluatorConfigs[taskId];
        if (who != cfg.evaluator) revert ITMPCore.NotEvaluator();
        // Rev030: ownership can move to the evaluator after it was assigned.
        if (LibProject.isActingParty(s, taskId, who)) revert ITMPCore.EvaluatorCannotBeRequester();
    }

    /// @notice Read the task's terms and return the end of its current review window.
    ///         Reverts DeliverableRequired when no delivery is under review.
    function requireUnderReview(AppStorage storage s, bytes32 taskId)
        internal
        returns (ITMPCore.TaskTerms storage t, uint256 deadline)
    {
        t = LibTerms.terms(s, taskId);
        deadline = requireReviewDeadline(s, taskId, t);
    }

    /// @notice End of the current review window under the given terms.
    ///         Reverts DeliverableRequired when no delivery is under review.
    function requireReviewDeadline(AppStorage storage s, bytes32 taskId, ITMPCore.TaskTerms storage t)
        internal
        view
        returns (uint256 deadline)
    {
        uint256 start = reviewStart(s.taskClocks[taskId]);
        if (start == 0) revert ITMPCore.DeliverableRequired();
        deadline = start + reviewWindow(t);
    }

    /// @notice Close the review: the delivery is decided.
    function clear(ITMPCore.TaskClock storage c) internal {
        c.deliveredAt = 0;
        c.revisionDueAt = 0;
    }

    /// @notice Whether a Bounty or Benchmark without an evaluator still has live submissions past
    ///         its decision deadline, `max(expiryTime, decisionStartAt) + decisionWindowSecs`.
    ///         `decisionStartAt` is read as stored; it is set for a task normalized at the rev025
    ///         cut and, from rev030, by evaluatorTimeout when it clears the task's evaluator, and
    ///         is zero otherwise. This function seeds nothing. A task with an evaluator never
    ///         lapses here: it exits through the verdict or evaluatorTimeout.
    function decisionLapsed(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task) internal returns (bool) {
        if (task.mode != TMP_BOUNTY && task.mode != TMP_BENCHMARK) return false;
        if (s.taskEvaluatorConfigs[taskId].evaluator != address(0)) return false;
        if (s.taskActiveSubmissionCount[taskId] == 0) return false;
        ITMPCore.TaskTerms storage t = LibTerms.terms(s, taskId);
        uint256 start = task.expiryTime;
        uint256 seeded = s.taskClocks[taskId].decisionStartAt;
        if (seeded > start) start = seeded;
        uint256 window = t.decisionWindowSecs == 0 ? LibTerms.DEFAULT_DECISION_WINDOW_SECS : t.decisionWindowSecs;
        return block.timestamp > start + window;
    }

    /// @notice Rev030: the evaluator's deadline on a Bounty or Benchmark, which settles through
    ///         submissions and never enters Review: `max(expiryTime, decisionStartAt) +
    ///         evaluationWindow`, the start decisionLapsed uses for a task without an evaluator.
    ///         decisionStartAt is zero here unless the task was normalized at the rev025 cut.
    function submissionsDeadline(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task)
        internal
        view
        returns (uint256)
    {
        uint256 start = task.expiryTime;
        uint256 seeded = s.taskClocks[taskId].decisionStartAt;
        if (seeded > start) start = seeded;
        return start + s.taskEvaluatorConfigs[taskId].evaluationWindow;
    }

    /// @notice Revert DecisionWindowLapsed when `decisionLapsed`.
    function requireDecisionOpen(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task) internal {
        if (decisionLapsed(s, taskId, task)) revert ITMPCore.DecisionWindowLapsed();
    }
}
