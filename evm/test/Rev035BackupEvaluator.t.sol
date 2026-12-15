// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { ITMPCore } from "../src/interfaces/ITMPCore.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { ITMPTerms } from "../src/interfaces/ITMPTerms.sol";
import { ITMPEvaluator } from "../src/interfaces/ITMPEvaluator.sol";
import { ITMPProject } from "../src/interfaces/ITMPProject.sol";
import { ITMPBackupEvaluator } from "../src/interfaces/ITMPBackupEvaluator.sol";
import { ITMPHooksV2 } from "../src/interfaces/ITMPHooksV2.sol";
import { BaseTMPHookV2 } from "../src/hooks/base/BaseTMPHookV2.sol";
import { LibDiamond } from "../src/libraries/LibDiamond.sol";
import { LibGuards } from "../src/libraries/LibGuards.sol";
import {
    TMP_BOUNTY,
    TMP_BENCHMARK,
    TMP_CLAIM,
    TMP_PITCH,
    TMP_AUCTION,
    TMP_AUCTION_DUTCH,
    TMP_AUCTION_ENGLISH
} from "../src/interfaces/ITMPModes.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { MockPGTRForwarder } from "./mocks/MockPGTRForwarder.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";
import { taskConfig } from "./helpers/TaskConfigHelper.sol";

/// @dev A contract wallet: the backup may be any address.
contract BackupWallet { }

/// @dev A V2 hook gating only assignEvaluator: counts its calls and can veto them.
contract AssignEvaluatorGateHook is BaseTMPHookV2 {
    bool public veto;
    uint256 public calls;
    address public lastEvaluator;

    constructor(address diamond_) BaseTMPHookV2(diamond_) { }

    function setVeto(bool v) external {
        veto = v;
    }

    function hookCapabilities() external pure override returns (uint32) {
        return uint32(1) << 1;
    }

    function beforeAssignEvaluator(bytes32, TaskContextV2 calldata, address who, bytes calldata)
        external
        override
        onlyDiamond
        returns (bytes4)
    {
        if (veto) revert("evaluator frozen");
        calls++;
        lastEvaluator = who;
        return this.beforeAssignEvaluator.selector;
    }
}

