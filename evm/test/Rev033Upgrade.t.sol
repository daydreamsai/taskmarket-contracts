// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { IDiamondCut } from "../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../src/interfaces/IDiamondLoupe.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { ITMPCampaign } from "../src/interfaces/ITMPCampaign.sol";
import { AdminFacet } from "../src/facets/AdminFacet.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { FacetSelectors } from "../script/lib/FacetSelectors.sol";
import { Rev033Upgrade } from "../script/upgrades/Rev033Upgrade.s.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";

/// @title Rev033UpgradeTest
/// @dev Rev033 replaces CampaignFacet and SettlementFacet and Adds six selectors to the new
///      CampaignFacet. The checks prove every campaign selector, old and new, lands on one new
///      facet, SettlementFacet reaches new bytecode, every other facet keeps its route, the Tempo
///      split cut lands the same routing, a split cut that stopped after the Add is completed onto
///      one facet, only a rev032 diamond takes the step, and a rerun sends no cut.
contract Rev033UpgradeTest is Test, DiamondTestHelper {
    uint256 internal constant OWNER_KEY = 0xA11CE;

    address internal owner;
    ITMPDiamond internal market;

    function setUp() public {
        owner = vm.addr(OWNER_KEY);
        vm.startPrank(owner);
        MockUSDC usdc = new MockUSDC();
        market = deployDiamond(owner, address(usdc), address(0xFEE0), 750);
        vm.stopPrank();
        // A rev032 diamond routes none of the rev033 selectors, and its campaign and settlement
        // facets run older code than this build's: stubs stand in for them (routing only).
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](3);
        cut[0] =
            IDiamondCut.FacetCut(address(0), IDiamondCut.FacetCutAction.Remove, FacetSelectors.selectorsAddedRev033());
        cut[1] = IDiamondCut.FacetCut(
            address(new Rev032FacetStub()),
            IDiamondCut.FacetCutAction.Replace,
            FacetSelectors.campaignFacetSelectorsRev032()
        );
        cut[2] = IDiamondCut.FacetCut(
            address(new Rev032FacetStub()),
            IDiamondCut.FacetCutAction.Replace,
            FacetSelectors.settlementFacetSelectors()
        );
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(cut, address(0), "");
        placeAtVersion(address(market), 32);

        vm.chainId(84532);
        vm.setEnv("FORGE_DEV_PRIVATE_KEY", vm.toString(OWNER_KEY));
        vm.setEnv("FORGE_DIAMOND_ADDRESS_84532", vm.toString(address(market)));
        // Process-wide: reset what a test below sets, so no test inherits it.
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
    }

    function _unchanged() internal pure returns (bytes4[][] memory sets) {
        sets = new bytes4[][](14);
        sets[0] = FacetSelectors.cutFacetSelectors();
        sets[1] = FacetSelectors.loupeFacetSelectors();
        sets[2] = FacetSelectors.adminFacetSelectors();
        sets[3] = FacetSelectors.auctionFacetSelectors();
        sets[4] = FacetSelectors.acceptFacetSelectorsRev028();
        sets[5] = FacetSelectors.ratingFacetSelectors();
        sets[6] = FacetSelectors.registryFacetSelectors();
        sets[7] = FacetSelectors.feedbackFacetSelectors();
        sets[8] = FacetSelectors.projectFacetSelectors();
        sets[9] = FacetSelectors.hookDispatchFacetSelectors();
        sets[10] = FacetSelectors.hooksV2FacetSelectors();
        sets[11] = FacetSelectors.coreFacetSelectors();
        sets[12] = FacetSelectors.evalFacetSelectors();
        sets[13] = FacetSelectors.workerFacetSelectors();
    }

    function _routes(bytes4[][] memory sets) internal view returns (address[] memory at) {
        at = new address[](sets.length);
        for (uint256 i; i < sets.length; ++i) {
            at[i] = IDiamondLoupe(address(market)).facetAddress(sets[i][0]);
        }
    }

    function _campaignFacet() internal view returns (address) {
        return IDiamondLoupe(address(market)).facetAddress(FacetSelectors.campaignFacetSelectorsRev032()[0]);
    }

    function _settlementFacet() internal view returns (address) {
        return IDiamondLoupe(address(market)).facetAddress(FacetSelectors.settlementFacetSelectors()[0]);
    }

    function _assertRev033(address campaignBefore, address settlementBefore, address[] memory unchangedBefore)
        internal
        view
    {
        IDiamondLoupe loupe = IDiamondLoupe(address(market));
        address campaign = _campaignFacet();
        assertTrue(campaign != address(0) && campaign != campaignBefore, "campaign facet replaced");
        bytes4[] memory all = FacetSelectors.campaignFacetSelectors();
        assertEq(all.length, 21, "fifteen rev032 selectors and six rev033");
        for (uint256 j; j < all.length; ++j) {
            assertEq(loupe.facetAddress(all[j]), campaign, "every campaign selector on the one new facet");
        }
        assertEq(loupe.facetFunctionSelectors(campaign).length, all.length, "the facet serves nothing else");

        address settlement = _settlementFacet();
        assertTrue(settlement != settlementBefore, "settlement facet replaced");
        bytes4[] memory st = FacetSelectors.settlementFacetSelectors();
        for (uint256 j; j < st.length; ++j) {
            assertEq(loupe.facetAddress(st[j]), settlement, "every settlement selector on the new facet");
        }

        bytes4[][] memory sets = _unchanged();
        for (uint256 i; i < sets.length; ++i) {
            for (uint256 j; j < sets[i].length; ++j) {
                assertEq(loupe.facetAddress(sets[i][j]), unchangedBefore[i], "unchanged facet keeps its route");
            }
        }
        assertEq(ITMPCampaign(address(market)).campaignRefundsParked(), 0, "new views answer");
        assertEq(ITMPCampaign(address(market)).campaignMinUnitPrice(), 100_000, "unset minimum reads 0.10");
        assertEq(AdminFacet(address(market)).diamondVersion(), 33, "diamondVersion 33");
        assertFalse(AdminFacet(address(market)).paused(), "not left paused");
    }

    function test_Upgrade_ReplacesCampaignAndSettlementAndAddsTheRev033Selectors() public {
        address campaign = _campaignFacet();
        address settlement = _settlementFacet();
        address[] memory unchanged = _routes(_unchanged());
        assertEq(IDiamondLoupe(address(market)).facetAddress(FacetSelectors.selectorsAddedRev033()[0]), address(0));
        new Rev033Upgrade().run();
        _assertRev033(campaign, settlement, unchanged);
    }

    function test_Upgrade_TempoSplitCutLandsTheSameRouting() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address campaign = _campaignFacet();
        address settlement = _settlementFacet();
        address[] memory unchanged = _routes(_unchanged());
        new Rev033Upgrade().run();
        _assertRev033(campaign, settlement, unchanged);
    }

    /// @dev A Tempo run that stopped after its first two transactions (the campaign Replace and the
    ///      Add) left the rev033 selectors routed but the version at 32. The rerun replaces them
    ///      onto its own new facet instead of adding, so all nineteen stay on one facet.
    function test_Upgrade_TempoRerunAfterAPartialSplitCutKeepsOneCampaignFacet() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address campaign = _campaignFacet();
        address settlement = _settlementFacet();
        address[] memory unchanged = _routes(_unchanged());

        Rev033Upgrade up = new Rev033Upgrade();
        IDiamondCut.FacetCut[] memory all = up.cut(address(market));
        IDiamondCut.FacetCut[] memory firstTwo = new IDiamondCut.FacetCut[](2);
        firstTwo[0] = all[0];
        firstTwo[1] = all[1];
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(firstTwo, address(0), "");
        assertTrue(up.cutLanded(address(market)));
        assertEq(AdminFacet(address(market)).diamondVersion(), 32);

        up.run();
        _assertRev033(campaign, settlement, unchanged);
    }

    /// @dev A Tempo run that sent all three entries and stopped before the version bump: the rerun
    ///      finds the old facets route nothing, sends no cut and only bumps the version.
    function test_Upgrade_TempoRerunAfterTheWholeSplitCutOnlyBumpsTheVersion() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address campaign = _campaignFacet();
        address settlement = _settlementFacet();
        address[] memory unchanged = _routes(_unchanged());

        Rev033Upgrade up = new Rev033Upgrade();
        assertFalse(up.cutComplete(address(market)));
        IDiamondCut.FacetCut[] memory all = up.cut(address(market));
        for (uint256 i; i < all.length; ++i) {
            IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
            one[0] = all[i];
            vm.prank(owner);
            IDiamondCut(address(market)).diamondCut(one, address(0), "");
        }
        assertTrue(up.cutComplete(address(market)));
        assertEq(IDiamondLoupe(address(market)).facetFunctionSelectors(campaign).length, 0, "old campaign idle");
        assertEq(IDiamondLoupe(address(market)).facetFunctionSelectors(settlement).length, 0, "old settlement idle");
        address newCampaign = _campaignFacet();
        address newSettlement = _settlementFacet();

        vm.recordLogs();
        up.run();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IDiamondCut.DiamondCut.selector, "no diamondCut sent again");
        }
        assertEq(_campaignFacet(), newCampaign);
        assertEq(_settlementFacet(), newSettlement);
        _assertRev033(campaign, settlement, unchanged);
    }

    /// @dev The step never unpauses a diamond it did not pause: a paused diamond is refused unless
    ///      FORGE_RESUME_PAUSED says the operator is resuming a stopped run.
    function test_RefusesAPausedDiamondUnlessResuming() public {
        vm.prank(owner);
        AdminFacet(address(market)).pause();
        Rev033Upgrade up = new Rev033Upgrade();
        vm.expectRevert(
            "Rev033Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        up.run();
        assertEq(AdminFacet(address(market)).diamondVersion(), 32);

        vm.setEnv("FORGE_RESUME_PAUSED", "true");
        address campaign = _campaignFacet();
        address settlement = _settlementFacet();
        address[] memory unchanged = _routes(_unchanged());
        up.run();
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        _assertRev033(campaign, settlement, unchanged);
    }

    /// @dev FORGE_KEEP_PAUSED leaves the diamond paused at 33 for the verify reads; a rerun then
    ///      refuses the paused diamond instead of unpausing it, so only the owner's unpause ends it.
    function test_KeepPausedLeavesItPausedAndARerunDoesNotUnpause() public {
        vm.setEnv("FORGE_KEEP_PAUSED", "true");
        new Rev033Upgrade().run();
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
        assertEq(AdminFacet(address(market)).diamondVersion(), 33);
        assertTrue(AdminFacet(address(market)).paused());
        Rev033Upgrade up = new Rev033Upgrade();
        vm.expectRevert(
            "Rev033Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        up.run();
        assertTrue(AdminFacet(address(market)).paused());
    }

    function test_CutIsSplitOnTempoOnly() public {
        Rev033Upgrade up = new Rev033Upgrade();
        assertTrue(up.splitCut(4217));
        assertTrue(up.splitCut(42431));
        assertFalse(up.splitCut(8453));
        assertFalse(up.splitCut(84532));
    }

    function test_EachCutEntryStaysFarUnderTempoCap() public {
        IDiamondCut.FacetCut[] memory all = new Rev033Upgrade().cut(address(market));
        uint256 worst;
        for (uint256 i = 0; i < all.length; i++) {
            IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
            one[0] = all[i];
            uint256 g = gasleft();
            vm.prank(owner);
            IDiamondCut(address(market)).diamondCut(one, address(0), "");
            uint256 used = g - gasleft();
            if (used > worst) worst = used;
        }
        emit log_named_uint("  largest entry gas", worst);
        assertLt(worst, 8_000_000, "one entry must stay well under Tempo's per-transaction cap");
    }

    function test_RerunAtRev033SendsNoCut() public {
        new Rev033Upgrade().run();
        address facet = _campaignFacet();
        vm.recordLogs();
        new Rev033Upgrade().run();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IDiamondCut.DiamondCut.selector, "no diamondCut sent again");
        }
        assertEq(_campaignFacet(), facet);
        assertEq(AdminFacet(address(market)).diamondVersion(), 33);
        assertFalse(AdminFacet(address(market)).paused());
    }

    function test_RevertsUnlessAtRev032() public {
        placeAtVersion(address(market), 31);
        Rev033Upgrade up = new Rev033Upgrade();
        vm.expectRevert("Rev033Upgrade: diamond is not at rev032");
        up.run();
    }
}

/// @dev Stands in for a rev032 facet: code that is not this build's CampaignFacet or SettlementFacet.
contract Rev032FacetStub {
    function rev032Stub() external pure returns (bool) {
        return true;
    }
}
