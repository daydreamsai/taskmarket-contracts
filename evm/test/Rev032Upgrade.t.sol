// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { IDiamondCut } from "../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../src/interfaces/IDiamondLoupe.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { ITMPCampaign } from "../src/interfaces/ITMPCampaign.sol";
import { AdminFacet } from "../src/facets/AdminFacet.sol";
import { CampaignFacet } from "../src/facets/CampaignFacet.sol";
import { LibCampaign } from "../src/libraries/LibCampaign.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { FacetSelectors } from "../script/lib/FacetSelectors.sol";
import { CampaignBatchCap } from "../script/lib/CampaignBatchCap.sol";
import { Rev032Upgrade } from "../script/upgrades/Rev032Upgrade.s.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";

/// @title Rev032UpgradeTest
/// @dev Rev032 Adds CampaignFacet and replaces CoreFacet, EvaluatorFacet, SettlementFacet and
///      WorkerFacet. The checks prove the campaign selectors land on one new facet, each replaced
///      facet's selectors reach new bytecode, every other facet keeps its route, Tempo gets its batch
///      cap through the split cut, only a rev031 diamond takes the step, and a rerun sends no cut.
contract Rev032UpgradeTest is Test, DiamondTestHelper {
    uint256 internal constant OWNER_KEY = 0xA11CE;

    address internal owner;
    ITMPDiamond internal market;

    function setUp() public {
        owner = vm.addr(OWNER_KEY);
        vm.startPrank(owner);
        MockUSDC usdc = new MockUSDC();
        market = deployDiamond(owner, address(usdc), address(0xFEE0), 750);
        vm.stopPrank();
        // A rev031 diamond routes none of the campaign selectors, rev033's included.
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut(
            address(0), IDiamondCut.FacetCutAction.Remove, FacetSelectors.campaignFacetSelectors()
        );
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(cut, address(0), "");
        placeAtVersion(address(market), 31);

        vm.chainId(84532);
        vm.setEnv("FORGE_DEV_PRIVATE_KEY", vm.toString(OWNER_KEY));
        vm.setEnv("FORGE_DIAMOND_ADDRESS_84532", vm.toString(address(market)));
    }

    function _replaced() internal pure returns (bytes4[][] memory sets) {
        sets = new bytes4[][](4);
        sets[0] = FacetSelectors.coreFacetSelectors();
        sets[1] = FacetSelectors.evalFacetSelectors();
        sets[2] = FacetSelectors.settlementFacetSelectors();
        sets[3] = FacetSelectors.workerFacetSelectors();
    }

    function _unchanged() internal pure returns (bytes4[][] memory sets) {
        sets = new bytes4[][](11);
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
    }

    function _routes(bytes4[][] memory sets) internal view returns (address[] memory at) {
        at = new address[](sets.length);
        for (uint256 i; i < sets.length; ++i) {
            at[i] = IDiamondLoupe(address(market)).facetAddress(sets[i][0]);
        }
    }

    function _assertRev032(address[] memory replacedBefore, address[] memory unchangedBefore, uint256 cap)
        internal
        view
    {
        IDiamondLoupe loupe = IDiamondLoupe(address(market));
        bytes4[][] memory sets = _replaced();
        assertEq(sets[0].length, 14, "core selectors");
        assertEq(sets[1].length, 6, "evaluator selectors");
        assertEq(sets[2].length, 9, "settlement selectors");
        assertEq(sets[3].length, 6, "worker selectors");
        assertEq(FacetSelectors.selectorsAddedRev032().length, 15, "campaign selectors");
        for (uint256 i; i < sets.length; ++i) {
            assertEq(loupe.facetFunctionSelectors(replacedBefore[i]).length, 0, "old facet routes nothing");
            address after_ = loupe.facetAddress(sets[i][0]);
            assertNotEq(after_, replacedBefore[i], "facet replaced");
            for (uint256 j; j < sets[i].length; ++j) {
                assertEq(loupe.facetAddress(sets[i][j]), after_, "every selector on the new facet");
            }
        }
        sets = _unchanged();
        for (uint256 i; i < sets.length; ++i) {
            for (uint256 j; j < sets[i].length; ++j) {
                assertEq(loupe.facetAddress(sets[i][j]), unchangedBefore[i], "unchanged facet keeps its route");
            }
        }
        bytes4[] memory added = FacetSelectors.selectorsAddedRev032();
        address campaign = loupe.facetAddress(added[0]);
        assertTrue(campaign != address(0), "campaign facet routed");
        for (uint256 j; j < added.length; ++j) {
            assertEq(loupe.facetAddress(added[j]), campaign, "every campaign selector on one facet");
        }
        assertEq(ITMPCampaign(address(market)).maxCampaignBatch(), cap);
        assertEq(AdminFacet(address(market)).diamondVersion(), 32, "diamondVersion 32");
        assertFalse(AdminFacet(address(market)).paused(), "not left paused");
    }

    function test_Upgrade_AddsCampaignAndReplacesTheChangedFacets() public {
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        new Rev032Upgrade().run();
        _assertRev032(replaced, unchanged, LibCampaign.MAX_CAMPAIGN_BATCH);
    }

    function test_Upgrade_TempoSplitCutSetsTheTempoCap() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        new Rev032Upgrade().run();
        _assertRev032(replaced, unchanged, CampaignBatchCap.TEMPO_MAX_CAMPAIGN_BATCH);
    }

    function test_CutIsSplitOnTempoOnly() public {
        Rev032Upgrade up = new Rev032Upgrade();
        assertTrue(up.splitCut(4217));
        assertTrue(up.splitCut(42431));
        assertFalse(up.splitCut(8453));
        assertFalse(up.splitCut(84532));
    }

    function test_EachCutEntryStaysFarUnderTempoCap() public {
        IDiamondCut.FacetCut[] memory all = new Rev032Upgrade().cut();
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

    function test_RerunAtRev032SendsNoCut() public {
        new Rev032Upgrade().run();
        address facet = IDiamondLoupe(address(market)).facetAddress(FacetSelectors.selectorsAddedRev032()[0]);
        vm.recordLogs();
        new Rev032Upgrade().run();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IDiamondCut.DiamondCut.selector, "no diamondCut sent again");
        }
        assertEq(IDiamondLoupe(address(market)).facetAddress(FacetSelectors.selectorsAddedRev032()[0]), facet);
        assertEq(AdminFacet(address(market)).diamondVersion(), 32);
        assertFalse(AdminFacet(address(market)).paused());
    }

    function test_RevertsUnlessAtRev031() public {
        placeAtVersion(address(market), 30);
        Rev032Upgrade up = new Rev032Upgrade();
        vm.expectRevert("Rev032Upgrade: diamond is not at rev031");
        up.run();
    }

    function test_RefusesADiamondPausedAtRev031() public {
        vm.prank(owner);
        AdminFacet(address(market)).pause();
        Rev032Upgrade up = new Rev032Upgrade();
        vm.expectRevert("Rev032Upgrade: diamond is paused at rev031, find out why before cutting");
        up.run();
        assertTrue(AdminFacet(address(market)).paused(), "still paused");
        assertEq(AdminFacet(address(market)).diamondVersion(), 31, "no cut sent");
    }

    function test_ResumesAPausedPartialRunOnTempo() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        IDiamondCut.FacetCut[] memory add = new IDiamondCut.FacetCut[](1);
        add[0] = IDiamondCut.FacetCut(
            address(new CampaignFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.selectorsAddedRev032()
        );
        vm.startPrank(owner);
        AdminFacet(address(market)).pause();
        IDiamondCut(address(market)).diamondCut(add, address(0), "");
        vm.stopPrank();
        assertEq(AdminFacet(address(market)).diamondVersion(), 31, "still rev031");

        new Rev032Upgrade().run();
        _assertRev032(replaced, unchanged, CampaignBatchCap.TEMPO_MAX_CAMPAIGN_BATCH);
    }
}