/// @dev rev035: a task's requester names one backup evaluator, with its own fee, while the terms are
///      open. When the evaluator times out, the backup takes the seat once with a whole fresh
///      evaluation window, and the timed-out evaluator's forfeited stake joins the award budget the
///      backup's verdict divides: paid to the workers it awards, otherwise back to the requester,
///      never to the fee recipient. Off until the owner turns it on.
contract Rev035BackupEvaluatorTest is DiamondTestHelper {
    ITMPDiamond internal market;
    ITMPBackupEvaluator internal backups;
    ITMPProject internal projects;
    MockUSDC internal usdc;
    MockPGTRForwarder internal forwarder;

    address internal owner = address(0xA0);
    address internal feeRecipient = address(0xFEE);
    address internal requester = address(0xB0);
    address internal worker = address(0xC0);
    address internal worker2 = address(0xC1);
    address internal stranger = address(0xD0);
    address internal evaluator = address(0xE0);
    address internal resolver = address(0xE1);
    address internal backup = address(0xE2);
    address internal evaluator2 = address(0xE3);

    uint256 internal constant REWARD = 100e6;
    uint256 internal constant PRICE = 60e6;
    uint256 internal constant CLAIM_STAKE = 10e6;
    uint256 internal constant EVAL_STAKE = 5e6;
    uint256 internal constant DURATION = 7 days;
    uint16 internal constant EVAL_FEE = 1000;
    uint16 internal constant BACKUP_FEE = 2500;
    uint16 internal constant PLATFORM_FEE = 500;
    uint32 internal constant EVAL_WINDOW = 5 days;
    uint32 internal constant APPEAL_WINDOW = 1 days;
    bytes32 internal constant WORK = keccak256("work");
    bytes32 internal constant WORK2 = keccak256("work2");

    function setUp() public {
        vm.startPrank(owner);
        usdc = new MockUSDC();
        market = deployDiamond(owner, address(usdc), feeRecipient, PLATFORM_FEE);
        forwarder = new MockPGTRForwarder(address(usdc));
        market.addForwarder(address(forwarder));
        vm.stopPrank();
        backups = ITMPBackupEvaluator(address(market));
        projects = ITMPProject(address(market));
        initMockPool(address(market), owner);
        usdc.mint(address(forwarder), 1_000_000e6);
        _enable(true);
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    function _enable(bool on) internal {
        vm.prank(owner);
        backups.setBackupEvaluatorEnabled(on);
    }

    function _relay(address sender, uint256 payment, bytes memory data) internal returns (bytes memory) {
        return forwarder.relay(address(market), sender, payment, data);
    }

    function _expectRevert(address sender, bytes memory data, bytes4 err) internal {
        vm.expectRevert(err);
        forwarder.relay(address(market), sender, 0, data);
    }

    function _evalCfg(address disputeResolver) internal view returns (ITMPCore.TaskEvaluatorConfig memory) {
        return ITMPCore.TaskEvaluatorConfig({
            evaluator: evaluator,
            evaluatorStake: EVAL_STAKE,
            evaluatorFeeBps: EVAL_FEE,
            evaluationWindow: EVAL_WINDOW,
            appealWindow: APPEAL_WINDOW,
            disputeResolver: disputeResolver
        });
    }

    function _create(bytes4 mode) internal returns (bytes32) {
        ITMPCore.TaskConfig memory cfg = mode == TMP_PITCH
            ? taskConfig(REWARD, DURATION, mode, 1 days, 0, bytes4(0))
            : mode == TMP_AUCTION
                ? taskConfig(REWARD, DURATION, mode, 0, 1 days, TMP_AUCTION_DUTCH)
                : taskConfig(REWARD, DURATION, mode);
        ITMPCore.TaskTerms memory terms;
        terms.version = 1;
        bytes memory data = abi.encodeCall(
            ITMPTerms.createTask,
            (
                cfg,
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                _evalCfg(resolver),
                terms
            )
        );
        return abi.decode(_relay(requester, REWARD + EVAL_STAKE, data), (bytes32));
    }

    function _setData(bytes32 taskId, address who, uint16 feeBps) internal pure returns (bytes memory) {
        return abi.encodeCall(ITMPBackupEvaluator.setBackupEvaluator, (taskId, who, feeBps));
    }

    function _setBackup(bytes32 taskId) internal {
        _relay(requester, 0, _setData(taskId, backup, BACKUP_FEE));
    }

    function _withBackup(bytes4 mode) internal returns (bytes32 taskId) {
        taskId = _create(mode);
        _setBackup(taskId);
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

    /// @dev A single-payee task with a backup, delivered: in Review until now + EVAL_WINDOW.
    function _delivered(bytes4 mode) internal returns (bytes32 taskId) {
        taskId = _withBackup(mode);
        _take(taskId, mode);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Review), "in review");
    }

    /// @dev A contest with a backup and two live entries.
    function _entered(bytes4 mode) internal returns (bytes32 taskId) {
        taskId = _withBackup(mode);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        _relay(worker2, 0, abi.encodeCall(market.submitWork, (taskId, WORK2)));
    }

    /// @dev Warps past the evaluator's deadline and times it out. A contest's deadline is
    ///      expiry + EVAL_WINDOW; a delivered task's is the delivery + EVAL_WINDOW.
    function _timeOutPrimary(bytes32 taskId, bool contest, uint256 deliveredAt) internal returns (uint256 at) {
        at = (contest ? market.getTask(taskId).expiryTime : deliveredAt) + EVAL_WINDOW + 1;
        vm.warp(at);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _solvent();
    }

    function _status(bytes32 taskId) internal view returns (uint8) {
        return uint8(market.getTask(taskId).status);
    }

    function _budget(bytes4 mode) internal pure returns (uint256) {
        return mode == TMP_AUCTION ? PRICE : REWARD;
    }

    function _award(address who, uint256 amount, uint8 rank) internal pure returns (ITMPCore.Award memory) {
        return ITMPCore.Award({ worker: who, amount: amount, rank: rank });
    }

    function _one(address who, uint256 amount) internal pure returns (ITMPCore.Award[] memory awards) {
        awards = new ITMPCore.Award[](1);
        awards[0] = _award(who, amount, 1);
    }

    function _evaluate(address by, bytes32 taskId, ITMPCore.VerdictType verdict, ITMPCore.Award[] memory awards)
        internal
    {
        _relay(by, 0, abi.encodeCall(market.evaluate, (taskId, verdict, uint16(900), uint16(1000), WORK, awards)));
        _solvent();
    }

    function _evaluateData(bytes32 taskId, ITMPCore.Award[] memory awards) internal pure returns (bytes memory) {
        return abi.encodeCall(
            ITMPDiamond.evaluate, (taskId, ITMPCore.VerdictType.PARTIAL, uint16(900), uint16(1000), WORK, awards)
        );
    }

    function _finalize(bytes32 taskId) internal {
        vm.warp(block.timestamp + APPEAL_WINDOW);
        vm.prank(stranger);
        market.finalizeVerdict(taskId);
        _solvent();
    }

    function _solvent() internal view {
        assertEq(usdc.balanceOf(address(market)), market.totalLiabilities(), "escrow equals liabilities");
    }

    function _net(uint256 amount) internal pure returns (uint256) {
        return amount - (amount * PLATFORM_FEE) / 10000;
    }

    function _assertPromoted(bytes32 taskId, uint256 baseReward) internal view {
        ITMPCore.TaskEvaluatorConfig memory c = market.getTaskEvaluatorConfig(taskId);
        assertEq(c.evaluator, backup, "backup holds the seat");
        assertEq(c.evaluatorFeeBps, BACKUP_FEE, "backup's fee replaces the primary's");
        assertEq(c.evaluatorStake, 0, "stake forfeited");
        assertEq(market.getTask(taskId).reward, baseReward + EVAL_STAKE, "forfeit joins the reward");
        (address b, uint16 fee, uint256 forfeit) = backups.getBackupEvaluator(taskId);
        assertEq(b, address(0), "backup slot cleared");
        assertEq(fee, 0, "backup fee cleared");
        assertEq(forfeit, EVAL_STAKE, "forfeit recorded");
        assertEq(usdc.balanceOf(feeRecipient), 0, "nothing to the fee recipient");
    }

    // -------------------------------------------------------------------------
    // The owner's switch
    // -------------------------------------------------------------------------

    function test_Switch_OwnerOnlyAndEmits() public {
        assertTrue(backups.backupEvaluatorEnabled());
        vm.expectRevert(abi.encodeWithSelector(LibDiamond.NotContractOwner.selector, stranger, owner));
        vm.prank(stranger);
        backups.setBackupEvaluatorEnabled(false);
        vm.expectEmit(false, false, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorEnabledSet(false);
        _enable(false);
        assertFalse(backups.backupEvaluatorEnabled());
    }

    function test_Switch_OffOnAFreshDiamond() public {
        vm.startPrank(owner);
        ITMPDiamond fresh = deployDiamond(owner, address(usdc), feeRecipient, PLATFORM_FEE);
        vm.stopPrank();
        assertFalse(ITMPBackupEvaluator(address(fresh)).backupEvaluatorEnabled());
    }

    function test_Switch_OffRefusesTheSetter() public {
        bytes32 taskId = _create(TMP_BOUNTY);
        _enable(false);
        _expectRevert(
            requester, _setData(taskId, backup, BACKUP_FEE), ITMPBackupEvaluator.BackupEvaluatorDisabled.selector
        );
    }

    function test_Switch_OffStillLetsTheRequesterClearAStoredBackup() public {
        bytes32 taskId = _withBackup(TMP_CLAIM);
        _enable(false);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorSet(taskId, address(0), 0);
        _relay(requester, 0, _setData(taskId, address(0), 0));
        (address b, uint16 fee,) = backups.getBackupEvaluator(taskId);
        assertEq(b, address(0), "cleared with the switch off");
        assertEq(fee, 0);
        _expectRevert(
            requester,
            _setData(taskId, address(0), BACKUP_FEE),
            ITMPBackupEvaluator.BackupEvaluatorFeeWithoutBackup.selector
        );
        _expectRevert(stranger, _setData(taskId, address(0), 0), ITMPCore.NotRequester.selector);

        _enable(true);
        _take(taskId, TMP_CLAIM);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        vm.recordLogs();
        _timeOutPrimary(taskId, false, block.timestamp);
        _assertNoPromotion();
        assertEq(usdc.balanceOf(feeRecipient), EVAL_STAKE, "no backup once cleared: today's path");
    }

    function test_Switch_OffIgnoresAStoredBackupAtTheTimeout() public {
        bytes32 taskId = _entered(TMP_BOUNTY);
        _enable(false);
        vm.recordLogs();
        _timeOutPrimary(taskId, true, 0);
        _assertNoPromotion();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0), "evaluator cleared as today");
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.PendingApproval));
        assertEq(usdc.balanceOf(feeRecipient), EVAL_STAKE, "forfeit to the fee recipient as today");
        assertEq(market.getTask(taskId).reward, REWARD, "reward unchanged");
        (address b,,) = backups.getBackupEvaluator(taskId);
        assertEq(b, backup, "stored backup kept");
    }

    function _assertNoPromotion() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(
                logs[i].topics[0] != ITMPBackupEvaluator.BackupEvaluatorPromoted.selector, "no BackupEvaluatorPromoted"
            );
        }
    }

    // -------------------------------------------------------------------------
    // setBackupEvaluator
    // -------------------------------------------------------------------------

    function test_Set_StoresAndEmitsThenClears() public {
        bytes32 taskId = _create(TMP_CLAIM);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorSet(taskId, backup, BACKUP_FEE);
        _setBackup(taskId);
        (address b, uint16 fee, uint256 forfeit) = backups.getBackupEvaluator(taskId);
        assertEq(b, backup);
        assertEq(fee, BACKUP_FEE);
        assertEq(forfeit, 0);

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorSet(taskId, address(0), 0);
        _relay(requester, 0, _setData(taskId, address(0), 0));
        (b, fee,) = backups.getBackupEvaluator(taskId);
        assertEq(b, address(0));
        assertEq(fee, 0);
    }

    function test_Set_AcceptsAContractAndTheWholeFeeRange() public {
        bytes32 taskId = _create(TMP_CLAIM);
        address wallet = address(new BackupWallet());
        _relay(requester, 0, _setData(taskId, wallet, 10000));
        (address b, uint16 fee,) = backups.getBackupEvaluator(taskId);
        assertEq(b, wallet);
        assertEq(fee, 10000);
        _relay(requester, 0, _setData(taskId, backup, 0));
        (b, fee,) = backups.getBackupEvaluator(taskId);
        assertEq(b, backup);
        assertEq(fee, 0);
    }

    function test_Set_RefusesEveryoneButTheRequester() public {
        bytes32 taskId = _create(TMP_CLAIM);
        _expectRevert(stranger, _setData(taskId, backup, BACKUP_FEE), ITMPCore.NotRequester.selector);
        _expectRevert(evaluator, _setData(taskId, backup, BACKUP_FEE), ITMPCore.NotRequester.selector);
        _expectRevert(backup, _setData(taskId, backup, BACKUP_FEE), ITMPCore.NotRequester.selector);
        _expectRevert(requester, _setData(keccak256("none"), backup, BACKUP_FEE), ITMPCore.NotRequester.selector);
    }

    function test_Set_RefusesADirectCall() public {
        bytes32 taskId = _create(TMP_CLAIM);
        vm.expectRevert(ITMPCore.NotTrustedForwarder.selector);
        vm.prank(requester);
        backups.setBackupEvaluator(taskId, backup, BACKUP_FEE);
    }

    function test_Set_RefusesConflictedBackupsAndBadInputs() public {
        bytes32 taskId = _create(TMP_CLAIM);
        _expectRevert(
            requester, _setData(taskId, evaluator, BACKUP_FEE), ITMPBackupEvaluator.BackupEvaluatorIsEvaluator.selector
        );
        _expectRevert(
            requester,
            _setData(taskId, requester, BACKUP_FEE),
            ITMPBackupEvaluator.BackupEvaluatorIsActingParty.selector
        );
        _expectRevert(
            requester,
            _setData(taskId, resolver, BACKUP_FEE),
            ITMPBackupEvaluator.BackupEvaluatorIsDisputeResolver.selector
        );
        _expectRevert(requester, _setData(taskId, backup, 10001), ITMPCore.FeeBpsTooHigh.selector);
        _expectRevert(
            requester,
            _setData(taskId, address(0), BACKUP_FEE),
            ITMPBackupEvaluator.BackupEvaluatorFeeWithoutBackup.selector
        );
    }

    function test_Set_RefusesATaskWithoutAnEvaluator() public {
        ITMPCore.TaskEvaluatorConfig memory none;
        ITMPCore.TaskTerms memory terms;
        terms.version = 1;
        bytes32 taskId = abi.decode(
            _relay(
                requester,
                REWARD,
                abi.encodeCall(
                    ITMPTerms.createTask,
                    (
                        taskConfig(REWARD, DURATION, TMP_CLAIM),
                        ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                        ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                        none,
                        terms
                    )
                )
            ),
            (bytes32)
        );
        _expectRevert(
            requester, _setData(taskId, backup, BACKUP_FEE), ITMPBackupEvaluator.BackupEvaluatorNeedsEvaluator.selector
        );
    }

    function test_Set_FreezesWithTheTerms() public {
        bytes32 bounty = _create(TMP_BOUNTY);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (bounty, WORK)));
        _expectRevert(requester, _setData(bounty, backup, BACKUP_FEE), ITMPCore.TermsFrozen.selector);

        bytes4[3] memory modes = [TMP_CLAIM, TMP_PITCH, TMP_AUCTION];
        for (uint256 i; i < modes.length; ++i) {
            bytes32 taskId = _create(modes[i]);
            _take(taskId, modes[i]);
            _expectRevert(requester, _setData(taskId, backup, BACKUP_FEE), ITMPCore.TermsFrozen.selector);
        }
    }

    function test_Set_RefusedWhilePaused() public {
        bytes32 taskId = _create(TMP_CLAIM);
        vm.prank(owner);
        market.pause();
        _expectRevert(requester, _setData(taskId, backup, BACKUP_FEE), LibGuards.EnforcedPause.selector);
    }

    function test_Set_RefusedOnceAnAuctionHasBids() public {
        bytes32 taskId = abi.decode(
            _relay(
                requester,
                REWARD + EVAL_STAKE,
                abi.encodeCall(
                    ITMPTerms.createTask,
                    (
                        taskConfig(REWARD, DURATION, TMP_AUCTION, 0, 1 days, TMP_AUCTION_ENGLISH),
                        ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                        ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                        _evalCfg(resolver),
                        _v1Terms()
                    )
                )
            ),
            (bytes32)
        );
        _setBackup(taskId);
        _relay(worker, 0, abi.encodeCall(market.submitBid, (taskId, PRICE)));
        _expectRevert(requester, _setData(taskId, backup, BACKUP_FEE + 1), ITMPCore.BidsExist.selector);
        _expectRevert(requester, _setData(taskId, address(0), 0), ITMPCore.BidsExist.selector);
        (, uint16 fee,) = backups.getBackupEvaluator(taskId);
        assertEq(fee, BACKUP_FEE, "the terms bidders priced stand");
    }

    function _v1Terms() internal pure returns (ITMPCore.TaskTerms memory terms) {
        terms.version = 1;
    }

    function test_AssignEvaluator_RefusesTheStoredBackup() public {
        ITMPCore.TaskEvaluatorConfig memory none;
        ITMPCore.TaskTerms memory terms;
        terms.version = 1;
        bytes32 taskId = abi.decode(
            _relay(
                requester,
                REWARD,
                abi.encodeCall(
                    ITMPTerms.createTask,
                    (
                        taskConfig(REWARD, DURATION, TMP_CLAIM),
                        ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                        ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                        none,
                        terms
                    )
                )
            ),
            (bytes32)
        );
        // The setter needs an evaluator, so a stored backup on a task without one is written directly:
        // assignEvaluator's reverse check holds whatever the path to that state.
        bytes32 base = keccak256("taskmarket.appstorage.v1");
        bytes32 slot = keccak256(abi.encode(taskId, uint256(base) + 73));
        vm.store(address(market), slot, bytes32(uint256(uint160(backup))));
        (address b,,) = backups.getBackupEvaluator(taskId);
        assertEq(b, backup, "slot written");
        bytes memory data = abi.encodeCall(
            market.assignEvaluator, (taskId, backup, 0, EVAL_FEE, EVAL_WINDOW, APPEAL_WINDOW, resolver)
        );
        _expectRevert(requester, data, ITMPBackupEvaluator.BackupEvaluatorIsEvaluator.selector);
        _relay(
            requester,
            0,
            abi.encodeCall(
                market.assignEvaluator, (taskId, evaluator, 0, EVAL_FEE, EVAL_WINDOW, APPEAL_WINDOW, resolver)
            )
        );
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, evaluator);
    }

    function test_SettleEvaluatorTimeout_OnlyTheDiamond() public {
        bytes32 taskId = _entered(TMP_BOUNTY);
        vm.expectRevert(ITMPProject.NotDiamond.selector);
        vm.prank(stranger);
        backups.settleEvaluatorTimeout(taskId);
        vm.expectRevert(ITMPProject.NotDiamond.selector);
        _relay(requester, 0, abi.encodeCall(ITMPBackupEvaluator.settleEvaluatorTimeout, (taskId)));
    }

    // -------------------------------------------------------------------------
    // Promotion on a Bounty or Benchmark
    // -------------------------------------------------------------------------

    function test_Contest_PromotesWithAFreshWindowAndPaysTheForfeitToTheWorkers() public {
        bytes4[2] memory modes = [TMP_BOUNTY, TMP_BENCHMARK];
        for (uint256 m; m < modes.length; ++m) {
            uint256 before = usdc.balanceOf(feeRecipient);
            bytes32 taskId = _entered(modes[m]);
            uint256 at = market.getTask(taskId).expiryTime + EVAL_WINDOW + 1;
            vm.warp(at);
            vm.expectEmit(true, true, false, true, address(market));
            emit ITMPEvaluator.EvaluatorTimedOut(taskId, evaluator, EVAL_STAKE);
            vm.expectEmit(true, true, true, true, address(market));
            emit ITMPBackupEvaluator.BackupEvaluatorPromoted(taskId, evaluator, backup, at + EVAL_WINDOW);
            vm.prank(stranger);
            market.evaluatorTimeout(taskId);
            _solvent();
            if (m == 0) _assertPromoted(taskId, REWARD);
            assertEq(usdc.balanceOf(feeRecipient), before, "no forfeit to the fee recipient");

            // The requester's decision path stays shut while the backup holds the seat.
            vm.expectRevert(ITMPCore.DecisionWindowNotLapsed.selector);
            market.requesterTimeout(taskId);
            // The primary can no longer rule.
            _expectRevert(evaluator, _evaluateData(taskId, _one(worker, 1)), ITMPCore.NotEvaluator.selector);

            // Budget: (reward - backup fee on the reward) + forfeit = 75 + 5. The verdict divides it.
            uint256 budget = REWARD - (REWARD * BACKUP_FEE) / 10000 + EVAL_STAKE;
            ITMPCore.Award[] memory over = new ITMPCore.Award[](2);
            over[0] = _award(worker, 50e6, 1);
            over[1] = _award(worker2, budget - 50e6 + 1, 2);
            _expectRevert(backup, _evaluateData(taskId, over), ITMPCore.AwardsExceedEscrow.selector);

            ITMPCore.Award[] memory awards = new ITMPCore.Award[](2);
            awards[0] = _award(worker, 50e6, 1);
            awards[1] = _award(worker2, budget - 50e6, 2);
            uint256 req = usdc.balanceOf(requester);
            uint256 w1 = usdc.balanceOf(worker);
            uint256 w2 = usdc.balanceOf(worker2);
            uint256 fees = usdc.balanceOf(feeRecipient);
            vm.warp(at + EVAL_WINDOW);
            _evaluate(backup, taskId, ITMPCore.VerdictType.PARTIAL, awards);
            _finalize(taskId);

            assertEq(usdc.balanceOf(worker) - w1, _net(50e6));
            assertEq(usdc.balanceOf(worker2) - w2, _net(budget - 50e6));
            assertEq(usdc.balanceOf(requester), req, "the whole budget went to the workers");
            assertEq(usdc.balanceOf(feeRecipient) - fees, budget - _net(50e6) - _net(budget - 50e6), "platform fee");
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Accepted));
            assertEq(usdc.balanceOf(address(market)), 0, "escrow empty");
            vm.warp(1);
        }
        assertEq(usdc.balanceOf(backup), 2 * (REWARD * BACKUP_FEE) / 10000, "backup fee on the reward only");
    }

    function test_Contest_UnawardedForfeitGoesBackToTheRequester() public {
        bytes32 taskId = _entered(TMP_BOUNTY);
        uint256 at = _timeOutPrimary(taskId, true, 0);
        uint256 oldBudget = REWARD - (REWARD * BACKUP_FEE) / 10000;
        uint256 req = usdc.balanceOf(requester);
        vm.warp(at + 1);
        _evaluate(backup, taskId, ITMPCore.VerdictType.PARTIAL, _one(worker, oldBudget));
        _finalize(taskId);
        assertEq(usdc.balanceOf(requester) - req, EVAL_STAKE, "the forfeit the verdict left back to the requester");
        assertEq(usdc.balanceOf(feeRecipient), oldBudget - _net(oldBudget), "only the platform fee");
        assertEq(usdc.balanceOf(backup), (REWARD * BACKUP_FEE) / 10000);
    }

    function test_Contest_BackupTimesOutThenTheRequesterIsRefundedTheForfeit() public {
        bytes32 taskId = _entered(TMP_BOUNTY);
        uint256 at = _timeOutPrimary(taskId, true, 0);

        // The backup's deadline is the promotion plus a whole window.
        vm.warp(at + EVAL_WINDOW);
        vm.expectRevert(ITMPCore.EvaluationWindowNotExpired.selector);
        market.evaluatorTimeout(taskId);

        vm.warp(at + EVAL_WINDOW + 1);
        _expectRevert(backup, _evaluateData(taskId, _one(worker, 1)), ITMPCore.EvaluationWindowClosed.selector);
        vm.recordLogs();
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _assertNoPromotion();
        _solvent();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0), "seat empty: once only");
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.PendingApproval));
        assertEq(usdc.balanceOf(feeRecipient), 0, "the backup posted no stake");

        vm.expectRevert(ITMPCore.NotInReviewState.selector);
        market.evaluatorTimeout(taskId);

        uint256 req = usdc.balanceOf(requester);
        vm.warp(block.timestamp + 7 days + 1);
        market.requesterTimeout(taskId);
        _solvent();
        assertEq(usdc.balanceOf(requester) - req, REWARD + EVAL_STAKE, "reward and forfeit back to the requester");
        assertEq(usdc.balanceOf(address(market)), 0);
    }

    function test_Contest_PassedOverWhenTheBackupEntered() public {
        bytes32 taskId = _withBackup(TMP_BOUNTY);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        _relay(backup, 0, abi.encodeCall(market.submitWork, (taskId, WORK2)));
        vm.warp(market.getTask(taskId).expiryTime + EVAL_WINDOW + 1);
        uint256 req = usdc.balanceOf(requester);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorPassedOver(taskId, backup, 2);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _solvent();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0), "falls back to the requester");
        assertEq(usdc.balanceOf(feeRecipient), 0, "never to the fee recipient");
        assertEq(usdc.balanceOf(requester) - req, EVAL_STAKE, "the forfeit back to the requester");
        (address b,,) = backups.getBackupEvaluator(taskId);
        assertEq(b, address(0), "backup cleared");
    }

    // -------------------------------------------------------------------------
    // Promotion on a Claim, Pitch or Auction
    // -------------------------------------------------------------------------

    function test_SinglePayee_PromotesInReviewAndPaysTheForfeitToTheWorker() public {
        bytes4[3] memory modes = [TMP_CLAIM, TMP_PITCH, TMP_AUCTION];
        for (uint256 m; m < modes.length; ++m) {
            bytes4 mode = modes[m];
            bytes32 taskId = _delivered(mode);
            uint256 at = block.timestamp + EVAL_WINDOW + 1;
            vm.warp(at);
            vm.expectEmit(true, true, true, true, address(market));
            emit ITMPBackupEvaluator.BackupEvaluatorPromoted(taskId, evaluator, backup, at + EVAL_WINDOW);
            vm.prank(stranger);
            market.evaluatorTimeout(taskId);
            _solvent();
            if (m == 0) _assertPromoted(taskId, REWARD);
            assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Review), "stays in review");
            assertGe(market.getTask(taskId).expiryTime, at + EVAL_WINDOW, "expiry holds the new deadline");
            if (mode == TMP_AUCTION) assertEq(market.getTask(taskId).stakeAmount, PRICE + EVAL_STAKE);

            // The backup's deadline: refused one second past it, so the window is whole.
            vm.warp(at + EVAL_WINDOW);
            vm.expectRevert(ITMPCore.EvaluationWindowNotExpired.selector);
            market.evaluatorTimeout(taskId);

            uint256 budget = _budget(mode) - (_budget(mode) * BACKUP_FEE) / 10000 + EVAL_STAKE;
            uint256 w = usdc.balanceOf(worker);
            uint256 req = usdc.balanceOf(requester);
            uint256 b = usdc.balanceOf(backup);
            _evaluate(backup, taskId, ITMPCore.VerdictType.APPROVE, _one(worker, budget));
            _finalize(taskId);
            uint256 stakeBack = mode == TMP_CLAIM ? CLAIM_STAKE : 0;
            assertEq(usdc.balanceOf(worker) - w, _net(budget) + stakeBack, "worker paid the forfeit");
            assertEq(usdc.balanceOf(backup) - b, (_budget(mode) * BACKUP_FEE) / 10000, "fee leaves out the forfeit");
            assertEq(
                usdc.balanceOf(requester) - req, mode == TMP_AUCTION ? REWARD - PRICE : 0, "only the unused cap back"
            );
            assertEq(usdc.balanceOf(address(market)), 0, "escrow empty");
            vm.warp(1);
        }
    }

    function test_SinglePayee_RejectReturnsTheForfeitToTheRequester() public {
        bytes32 taskId = _delivered(TMP_PITCH);
        _timeOutPrimary(taskId, false, block.timestamp);
        uint256 req = usdc.balanceOf(requester);
        uint256 fee = (REWARD * BACKUP_FEE) / 10000;
        _evaluate(backup, taskId, ITMPCore.VerdictType.REJECT, new ITMPCore.Award[](0));
        _finalize(taskId);
        assertEq(usdc.balanceOf(requester) - req, REWARD + EVAL_STAKE - fee, "reward less the fee, and the forfeit");
        assertEq(usdc.balanceOf(backup), fee);
        assertEq(usdc.balanceOf(feeRecipient), 0, "nothing to the fee recipient");
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Cancelled));
        assertEq(usdc.balanceOf(address(market)), 0);
    }

    function test_SinglePayee_OverturnedVerdictPaysTheResolverAwardsAndRefundsTheFee() public {
        bytes32 taskId = _delivered(TMP_PITCH);
        _timeOutPrimary(taskId, false, block.timestamp);
        uint256 budget = REWARD - (REWARD * BACKUP_FEE) / 10000 + EVAL_STAKE;
        _evaluate(backup, taskId, ITMPCore.VerdictType.PARTIAL, _one(worker, 10e6));
        _relay(worker, 0, abi.encodeCall(market.appeal, (taskId)));
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Disputed));
        uint256 req = usdc.balanceOf(requester);
        uint256 w = usdc.balanceOf(worker);
        vm.prank(resolver);
        market.resolveDispute(taskId, ITMPCore.VerdictType.APPROVE, _one(worker, budget));
        _solvent();
        assertEq(usdc.balanceOf(worker) - w, _net(budget), "resolver awards the whole budget, forfeit included");
        assertEq(usdc.balanceOf(requester) - req, (REWARD * BACKUP_FEE) / 10000, "overturned: fee back");
        assertEq(usdc.balanceOf(backup), 0);
        assertEq(usdc.balanceOf(address(market)), 0);
    }

    function test_SinglePayee_BackupTimesOutAndTheTaskGoesToTheRequester() public {
        bytes4[3] memory modes = [TMP_CLAIM, TMP_PITCH, TMP_AUCTION];
        for (uint256 m; m < modes.length; ++m) {
            bytes32 taskId = _delivered(modes[m]);
            uint256 at = _timeOutPrimary(taskId, false, block.timestamp);
            vm.warp(at + EVAL_WINDOW + 1);
            vm.recordLogs();
            vm.prank(stranger);
            market.evaluatorTimeout(taskId);
            _assertNoPromotion();
            _solvent();
            assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0), "once only");
            uint8 taken =
                uint8(modes[m] == TMP_PITCH ? ITMPCore.TaskStatus.WorkerSelected : ITMPCore.TaskStatus.Claimed);
            assertEq(_status(taskId), taken, "back to the requester's review");
            assertEq(market.getTaskClock(taskId).deliveredAt, block.timestamp);
            assertEq(market.getTask(taskId).reward, REWARD + EVAL_STAKE, "the forfeit stays with the task");
            assertEq(usdc.balanceOf(feeRecipient), 0);
            vm.expectRevert(ITMPCore.NotInReviewState.selector);
            market.evaluatorTimeout(taskId);
            vm.warp(1);
        }
    }

    function test_SinglePayee_PassedOverWhenTheBackupIsTheWorker() public {
        bytes32 taskId = _withBackup(TMP_CLAIM);
        _relay(backup, CLAIM_STAKE, abi.encodeCall(market.claimTask, (taskId, CLAIM_STAKE)));
        _relay(backup, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        uint256 deliveredAt = block.timestamp;
        uint256 req = usdc.balanceOf(requester);
        vm.warp(deliveredAt + EVAL_WINDOW + 1);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorPassedOver(taskId, backup, 2);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _solvent();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0));
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Claimed), "today's path");
        assertEq(usdc.balanceOf(feeRecipient), 0, "never to the fee recipient");
        assertEq(usdc.balanceOf(requester) - req, EVAL_STAKE, "the forfeit back to the requester");
    }

    function test_NoBackup_TimeoutUnchanged() public {
        bytes32 taskId = _create(TMP_CLAIM);
        _take(taskId, TMP_CLAIM);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        vm.recordLogs();
        _timeOutPrimary(taskId, false, block.timestamp);
        _assertNoPromotion();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0));
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Claimed));
        assertEq(usdc.balanceOf(feeRecipient), EVAL_STAKE);
        assertEq(market.getTask(taskId).reward, REWARD);
    }

    // -------------------------------------------------------------------------
    // Project tasks: the project's end and a new owner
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
        _relay(requester, 0, _setData(taskId, backup, BACKUP_FEE));
        _relay(worker, 0, abi.encodeCall(market.claimTask, (taskId, 0)));
    }

    function test_Project_PassedOverWhenTheProjectEndCannotHoldTheWindow() public {
        uint64 endsAt = uint64(block.timestamp + 8 days);
        uint256 latest = uint256(endsAt) + GRACE;
        (, bytes32 taskId) = _projectTask(endsAt);
        vm.warp(latest - P_EVAL_WINDOW);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        vm.warp(latest + 1);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorPassedOver(taskId, backup, 1);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _solvent();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0), "falls back to the requester");
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Claimed));
    }

    function test_Project_PromotedWhenTheProjectEndHoldsTheWindow() public {
        (, bytes32 taskId) = _projectTask(uint64(block.timestamp + 30 days));
        vm.warp(block.timestamp + 5 days);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        uint256 at = block.timestamp + P_EVAL_WINDOW + 1;
        vm.warp(at);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _solvent();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, backup);
        assertEq(market.getTask(taskId).expiryTime, at + P_EVAL_WINDOW, "expiry extended to the new deadline");
    }

    function test_Project_PassedOverWhenTheBackupBecameTheOwner() public {
        (uint256 pid, bytes32 taskId) = _projectTask(uint64(block.timestamp + 30 days));
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        _relay(requester, 0, abi.encodeCall(projects.proposeProjectOwner, (pid, backup)));
        _relay(backup, 0, abi.encodeCall(projects.acceptProjectOwner, (pid)));
        vm.warp(block.timestamp + P_EVAL_WINDOW + 1);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPBackupEvaluator.BackupEvaluatorPassedOver(taskId, backup, 2);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0));
    }

    function test_Project_SetterRefusesTheProjectOwner() public {
        address projectOwner = address(0xB1);
        (uint256 pid, bytes32 taskId) = _projectTaskUnclaimed(uint64(block.timestamp + 30 days));
        _relay(requester, 0, abi.encodeCall(projects.proposeProjectOwner, (pid, projectOwner)));
        _relay(projectOwner, 0, abi.encodeCall(projects.acceptProjectOwner, (pid)));
        _expectRevert(
            projectOwner,
            _setData(taskId, requester, BACKUP_FEE),
            ITMPBackupEvaluator.BackupEvaluatorIsActingParty.selector
        );
        _relay(projectOwner, 0, _setData(taskId, backup, BACKUP_FEE));
        _expectRevert(requester, _setData(taskId, backup, BACKUP_FEE), ITMPCore.NotRequester.selector);
    }

    function _projectTaskUnclaimed(uint64 endsAt) internal returns (uint256 pid, bytes32 taskId) {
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
    }

    // -------------------------------------------------------------------------
    // The promoted backup's seat ends: no stale forfeit for a later evaluator
    // -------------------------------------------------------------------------

    /// @dev A Claim or Pitch whose backup was promoted and then timed out too, rejected by the
    ///      requester so it reopens, optionally with a lower reward, and given a second evaluator.
    function _reopenedAfterTheBackupTimedOut(bytes4 mode, uint256 newReward) internal returns (bytes32 taskId) {
        taskId = _withBackup(mode);
        if (mode == TMP_CLAIM) {
            _take(taskId, mode);
        } else {
            _relay(worker, 0, abi.encodeCall(market.submitPitch, (taskId, keccak256(abi.encode(worker)))));
            _relay(worker2, 0, abi.encodeCall(market.submitPitch, (taskId, keccak256(abi.encode(worker2)))));
            _relay(requester, 0, abi.encodeCall(market.selectWorker, (taskId, worker)));
        }
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        uint256 at = _timeOutPrimary(taskId, false, block.timestamp);
        (,, uint256 forfeit) = backups.getBackupEvaluator(taskId);
        assertEq(forfeit, EVAL_STAKE, "promoted");

        vm.warp(at + EVAL_WINDOW + 1);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _solvent();
        (,, forfeit) = backups.getBackupEvaluator(taskId);
        assertEq(forfeit, 0, "the forfeit record ends with the backup's seat");

        _relay(requester, 0, abi.encodeCall(market.rejectDelivery, (taskId)));
        _solvent();
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Open), "reopened");
        // The reject fee comes out of the reward, the forfeit included; what is left stays escrowed.
        assertGt(market.getTask(taskId).reward, EVAL_STAKE, "the reopened reward still covers the forfeit");
        if (newReward != 0) {
            _relay(requester, 0, abi.encodeCall(market.updateTask, (taskId, newReward, 0, 0, 0)));
            _solvent();
        }
        _relay(
            requester,
            EVAL_STAKE,
            abi.encodeCall(
                market.assignEvaluator, (taskId, evaluator2, EVAL_STAKE, EVAL_FEE, EVAL_WINDOW, APPEAL_WINDOW, resolver)
            )
        );
        if (mode == TMP_CLAIM) {
            _relay(worker2, CLAIM_STAKE, abi.encodeCall(market.claimTask, (taskId, CLAIM_STAKE)));
        } else {
            _relay(requester, 0, abi.encodeCall(market.selectWorker, (taskId, worker2)));
        }
        _relay(worker2, 0, abi.encodeCall(market.submitWork, (taskId, WORK2)));
    }

    function _secondEvaluatorPaysOnTheWholeReward(bytes4 mode, uint256 newReward) internal {
        bytes32 taskId = _reopenedAfterTheBackupTimedOut(mode, newReward);
        uint256 reward = market.getTask(taskId).reward;
        if (newReward != 0) assertEq(reward, newReward);
        uint256 fee = (reward * EVAL_FEE) / 10000;
        uint256 w = usdc.balanceOf(worker2);
        uint256 e = usdc.balanceOf(evaluator2);
        _evaluate(evaluator2, taskId, ITMPCore.VerdictType.APPROVE, _one(worker2, reward - fee));
        _finalize(taskId);
        assertEq(usdc.balanceOf(evaluator2) - e, fee + EVAL_STAKE, "fee on the whole reward, and its stake back");
        uint256 stakeBack = mode == TMP_CLAIM ? CLAIM_STAKE : 0;
        assertEq(usdc.balanceOf(worker2) - w, _net(reward - fee) + stakeBack, "the whole budget is awardable");
        assertEq(usdc.balanceOf(address(market)), 0, "escrow empty");
    }

    function test_Reopen_Claim_SecondEvaluatorFeeOnTheWholeReward() public {
        _secondEvaluatorPaysOnTheWholeReward(TMP_CLAIM, 0);
    }

    function test_Reopen_Pitch_SecondEvaluatorFeeOnTheWholeReward() public {
        _secondEvaluatorPaysOnTheWholeReward(TMP_PITCH, 0);
    }

    function test_Reopen_Claim_RewardLoweredBelowTheForfeit() public {
        _secondEvaluatorPaysOnTheWholeReward(TMP_CLAIM, 1e6);
    }

    function test_Reopen_Pitch_RewardLoweredBelowTheForfeit() public {
        _secondEvaluatorPaysOnTheWholeReward(TMP_PITCH, 1e6);
    }

    function test_Reopen_SecondEvaluatorTimeoutGoesToTheFeeRecipient() public {
        bytes32 taskId = _reopenedAfterTheBackupTimedOut(TMP_CLAIM, 1e6);
        uint256 fees = usdc.balanceOf(feeRecipient);
        _timeOutPrimary(taskId, false, block.timestamp);
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0), "no backup left to promote");
        assertEq(usdc.balanceOf(feeRecipient) - fees, EVAL_STAKE, "today's forfeit path");
    }

    function test_PromotedBackup_RequestsARevision() public {
        bytes32 taskId = _delivered(TMP_CLAIM);
        _timeOutPrimary(taskId, false, block.timestamp);
        _expectRevert(evaluator, abi.encodeCall(market.requestRevision, (taskId)), ITMPCore.NotEvaluator.selector);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCore.RevisionRequested(taskId, worker, 1);
        _relay(backup, 0, abi.encodeCall(market.requestRevision, (taskId)));
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK2)));
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Review));

        uint256 budget = REWARD - (REWARD * BACKUP_FEE) / 10000 + EVAL_STAKE;
        uint256 w = usdc.balanceOf(worker);
        _evaluate(backup, taskId, ITMPCore.VerdictType.APPROVE, _one(worker, budget));
        _finalize(taskId);
        assertEq(usdc.balanceOf(worker) - w, _net(budget) + CLAIM_STAKE, "the forfeit paid after the revision");
        assertEq(usdc.balanceOf(backup), (REWARD * BACKUP_FEE) / 10000);
        assertEq(usdc.balanceOf(address(market)), 0);
    }

    function test_Project_BackupTimesOutAndTheTaskGoesToTheRequester() public {
        (, bytes32 taskId) = _projectTask(uint64(block.timestamp + 30 days));
        vm.warp(block.timestamp + 5 days);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        uint256 at = block.timestamp + P_EVAL_WINDOW + 1;
        vm.warp(at);
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, backup);

        vm.warp(at + P_EVAL_WINDOW);
        vm.expectRevert(ITMPCore.EvaluationWindowNotExpired.selector);
        market.evaluatorTimeout(taskId);
        vm.warp(at + P_EVAL_WINDOW + 1);
        vm.recordLogs();
        vm.prank(stranger);
        market.evaluatorTimeout(taskId);
        _assertNoPromotion();
        _solvent();
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, address(0), "once only");
        assertEq(_status(taskId), uint8(ITMPCore.TaskStatus.Claimed), "back to the requester's review");
        assertEq(market.getTask(taskId).reward, P_REWARD, "no stake to forfeit on a project task here");
        (,, uint256 forfeit) = backups.getBackupEvaluator(taskId);
        assertEq(forfeit, 0);
        assertEq(usdc.balanceOf(feeRecipient), 0);
    }

    // -------------------------------------------------------------------------
    // The assign-evaluator before-hook
    // -------------------------------------------------------------------------

    function _hooked(AssignEvaluatorGateHook hook) internal returns (bytes32) {
        address[] memory hooks = new address[](1);
        hooks[0] = address(hook);
        return abi.decode(
            _relay(
                requester,
                REWARD + EVAL_STAKE,
                abi.encodeCall(
                    ITMPTerms.createTask,
                    (
                        taskConfig(REWARD, DURATION, TMP_CLAIM),
                        ITMPCore.HookConfig({ contracts: hooks, data: hex"" }),
                        ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                        _evalCfg(resolver),
                        _v1Terms()
                    )
                )
            ),
            (bytes32)
        );
    }

    function test_Hook_SetRunsTheAssignEvaluatorHookWithTheBackup() public {
        AssignEvaluatorGateHook hook = new AssignEvaluatorGateHook(address(market));
        bytes32 taskId = _hooked(hook);
        _setBackup(taskId);
        assertEq(hook.calls(), 1, "the setter ran the hook once");
        assertEq(hook.lastEvaluator(), backup, "with the backup as the evaluator");
        (address b,,) = backups.getBackupEvaluator(taskId);
        assertEq(b, backup, "set when no hook objects");
    }

    function test_Hook_VetoRefusesTheBackup() public {
        AssignEvaluatorGateHook hook = new AssignEvaluatorGateHook(address(market));
        bytes32 taskId = _hooked(hook);
        hook.setVeto(true);
        vm.expectPartialRevert(ITMPHooksV2.HookRejected.selector);
        forwarder.relay(address(market), requester, 0, _setData(taskId, backup, BACKUP_FEE));
        (address b,,) = backups.getBackupEvaluator(taskId);
        assertEq(b, address(0), "nothing stored");
    }

    function test_Hook_ClearingAndPromotionRunNoHook() public {
        AssignEvaluatorGateHook hook = new AssignEvaluatorGateHook(address(market));
        bytes32 taskId = _hooked(hook);
        _setBackup(taskId);
        hook.setVeto(true);
        _relay(requester, 0, _setData(taskId, address(0), 0));
        (address b,,) = backups.getBackupEvaluator(taskId);
        assertEq(b, address(0), "cleared under a vetoing hook");

        hook.setVeto(false);
        _setBackup(taskId);
        hook.setVeto(true);
        _take(taskId, TMP_CLAIM);
        _relay(worker, 0, abi.encodeCall(market.submitWork, (taskId, WORK)));
        _timeOutPrimary(taskId, false, block.timestamp);
        assertEq(market.getTaskEvaluatorConfig(taskId).evaluator, backup, "a vetoing hook cannot block the promotion");
        assertEq(hook.calls(), 2, "only the two sets ran it");
    }
}
