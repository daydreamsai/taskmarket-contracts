// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { IDiamondCut } from "../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../src/interfaces/IDiamondLoupe.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { ITMPBackupEvaluator } from "../src/interfaces/ITMPBackupEvaluator.sol";
import { AdminFacet } from "../src/facets/AdminFacet.sol";
import { BackupEvaluatorFacet } from "../src/facets/BackupEvaluatorFacet.sol";
import { EvaluatorFacet } from "../src/facets/EvaluatorFacet.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { FacetSelectors } from "../script/lib/FacetSelectors.sol";
import { Rev035Upgrade } from "../script/upgrades/Rev035Upgrade.s.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";

/// @title Rev035UpgradeTest
/// @dev Rev035 replaces EvaluatorFacet with its current selector set and Adds BackupEvaluatorFacet.
///      The checks prove both land on facets running this build's code, every other facet keeps
///      its route, the Tempo split cut lands the same routing, a partial run resumes, only a rev034
///      diamond takes the step, a paused diamond is refused unless resuming, a rerun sends no cut and
///      never pauses a live diamond, and the owner's switch stays off.
contract Rev035UpgradeTest is Test, DiamondTestHelper {
    uint256 internal constant OWNER_KEY = 0xA11CE;

    address internal owner;
    ITMPDiamond internal market;

    function setUp() public {
        owner = vm.addr(OWNER_KEY);
        vm.startPrank(owner);
        MockUSDC usdc = new MockUSDC();
        market = deployDiamond(owner, address(usdc), address(0xFEE0), 750);
        vm.stopPrank();
        // A rev034 diamond: EvaluatorFacet runs older code (a stub stands in, routing only) and
        // BackupEvaluatorFacet is not routed.
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](2);
        cut[0] = IDiamondCut.FacetCut(
            address(new Rev034FacetStub()), IDiamondCut.FacetCutAction.Replace, FacetSelectors.evalFacetSelectors()
        );
        cut[1] =
            IDiamondCut.FacetCut(address(0), IDiamondCut.FacetCutAction.Remove, FacetSelectors.selectorsAddedRev035());
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(cut, address(0), "");
        placeAtVersion(address(market), 34);

        vm.chainId(84532);
        vm.setEnv("FORGE_DEV_PRIVATE_KEY", vm.toString(OWNER_KEY));
        vm.setEnv("FORGE_DIAMOND_ADDRESS_84532", vm.toString(address(market)));
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
    }

    function _unchanged() internal pure returns (bytes4[][] memory sets) {
        sets = new bytes4[][](15);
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
        sets[11] = FacetSelectors.settlementFacetSelectors();
        sets[12] = FacetSelectors.workerFacetSelectors();
        sets[13] = FacetSelectors.campaignFacetSelectors();
        sets[14] = FacetSelectors.registryFacetSelectors();
    }

    function _routes(bytes4[][] memory sets) internal view returns (address[] memory at) {
        at = new address[](sets.length);
        for (uint256 i; i < sets.length; ++i) {
            at[i] = IDiamondLoupe(address(market)).facetAddress(sets[i][0]);
        }
    }

    function _assertOnOneFacet(bytes4[] memory set, bytes32 codehash) internal view {
        IDiamondLoupe loupe = IDiamondLoupe(address(market));
        address facet = loupe.facetAddress(set[0]);
        assertTrue(facet != address(0) && facet.codehash == codehash, "this build's code");
        for (uint256 j; j < set.length; ++j) {
            assertEq(loupe.facetAddress(set[j]), facet, "every selector of the set on the one facet");
        }
        assertEq(loupe.facetFunctionSelectors(facet).length, set.length, "the facet serves nothing else");
    }

    function _assertRev035(address[] memory unchangedBefore) internal view {
        _assertOnOneFacet(FacetSelectors.evalFacetSelectors(), keccak256(type(EvaluatorFacet).runtimeCode));
        _assertOnOneFacet(FacetSelectors.selectorsAddedRev035(), keccak256(type(BackupEvaluatorFacet).runtimeCode));
        bytes4[][] memory sets = _unchanged();
        IDiamondLoupe loupe = IDiamondLoupe(address(market));
        for (uint256 i; i < sets.length; ++i) {
            for (uint256 j; j < sets[i].length; ++j) {
                assertEq(loupe.facetAddress(sets[i][j]), unchangedBefore[i], "unchanged facet keeps its route");
            }
        }
        assertEq(AdminFacet(address(market)).diamondVersion(), 35, "diamondVersion 35");
        assertFalse(AdminFacet(address(market)).paused(), "not left paused");
        assertFalse(ITMPBackupEvaluator(address(market)).backupEvaluatorEnabled(), "switch stays off");
    }

    function _cutsIn(Vm.Log[] memory logs) internal pure returns (uint256 cuts) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IDiamondCut.DiamondCut.selector) cuts++;
        }
    }

    function _useTempo() internal {
        vm.chainId(42431);
        vm.setEnv("FORGE_DIAMOND_ADDRESS_42431", vm.toString(address(market)));
    }

    function test_Upgrade_ReplacesEvaluatorAddsBackupAndKeepsEveryOtherRoute() public {
        address[] memory unchanged = _routes(_unchanged());
        vm.recordLogs();
        new Rev035Upgrade().run();
        assertEq(_cutsIn(vm.getRecordedLogs()), 1, "one diamondCut");
        _assertRev035(unchanged);
    }

    function test_Upgrade_TempoSplitCutLandsTheSameRouting() public {
        _useTempo();
        address[] memory unchanged = _routes(_unchanged());
        vm.recordLogs();
        new Rev035Upgrade().run();
        assertEq(_cutsIn(vm.getRecordedLogs()), 2, "one diamondCut per entry");
        _assertRev035(unchanged);
    }

    /// @dev A run that stopped after the Add leaves the version at 34: the rerun sends only the
    ///      Replace.
    function test_Upgrade_RerunAfterOnlyTheAddLandedSendsTheReplace() public {
        _useTempo();
        address[] memory unchanged = _routes(_unchanged());
        Rev035Upgrade up = new Rev035Upgrade();
        IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
        one[0] = up.cut()[1];
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(one, address(0), "");
        assertFalse(up.cutComplete(address(market)));
        IDiamondCut.FacetCut[] memory todo = up.pendingCut(address(market));
        assertEq(todo.length, 1);
        assertEq(uint8(todo[0].action), uint8(IDiamondCut.FacetCutAction.Replace));
        vm.recordLogs();
        up.run();
        assertEq(_cutsIn(vm.getRecordedLogs()), 1, "only the Replace");
        _assertRev035(unchanged);
    }

    /// @dev A run that stopped after the Replace leaves the backup selectors unrouted: the rerun
    ///      sends only the Add.
    function test_Upgrade_RerunAfterOnlyTheReplaceLandedSendsTheAdd() public {
        address[] memory unchanged = _routes(_unchanged());
        Rev035Upgrade up = new Rev035Upgrade();
        IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
        one[0] = up.cut()[0];
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(one, address(0), "");
        IDiamondCut.FacetCut[] memory todo = up.pendingCut(address(market));
        assertEq(todo.length, 1);
        assertEq(uint8(todo[0].action), uint8(IDiamondCut.FacetCutAction.Add));
        up.run();
        _assertRev035(unchanged);
    }

    /// @dev The backup selectors routed to code from another build are Replaced, since the diamond
    ///      refuses to Add a routed selector.
    function test_Upgrade_ReplacesABackupFacetFromAnotherBuild() public {
        address[] memory unchanged = _routes(_unchanged());
        IDiamondCut.FacetCut[] memory stub = new IDiamondCut.FacetCut[](1);
        stub[0] = IDiamondCut.FacetCut(
            address(new Rev034FacetStub()), IDiamondCut.FacetCutAction.Add, FacetSelectors.selectorsAddedRev035()
        );
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(stub, address(0), "");
        Rev035Upgrade up = new Rev035Upgrade();
        IDiamondCut.FacetCut[] memory todo = up.pendingCut(address(market));
        assertEq(todo.length, 2);
        assertEq(uint8(todo[1].action), uint8(IDiamondCut.FacetCutAction.Replace));
        up.run();
        _assertRev035(unchanged);
    }

    function test_Upgrade_RerunAfterTheWholeCutOnlyBumpsTheVersion() public {
        address[] memory unchanged = _routes(_unchanged());
        Rev035Upgrade up = new Rev035Upgrade();
        IDiamondCut.FacetCut[] memory all = up.cut();
        vm.prank(owner);
        IDiamondCut(address(market)).diamondCut(all, address(0), "");
        assertTrue(up.cutComplete(address(market)));
        assertEq(AdminFacet(address(market)).diamondVersion(), 34);
        vm.recordLogs();
        up.run();
        assertEq(_cutsIn(vm.getRecordedLogs()), 0, "no diamondCut sent");
        _assertRev035(unchanged);
    }

    function test_RefusesAPausedDiamondUnlessResuming() public {
        vm.prank(owner);
        AdminFacet(address(market)).pause();
        Rev035Upgrade up = new Rev035Upgrade();
        vm.expectRevert(
            "Rev035Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        up.run();
        assertEq(AdminFacet(address(market)).diamondVersion(), 34);

        vm.setEnv("FORGE_RESUME_PAUSED", "true");
        address[] memory unchanged = _routes(_unchanged());
        up.run();
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        _assertRev035(unchanged);
    }

    function test_KeepPausedLeavesItPausedAndARerunDoesNotUnpause() public {
        vm.setEnv("FORGE_KEEP_PAUSED", "true");
        new Rev035Upgrade().run();
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
        assertEq(AdminFacet(address(market)).diamondVersion(), 35);
        assertTrue(AdminFacet(address(market)).paused());
        Rev035Upgrade up = new Rev035Upgrade();
        vm.expectRevert(
            "Rev035Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        up.run();
        assertTrue(AdminFacet(address(market)).paused());
    }

    function test_CutIsSplitOnTempoOnly() public {
        Rev035Upgrade up = new Rev035Upgrade();
        assertTrue(up.splitCut(4217));
        assertTrue(up.splitCut(42431));
        assertFalse(up.splitCut(8453));
        assertFalse(up.splitCut(84532));
    }

    function test_EachCutEntryStaysFarUnderTempoCap() public {
        IDiamondCut.FacetCut[] memory all = new Rev035Upgrade().cut();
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

    function test_RerunAtRev035SendsNoCut() public {
        new Rev035Upgrade().run();
        address facet = IDiamondLoupe(address(market)).facetAddress(FacetSelectors.selectorsAddedRev035()[0]);
        vm.recordLogs();
        new Rev035Upgrade().run();
        assertEq(_cutsIn(vm.getRecordedLogs()), 0, "no diamondCut sent");
        assertEq(IDiamondLoupe(address(market)).facetAddress(FacetSelectors.selectorsAddedRev035()[0]), facet);
        assertEq(AdminFacet(address(market)).diamondVersion(), 35);
        assertFalse(AdminFacet(address(market)).paused());
    }

    function test_RerunAtRev035NeverPausesALiveDiamond() public {
        new Rev035Upgrade().run();
        vm.expectCall(address(market), abi.encodeWithSelector(AdminFacet.pause.selector), 0);
        vm.expectCall(address(market), abi.encodeWithSelector(AdminFacet.unpause.selector), 0);
        new Rev035Upgrade().run();
        assertFalse(AdminFacet(address(market)).paused());
    }

    function test_ResumeAtRev035UnpausesAKeptPausedDiamond() public {
        vm.setEnv("FORGE_KEEP_PAUSED", "true");
        new Rev035Upgrade().run();
        vm.setEnv("FORGE_KEEP_PAUSED", "false");
        assertTrue(AdminFacet(address(market)).paused());
        vm.setEnv("FORGE_RESUME_PAUSED", "true");
        new Rev035Upgrade().run();
        vm.setEnv("FORGE_RESUME_PAUSED", "false");
        assertFalse(AdminFacet(address(market)).paused());
        assertEq(AdminFacet(address(market)).diamondVersion(), 35);
    }

    function test_RevertsUnlessAtRev034() public {
        placeAtVersion(address(market), 33);
        Rev035Upgrade up = new Rev035Upgrade();
        vm.expectRevert("Rev035Upgrade: diamond is not at rev034");
        up.run();
    }
}

/// @dev Stands in for a facet that is not this build's.
contract Rev034FacetStub {
    function rev034Stub() external pure returns (bool) {
        return true;
    }
}
