// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Vm } from "forge-std/Vm.sol";
import { ITMPCore } from "../src/interfaces/ITMPCore.sol";
import { ITMPCampaign } from "../src/interfaces/ITMPCampaign.sol";
import { ITMPHookV2 } from "../src/interfaces/ITMPHookV2.sol";
import { ITMPHooksV2 } from "../src/interfaces/ITMPHooksV2.sol";
import { ITMPTerms } from "../src/interfaces/ITMPTerms.sol";
import { LibCampaign } from "../src/libraries/LibCampaign.sol";
import { LibGuards } from "../src/libraries/LibGuards.sol";
import { TMP_CAMPAIGN, TMP_BOUNTY } from "../src/interfaces/ITMPModes.sol";
import { MockTaskHookV2 } from "./mocks/MockTaskHookV2.sol";
import { MockReputationRegistry } from "./mocks/MockReputationRegistry.sol";
import { CampaignTestBase } from "./helpers/CampaignTestBase.sol";
import { taskConfig } from "./helpers/TaskConfigHelper.sol";
import { noEvaluatorConfig } from "./helpers/EvaluatorConfigHelper.sol";

/// @dev rev032 campaign mode: creation, entry, batch settlement and rejection, the settler, pause,
///      close with its hold-back, expiry, top-ups, reputation, and the existing paths refusing it.
contract CampaignTest is CampaignTestBase {
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA201);
    address internal dave = address(0xDA7E);

    function _bounty() internal returns (bytes32) {
        bytes memory create = abi.encodeCall(
            ITMPTerms.createTask,
            (
                taskConfig(1e6, DURATION, TMP_BOUNTY),
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                noEvaluatorConfig(),
                _terms()
            )
        );
        return abi.decode(_relay(requester, 1e6, create), (bytes32));
    }

    // -------------------------------------------------------------------------
    // Creation
    // -------------------------------------------------------------------------

    function test_Create_SnapshotsPriceAndGrossAndBooksTheBudget() public {
        uint256 liabilitiesBefore = market.totalLiabilities();
        bytes32 id = _create(10, _open());

        ITMPCampaign.Campaign memory c = camp.getCampaign(id);
        assertEq(c.unitPrice, PRICE);
        assertEq(c.unitGross, GROSS, "0.10 net costs 0.1075 at 750 bps");
        assertEq(c.settler, settler);
        assertEq(uint8(c.campaignType), uint8(ITMPCampaign.CampaignType.Open));
        ITMPCore.Task memory t = market.getTask(id);
        assertEq(t.mode, TMP_CAMPAIGN);
        assertEq(t.reward, 10 * GROSS);
        assertEq(uint8(t.status), uint8(ITMPCore.TaskStatus.Open));
        assertEq(camp.campaignUnitsLeft(id), 10);
        assertEq(market.totalLiabilities() - liabilitiesBefore, 10 * GROSS);
        _assertSolvent(id);
    }

    function test_Create_FeeIsRoundedUpAndFixedAtCreation() public {
        bytes32 id = _create(3, _params(ITMPCampaign.CampaignType.Open, settler, 100_001));
        // 100_001 * 750 / 10000 = 7500.075, rounded up to 7501.
        assertEq(camp.getCampaign(id).unitGross, 107_502);

        vm.prank(owner);
        market.setDefaultFeeBps(1000);
        _enter(id, alice);
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), 100_001, "the agent receives the advertised price");
        assertEq(usdc.balanceOf(feeRecipient), 7501, "the fee snapshotted at creation");
    }

    function test_Create_Reverts() public {
        uint256 reward = 2 * GROSS;
        // One base unit below the effective minimum, the default 0.10 while unset.
        ITMPCampaign.CampaignParams memory p =
            _params(ITMPCampaign.CampaignType.Open, settler, camp.campaignMinUnitPrice() - 1);
        vm.expectRevert(ITMPCampaign.UnitPriceTooLow.selector);
        _relay(requester, 2 * 107_499, _createData(2 * 107_499, p, new address[](0)));

        vm.expectRevert(ITMPCampaign.BudgetNotWholeUnits.selector);
        _relay(requester, reward + 1, _createData(reward + 1, _open(), new address[](0)));

        p = _open();
        p.minCompletedTasks = 1;
        vm.expectRevert(ITMPCampaign.InvalidCampaignParams.selector);
        _relay(requester, reward, _createData(reward, p, new address[](0)));

        vm.expectRevert(ITMPCampaign.InvalidCampaignParams.selector);
        _relay(requester, reward, _createData(reward, _proven(0, 0), new address[](0)));

        vm.expectRevert(ITMPCampaign.InvalidCampaignParams.selector);
        _relay(requester, reward, _createData(reward, _proven(0, 1001), new address[](0)));

        p = _open();
        p.settler = requester;
        vm.expectRevert(ITMPCampaign.InvalidSettler.selector);
        _relay(requester, reward, _createData(reward, p, new address[](0)));

        vm.expectRevert(ITMPCore.ForwardedPaymentMismatch.selector);
        _relay(requester, reward - 1, _createData(reward, _open(), new address[](0)));

        vm.prank(requester);
        (bool ok, bytes memory ret) = address(market).call(_createData(reward, _open(), new address[](0)));
        assertFalse(ok, "a campaign is created through the forwarder");
        assertEq(bytes4(ret), ITMPCore.NotTrustedForwarder.selector);
    }

    function test_Create_RefusesAnyOtherModeAndExtraConfig() public {
        uint256 reward = 2 * GROSS;
        bytes memory data = abi.encodeCall(
            ITMPCampaign.createCampaign,
            (
                taskConfig(reward, DURATION, TMP_BOUNTY),
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                _terms(),
                _open()
            )
        );
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        _relay(requester, reward, data);

        data = abi.encodeCall(
            ITMPCampaign.createCampaign,
            (
                taskConfig(reward, DURATION, TMP_CAMPAIGN, 1 days, 0, bytes4(0)),
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                _terms(),
                _open()
            )
        );
        vm.expectRevert(ITMPCampaign.InvalidCampaignParams.selector);
        _relay(requester, reward, data);
    }

    function test_CreateTask_RefusesTheCampaignMode() public {
        bytes memory data = abi.encodeCall(
            ITMPTerms.createTask,
            (
                taskConfig(GROSS, DURATION, TMP_CAMPAIGN),
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                noEvaluatorConfig(),
                _terms()
            )
        );
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        _relay(requester, GROSS, data);
    }

    function test_Create_RefusesATransformingHook() public {
        MockTaskHookV2 h = new MockTaskHookV2(address(market), (uint32(1) << 13) | (uint32(1) << 26));
        address[] memory hooks = _list(address(h));
        vm.expectRevert(ITMPCampaign.CampaignHookNotAllowed.selector);
        _relay(requester, 2 * GROSS, _createData(2 * GROSS, _open(), hooks));

        MockTaskHookV2 fee = new MockTaskHookV2(address(market), (uint32(1) << 13) | (uint32(1) << 27));
        vm.expectRevert(ITMPCampaign.CampaignHookNotAllowed.selector);
        _relay(requester, 2 * GROSS, _createData(2 * GROSS, _open(), _list(address(fee))));
    }

    // -------------------------------------------------------------------------
    // Entering
    // -------------------------------------------------------------------------

    function test_Enter_RecordsTheSignedPayoutWithoutASubmission() public {
        bytes32 id = _create(5, _open());
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntered(id, alice, _payoutOf(alice), keccak256(abi.encode(alice)));
        _enter(id, alice);

        ITMPCampaign.CampaignEntry memory e = camp.getCampaignEntry(id, alice);
        assertEq(e.payout, _payoutOf(alice));
        assertEq(uint8(e.state), uint8(ITMPCampaign.EntryState.Entered));
        assertEq(camp.getCampaign(id).pending, 1);
        assertEq(market.taskActiveSubmissionCount(id), 0, "an entry is not a submission");
    }

    function test_Enter_Reverts() public {
        bytes32 id = _create(5, _open());
        vm.expectRevert(ITMPCore.InvalidWorker.selector);
        _enter(id, requester);
        vm.expectRevert(ITMPCore.InvalidWorker.selector);
        _enter(id, settler);
        vm.expectRevert(ITMPCampaign.InvalidPayout.selector);
        _enterTo(id, alice, address(0));
        vm.expectRevert(ITMPCampaign.InvalidPayout.selector);
        _enterTo(id, alice, address(market));
        vm.expectRevert(ITMPCore.EmptyDeliverable.selector);
        _relay(alice, 0, abi.encodeCall(ITMPCampaign.enterCampaign, (id, bytes32(0), alice)));
        vm.expectRevert(ITMPCore.NotTrustedForwarder.selector);
        vm.prank(alice);
        camp.enterCampaign(id, keccak256("x"), alice);

        _enter(id, alice);
        vm.expectRevert(ITMPCampaign.AlreadyEntered.selector);
        _enterTo(id, alice, address(0xBEEF));

        vm.expectRevert(ITMPCore.TaskDoesNotExist.selector);
        _enter(keccak256("nothing"), bob);
        bytes32 bounty = _bounty();
        vm.expectRevert(ITMPCampaign.NotACampaignTask.selector);
        _enter(bounty, bob);

        vm.warp(block.timestamp + DURATION + 1);
        vm.expectRevert(ITMPCore.TaskIsExpired.selector);
        _enter(id, bob);
    }

    function test_Enter_ProvenFailsFastForAnUnqualifiedWorker() public {
        bytes32 id = _create(5, _proven(2, 0));
        _setStats(alice, 1, 0, 0);
        vm.expectRevert(ITMPCampaign.NotQualified.selector);
        _enter(id, alice);
        _setStats(alice, 2, 0, 0);
        _enter(id, alice);
    }

    function test_Enter_DispatchesBeforeSubmitWork() public {
        MockTaskHookV2 h = new MockTaskHookV2(address(market), uint32(1) << 9);
        bytes32 id =
            abi.decode(_relay(requester, 3 * GROSS, _createData(3 * GROSS, _open(), _list(address(h)))), (bytes32));
        h.setVeto(9, true);
        vm.expectRevert();
        _enter(id, alice);
        h.setVeto(9, false);
        _enter(id, alice);
    }

    // -------------------------------------------------------------------------
    // Settling: the happy paths
    // -------------------------------------------------------------------------

    function test_Settle_OpenBySettlerPaysNetAndOneFeeTransfer() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);

        vm.recordLogs();
        _settle(settler, id, _list(alice, bob, carol));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 feeTransfers;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(usdc) && logs[i].topics[0] == keccak256("Transfer(address,address,uint256)")
                    && address(uint160(uint256(logs[i].topics[2]))) == feeRecipient
            ) ++feeTransfers;
        }
        assertEq(feeTransfers, 1, "one fee transfer per batch");

        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
        assertEq(usdc.balanceOf(_payoutOf(carol)), PRICE);
        assertEq(usdc.balanceOf(feeRecipient), 3 * (GROSS - PRICE));
        assertEq(market.getTask(id).reward, 2 * GROSS);
        ITMPCampaign.Campaign memory c = camp.getCampaign(id);
        assertEq(c.settledCount, 3);
        assertEq(c.pending, 0);
        assertEq(c.settlerPaid, 3);
        assertEq(uint8(camp.getCampaignEntry(id, bob).state), uint8(ITMPCampaign.EntryState.Paid));
        assertEq(market.getWorkerStats(alice).completedTasks, 0, "no completed task for a campaign payout");
        _assertSolvent(id);
    }

    function test_Settle_ByTheRequesterThroughTheForwarder() public {
        bytes32 id = _create(2, _proven(1, 0));
        _setStats(alice, 1, 0, 0);
        _enter(id, alice);
        _relay(requester, 0, abi.encodeCall(ITMPCampaign.settleCampaign, (id, _list(alice))));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
    }

    function test_Settle_ProvenChecksTheRecordAtSettle() public {
        // minAvgRating is on getAverageRating's scale: 800 is a mean rating of 80 out of 100.
        bytes32 id = _create(5, _proven(2, 800));
        _setStats(alice, 2, 2, 160); // mean 80 -> 800
        _setStats(bob, 2, 2, 160);
        _setStats(carol, 2, 2, 159); // 795
        _enter(id, alice);
        _enter(id, bob);
        _setStats(carol, 3, 2, 160);
        _enter(id, carol);
        _setStats(carol, 3, 2, 159); // falls below after entering
        _setStats(bob, 1, 2, 160); // loses a completed task

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, bob, ITMPCampaign.SkipReason.NotQualified);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, carol, ITMPCampaign.SkipReason.NotQualified);
        _settle(requester, id, _list(alice, bob, carol));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
        assertEq(usdc.balanceOf(_payoutOf(bob)), 0);
        assertEq(market.getAverageRating(alice), 800, "the same scale as the public view");
    }

    function test_Settle_ProvenUnratedWorkerFailsANonzeroRatingMinimum() public {
        bytes32 id = _create(3, _proven(0, 1));
        _setStats(alice, 5, 1, 1);
        _enter(id, alice);
        _setStats(alice, 5, 0, 0);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, alice, ITMPCampaign.SkipReason.NotQualified);
        _settle(requester, id, _list(alice));
    }

    // -------------------------------------------------------------------------
    // Settling: skips and reverts
    // -------------------------------------------------------------------------

    function test_Settle_SkipsWithAReasonAndReplaysAsANoOp() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);
        _reject(requester, id, _list(bob));
        _settle(settler, id, _list(alice));
        uint256 rewardAfter = market.getTask(id).reward;

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, alice, ITMPCampaign.SkipReason.AlreadyPaid);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, bob, ITMPCampaign.SkipReason.Rejected);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, carol, ITMPCampaign.SkipReason.NotEntered);
        _settle(settler, id, _list(alice, bob, carol));
        assertEq(market.getTask(id).reward, rewardAfter, "a replay moves nothing");
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE, "paid once");
        _assertSolvent(id);
    }

    function test_Settle_FailedTransferIsSkippedAndCostsNothing() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);
        vm.prank(owner);
        usdc.blacklist(_payoutOf(alice));

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, alice, ITMPCampaign.SkipReason.TransferFailed);
        _settle(settler, id, _list(alice, bob));
        assertEq(market.getTask(id).reward, 4 * GROSS, "only bob's unit was taken");
        assertEq(uint8(camp.getCampaignEntry(id, alice).state), uint8(ITMPCampaign.EntryState.Entered));
        assertEq(camp.getCampaign(id).pending, 1);
        assertEq(usdc.balanceOf(feeRecipient), GROSS - PRICE);
        _assertSolvent(id);

        vm.prank(owner);
        usdc.unBlacklist(_payoutOf(alice));
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
    }

    function test_Settle_SettlerAllowanceSkipsOnceSpent() public {
        ITMPCampaign.CampaignParams memory p = _open();
        p.settlerAllowance = 2;
        bytes32 id = _create(5, p);
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, carol, ITMPCampaign.SkipReason.AllowanceExhausted);
        _settle(settler, id, _list(alice, bob, carol));
        assertEq(camp.getCampaign(id).settlerPaid, 2);

        // The allowance binds the settler only.
        _settle(requester, id, _list(carol));
        assertEq(usdc.balanceOf(_payoutOf(carol)), PRICE);
        assertEq(camp.getCampaign(id).settlerPaid, 2);
    }

    function test_Settle_StructuralReverts() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);

        vm.expectRevert(ITMPCampaign.EmptyBatch.selector);
        _settle(settler, id, new address[](0));

        vm.expectRevert(ITMPCore.NotRequester.selector);
        _settle(dave, id, _list(alice));

        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.DuplicateInBatch.selector, alice));
        _settle(settler, id, _list(alice, bob, alice));

        vm.prank(owner);
        camp.setMaxCampaignBatch(2);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.BatchTooLarge.selector, 3, 2));
        _settle(settler, id, _list(alice, bob, carol));

        vm.expectRevert(ITMPCore.TaskDoesNotExist.selector);
        _settle(settler, keccak256("nothing"), _list(alice));
        bytes32 bounty = _bounty();
        vm.expectRevert(ITMPCampaign.NotACampaignTask.selector);
        _settle(requester, bounty, _list(alice));

        // A duplicate anywhere reverts, even in a tail the budget would never reach.
        bytes32 small = _create(1, _open());
        _enter(small, alice);
        vm.prank(owner);
        camp.setMaxCampaignBatch(250);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.DuplicateInBatch.selector, bob));
        _settle(settler, small, _list(alice, bob, bob));

        // Two batches in one transaction do not see each other's marks.
        _settle(settler, id, _list(alice));
        _settle(settler, id, _list(alice, bob));
        assertEq(camp.getCampaign(id).settledCount, 2);
    }

    function test_Settle_ABlockedFeeRecipientRevertsTheBatch() public {
        bytes32 id = _create(3, _open());
        _enter(id, alice);
        vm.prank(owner);
        usdc.blacklist(feeRecipient);
        vm.expectRevert("Blacklistable: account is blacklisted");
        _settle(settler, id, _list(alice));
        assertEq(uint8(camp.getCampaignEntry(id, alice).state), uint8(ITMPCampaign.EntryState.Entered));
    }

    function test_Settle_RelayedWithAPaymentReverts() public {
        bytes32 id = _create(3, _open());
        _enter(id, alice);
        vm.expectRevert(ITMPCore.ForwardedPaymentMismatch.selector);
        _relay(settler, 1, abi.encodeCall(ITMPCampaign.settleCampaign, (id, _list(alice))));
        _relay(settler, 0, abi.encodeCall(ITMPCampaign.settleCampaign, (id, _list(alice))));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE, "the settler may relay too");
    }

    function test_Settle_PausedRevertsButRejectAndEnterStillWork() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        vm.prank(requester);
        camp.setCampaignPaused(id, true);
        assertTrue(camp.getCampaign(id).paused);

        vm.expectRevert(ITMPCampaign.CampaignIsPaused.selector);
        _settle(settler, id, _list(alice));
        vm.expectRevert(ITMPCampaign.CampaignIsPaused.selector);
        _settle(requester, id, _list(alice));
        _enter(id, bob);
        _reject(settler, id, _list(bob));

        vm.expectRevert(ITMPCore.NotRequester.selector);
        vm.prank(settler);
        camp.setCampaignPaused(id, false);

        vm.prank(requester);
        camp.setCampaignPaused(id, false);
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
    }

    // -------------------------------------------------------------------------
    // Budget exhaustion
    // -------------------------------------------------------------------------

    function test_Exhaustion_SettlesThePrefixAndEndsAccepted() public {
        bytes32 id = _create(2, _open());
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);
        uint256 requesterBefore = usdc.balanceOf(requester);

        vm.recordLogs();
        _settle(settler, id, _list(alice, bob, carol));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == ITMPCampaign.CampaignEntrySkipped.selector) {
                assertTrue(address(uint160(uint256(logs[i].topics[2]))) != carol, "the tail is not touched");
            }
        }

        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
        assertEq(usdc.balanceOf(_payoutOf(bob)), PRICE);
        assertEq(usdc.balanceOf(_payoutOf(carol)), 0);
        assertEq(uint8(camp.getCampaignEntry(id, carol).state), uint8(ITMPCampaign.EntryState.Entered));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(market.getTask(id).reward, 0);
        assertEq(usdc.balanceOf(requester), requesterBefore, "whole units leave no dust");
        assertEq(camp.campaignUnitsLeft(id), 0);
        _assertSolvent(id);

        vm.expectRevert(ITMPCore.TaskNotOpen.selector);
        _settle(settler, id, _list(carol));
        vm.expectRevert(ITMPCore.TaskNotOpen.selector);
        _enter(id, dave);
    }

    /// @dev The budget is always a whole number of units (creation, top-ups and settlement each move
    ///      whole units), so the last unit leaves exactly zero: no dust is ever left to refund.
    function testFuzz_Exhaustion_LeavesNoDust(uint256 price, uint16 feeBps, uint8 units) public {
        vm.startPrank(owner);
        camp.setCampaignMinUnitPrice(LibCampaign.MIN_UNIT_PRICE_FLOOR);
        price = bound(price, camp.campaignMinUnitPrice(), 50e6);
        feeBps = uint16(bound(feeBps, 0, 2000));
        units = uint8(bound(units, 1, 6));
        market.setDefaultFeeBps(feeBps);
        vm.stopPrank();
        uint256 gross = price + (price * feeBps + 9999) / 10000;
        uint256 reward = gross * units;
        bytes32 id = abi.decode(
            _relay(
                requester,
                reward,
                _createData(reward, _params(ITMPCampaign.CampaignType.Open, settler, price), new address[](0))
            ),
            (bytes32)
        );
        address[] memory ws = _workers(0, units);
        for (uint256 i; i < units; ++i) {
            _enter(id, ws[i]);
        }
        uint256 requesterBefore = usdc.balanceOf(requester);
        _settle(settler, id, ws);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(usdc.balanceOf(requester), requesterBefore, "nothing left to refund");
        assertEq(usdc.balanceOf(feeRecipient), units * (gross - price));
        _assertSolvent(id);
    }

    // -------------------------------------------------------------------------
    // Repeat workers and rejection
    // -------------------------------------------------------------------------

    function test_RepeatWorker_IsPaidOnceAndCannotEnterAgain() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _settle(settler, id, _list(alice));
        vm.expectRevert(ITMPCampaign.AlreadyEntered.selector);
        _enter(id, alice);
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);

        // The same worker may enter a different campaign.
        bytes32 other = _create(2, _open());
        _enter(other, alice);
        _settle(settler, other, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), 2 * PRICE);
    }

    function test_RejectThenSettle() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCore.SubmissionRejected(id, alice);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, carol, ITMPCampaign.SkipReason.NotEntered);
        _reject(settler, id, _list(alice, carol));
        assertEq(camp.getCampaign(id).pending, 1);

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, alice, ITMPCampaign.SkipReason.Rejected);
        _reject(requester, id, _list(alice));

        _settle(settler, id, _list(alice, bob));
        assertEq(usdc.balanceOf(_payoutOf(alice)), 0);
        assertEq(usdc.balanceOf(_payoutOf(bob)), PRICE);

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, bob, ITMPCampaign.SkipReason.AlreadyPaid);
        _reject(requester, id, _list(bob));
        vm.expectRevert(ITMPCampaign.AlreadyEntered.selector);
        _enter(id, alice);
        assertEq(camp.getCampaign(id).pending, 0);
    }

    // -------------------------------------------------------------------------
    // The settler
    // -------------------------------------------------------------------------

    function test_Settler_RevokedReplacedAndCapped() public {
        bytes32 id = _create(6, _open());
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);

        vm.expectRevert(ITMPCore.NotRequester.selector);
        vm.prank(settler);
        camp.setCampaignSettler(id, settler, 0);

        vm.prank(requester);
        camp.setCampaignSettler(id, address(0), 0);
        vm.expectRevert(ITMPCore.NotRequester.selector);
        _settle(settler, id, _list(alice));
        vm.expectRevert(ITMPCore.NotRequester.selector);
        _reject(settler, id, _list(alice));
        _settle(requester, id, _list(alice));

        address next = address(0x5E78);
        vm.expectEmit(true, false, false, true, address(market));
        emit ITMPCampaign.CampaignSettlerSet(id, next, 1);
        vm.prank(requester);
        camp.setCampaignSettler(id, next, 1);
        _settle(next, id, _list(bob, carol));
        assertEq(usdc.balanceOf(_payoutOf(carol)), 0, "allowance of one");
        assertEq(camp.getCampaign(id).settlerPaid, 1);

        // A new allowance counts from zero.
        vm.prank(requester);
        camp.setCampaignSettler(id, next, 1);
        _settle(next, id, _list(carol));
        assertEq(usdc.balanceOf(_payoutOf(carol)), PRICE);

        // The settler can never be the requester or an entrant.
        vm.startPrank(requester);
        vm.expectRevert(ITMPCampaign.InvalidSettler.selector);
        camp.setCampaignSettler(id, requester, 0);
        vm.expectRevert(ITMPCampaign.InvalidSettler.selector);
        camp.setCampaignSettler(id, alice, 0);
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // Close and its hold-back
    // -------------------------------------------------------------------------

    function test_Close_WithNothingPendingAndNothingPaidCancels() public {
        bytes32 id = _create(4, _open());
        uint256 before = usdc.balanceOf(requester);
        vm.prank(requester);
        camp.closeCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Cancelled));
        assertEq(usdc.balanceOf(requester) - before, 4 * GROSS);
        _assertSolvent(id);
    }

    function test_Close_WithNothingPendingAfterPayingAccepts() public {
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        _settle(settler, id, _list(alice));
        uint256 before = usdc.balanceOf(requester);
        vm.prank(requester);
        camp.closeCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(usdc.balanceOf(requester) - before, 3 * GROSS);
        _assertSolvent(id);
    }

    function test_Close_HoldsAUnitPerPendingEntryUntilSettled() public {
        bytes32 id = _create(10, _open());
        _enter(id, alice);
        _enter(id, bob);
        uint256 before = usdc.balanceOf(requester);

        vm.expectEmit(true, false, false, true, address(market));
        emit ITMPCampaign.CampaignClosed(id, 8 * GROSS, 2 * GROSS, block.timestamp + DECISION);
        vm.prank(requester);
        camp.closeCampaign(id);
        assertEq(usdc.balanceOf(requester) - before, 8 * GROSS);
        assertEq(market.getTask(id).reward, 2 * GROSS);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Open));
        _assertSolvent(id);

        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        _enter(id, carol);
        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        _relay(requester, GROSS, abi.encodeCall(ITMPCampaign.topUpCampaign, (id, 1)));
        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        vm.prank(requester);
        camp.closeCampaign(id);
        vm.expectRevert(ITMPCampaign.SettleGraceOpen.selector);
        camp.finishCampaign(id);

        _settle(settler, id, _list(alice));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Open));
        _settle(settler, id, _list(bob));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted), "ends when the last pending entry settles");
        assertEq(usdc.balanceOf(_payoutOf(bob)), PRICE);
        _assertSolvent(id);
    }

    function test_Close_RejectingTheLastPendingEntryEndsIt() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        vm.prank(requester);
        camp.closeCampaign(id);
        uint256 before = usdc.balanceOf(requester);
        _reject(requester, id, _list(alice));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Cancelled));
        assertEq(usdc.balanceOf(requester) - before, GROSS);
        _assertSolvent(id);
    }

    function test_Close_HoldsNoMoreThanTheUnitsLeft() public {
        bytes32 id = _create(2, _open());
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);
        vm.prank(requester);
        camp.closeCampaign(id);
        assertEq(market.getTask(id).reward, 2 * GROSS);
        _settle(settler, id, _list(alice, bob, carol));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(usdc.balanceOf(_payoutOf(carol)), 0);
    }

    function test_Close_GracePassesThenAnyoneFinishes() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);
        _settle(settler, id, _list(alice));
        vm.prank(requester);
        camp.closeCampaign(id);

        vm.warp(block.timestamp + DECISION + 1);
        vm.expectRevert(ITMPCampaign.SettleGraceOver.selector);
        _settle(settler, id, _list(bob));
        vm.expectRevert(ITMPCampaign.SettleGraceOver.selector);
        _reject(requester, id, _list(bob));

        uint256 before = usdc.balanceOf(requester);
        vm.prank(dave);
        camp.finishCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted), "an entry was paid");
        assertEq(usdc.balanceOf(requester) - before, GROSS);
        _assertSolvent(id);
    }

    function test_Close_FinishWithNothingPaidCancels() public {
        bytes32 id = _create(3, _open());
        _enter(id, alice);
        vm.prank(requester);
        camp.closeCampaign(id);
        vm.warp(block.timestamp + DECISION + 1);
        camp.finishCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Cancelled));

        bytes32 open = _create(3, _open());
        vm.expectRevert(ITMPCampaign.CampaignNotClosing.selector);
        camp.finishCampaign(open);
    }

    function test_Close_AfterExpiryHoldsOnlyToTheSettleGrace() public {
        bytes32 id = _create(3, _open());
        _enter(id, alice);
        uint256 expiry = market.getTask(id).expiryTime;
        vm.warp(expiry + 1 days);
        vm.prank(requester);
        camp.closeCampaign(id);
        assertEq(camp.getCampaign(id).closingUntil, expiry + DECISION);

        bytes32 late = _create(3, _open());
        vm.warp(market.getTask(late).expiryTime + DECISION + 1);
        vm.expectRevert(ITMPCampaign.SettleGraceOver.selector);
        vm.prank(requester);
        camp.closeCampaign(late);
    }

    function test_Close_PauseRefusedWhileClosingButUnpauseAllowed() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        vm.prank(requester);
        camp.closeCampaign(id);

        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        vm.prank(requester);
        camp.setCampaignPaused(id, true);
        vm.prank(requester);
        camp.setCampaignPaused(id, false);
        assertFalse(camp.getCampaign(id).paused);
    }

    function test_Close_SettlerFixedWhileClosing() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        vm.prank(requester);
        camp.closeCampaign(id);

        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        vm.prank(requester);
        camp.setCampaignSettler(id, address(0), 0);
        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        vm.prank(requester);
        camp.setCampaignSettler(id, dave, 0);
        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        vm.prank(requester);
        camp.setCampaignSettler(id, settler, 10);
        assertEq(camp.getCampaign(id).settler, settler);
    }

    function test_Close_ClearsAPauseMadeBeforeClosing() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        vm.prank(requester);
        camp.setCampaignPaused(id, true);

        vm.expectEmit(true, false, false, true, address(market));
        emit ITMPCampaign.CampaignPaused(id, false);
        vm.prank(requester);
        camp.closeCampaign(id);
        assertFalse(camp.getCampaign(id).paused);
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
    }

    function test_Close_RequesterCannotKeepTheSettlerFromPayingPendingEntries() public {
        bytes32 id = _create(10, _open());
        _enter(id, alice);
        _enter(id, bob);
        vm.prank(requester);
        camp.closeCampaign(id);

        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        vm.prank(requester);
        camp.setCampaignPaused(id, true);
        vm.expectRevert(ITMPCampaign.CampaignIsClosing.selector);
        vm.prank(requester);
        camp.setCampaignSettler(id, address(0), 0);

        _settle(settler, id, _list(alice, bob));
        assertEq(usdc.balanceOf(_payoutOf(alice)), PRICE);
        assertEq(usdc.balanceOf(_payoutOf(bob)), PRICE);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        _assertSolvent(id);
    }

    function test_Close_UnitsLeftIsZeroWhileClosing() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);
        assertEq(camp.campaignUnitsLeft(id), 5);
        vm.prank(requester);
        camp.closeCampaign(id);
        assertEq(market.getTask(id).reward, 2 * GROSS);
        assertEq(camp.campaignUnitsLeft(id), 0, "held units are not open to new entries");
    }

    function test_Close_OnlyTheRequester() public {
        bytes32 id = _create(3, _open());
        vm.expectRevert(ITMPCore.NotRequester.selector);
        vm.prank(settler);
        camp.closeCampaign(id);
    }

    // -------------------------------------------------------------------------
    // Expiry
    // -------------------------------------------------------------------------

    function test_Expiry_SettleGraceThenRefundExpired() public {
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        _enter(id, bob);
        uint256 expiry = market.getTask(id).expiryTime;

        vm.warp(expiry + 1);
        vm.expectRevert(ITMPCore.TaskIsExpired.selector);
        _enter(id, carol);
        vm.expectRevert(ITMPCore.TaskNotYetExpired.selector);
        market.refundExpired(id, 0);
        _settle(settler, id, _list(alice));

        vm.warp(expiry + DECISION);
        _reject(requester, id, _list(bob));
        vm.expectRevert(ITMPCore.TaskNotYetExpired.selector);
        market.refundExpired(id, 0);

        vm.warp(expiry + DECISION + 1);
        vm.expectRevert(ITMPCampaign.SettleGraceOver.selector);
        _settle(settler, id, _list(bob));
        uint256 before = usdc.balanceOf(requester);
        market.refundExpired(id, 0);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Expired));
        assertEq(usdc.balanceOf(requester) - before, 3 * GROSS);
        _assertSolvent(id);
        vm.expectRevert(ITMPCore.TaskAlreadyRefunded.selector);
        market.refundExpired(id, 0);
    }

    function test_Expiry_DefaultDecisionWindowIsTheGrace() public {
        uint256 reward = 2 * GROSS;
        bytes memory data = abi.encodeCall(
            ITMPCampaign.createCampaign,
            (
                taskConfig(reward, DURATION, TMP_CAMPAIGN),
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                ITMPCore.TaskTerms({
                    version: 0,
                    stakeRequired: false,
                    stakeBps: 0,
                    penaltyTo: ITMPCore.PenaltyTo.Requester,
                    reviewWindowSecs: 0,
                    decisionWindowSecs: 0,
                    reopenExtensionSecs: 0,
                    releaseAllowed: ITMPCore.ReleaseAllowed.Default,
                    releaseGraceBps: 0,
                    rejectOutcome: ITMPCore.RejectOutcome.Default,
                    rejectFeeBps: 0,
                    maxRevisions: 0,
                    resolutionWindowSecs: 0,
                    acceptWindowSecs: 0
                }),
                _open()
            )
        );
        bytes32 id = abi.decode(_relay(requester, reward, data), (bytes32));
        uint256 expiry = market.getTask(id).expiryTime;
        vm.warp(expiry + 7 days);
        vm.expectRevert(ITMPCore.TaskNotYetExpired.selector);
        market.refundExpired(id, 0);
        vm.warp(expiry + 7 days + 1);
        market.refundExpired(id, 0);
    }

    // -------------------------------------------------------------------------
    // Terms, top-ups and the existing paths
    // -------------------------------------------------------------------------

    function test_TopUp_InWholeUnitsAfterTheFirstEntry() public {
        bytes32 id = _create(2, _open());
        _enter(id, alice);
        uint256 liabilities = market.totalLiabilities();

        vm.expectEmit(true, false, false, true, address(market));
        emit ITMPCampaign.CampaignToppedUp(id, 3, 5 * GROSS);
        _relay(requester, 3 * GROSS, abi.encodeCall(ITMPCampaign.topUpCampaign, (id, 3)));
        assertEq(market.getTask(id).reward, 5 * GROSS);
        assertEq(market.totalLiabilities() - liabilities, 3 * GROSS);
        _assertSolvent(id);

        vm.expectRevert(ITMPCore.ForwardedPaymentMismatch.selector);
        _relay(requester, 3 * GROSS - 1, abi.encodeCall(ITMPCampaign.topUpCampaign, (id, 3)));
        vm.expectRevert(ITMPCampaign.InvalidUnits.selector);
        _relay(requester, 0, abi.encodeCall(ITMPCampaign.topUpCampaign, (id, 0)));
        vm.expectRevert(ITMPCore.NotRequester.selector);
        _relay(alice, GROSS, abi.encodeCall(ITMPCampaign.topUpCampaign, (id, 1)));

        vm.warp(market.getTask(id).expiryTime + 1);
        vm.expectRevert(ITMPCore.TaskIsExpired.selector);
        _relay(requester, GROSS, abi.encodeCall(ITMPCampaign.topUpCampaign, (id, 1)));
    }

    function test_Terms_FrozenFromCreation() public {
        bytes32 id = _create(2, _open());
        vm.expectRevert(ITMPCore.TermsFrozen.selector);
        _relay(requester, 0, abi.encodeCall(market.updateTask, (id, 0, block.timestamp + 20 days, 0, 0)));
        vm.expectRevert(ITMPCore.TermsFrozen.selector);
        _relay(requester, GROSS, abi.encodeCall(market.updateTask, (id, 3 * GROSS, 0, 0, 0)));
        vm.expectRevert(ITMPCore.TermsFrozen.selector);
        _relay(
            requester,
            0,
            abi.encodeCall(market.assignEvaluator, (id, dave, 0, 0, uint32(2 days), uint32(1 days), address(0)))
        );
        _enter(id, alice);
        vm.expectRevert(ITMPCore.TermsFrozen.selector);
        _relay(requester, 0, abi.encodeCall(market.updateTask, (id, GROSS, 0, 0, 0)));
    }

    function test_ExistingPaths_RefuseACampaign() public {
        bytes32 id = _create(3, _open());
        _enter(id, alice);
        bytes32 work = keccak256("work");

        vm.expectRevert(ITMPCore.InvalidMode.selector);
        _relay(alice, 0, abi.encodeCall(market.submitWork, (id, work)));
        vm.expectRevert(ITMPCore.NotAClaimTask.selector);
        _relay(alice, 0, abi.encodeWithSignature("claimTask(bytes32,uint256)", id, uint256(0)));
        vm.expectRevert(ITMPCore.NotAPitchTask.selector);
        _relay(alice, 0, abi.encodeCall(market.submitPitch, (id, work)));
        vm.expectRevert(ITMPCore.NotAPitchTask.selector);
        _relay(requester, 0, abi.encodeCall(market.selectWorker, (id, alice)));
        vm.expectRevert(ITMPCore.NotABenchmarkTask.selector);
        _relay(alice, 0, abi.encodeCall(market.submitProof, (id, work, bytes32(0), 1)));
        vm.expectRevert(ITMPCore.NotAnAuctionTask.selector);
        _relay(alice, 0, abi.encodeCall(market.submitBid, (id, 1)));
        vm.expectRevert(ITMPCore.NotAnAuctionTask.selector);
        _relay(alice, 0, abi.encodeCall(market.acceptAuction, (id, 1)));
        vm.expectRevert(ITMPCore.SubmissionNotFound.selector);
        _relay(requester, 0, abi.encodeCall(market.acceptSubmission, (id, alice, work, 0)));
        uint16[] memory shares = new uint16[](1);
        shares[0] = 10000;
        vm.expectRevert(ITMPCore.MultiSubmissionOnlyForBountyBenchmark.selector);
        _relay(requester, 0, abi.encodeCall(market.acceptSubmissions, (id, _list(alice), shares, new bytes32[](0), 0)));
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        _relay(requester, 0, abi.encodeCall(market.rejectSubmission, (id, alice)));
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        market.requesterTimeout(id);
        vm.expectRevert(ITMPCore.NotAClaimTask.selector);
        _relay(requester, 0, abi.encodeCall(market.forfeitAndReopen, (id)));
        vm.expectRevert(ITMPCore.NotAClaimTask.selector);
        _relay(alice, 0, abi.encodeCall(market.releaseClaim, (id)));
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        _relay(requester, 0, abi.encodeCall(market.rejectDelivery, (id)));
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        _relay(requester, 0, abi.encodeCall(market.requestRevision, (id)));
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        market.settleLapsedReview(id);
        vm.expectRevert(ITMPCore.NotEvaluator.selector);
        _relay(
            dave,
            0,
            abi.encodeCall(
                market.evaluate, (id, ITMPCore.VerdictType.APPROVE, 1000, 1000, bytes32(0), new ITMPCore.Award[](0))
            )
        );
        vm.expectRevert(ITMPCore.NotInReviewState.selector);
        market.evaluatorTimeout(id);
        vm.expectRevert(ITMPCore.InvalidMode.selector);
        _relay(requester, 0, abi.encodeCall(market.cancelTask, (id, 0)));
        vm.expectRevert(ITMPCore.NotReserved.selector);
        _relay(alice, 0, abi.encodeCall(market.declineReservation, (id, 0)));

        _settle(settler, id, _list(alice));
        vm.prank(requester);
        camp.closeCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        vm.expectRevert(ITMPCore.NotAwarded.selector);
        _relay(requester, 0, abi.encodeCall(market.rateTask, (id, alice, 90, 0, 0, "", bytes32(0))));
    }

    // -------------------------------------------------------------------------
    // Settlement record, hooks and requester feedback
    // -------------------------------------------------------------------------

    function test_End_RecordCoversEveryBatchAndHooksSeeComplete() public {
        MockTaskHookV2 h = new MockTaskHookV2(address(market), uint32(1) << 21);
        bytes32 id =
            abi.decode(_relay(requester, 5 * GROSS, _createData(5 * GROSS, _open(), _list(address(h)))), (bytes32));
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);
        _settle(settler, id, _list(alice));
        _settle(settler, id, _list(bob));
        vm.prank(requester);
        camp.closeCampaign(id);
        _settle(settler, id, _list(carol));

        ITMPHookV2.SettlementAmounts memory a = ITMPHooksV2(address(market)).getTaskSettlement(id);
        assertTrue(a.recorded);
        assertEq(a.workerPaid, 3 * PRICE);
        assertEq(a.protocolFee, 3 * (GROSS - PRICE));
        assertEq(a.requesterRefund, 2 * GROSS);
        assertEq(a.terminalStatus, uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(h.lastTerminalKind(), 1, "afterComplete");
        assertEq(h.lastAmounts().workerPaid, 3 * PRICE);
    }

    function test_End_RequesterGetsOneCompletedFeedback() public {
        MockReputationRegistry reg = new MockReputationRegistry();
        vm.prank(owner);
        market.setReputationRegistry(address(reg));
        // Bind the requester's agent through its own relayed cancel of a clean Bounty (worth 0).
        bytes32 bounty = _bounty();
        _relay(requester, 0, abi.encodeCall(market.cancelTask, (bounty, 42)));
        assertEq(reg.calls(), 0);

        bytes32 unpaid = _create(1, _open());
        vm.prank(requester);
        camp.closeCampaign(unpaid);
        assertEq(reg.calls(), 0, "nothing paid, no feedback");

        bytes32 id = _create(2, _open());
        _enter(id, alice);
        _enter(id, bob);
        _settle(settler, id, _list(alice));
        assertEq(reg.calls(), 0, "no feedback per entry");
        _settle(settler, id, _list(bob));
        assertEq(reg.calls(), 1);
        assertEq(reg.lastAgentId(), 42);
        assertEq(reg.lastValue(), 100);
        assertEq(reg.lastTag2(), "tmp.mode.campaign");

        bytes32 expiring = _create(2, _open());
        _enter(expiring, alice);
        _settle(settler, expiring, _list(alice));
        vm.warp(market.getTask(expiring).expiryTime + DECISION + 1);
        market.refundExpired(expiring, 0);
        assertEq(reg.calls(), 2, "an expired campaign that paid an entry");
    }

    // -------------------------------------------------------------------------
    // The per-chain batch cap
    // -------------------------------------------------------------------------

    function test_MaxCampaignBatch_OwnerSetsWithinTheCeiling() public {
        assertEq(camp.MAX_CAMPAIGN_BATCH(), LibCampaign.MAX_CAMPAIGN_BATCH);
        assertEq(camp.maxCampaignBatch(), LibCampaign.MAX_CAMPAIGN_BATCH);
        vm.expectRevert();
        camp.setMaxCampaignBatch(10);
        vm.startPrank(owner);
        vm.expectRevert(ITMPCampaign.InvalidMaxCampaignBatch.selector);
        camp.setMaxCampaignBatch(0);
        vm.expectRevert(ITMPCampaign.InvalidMaxCampaignBatch.selector);
        camp.setMaxCampaignBatch(uint16(LibCampaign.MAX_CAMPAIGN_BATCH + 1));
        vm.expectEmit(false, false, false, true, address(market));
        emit ITMPCampaign.MaxCampaignBatchUpdated(80);
        camp.setMaxCampaignBatch(80);
        vm.stopPrank();
        assertEq(camp.maxCampaignBatch(), 80);
    }

    function test_DiamondPause_StopsEverySettlementPath() public {
        bytes32 id = _create(3, _open());
        _enter(id, alice);
        vm.prank(owner);
        market.pause();
        vm.expectRevert(LibGuards.EnforcedPause.selector);
        _settle(settler, id, _list(alice));
        vm.expectRevert(LibGuards.EnforcedPause.selector);
        _enter(id, bob);
        vm.expectRevert(LibGuards.EnforcedPause.selector);
        vm.prank(requester);
        camp.closeCampaign(id);
    }
}
