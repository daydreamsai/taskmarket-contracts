// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { IDiamondCut } from "../../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../../src/interfaces/IDiamondLoupe.sol";
import { AdminFacet } from "../../src/facets/AdminFacet.sol";
import { BackupEvaluatorFacet } from "../../src/facets/BackupEvaluatorFacet.sol";
import { EvaluatorFacet } from "../../src/facets/EvaluatorFacet.sol";
import { DeployTarget } from "../lib/DeployTarget.sol";
import { FacetSelectors } from "../lib/FacetSelectors.sol";

/// @title Rev035Upgrade -- a task's backup evaluator takes the seat once when its evaluator times out
/// @dev See packages/contracts/docs/specs/erc8195/rev035-backup-evaluator.md.
///      Replaces EvaluatorFacet (evaluatorTimeout checks and settles through the new facet, assignEvaluator
///      refuses the stored backup, the evaluator fee leaves out a promoted forfeit) with its current
///      selector set, and Adds BackupEvaluatorFacet. AppStorage gains three fields at its end; the
///      owner's switch reads off, so nothing changes for any task until the owner turns it on. The
///      diamond is paused across the cut, and the version is set to 35 after it. A fresh deploy
///      stamps 35 (LibRevision.CURRENT_REVISION).
/// @dev Required env vars:
///      FORGE_DEV_PRIVATE_KEY        -- owner key (must match Diamond owner)
///      FORGE_DIAMOND_ADDRESS_<chain> -- Diamond proxy on the target chain
///      FORGE_KEEP_PAUSED            -- optional; true leaves the diamond paused after the run
///      FORGE_RESUME_PAUSED          -- optional; true lets the run start on a paused diamond, to
///                                      resume a run that stopped part way. Without it a paused
///                                      diamond is refused, so the run never unpauses a diamond
///                                      someone else paused.
/// @dev Usage:
///      make upgrade 84532 rev035
contract Rev035Upgrade is Script {
    uint256 internal constant EXPECTED_PRE_VERSION = 34;
    uint256 internal constant TARGET_VERSION = 35;

    function run() external {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address diamond = DeployTarget.diamondFor(vm);

        uint256 currentVersion = AdminFacet(diamond).diamondVersion();
        require(
            currentVersion == EXPECTED_PRE_VERSION || currentVersion == TARGET_VERSION,
            "Rev035Upgrade: diamond is not at rev034"
        );
        bool paused = AdminFacet(diamond).paused();
        require(
            !paused || vm.envOr("FORGE_RESUME_PAUSED", false),
            "Rev035Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        bool pending = currentVersion != TARGET_VERSION;
        bool keepPaused = vm.envOr("FORGE_KEEP_PAUSED", false);

        vm.startBroadcast(ownerKey);
        // Resumable: a rerun sends only the entries not yet on the diamond with this build's code,
        // and one after the whole cut landed only bumps the version. A rerun at rev035 never pauses.
        // pendingCut deploys the new facets, so it runs inside the broadcast.
        if (!paused && pending) AdminFacet(diamond).pause();
        IDiamondCut.FacetCut[] memory todo = pending ? pendingCut(diamond) : new IDiamondCut.FacetCut[](0);
        if (todo.length != 0) {
            if (splitCut(block.chainid)) {
                for (uint256 i = 0; i < todo.length; i++) {
                    IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
                    one[0] = todo[i];
                    IDiamondCut(diamond).diamondCut(one, address(0), "");
                }
            } else {
                IDiamondCut(diamond).diamondCut(todo, address(0), "");
            }
        }
        if (pending) AdminFacet(diamond).setDiamondVersion(TARGET_VERSION);
        if (!keepPaused && (pending || paused)) AdminFacet(diamond).unpause();
        vm.stopBroadcast();

        if (todo.length != 0) {
            console.log("cut sent, entries:", todo.length);
        } else if (pending) {
            console.log("cut already on the diamond, skipped; version bumped");
        } else if (cutComplete(diamond)) {
            console.log("diamond already at rev035 with this build's code; nothing sent");
        } else {
            console.log(
                "WARNING: diamond reads 35 but this build's rev035 code is not routed; check the routing by hand"
            );
        }
        console.log("Rev035 upgrade complete. Diamond:", diamond);
        console.log(
            "EvaluatorFacet:       ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.evalFacetSelectors()[0])
        );
        console.log(
            "BackupEvaluatorFacet: ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.selectorsAddedRev035()[0])
        );
        console.log("diamondVersion:       ", TARGET_VERSION);
    }

    /// @notice Whether the cut goes out as one transaction per facet entry on `chainId`, as on Tempo
    ///         at rev031 to rev034.
    function splitCut(uint256 chainId) public pure returns (bool) {
        return chainId == 4217 || chainId == 42431;
    }

    /// @notice Whether both entries are on `diamond`: each facet's selectors on one facet running
    ///         this build's code.
    function cutComplete(address diamond) public view returns (bool) {
        return _onOneFacet(diamond, FacetSelectors.evalFacetSelectors(), keccak256(type(EvaluatorFacet).runtimeCode))
            && _onOneFacet(
            diamond, FacetSelectors.selectorsAddedRev035(), keccak256(type(BackupEvaluatorFacet).runtimeCode)
        );
    }

    function _onOneFacet(address diamond, bytes4[] memory selectors, bytes32 codehash) internal view returns (bool) {
        address facet = IDiamondLoupe(diamond).facetAddress(selectors[0]);
        if (facet == address(0) || facet.codehash != codehash) return false;
        for (uint256 i = 1; i < selectors.length; i++) {
            if (IDiamondLoupe(diamond).facetAddress(selectors[i]) != facet) return false;
        }
        return true;
    }

    /// @notice The whole cut on a rev034 diamond: Replace EvaluatorFacet's selector set with a new
    ///         facet, and Add BackupEvaluatorFacet.
    function cut() public returns (IDiamondCut.FacetCut[] memory cuts) {
        cuts = new IDiamondCut.FacetCut[](2);
        cuts[0] = _evaluatorEntry();
        cuts[1] = IDiamondCut.FacetCut(
            address(new BackupEvaluatorFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.selectorsAddedRev035()
        );
    }

    /// @notice The entries of the cut `diamond` still needs. EvaluatorFacet is Replaced unless it
    ///         runs this build's code. BackupEvaluatorFacet is Added when unrouted, Replaced when
    ///         routed to other code (the diamond refuses to Add a routed selector), and skipped
    ///         when it runs this build's code.
    function pendingCut(address diamond) public returns (IDiamondCut.FacetCut[] memory cuts) {
        bool evalDone =
            _onOneFacet(diamond, FacetSelectors.evalFacetSelectors(), keccak256(type(EvaluatorFacet).runtimeCode));
        bytes4[] memory added = FacetSelectors.selectorsAddedRev035();
        bool backupDone = _onOneFacet(diamond, added, keccak256(type(BackupEvaluatorFacet).runtimeCode));
        cuts = new IDiamondCut.FacetCut[]((evalDone ? 0 : 1) + (backupDone ? 0 : 1));
        uint256 n;
        if (!evalDone) cuts[n++] = _evaluatorEntry();
        if (!backupDone) {
            IDiamondCut.FacetCutAction action = IDiamondLoupe(diamond).facetAddress(added[0]) == address(0)
                ? IDiamondCut.FacetCutAction.Add
                : IDiamondCut.FacetCutAction.Replace;
            cuts[n] = IDiamondCut.FacetCut(address(new BackupEvaluatorFacet()), action, added);
        }
    }

    function _evaluatorEntry() internal returns (IDiamondCut.FacetCut memory) {
        return IDiamondCut.FacetCut(
            address(new EvaluatorFacet()), IDiamondCut.FacetCutAction.Replace, FacetSelectors.evalFacetSelectors()
        );
    }
}
