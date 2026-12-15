// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { IDiamondCut } from "../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../src/interfaces/IDiamondLoupe.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { AdminFacet } from "../src/facets/AdminFacet.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { FacetSelectors } from "../script/lib/FacetSelectors.sol";
import { Rev034Upgrade } from "../script/upgrades/Rev034Upgrade.s.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";

/// @title Rev034UpgradeTest
/// @dev Rev034 replaces SettlementFacet, WorkerFacet, EvaluatorFacet, CampaignFacet and RegistryFacet, each with
///      its current selector set. The checks prove each set lands on one new facet, every other
///      facet keeps its route, the Tempo split cut lands the same routing, only a rev033 diamond
///      takes the step, a paused diamond is refused unless resuming, and a rerun sends no cut.
contract Rev034UpgradeTest is Test, DiamondTestHelper {
    uint256 internal constant OWNER_KEY = 0xA11CE;

    address internal owner;
    ITMPDiamond internal market;

    function setUp() public {
        owner = vm.addr(OWNER_KEY);
        vm.startPrank(owner);
        MockUSDC usdc = new MockUSDC();
        market = deployDiamond(owner, address(usdc), address(0xFEE0), 750);
        vm.stopPrank();
        // A rev033 diamond's four facets run older code than this build's: a stub per facet stands
        // in for them (routing only).
        bytes4[][] memory sets = _replaced();
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](sets.length);
        for (uint256 i; i < sets.length; ++i) {
            cut[i] = IDiamondCut.FacetCut(address(new Rev033FacetStub()), IDiamondCut.FacetCutAction.Replace, sets[i]);
        }
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(cut, address(0), "");
        placeAtVersion(address(market), 33);

        vm.chainId(84532);
        vm.setEnv("FORGE_DEV_PRIVATE_KEY", vm.toString(OWNER_KEY));
        vm.setEnv("FORGE_DIAMOND_ADDRESS_84532", vm.toString(address(market)));
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
    }

    function _replaced() internal pure returns (bytes4[][] memory sets) {
        sets = new bytes4[][](5);
        sets[0] = FacetSelectors.settlementFacetSelectors();
        sets[1] = FacetSelectors.workerFacetSelectors();
        sets[2] = FacetSelectors.evalFacetSelectors();
        sets[3] = FacetSelectors.campaignFacetSelectors();
        sets[4] = FacetSelectors.registryFacetSelectors();
    }

    function _unchanged() internal pure returns (bytes4[][] memory sets) {
        sets = new bytes4[][](11);
        sets[0] = FacetSelectors.cutFacetSelectors();
        sets[1] = FacetSelectors.loupeFacetSelectors();
        sets[2] = FacetSelectors.adminFacetSelectors();
        sets[3] = FacetSelectors.auctionFacetSelectors();
        sets[4] = FacetSelectors.acceptFacetSelectorsRev028();
        sets[5] = FacetSelectors.ratingFacetSelectors();
        sets[6] = FacetSelectors.feedbackFacetSelectors();
        sets[7] = FacetSelectors.projectFacetSelectors();
        sets[8] = FacetSelectors.hookDispatchFacetSelectors();
        sets[9] = FacetSelectors.hooksV2FacetSelectors();
        sets[10] = FacetSelectors.coreFacetSelectors();
    }

    function _routes(bytes4[][] memory sets) internal view returns (address[] memory at) {
        at = new address[](sets.length);
        for (uint256 i; i < sets.length; ++i) {
            at[i] = IDiamondLoupe(address(market)).facetAddress(sets[i][0]);
        }
    }

    function _assertRev034(address[] memory replacedBefore, address[] memory unchangedBefore) internal view {
        IDiamondLoupe loupe = IDiamondLoupe(address(market));
        bytes4[][] memory sets = _replaced();
        for (uint256 i; i < sets.length; ++i) {
            address facet = loupe.facetAddress(sets[i][0]);
            assertTrue(facet != address(0) && facet != replacedBefore[i], "facet replaced");
            for (uint256 j; j < sets[i].length; ++j) {
                assertEq(loupe.facetAddress(sets[i][j]), facet, "every selector of the set on the one new facet");
            }
            assertEq(loupe.facetFunctionSelectors(facet).length, sets[i].length, "the facet serves nothing else");
        }
        sets = _unchanged();
        for (uint256 i; i < sets.length; ++i) {
            for (uint256 j; j < sets[i].length; ++j) {
                assertEq(loupe.facetAddress(sets[i][j]), unchangedBefore[i], "unchanged facet keeps its route");
            }
        }
        assertEq(AdminFacet(address(market)).diamondVersion(), 34, "diamondVersion 34");
        assertFalse(AdminFacet(address(market)).paused(), "not left paused");
    }

    function _assertNoCut() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IDiamondCut.DiamondCut.selector, "no diamondCut sent");
        }
    }

    function test_Upgrade_ReplacesTheFiveFacetsAndKeepsEveryOtherRoute() public {
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        new Rev034Upgrade().run();
        _assertRev034(replaced, unchanged);
    }

    function test_Upgrade_TempoSplitCutLandsTheSameRouting() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        vm.recordLogs();
        new Rev034Upgrade().run();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 cuts;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IDiamondCut.DiamondCut.selector) cuts++;
        }
        assertEq(cuts, 5, "one diamondCut per Replace");
        _assertRev034(replaced, unchanged);
    }

    /// @dev A Tempo run that stopped part way leaves the version at 33: the rerun resends the
    ///      Replaces onto new facets and lands the same routing.
    function test_Upgrade_TempoRerunAfterAPartialSplitCut() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        Rev034Upgrade up = new Rev034Upgrade();
        IDiamondCut.FacetCut[] memory all = up.cut();
        IDiamondCut.FacetCut[] memory firstTwo = new IDiamondCut.FacetCut[](2);
        firstTwo[0] = all[0];
        firstTwo[1] = all[1];
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(firstTwo, address(0), "");
        assertFalse(up.cutComplete(address(market)));
        up.run();
        _assertRev034(replaced, unchanged);
    }

    function test_Upgrade_TempoRerunAfterTheWholeSplitCutOnlyBumpsTheVersion() public {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        Rev034Upgrade up = new Rev034Upgrade();
        IDiamondCut.FacetCut[] memory all = up.cut();
        for (uint256 i; i < all.length; ++i) {
            IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
            one[0] = all[i];
            vm.prank(owner);
            IDiamondCut(address(market)).diamondCut(one, address(0), "");
        }
        assertTrue(up.cutComplete(address(market)));
        assertEq(AdminFacet(address(market)).diamondVersion(), 33);
        vm.recordLogs();
        up.run();
        _assertNoCut();
        _assertRev034(replaced, unchanged);
    }

    function test_RefusesAPausedDiamondUnlessResuming() public {
        vm.prank(owner);
        AdminFacet(address(market)).pause();
        Rev034Upgrade up = new Rev034Upgrade();
        vm.expectRevert(
            "Rev034Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        up.run();
        assertEq(AdminFacet(address(market)).diamondVersion(), 33);

        vm.setEnv("FORGE_RESUME_PAUSED", "true");
        address[] memory replaced = _routes(_replaced());
        address[] memory unchanged = _routes(_unchanged());
        up.run();
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        _assertRev034(replaced, unchanged);
    }

    function test_KeepPausedLeavesItPausedAndARerunDoesNotUnpause() public {
        vm.setEnv("FORGE_KEEP_PAUSED", "true");
        new Rev034Upgrade().run();
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
        assertEq(AdminFacet(address(market)).diamondVersion(), 34);
        assertTrue(AdminFacet(address(market)).paused());
        Rev034Upgrade up = new Rev034Upgrade();
        vm.expectRevert(
            "Rev034Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        up.run();
        assertTrue(AdminFacet(address(market)).paused());
    }

    function test_CutIsSplitOnTempoOnly() public {
        Rev034Upgrade up = new Rev034Upgrade();
        assertTrue(up.splitCut(4217));
        assertTrue(up.splitCut(42431));
        assertFalse(up.splitCut(8453));
        assertFalse(up.splitCut(84532));
    }

    function test_EachCutEntryStaysFarUnderTempoCap() public {
        IDiamondCut.FacetCut[] memory all = new Rev034Upgrade().cut();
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

    function test_RerunAtRev034SendsNoCut() public {
        new Rev034Upgrade().run();
        address facet = IDiamondLoupe(address(market)).facetAddress(FacetSelectors.settlementFacetSelectors()[0]);
        vm.recordLogs();
        new Rev034Upgrade().run();
        _assertNoCut();
        assertEq(IDiamondLoupe(address(market)).facetAddress(FacetSelectors.settlementFacetSelectors()[0]), facet);
        assertEq(AdminFacet(address(market)).diamondVersion(), 34);
        assertFalse(AdminFacet(address(market)).paused());
    }

    function test_RerunAtRev034NeverPausesALiveDiamond() public {
        new Rev034Upgrade().run();
        vm.expectCall(address(market), abi.encodeWithSelector(AdminFacet.pause.selector), 0);
        vm.expectCall(address(market), abi.encodeWithSelector(AdminFacet.unpause.selector), 0);
        new Rev034Upgrade().run();
        assertFalse(AdminFacet(address(market)).paused());
    }

    function test_ResumeAtRev034UnpausesAKeptPausedDiamond() public {
        vm.setEnv("FORGE_KEEP_PAUSED", "true");
        new Rev034Upgrade().run();
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
        assertTrue(AdminFacet(address(market)).paused());
        vm.setEnv("FORGE_RESUME_PAUSED", "true");
        new Rev034Upgrade().run();
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        assertFalse(AdminFacet(address(market)).paused());
        assertEq(AdminFacet(address(market)).diamondVersion(), 34);
    }

    function test_RefusesAt34WithoutThisBuildsCodeAndNeverUnpauses() public {
        placeAtVersion(address(market), 34);
        vm.prank(owner);
        AdminFacet(address(market)).pause();
        vm.setEnv("FORGE_RESUME_PAUSED", "true");
        Rev034Upgrade up = new Rev034Upgrade();
        vm.expectRevert("Rev034Upgrade: diamond reads 34 but this build's rev034 code is not routed");
        up.run();
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        assertTrue(AdminFacet(address(market)).paused(), "left paused");
    }

    function test_RevertsUnlessAtRev033() public {
        placeAtVersion(address(market), 32);
        Rev034Upgrade up = new Rev034Upgrade();
        vm.expectRevert("Rev034Upgrade: diamond is not at rev033");
        up.run();
    }
}

/// @dev Stands in for a rev033 facet: code that is not this build's.
contract Rev033FacetStub {
    function rev033Stub() external pure returns (bool) {
        return true;
    }
}
