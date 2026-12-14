// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { RegistryFacet } from "../src/facets/RegistryFacet.sol";
import { ITMPCore } from "../src/interfaces/ITMPCore.sol";
import { ITMPCampaign } from "../src/interfaces/ITMPCampaign.sol";
import { LibCampaign } from "../src/libraries/LibCampaign.sol";
import { LibDiamond } from "../src/libraries/LibDiamond.sol";
import { ITMPHookV2 } from "../src/interfaces/ITMPHookV2.sol";
import { ITMPHooksV2 } from "../src/interfaces/ITMPHooksV2.sol";
import { ITMPTerms } from "../src/interfaces/ITMPTerms.sol";
import { TMP_BOUNTY } from "../src/interfaces/ITMPModes.sol";
import { MockReputationRegistry } from "./mocks/MockReputationRegistry.sol";
import { CampaignTestBase } from "./helpers/CampaignTestBase.sol";
import { taskConfig } from "./helpers/TaskConfigHelper.sol";
import { noEvaluatorConfig } from "./helpers/EvaluatorConfigHelper.sol";

/// @dev rev033 campaign fixes: the close guard after a settler weakening, settler rejections
///      counted against the allowance, completed feedback only with nothing pending, and refunds
///      parked for a requester the token will not pay.
contract Rev033CampaignTest is CampaignTestBase {
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA201);
    address internal dave = address(0xDA7E);

    /// @dev AppStorage's campaigns mapping (appstorage-layout.snapshot.json).
    uint256 internal constant CAMPAIGNS_FIELD = 66;

    function _setSettler(bytes32 id, address who, uint32 allowance) internal {
        vm.prank(requester);
        camp.setCampaignSettler(id, who, allowance);
    }

    function _close(bytes32 id) internal {
        vm.prank(requester);
        camp.closeCampaign(id);
    }

    function _blacklist(address who) internal {
        vm.prank(owner);
        usdc.blacklist(who);
    }

    function _unblacklist(address who) internal {
        vm.prank(owner);
        usdc.unBlacklist(who);
    }

    function _registry() internal returns (MockReputationRegistry reg) {
        reg = new MockReputationRegistry();
        vm.prank(owner);
        market.setReputationRegistry(address(reg));
        // Bind the requester's agent through its own relayed cancel of a clean Bounty (worth 0).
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
        bytes32 bounty = abi.decode(_relay(requester, 1e6, create), (bytes32));
        _relay(requester, 0, abi.encodeCall(market.cancelTask, (bounty, 42)));
        assertEq(reg.calls(), 0);
    }

    // -------------------------------------------------------------------------
    // Minimum unit price
    // -------------------------------------------------------------------------

    function _setMinUnitPrice(uint256 value) internal {
        vm.prank(owner);
        camp.setCampaignMinUnitPrice(value);
    }

    function _expectCreateBelow(uint256 price) internal {
        uint256 gross = price + (price * FEE_BPS + 9999) / 10000;
        ITMPCampaign.CampaignParams memory p = _params(ITMPCampaign.CampaignType.Open, settler, price);
        vm.expectRevert(ITMPCampaign.UnitPriceTooLow.selector);
        _relay(requester, 2 * gross, _createData(2 * gross, p, new address[](0)));
    }

    /// @dev Unset, the minimum reads as the rev032 floor of 0.10, and createCampaign enforces it.
    function test_MinUnitPrice_UnsetReadsTheDefault() public {
        assertEq(LibCampaign.DEFAULT_MIN_UNIT_PRICE, 100_000);
        assertEq(LibCampaign.MIN_UNIT_PRICE_FLOOR, 1);
        assertEq(camp.campaignMinUnitPrice(), 100_000);
        _expectCreateBelow(99_999);
        _create(1, _params(ITMPCampaign.CampaignType.Open, settler, 100_000));
    }

    /// @dev The owner sets the minimum; the getter and the event carry the effective values.
    function test_MinUnitPrice_OwnerSetsAndTheEventCarriesBothValues() public {
        vm.expectEmit(address(market));
        emit ITMPCampaign.CampaignMinUnitPriceSet(100_000, 50_000);
        _setMinUnitPrice(50_000);
        assertEq(camp.campaignMinUnitPrice(), 50_000);

        vm.expectEmit(address(market));
        emit ITMPCampaign.CampaignMinUnitPriceSet(50_000, 1);
        _setMinUnitPrice(1);
        assertEq(camp.campaignMinUnitPrice(), 1);
    }

    function test_MinUnitPrice_ZeroIsRefused() public {
        vm.prank(owner);
        vm.expectRevert(ITMPCampaign.CampaignMinUnitPriceTooLow.selector);
        camp.setCampaignMinUnitPrice(0);
        assertEq(camp.campaignMinUnitPrice(), 100_000, "unchanged");
    }

    /// @dev The ceiling is a sanity bound: setting it succeeds, one above reverts and changes nothing.
    function test_MinUnitPrice_CeilingIsAcceptedAndAboveItIsRefused() public {
        _setMinUnitPrice(1_000_000);
        assertEq(camp.campaignMinUnitPrice(), 1_000_000);
        vm.prank(owner);
        vm.expectRevert(ITMPCampaign.CampaignMinUnitPriceTooHigh.selector);
        camp.setCampaignMinUnitPrice(1_000_001);
        assertEq(camp.campaignMinUnitPrice(), 1_000_000, "unchanged");
    }

    function test_MinUnitPrice_NonOwnerIsRefused() public {
        vm.prank(requester);
        vm.expectRevert(abi.encodeWithSelector(LibDiamond.NotContractOwner.selector, requester, owner));
        camp.setCampaignMinUnitPrice(1000);
        assertEq(camp.campaignMinUnitPrice(), 100_000, "unchanged");
    }

    /// @dev A create below the stored minimum reverts; one at it is created and pays its price.
    function test_MinUnitPrice_StoredMinimumIsEnforced() public {
        _setMinUnitPrice(200_000);
        _expectCreateBelow(199_999);
        bytes32 id = _create(2, _params(ITMPCampaign.CampaignType.Open, settler, 200_000));
        assertEq(camp.getCampaign(id).unitGross, 215_000);
        _enter(id, alice);
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), 200_000, "the agent receives the minimum price");
        _assertSolvent(id);
    }

    /// @dev Lowered to 0.001, a campaign at exactly 0.001 is created and pays the advertised
    ///      price, and one base unit below it reverts.
    function test_MinUnitPrice_LoweredTo1000CreatesAndPaysAt1000() public {
        _setMinUnitPrice(1000);
        bytes32 id = _create(2, _params(ITMPCampaign.CampaignType.Open, settler, 1000));
        // 1000 * 750 / 10000 = 75 exactly.
        assertEq(camp.getCampaign(id).unitGross, 1075);
        _enter(id, alice);
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), 1000, "the agent receives the minimum price");
        _assertSolvent(id);
        _expectCreateBelow(999);
    }

    /// @dev The minimum applies only at creation: raising it leaves a running campaign's price,
    ///      entries and payouts as they were.
    function test_MinUnitPrice_RaisingItLeavesARunningCampaignAlone() public {
        _setMinUnitPrice(1000);
        bytes32 id = _create(2, _params(ITMPCampaign.CampaignType.Open, settler, 1000));
        _setMinUnitPrice(100_000);
        assertEq(camp.getCampaign(id).unitPrice, 1000);
        _enter(id, alice);
        _settle(settler, id, _list(alice));
        assertEq(usdc.balanceOf(_payoutOf(alice)), 1000);
        _assertSolvent(id);
    }

    // -------------------------------------------------------------------------
    // Close guard (a settler weakened just before a close)
    // -------------------------------------------------------------------------

    /// @dev The reported sequence: revoke the settler, then close. The close waits one decision
    ///      window from the revoke; after it the hold-back works as before.
    function test_CloseGuard_RevokeThenCloseWaitsADecisionWindow() public {
        bytes32 id = _create(10, _open());
        _enter(id, alice);
        _enter(id, bob);
        uint256 revokedAt = vm.getBlockTimestamp();
        _setSettler(id, address(0), 0);
        assertEq(camp.campaignSettlerWeakenedAt(id), revokedAt);

        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, revokedAt + DECISION));
        _close(id);
        vm.warp(revokedAt + DECISION - 1);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, revokedAt + DECISION));
        _close(id);

        vm.warp(revokedAt + DECISION);
        _close(id);
        assertEq(market.getTask(id).reward, 2 * GROSS, "a unit held per pending entry");
        _assertSolvent(id);
    }

    /// @dev The variant: cut the allowance (no cap to a cap of one) before the close.
    function test_CloseGuard_AllowanceCutThenCloseWaitsADecisionWindow() public {
        bytes32 id = _create(10, _open());
        _enter(id, alice);
        _enter(id, bob);
        uint256 cutAt = vm.getBlockTimestamp();
        _setSettler(id, settler, 1);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, cutAt + DECISION));
        _close(id);

        // A lower cap than the last one is a cut too, and moves the wait.
        vm.warp(cutAt + 1 days);
        _setSettler(id, settler, 3);
        assertEq(camp.campaignSettlerWeakenedAt(id), cutAt, "a raised cap records nothing");
        _setSettler(id, settler, 2);
        assertEq(camp.campaignSettlerWeakenedAt(id), cutAt + 1 days);
        vm.warp(cutAt + DECISION);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, cutAt + 1 days + DECISION));
        _close(id);
        vm.warp(cutAt + 1 days + DECISION);
        _close(id);
        _settle(settler, id, _list(alice, bob));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(usdc.balanceOf(_payoutOf(bob)), PRICE, "the settler of record pays the held units");
    }

    function test_CloseGuard_ReplacingTheSettlerIsAWeakening() public {
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        _setSettler(id, address(0x5E78), 0);
        assertEq(camp.campaignSettlerWeakenedAt(id), vm.getBlockTimestamp());
        vm.expectPartialRevert(ITMPCampaign.SettlerChangeTooRecent.selector);
        _close(id);
    }

    function test_CloseGuard_WithNothingPendingClosesAtOnce() public {
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        _enter(id, bob);
        _settle(settler, id, _list(alice));
        _reject(requester, id, _list(bob));
        _setSettler(id, address(0), 0);
        uint256 before = usdc.balanceOf(requester);
        _close(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(usdc.balanceOf(requester) - before, 3 * GROSS);
        _assertSolvent(id);
    }

    /// @dev The simplest rule: the wait runs from the last weakening, and restoring the settler
    ///      inside it does not clear it.
    function test_CloseGuard_RestoringTheSettlerDoesNotClearTheWait() public {
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        uint256 revokedAt = vm.getBlockTimestamp();
        _setSettler(id, address(0), 0);
        vm.warp(revokedAt + 1 hours);
        _setSettler(id, settler, 0);
        assertEq(camp.campaignSettlerWeakenedAt(id), revokedAt, "naming a settler where none was records nothing");
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, revokedAt + DECISION));
        _close(id);
        vm.warp(revokedAt + DECISION);
        _close(id);
    }

    /// @dev Room, not the raw cap, decides: a cap of 100 with 95 used leaves 5, so re-setting the
    ///      same settler with 50 (counted from zero) gives it more room and is no weakening.
    function test_CloseGuard_ALowerCapWithMoreRoomIsNotAWeakening() public {
        ITMPCampaign.CampaignParams memory p = _open();
        p.settlerAllowance = 100;
        bytes32 id = _create(4, p);
        _enter(id, alice);
        _setSettlerPaid(id, 95);
        assertEq(camp.getCampaign(id).settlerPaid, 95);
        _setSettler(id, settler, 50);
        assertEq(camp.campaignSettlerWeakenedAt(id), 0, "5 left becomes 50");
        _setSettlerPaid(id, 48);
        _setSettler(id, settler, 1);
        assertEq(camp.campaignSettlerWeakenedAt(id), vm.getBlockTimestamp(), "2 left becomes 1");
    }

    /// @dev A settler that used its whole cap has no room left, so re-setting it with any allowance
    ///      (counted from zero) cannot leave it less: no weakening, even past the cap.
    function test_CloseGuard_ResettingAnExhaustedCapIsNotAWeakening() public {
        ITMPCampaign.CampaignParams memory p = _open();
        p.settlerAllowance = 10;
        bytes32 id = _create(4, p);
        _enter(id, alice);
        _setSettlerPaid(id, 10);
        _setSettler(id, settler, 1);
        assertEq(camp.campaignSettlerWeakenedAt(id), 0, "0 left becomes 1");
        assertEq(camp.getCampaign(id).settlerPaid, 0);
        _setSettlerPaid(id, 3);
        _setSettler(id, settler, 1);
        assertEq(camp.campaignSettlerWeakenedAt(id), 0, "past the cap becomes 1");
        _close(id);
    }

    /// @dev Writes settlerPaid (slot 1 of the campaign struct, bytes 20-23) without touching the
    ///      rest of that slot.
    function _setSettlerPaid(bytes32 id, uint32 paid) internal {
        bytes32 base = keccak256(abi.encode(id, uint256(APPSTORAGE_SLOT) + CAMPAIGNS_FIELD));
        bytes32 slot = bytes32(uint256(base) + 1);
        uint256 word = uint256(vm.load(address(market), slot));
        word = (word & ~(uint256(type(uint32).max) << 160)) | (uint256(paid) << 160);
        vm.store(address(market), slot, bytes32(word));
    }

    /// @dev The reported time is capped at the settle grace, so a client never waits for a close
    ///      that the grace would refuse anyway.
    function test_CloseGuard_ReportedTimeIsCappedAtTheSettleGrace() public {
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        uint256 expiry = market.getTask(id).expiryTime;
        // Weakened a day after expiry: the wait would end a day after the grace does.
        vm.warp(expiry + 1 days);
        _setSettler(id, address(0), 0);
        vm.warp(expiry + 1 days + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, expiry + DECISION));
        _close(id);
        vm.warp(expiry + DECISION);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, expiry + DECISION));
        _close(id);
        // Inside the grace, before expiry, the uncapped time is reported.
        bytes32 early = _create(4, _open());
        _enter(early, bob);
        uint256 at = vm.getBlockTimestamp();
        _setSettler(early, address(0), 0);
        vm.expectRevert(abi.encodeWithSelector(ITMPCampaign.SettlerChangeTooRecent.selector, at + DECISION));
        _close(early);
        vm.warp(expiry + DECISION + 1);
        market.refundExpired(id, 0);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Expired));
    }

    function test_CloseGuard_StrengtheningChangesRecordNothing() public {
        // A Proven campaign starts with no settler; naming one is not a weakening.
        bytes32 proven = _create(4, _proven(1, 0));
        _setStats(alice, 1, 0, 0);
        _enter(proven, alice);
        _setSettler(proven, settler, 2);
        // Raising and lifting the cap, and setting the same settler and cap again, are not either.
        _setSettler(proven, settler, 5);
        _setSettler(proven, settler, 0);
        _setSettler(proven, settler, 0);
        assertEq(camp.campaignSettlerWeakenedAt(proven), 0);
        _close(proven);
        assertEq(camp.getCampaign(proven).closingUntil, vm.getBlockTimestamp() + DECISION);
    }

    function test_CloseGuard_AfterTheWindowTheHeldUnitsAreRefundedAsBefore() public {
        bytes32 id = _create(10, _open());
        _enter(id, alice);
        _enter(id, bob);
        _setSettler(id, address(0), 0);
        vm.warp(vm.getBlockTimestamp() + DECISION);
        _close(id);
        vm.warp(vm.getBlockTimestamp() + DECISION + 1);
        camp.finishCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Cancelled));
        assertEq(usdc.balanceOf(requester), 10 * GROSS);
        _assertSolvent(id);
    }

    // -------------------------------------------------------------------------
    // Settler rejections count against the allowance
    // -------------------------------------------------------------------------

    function test_Reject_SettlerRejectionsCountAgainstTheAllowance() public {
        ITMPCampaign.CampaignParams memory p = _open();
        p.settlerAllowance = 2;
        bytes32 id = _create(6, p);
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);
        _enter(id, dave);

        _settle(settler, id, _list(alice));
        _reject(settler, id, _list(bob));
        assertEq(camp.getCampaign(id).settlerPaid, 2, "a payout and a rejection");

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, carol, ITMPCampaign.SkipReason.AllowanceExhausted);
        _reject(settler, id, _list(carol));
        assertFalse(RegistryFacet(address(market)).taskRejectedWorkers(id, carol));
        _settle(settler, id, _list(carol));
        assertEq(usdc.balanceOf(_payoutOf(carol)), 0);
        assertEq(camp.getCampaign(id).pending, 2);

        // The requester's own rejections are not counted.
        _reject(requester, id, _list(carol, dave));
        assertEq(camp.getCampaign(id).settlerPaid, 2);
        assertEq(camp.getCampaign(id).pending, 0);
    }

    function test_Reject_UncappedSettlerRejectsAndIsCounted() public {
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        _enter(id, bob);
        _reject(settler, id, _list(alice, bob));
        assertEq(camp.getCampaign(id).settlerPaid, 2);
        assertEq(camp.getCampaign(id).pending, 0);
    }

    /// @dev A capped settler, even a compromised one, turns down at most its allowance while the
    ///      campaign is closing, where the requester cannot revoke it.
    function test_Reject_ClosingCappedSettlerRejectsNoMoreThanItsAllowance() public {
        ITMPCampaign.CampaignParams memory p = _open();
        p.settlerAllowance = 1;
        bytes32 id = _create(5, p);
        _enter(id, alice);
        _enter(id, bob);
        _enter(id, carol);
        _close(id);
        _reject(settler, id, _list(alice, bob, carol));
        assertTrue(RegistryFacet(address(market)).taskRejectedWorkers(id, alice));
        assertFalse(RegistryFacet(address(market)).taskRejectedWorkers(id, bob));
        assertFalse(RegistryFacet(address(market)).taskRejectedWorkers(id, carol));
        assertEq(camp.getCampaign(id).pending, 2);
    }

    // -------------------------------------------------------------------------
    // Completed feedback only with nothing pending
    // -------------------------------------------------------------------------

    function test_Feedback_ExpiryWithEntriesPendingSendsNone() public {
        MockReputationRegistry reg = _registry();
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        _enter(id, bob);
        _settle(settler, id, _list(alice));
        vm.prank(requester);
        camp.setCampaignPaused(id, true);
        vm.warp(market.getTask(id).expiryTime + DECISION + 1);
        market.refundExpired(id, 0);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Expired));
        assertEq(reg.calls(), 0, "an entry was left undecided");
    }

    function test_Feedback_ExhaustionWithEntriesPendingSendsNone() public {
        MockReputationRegistry reg = _registry();
        bytes32 id = _create(1, _open());
        _enter(id, alice);
        _enter(id, bob);
        _settle(settler, id, _list(alice));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(reg.calls(), 0);
    }

    function test_Feedback_FinishWithEntriesPendingSendsNone() public {
        MockReputationRegistry reg = _registry();
        bytes32 id = _create(4, _open());
        _enter(id, alice);
        _enter(id, bob);
        _settle(settler, id, _list(alice));
        _close(id);
        vm.warp(vm.getBlockTimestamp() + DECISION + 1);
        camp.finishCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        assertEq(reg.calls(), 0);
    }

    function test_Feedback_EveryEntryDecidedSendsCompleted() public {
        MockReputationRegistry reg = _registry();
        bytes32 closed = _create(4, _open());
        _enter(closed, alice);
        _enter(closed, bob);
        _settle(settler, closed, _list(alice));
        _close(closed);
        _reject(requester, closed, _list(bob));
        assertEq(reg.calls(), 1, "closed, every entry decided");

        bytes32 expired = _create(4, _open());
        _enter(expired, carol);
        _enter(expired, dave);
        _settle(settler, expired, _list(carol));
        _reject(requester, expired, _list(dave));
        vm.warp(market.getTask(expired).expiryTime + DECISION + 1);
        market.refundExpired(expired, 0);
        assertEq(reg.calls(), 2, "expired, every entry decided");
        assertEq(reg.lastValue(), 100);
    }

    // -------------------------------------------------------------------------
    // Refunds parked for a requester the token will not pay
    // -------------------------------------------------------------------------

    function _assertParkedBooks(bytes32 id, uint256 parked) internal view {
        assertEq(camp.campaignRefundOwed(requester), parked);
        assertEq(camp.campaignRefundsParked(), parked);
        uint256 owedTask = _status(id) == ITMPCore.TaskStatus.Open ? market.getTask(id).reward : 0;
        assertEq(market.totalLiabilities(), owedTask + parked, "a parked refund stays a liability");
        assertEq(usdc.balanceOf(address(market)), market.totalLiabilities(), "balance equals liabilities");
        _assertSolvent(id);
    }

    function test_Parked_BlockedRequesterDoesNotStopTheLastSettleBatch() public {
        bytes32 id = _create(10, _open());
        _enter(id, alice);
        _enter(id, bob);
        _blacklist(requester);

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignRefundParked(id, requester, 8 * GROSS);
        _close(id);
        _assertParkedBooks(id, 8 * GROSS);

        _settle(settler, id, _list(alice));
        _settle(settler, id, _list(bob));
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted), "the last batch ends the campaign");
        assertEq(usdc.balanceOf(_payoutOf(bob)), PRICE);
        _assertParkedBooks(id, 8 * GROSS);

        // The claim pays only the requester, so it waits until the requester can receive.
        vm.expectRevert("Blacklistable: account is blacklisted");
        camp.claimCampaignRefund(requester);
        _unblacklist(requester);
        vm.expectEmit(true, false, false, true, address(market));
        emit ITMPCampaign.CampaignRefundClaimed(requester, 8 * GROSS);
        vm.prank(dave);
        camp.claimCampaignRefund(requester);
        assertEq(usdc.balanceOf(requester), 8 * GROSS);
        _assertParkedBooks(id, 0);
        assertEq(market.totalLiabilities(), 0);

        vm.expectRevert(ITMPCampaign.NothingToClaim.selector);
        camp.claimCampaignRefund(requester);
    }

    function test_Parked_BlockedRequesterDoesNotStopFinish() public {
        bytes32 id = _create(5, _open());
        _enter(id, alice);
        _enter(id, bob);
        _settle(settler, id, _list(alice));
        _close(id);
        _blacklist(requester);
        vm.warp(vm.getBlockTimestamp() + DECISION + 1);
        camp.finishCampaign(id);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Accepted));
        _assertParkedBooks(id, GROSS);
        ITMPHookV2.SettlementAmounts memory a = ITMPHooksV2(address(market)).getTaskSettlement(id);
        assertEq(a.requesterRefund, 4 * GROSS, "the parked refund is in the settlement record");
    }

    function test_Parked_BlockedRequesterDoesNotStopRefundExpired() public {
        bytes32 id = _create(3, _open());
        _enter(id, alice);
        _blacklist(requester);
        vm.warp(market.getTask(id).expiryTime + DECISION + 1);
        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignRefundParked(id, requester, 3 * GROSS);
        market.refundExpired(id, 0);
        assertEq(uint8(_status(id)), uint8(ITMPCore.TaskStatus.Expired));
        _assertParkedBooks(id, 3 * GROSS);
    }

    function test_Parked_AcrossCampaignsAddUpAndClaimOnce() public {
        bytes32 first = _create(2, _open());
        bytes32 second = _create(3, _open());
        _blacklist(requester);
        _close(first);
        _close(second);
        assertEq(camp.campaignRefundOwed(requester), 5 * GROSS);
        assertEq(market.totalLiabilities(), 5 * GROSS);
        _unblacklist(requester);
        camp.claimCampaignRefund(requester);
        assertEq(usdc.balanceOf(requester), 5 * GROSS);
        assertEq(market.totalLiabilities(), 0);
        assertEq(usdc.balanceOf(address(market)), 0);
    }

    function test_Parked_ClaimRefusedWhileTheDiamondIsPaused() public {
        bytes32 id = _create(2, _open());
        _blacklist(requester);
        _close(id);
        _unblacklist(requester);
        vm.prank(owner);
        market.pause();
        vm.expectRevert();
        camp.claimCampaignRefund(requester);
        vm.prank(owner);
        market.unpause();
        camp.claimCampaignRefund(requester);
        assertEq(usdc.balanceOf(requester), 2 * GROSS);
    }
}
