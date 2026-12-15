// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { ITMPCore } from "../src/interfaces/ITMPCore.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { ITMPTerms } from "../src/interfaces/ITMPTerms.sol";
import { ITMPProject } from "../src/interfaces/ITMPProject.sol";
import { TMP_CLAIM, TMP_PITCH, TMP_AUCTION, TMP_AUCTION_DUTCH } from "../src/interfaces/ITMPModes.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { MockPGTRForwarder } from "./mocks/MockPGTRForwarder.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";
import { taskConfig } from "./helpers/TaskConfigHelper.sol";

/// @dev rev034: on a Claim, Pitch or Auction task with an evaluator, the evaluator of record sends
///      the delivery back with requestRevision. The task stays in Review, the worker resubmits
///      before revisionDueAt, and the evaluator judges the resubmission, or the superseded delivery
///      after a lapse, within a whole evaluation window. Every mode runs each check.
contract Rev034EvaluatorRevisionTest is DiamondTestHelper {
    ITMPDiamond internal market;
    ITMPProject internal projects;
    MockUSDC internal usdc;
    MockPGTRForwarder internal forwarder;

    address internal owner = address(0xA0);
    address internal feeRecipient = address(0xFEE);
    address internal requester = address(0xB0);
    address internal worker = address(0xC0);
    address internal stranger = address(0xD0);
    address internal evaluator = address(0xE0);
    address internal resolver = address(0xE1);

    uint256 internal constant REWARD = 100e6;
    uint256 internal constant PRICE = 60e6;
    uint256 internal constant CLAIM_STAKE = 10e6;
    uint256 internal constant EVAL_STAKE = 5e6;
    uint256 internal constant DURATION = 7 days;
    uint32 internal constant EVAL_WINDOW = 5 days;
    uint32 internal constant APPEAL_WINDOW = 1 days;
    uint256 internal constant REVIEW_WINDOW = 72 hours;
    bytes32 internal constant WORK = keccak256("work");
    bytes32 internal constant WORK2 = keccak256("work2");
    bytes32 internal constant WORK3 = keccak256("work3");

    function setUp() public {
        vm.startPrank(owner);
        usdc = new MockUSDC();
        market = deployDiamond(owner, address(usdc), feeRecipient, 500);
        forwarder = new MockPGTRForwarder(address(usdc));
        market.addForwarder(address(forwarder));
        vm.stopPrank();
        projects = ITMPProject(address(market));
        initMockPool(address(market), owner);
        usdc.mint(address(forwarder), 1_000_000e6);
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    function _modes() internal pure returns (bytes4[3] memory) {
        return [TMP_CLAIM, TMP_PITCH, TMP_AUCTION];
    }

    function _relay(address sender, uint256 payment, bytes memory data) internal returns (bytes memory) {
        return forwarder.relay(address(market), sender, payment, data);
    }

    function _expectRevert(address sender, bytes memory data, bytes4 err) internal {
        vm.expectRevert(err);
        forwarder.relay(address(market), sender, 0, data);
    }

    function _terms(uint8 maxRevisions) internal pure returns (ITMPCore.TaskTerms memory t) {
        t.version = 1;
        t.maxRevisions = maxRevisions;
    }

    function _evalCfg() internal view returns (ITMPCore.TaskEvaluatorConfig memory) {
        return ITMPCore.TaskEvaluatorConfig({
            evaluator: evaluator,
            evaluatorStake: EVAL_STAKE,
            evaluatorFeeBps: 0,
            evaluationWindow: EVAL_WINDOW,
            appealWindow: APPEAL_WINDOW,
            disputeResolver: resolver
        });
    }

    function _create(bytes4 mode, ITMPCore.TaskTerms memory terms) internal returns (bytes32) {
        ITMPCore.TaskConfig memory cfg = mode == TMP_PITCH
            ? taskConfig(REWARD, DURATION, mode, 1 days, 0, bytes4(0))
            : mode == TMP_AUCTION
                ? taskConfig(REWARD, DURATION, mode, 0, 1 days, TMP_AUCTION_DUTCH)
                : taskConfig(REWARD, DURATION, mode);
        bytes memory data = abi.encodeCall(
            ITMPTerms.createTask,
            (
                cfg,
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                _evalCfg(),
                terms
            )
        );
        return abi.decode(_relay(requester, REWARD + EVAL_STAKE, data), (bytes32));
    }

    function _take(bytes32 taskId, bytes4 mode) internal {
        if (mode == TMP_CLAIM) {
            _relay(worker, CLAIM_STAKE, abi.encodeCall(market.claimTask, (taskId, CLAIM_STAKE)));
        } else if (mode == TMP_PITCH) {
            _relay(worker, 0, abi.encodeCall(market.submitPitch, (taskId, keccak256(abi.encode(worker)))));
            _relay(requester, 0, abi.encodeCall(market.selectWorker, (taskId, worker)));
        } else {
            _relay(worker, 0, abi.encodeCall(market.acceptAuction, (taskId, PRICE)));
        }
    }

    function _delivered(bytes4 mode, ITMPCore.TaskTerms memory terms) internal returns (bytes32 taskId) {
        taskId = _create(mode, terms);
        _take(taskId, mode);
        _submit(taskId, WORK);
        assertEq(uint8(market.getTask(taskId).status), uint8(ITMPCore.TaskStatus.Review), "in review");
    }

    function _delivered(bytes4 mode) internal returns (bytes32) {
        return _delivered(mode, _terms(0));
    }

    function _submit(bytes32 taskId, bytes32 deliverable) internal {
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, deliverable)));
    }

    function _reviseData(bytes32 taskId) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("requestRevision(bytes32)", taskId);
    }

    function _revise(bytes32 taskId) internal {
        _relay(evaluator, 0, _reviseData(taskId));
        _solvent();
    }

    function _budget(bytes4 mode) internal pure returns (uint256) {
        return mode == TMP_AUCTION ? PRICE : REWARD;
    }

    function _evaluateData(bytes32 taskId, bytes4 mode, ITMPCore.VerdictType verdict)
        internal
        view
        returns (bytes memory)
    {
        ITMPCore.Award[] memory awards;
        if (verdict == ITMPCore.VerdictType.REJECT) {
            awards = new ITMPCore.Award[](0);
        } else {
            awards = _award(mode);
        }
        return abi.encodeCall(market.evaluate, (taskId, verdict, uint16(900), uint16(1000), bytes32(0), awards));
    }

    function _award(bytes4 mode) internal view returns (ITMPCore.Award[] memory awards) {
        awards = new ITMPCore.Award[](1);
        awards[0] = ITMPCore.Award({ worker: worker, amount: _budget(mode), rank: 1 });
    }

    function _evaluate(bytes32 taskId, bytes4 mode, ITMPCore.VerdictType verdict) internal {
        _relay(evaluator, 0, _evaluateData(taskId, mode, verdict));
        _solvent();
    }

    function _status(bytes32 taskId) internal view returns (uint8) {
        return uint8(market.getTask(taskId).status);
    }

    function _takenStatus(bytes4 mode) internal pure returns (uint8) {
        return uint8(mode == TMP_PITCH ? ITMPCore.TaskStatus.WorkerSelected : ITMPCore.TaskStatus.Claimed);
    }

    function _notTakenErr(bytes4 mode) internal pure returns (bytes4) {
        return mode == TMP_CLAIM ? ITMPCore.TaskNotClaimed.selector : ITMPCore.WorkerNotSelected.selector;
    }

    function _solvent() internal view {
        assertEq(usdc.balanceOf(address(market)), market.totalLiabilities(), "escrow equals liabilities");
    }

    function _finalizeAfterAppealWindow(bytes32 taskId) internal {
        vm.warp(vm.getBlockTimestamp() + APPEAL_WINDOW);
        vm.prank(stranger);
        market.finalizeVerdict(taskId);
        _solvent();
    }

    // -------------------------------------------------------------------------
    // requestRevision by the evaluator
    // -------------------------------------------------------------------------

    function test_Request_ByEvaluator_MovesTheDeadlines() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            uint256 due = block.timestamp + REVIEW_WINDOW;
            vm.expectEmit(true, true, false, true, address(market));
            emit ITMPCore.RevisionRequested(taskId, worker, 1);
            _revise(taskId);

            ITMPCore.TaskClock memory c = market.getTaskClock(taskId);
            assertEq(c.revisionDueAt, due, "resubmit by the review window");
            assertEq(c.revisionsUsed, 1, "one revision used");
            assertEq(c.deliveredAt, 0, "deliveredAt stays zero");
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Review), "stays in review");
            assertEq(market.getTask(taskId).expiryTime, due + EVAL_WINDOW, "expiry covers the new deadline");
            assertEq(market.getTaskEvaluatorConfig(taskId).evaluatorStake, EVAL_STAKE, "stake stays locked");
        }
    }

    function test_Request_RefusedForRequesterWorkerAndStranger() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _expectRevert(requester, _reviseData(taskId), ITMPCore.UseEvaluate.selector);
            _expectRevert(worker, _reviseData(taskId), ITMPCore.NotEvaluator.selector);
            _expectRevert(stranger, _reviseData(taskId), ITMPCore.NotEvaluator.selector);
            _expectRevert(resolver, _reviseData(taskId), ITMPCore.NotEvaluator.selector);
        }
    }

    function test_Request_RefusedOutsideReview() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _create(modes[i], _terms(0));
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.WrongStatusForEvaluation.selector);
            _take(taskId, modes[i]);
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.WrongStatusForEvaluation.selector);
            _submit(taskId, WORK);
            _evaluate(taskId, modes[i], ITMPCore.VerdictType.APPROVE);
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.WrongStatusForEvaluation.selector);
        }
    }

    function test_Request_RefusedAfterTheEvaluationDeadline() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            uint256 deadline = block.timestamp + EVAL_WINDOW;
            vm.warp(deadline + 1);
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.EvaluationWindowClosed.selector);
            vm.warp(deadline);
            _revise(taskId);
        }
    }

    function test_Request_RefusedWhileARevisionIsOpen() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.RevisionOpen.selector);
            vm.warp(market.getTaskClock(taskId).revisionDueAt);
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.RevisionOpen.selector);
            // Past the lapse the superseded delivery is back under review and can be sent back again.
            vm.warp(vm.getBlockTimestamp() + 1);
            _revise(taskId);
            assertEq(market.getTaskClock(taskId).revisionsUsed, 2);
        }
    }

    function test_Request_RefusedOnceTheDefaultRevisionsAreUsed() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _submit(taskId, WORK2);
            _revise(taskId);
            _submit(taskId, WORK3);
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.RevisionsExhausted.selector);
            _evaluate(taskId, modes[i], ITMPCore.VerdictType.APPROVE);
        }
    }

    function test_Request_RefusedOnceTheSetRevisionsAreUsed() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            // maxRevisions 2 in the terms allows one request, 1 allows none.
            bytes32 taskId = _delivered(modes[i], _terms(2));
            _revise(taskId);
            _submit(taskId, WORK2);
            _expectRevert(evaluator, _reviseData(taskId), ITMPCore.RevisionsExhausted.selector);

            bytes32 none = _delivered(modes[i], _terms(1));
            _expectRevert(evaluator, _reviseData(none), ITMPCore.RevisionsExhausted.selector);
        }
    }

    // -------------------------------------------------------------------------
    // The worker's resubmission in Review
    // -------------------------------------------------------------------------

    function test_Resubmit_InReviewGetsAFreshEvaluationDeadline() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            vm.warp(vm.getBlockTimestamp() + 1 days);
            uint256 at = block.timestamp;
            vm.expectEmit(true, true, false, true, address(market));
            emit ITMPCore.TaskSubmitted(taskId, worker, WORK2);
            _submit(taskId, WORK2);
            _solvent();

            assertEq(market.getTask(taskId).deliverable, WORK2, "deliverable replaced");
            assertEq(market.getTaskClock(taskId).revisionDueAt, 0, "revision closed");
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Review), "stays in review");
            // The fresh deadline is at + EVAL_WINDOW: the timeout waits for it, then fires.
            vm.warp(at + EVAL_WINDOW);
            vm.expectRevert(ITMPCore.EvaluationWindowNotExpired.selector);
            market.evaluatorTimeout(taskId);
            _evaluate(taskId, modes[i], ITMPCore.VerdictType.APPROVE);
        }
    }

    function test_Resubmit_SecondResubmissionRefused() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _submit(taskId, WORK2);
            _expectRevert(worker, abi.encodeCall(market.submitWork, (taskId, WORK3)), _notTakenErr(modes[i]));
        }
    }

    function test_Resubmit_AfterTheLapseRefused() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            vm.warp(market.getTaskClock(taskId).revisionDueAt + 1);
            _expectRevert(worker, abi.encodeCall(market.submitWork, (taskId, WORK2)), _notTakenErr(modes[i]));
        }
    }

    function test_Resubmit_WithoutARevisionRefused() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _expectRevert(worker, abi.encodeCall(market.submitWork, (taskId, WORK2)), _notTakenErr(modes[i]));
        }
    }

    function test_Resubmit_ByAnyoneButTheWorkerRefused() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            bytes memory data = abi.encodeCall(market.submitWork, (taskId, WORK2));
            _expectRevert(stranger, data, ITMPCore.WorkerMismatch.selector);
            _expectRevert(requester, data, ITMPCore.WorkerMismatch.selector);
            _expectRevert(evaluator, data, ITMPCore.InvalidWorker.selector);
            _expectRevert(
                worker, abi.encodeCall(market.submitWork, (taskId, bytes32(0))), ITMPCore.EmptyDeliverable.selector
            );
            _submit(taskId, WORK2);
        }
    }

    // -------------------------------------------------------------------------
    // refundExpired
    // -------------------------------------------------------------------------

    /// @dev The request extends the expiry past the original one, so refundExpired cannot pay out
    ///      while the revision is open; once the task is past its expiry in Review, after a lapse
    ///      or after the resubmission, the delivery guard holds.
    function test_RefundExpired_BlockedDuringAndAfterEvaluatorRevision() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            // During the open revision, past the original expiry.
            bytes32 taskId = _create(modes[i], _terms(0));
            _take(taskId, modes[i]);
            uint256 originalExpiry = market.getTask(taskId).expiryTime;
            vm.warp(originalExpiry - 1 days);
            _submit(taskId, WORK);
            _revise(taskId);
            vm.warp(originalExpiry + 1);
            assertTrue(market.getTaskClock(taskId).revisionDueAt >= block.timestamp, "revision still open");
            vm.expectRevert(ITMPCore.TaskNotYetExpired.selector);
            market.refundExpired(taskId, 0);

            // After the lapse, past the extended expiry: the evaluator's deadline has passed too.
            uint256 expiry = market.getTask(taskId).expiryTime;
            vm.warp(expiry + 1);
            vm.prank(stranger);
            vm.expectRevert(ITMPCore.DeliveryPending.selector);
            market.refundExpired(taskId, 0);
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Review));

            // After the resubmission, past its expiry.
            bytes32 resubmitted = _delivered(modes[i]);
            _revise(resubmitted);
            _submit(resubmitted, WORK2);
            vm.warp(market.getTask(resubmitted).expiryTime + 1);
            vm.prank(stranger);
            vm.expectRevert(ITMPCore.DeliveryPending.selector);
            market.refundExpired(resubmitted, 0);
            _solvent();
        }
    }

    // -------------------------------------------------------------------------
    // evaluate and evaluatorTimeout
    // -------------------------------------------------------------------------

    function test_Evaluate_RefusedWhileARevisionIsOpen() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _expectRevert(
                evaluator, _evaluateData(taskId, modes[i], ITMPCore.VerdictType.APPROVE), ITMPCore.RevisionOpen.selector
            );
            vm.warp(market.getTaskClock(taskId).revisionDueAt);
            _expectRevert(
                evaluator, _evaluateData(taskId, modes[i], ITMPCore.VerdictType.REJECT), ITMPCore.RevisionOpen.selector
            );
        }
    }

    function test_Evaluate_AcceptsTheResubmission() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _submit(taskId, WORK2);
            uint256 workerBefore = usdc.balanceOf(worker);
            _evaluate(taskId, modes[i], ITMPCore.VerdictType.APPROVE);
            _finalizeAfterAppealWindow(taskId);
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Accepted), "accepted");
            assertGt(usdc.balanceOf(worker), workerBefore, "worker paid");
        }
    }

    function test_Evaluate_RejectsTheResubmission() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _submit(taskId, WORK2);
            _evaluate(taskId, modes[i], ITMPCore.VerdictType.REJECT);
            _finalizeAfterAppealWindow(taskId);
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Cancelled), "rejected");
        }
    }

    function test_ReviewDeadline_ZeroOnAnEvaluatedTaskThroughALapsedRevision() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            assertEq(market.reviewDeadline(taskId), 0, "delivered");
            _revise(taskId);
            assertEq(market.reviewDeadline(taskId), 0, "revision open");
            vm.warp(market.getTaskClock(taskId).revisionDueAt + 1);
            assertEq(market.reviewDeadline(taskId), 0, "revision lapsed");
            // Once the evaluator times out, the requester's review window applies.
            vm.warp(vm.getBlockTimestamp() + EVAL_WINDOW);
            market.evaluatorTimeout(taskId);
            assertEq(market.reviewDeadline(taskId), block.timestamp + REVIEW_WINDOW, "requester review");
        }
    }

    function test_Evaluate_JudgesTheSupersededDeliveryAfterALapse() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            uint256 due = market.getTaskClock(taskId).revisionDueAt;
            // The whole window runs from the lapse: a verdict at its last second is allowed.
            vm.warp(due + EVAL_WINDOW);
            assertEq(market.getTask(taskId).deliverable, WORK, "superseded delivery stands");
            _evaluate(taskId, modes[i], ITMPCore.VerdictType.APPROVE);
            _finalizeAfterAppealWindow(taskId);
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Accepted));
        }
    }

    function test_AppealedAndResolvedAfterARevision() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _submit(taskId, WORK2);
            _evaluate(taskId, modes[i], ITMPCore.VerdictType.REJECT);
            _relay(worker, 0, abi.encodeCall(market.appeal, (taskId)));
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Disputed));
            _solvent();
            vm.prank(resolver);
            market.resolveDispute(taskId, ITMPCore.VerdictType.APPROVE, _award(modes[i]));
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Accepted), "resolved for the worker");
            _solvent();
        }
    }

    function test_Timeout_RefusedUntilTheDeadlineAfterTheRevisionThenFires() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            uint256 due = market.getTaskClock(taskId).revisionDueAt;
            vm.warp(due);
            vm.expectRevert(ITMPCore.EvaluationWindowNotExpired.selector);
            market.evaluatorTimeout(taskId);
            vm.warp(due + EVAL_WINDOW);
            vm.expectRevert(ITMPCore.EvaluationWindowNotExpired.selector);
            market.evaluatorTimeout(taskId);

            vm.warp(due + EVAL_WINDOW + 1);
            uint256 feesBefore = usdc.balanceOf(feeRecipient);
            vm.prank(stranger);
            market.evaluatorTimeout(taskId);
            _solvent();
            assertEq(usdc.balanceOf(feeRecipient) - feesBefore, EVAL_STAKE, "stake forfeited");
            assertEq(_status(taskId), _takenStatus(modes[i]), "back to the requester's review");
            ITMPCore.TaskClock memory c = market.getTaskClock(taskId);
            assertEq(c.deliveredAt, block.timestamp, "review window from the timeout");
            assertEq(c.revisionDueAt, 0, "revision cleared");

            // Timed out, then settled through the requester's lapsed review.
            vm.warp(vm.getBlockTimestamp() + REVIEW_WINDOW + 1);
            vm.prank(stranger);
            market.settleLapsedReview(taskId);
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Accepted), "timed out, then settled");
            _solvent();
        }
    }

    /// @dev After the evaluator's timeout the requester's own request reads the one count.
    function test_SharedCount_AfterATimeout() public {
        bytes4[3] memory modes = _modes();
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _delivered(modes[i]);
            _revise(taskId);
            _submit(taskId, WORK2);
            vm.warp(vm.getBlockTimestamp() + EVAL_WINDOW + 1);
            market.evaluatorTimeout(taskId);

            _relay(requester, 0, _reviseData(taskId));
            assertEq(market.getTaskClock(taskId).revisionsUsed, 2, "one count across both paths");
            _submit(taskId, WORK3);
            _expectRevert(requester, _reviseData(taskId), ITMPCore.RevisionsExhausted.selector);
            _relay(requester, 0, abi.encodeCall(market.acceptSubmission, (taskId, worker, WORK3, 0)));
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Accepted));
            _solvent();
        }
    }

    // -------------------------------------------------------------------------
    // Project tasks: acting parties and the project's end
    // -------------------------------------------------------------------------

    uint256 internal constant BUDGET = 10e6;
    uint256 internal constant P_REWARD = 4e6;
    uint32 internal constant GRACE = 12 hours;
    uint32 internal constant P_EVAL_WINDOW = 3 days;

    function _projectTask(uint64 endsAt) internal returns (uint256 pid, bytes32 taskId) {
        pid = abi.decode(
            _relay(requester, BUDGET, abi.encodeCall(projects.createProject, (address(usdc), BUDGET, endsAt, GRACE))),
            (uint256)
        );
        ITMPCore.TaskEvaluatorConfig memory ev;
        ev.evaluator = evaluator;
        ev.evaluationWindow = P_EVAL_WINDOW;
        ev.appealWindow = APPEAL_WINDOW;
        ITMPCore.TaskTerms memory t;
        t.version = 2;
        taskId = abi.decode(
            _relay(
                requester,
                0,
                abi.encodeCall(
                    projects.createProjectTask,
                    (
                        pid,
                        taskConfig(P_REWARD, 7 days, TMP_CLAIM),
                        ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                        ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                        ev,
                        t,
                        address(0)
                    )
                )
            ),
            (bytes32)
        );
        _relay(worker, 0, abi.encodeCall(market.claimTask, (taskId, 0)));
    }

    function test_Request_RefusedForAnEvaluatorThatBecameAnActingParty() public {
        (uint256 pid, bytes32 taskId) = _projectTask(uint64(block.timestamp + 20 days));
        _submit(taskId, WORK);
        _relay(requester, 0, abi.encodeCall(projects.proposeProjectOwner, (pid, evaluator)));
        _relay(evaluator, 0, abi.encodeCall(projects.acceptProjectOwner, (pid)));
        _expectRevert(evaluator, _reviseData(taskId), ITMPCore.EvaluatorCannotBeRequester.selector);
    }

    function test_Request_RefusedWhenTheProjectEndCannotHoldTheNewDeadline() public {
        uint64 endsAt = uint64(block.timestamp + 8 days);
        uint256 latest = uint256(endsAt) + GRACE;
        (, bytes32 taskId) = _projectTask(endsAt);
        // Delivered with exactly the whole evaluation window left: a revision fits before the latest
        // expiry, but the evaluation window after it does not.
        vm.warp(latest - P_EVAL_WINDOW);
        _submit(taskId, WORK);
        _expectRevert(evaluator, _reviseData(taskId), ITMPCore.ReviewWindowShortened.selector);
        // One second later the resubmission itself could not be delivered before the latest expiry.
        vm.warp(vm.getBlockTimestamp() + 1);
        _expectRevert(evaluator, _reviseData(taskId), ITMPCore.RevisionsExhausted.selector);
        assertEq(market.getTaskClock(taskId).revisionsUsed, 0, "nothing recorded");
    }

    function test_Request_OnAProjectTaskWithRoomForTheWholeWindow() public {
        uint64 endsAt = uint64(block.timestamp + 8 days);
        uint256 latest = uint256(endsAt) + GRACE;
        (, bytes32 taskId) = _projectTask(endsAt);
        vm.warp(latest - REVIEW_WINDOW - P_EVAL_WINDOW);
        _submit(taskId, WORK);
        _revise(taskId);
        assertEq(market.getTask(taskId).expiryTime, latest, "expiry raised to the latest");
    }
}
