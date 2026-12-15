// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { IDiamondCut } from "../../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../../src/interfaces/IDiamondLoupe.sol";
import { AdminFacet } from "../../src/facets/AdminFacet.sol";
import { CampaignFacet } from "../../src/facets/CampaignFacet.sol";
import { EvaluatorFacet } from "../../src/facets/EvaluatorFacet.sol";
import { SettlementFacet } from "../../src/facets/SettlementFacet.sol";
import { WorkerFacet } from "../../src/facets/WorkerFacet.sol";
import { RegistryFacet } from "../../src/facets/RegistryFacet.sol";
import { DeployTarget } from "../lib/DeployTarget.sol";
import { FacetSelectors } from "../lib/FacetSelectors.sol";

/// @title Rev034Upgrade -- an evaluator can request a revision
/// @dev See packages/contracts/docs/specs/erc8195/rev034-evaluator-revision-requests.md.
///      Replaces SettlementFacet (the evaluator's requestRevision), WorkerFacet (the resubmission
///      in Review), EvaluatorFacet (evaluate waits while a revision is open) and CampaignFacet (the
///      settler-room early return) and RegistryFacet (reviewDeadline reads zero on a task with an
///      evaluator), each with its current selector set. No selector is added and
///      AppStorage is unchanged. The diamond is paused across the cut, and the version is set to
///      34 after it. A fresh deploy stamps 34 (LibRevision.CURRENT_REVISION).
/// @dev Required env vars:
///      FORGE_DEV_PRIVATE_KEY        -- owner key (must match Diamond owner)
///      FORGE_DIAMOND_ADDRESS_<chain> -- Diamond proxy on the target chain
///      FORGE_KEEP_PAUSED            -- optional; true leaves the diamond paused after the run
///      FORGE_RESUME_PAUSED          -- optional; true lets the run start on a paused diamond, to
///                                      resume a run that stopped part way. Without it a paused
///                                      diamond is refused, so the run never unpauses a diamond
///                                      someone else paused.
/// @dev Usage:
///      make upgrade 84532 rev034
contract Rev034Upgrade is Script {
    uint256 internal constant EXPECTED_PRE_VERSION = 33;
    uint256 internal constant TARGET_VERSION = 34;

    function run() external {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address diamond = DeployTarget.diamondFor(vm);

        uint256 currentVersion = AdminFacet(diamond).diamondVersion();
        require(
            currentVersion == EXPECTED_PRE_VERSION || currentVersion == TARGET_VERSION,
            "Rev034Upgrade: diamond is not at rev033"
        );
        bool paused = AdminFacet(diamond).paused();
        require(
            !paused || vm.envOr("FORGE_RESUME_PAUSED", false),
            "Rev034Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        bool pending = currentVersion != TARGET_VERSION;
        bool routed = cutComplete(diamond);
        // A diamond that reads 34 without this build's code is not ours to resume or unpause.
        require(pending || routed, "Rev034Upgrade: diamond reads 34 but this build's rev034 code is not routed");
        bool sendCut = pending && !routed;
        bool keepPaused = vm.envOr("FORGE_KEEP_PAUSED", false);
        bool sendUnpause = !keepPaused && (pending || paused);

        vm.startBroadcast(ownerKey);
        // Resumable: a rerun after the whole cut landed only bumps the version. Paused across the
        // cut and unpaused after the bump unless FORGE_KEEP_PAUSED.
        if (!paused && pending) AdminFacet(diamond).pause();
        if (sendCut) {
            IDiamondCut.FacetCut[] memory all = cut();
            if (splitCut(block.chainid)) {
                for (uint256 i = 0; i < all.length; i++) {
                    IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
                    one[0] = all[i];
                    IDiamondCut(diamond).diamondCut(one, address(0), "");
                }
            } else {
                IDiamondCut(diamond).diamondCut(all, address(0), "");
            }
        }
        if (pending) AdminFacet(diamond).setDiamondVersion(TARGET_VERSION);
        if (sendUnpause) AdminFacet(diamond).unpause();
        vm.stopBroadcast();

        if (sendCut) {
            console.log("cut sent");
        } else if (pending) {
            console.log("cut already on the diamond, skipped; version bumped");
        } else if (sendUnpause) {
            console.log("diamond already at rev034 with this build's code; unpaused");
        } else {
            console.log("diamond already at rev034 with this build's code; nothing sent");
        }
        console.log("Rev034 upgrade complete. Diamond:", diamond);
        console.log(
            "SettlementFacet: ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.settlementFacetSelectors()[0])
        );
        console.log("WorkerFacet:     ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.workerFacetSelectors()[0]));
        console.log("EvaluatorFacet:  ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.evalFacetSelectors()[0]));
        console.log(
            "CampaignFacet:   ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.campaignFacetSelectors()[0])
        );
        console.log(
            "RegistryFacet:   ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.registryFacetSelectors()[0])
        );
        console.log("diamondVersion:  ", TARGET_VERSION);
    }

    /// @notice Whether the cut goes out as one transaction per facet entry on `chainId`, as on Tempo
    ///         at rev031 to rev033.
    function splitCut(uint256 chainId) public pure returns (bool) {
        return chainId == 4217 || chainId == 42431;
    }

    /// @notice Whether every entry of the cut is on `diamond`: each facet's selectors on one facet
    ///         running this build's code. A rerun from another build finds it false and resends the
    ///         cut, which is harmless.
    function cutComplete(address diamond) public view returns (bool) {
        return _onOneFacet(
            diamond, FacetSelectors.settlementFacetSelectors(), keccak256(type(SettlementFacet).runtimeCode)
        ) && _onOneFacet(diamond, FacetSelectors.workerFacetSelectors(), keccak256(type(WorkerFacet).runtimeCode))
            && _onOneFacet(diamond, FacetSelectors.evalFacetSelectors(), keccak256(type(EvaluatorFacet).runtimeCode))
            && _onOneFacet(diamond, FacetSelectors.campaignFacetSelectors(), keccak256(type(CampaignFacet).runtimeCode))
            && _onOneFacet(diamond, FacetSelectors.registryFacetSelectors(), keccak256(type(RegistryFacet).runtimeCode));
    }

    function _onOneFacet(address diamond, bytes4[] memory selectors, bytes32 codehash) internal view returns (bool) {
        address facet = IDiamondLoupe(diamond).facetAddress(selectors[0]);
        if (facet == address(0) || facet.codehash != codehash) return false;
        for (uint256 i = 1; i < selectors.length; i++) {
            if (IDiamondLoupe(diamond).facetAddress(selectors[i]) != facet) return false;
        }
        return true;
    }

    /// @notice One cut: Replace each of the five facets' selector sets with a new facet.
    function cut() public returns (IDiamondCut.FacetCut[] memory cuts) {
        IDiamondCut.FacetCutAction replace = IDiamondCut.FacetCutAction.Replace;
        cuts = new IDiamondCut.FacetCut[](5);
        cuts[0] =
            IDiamondCut.FacetCut(address(new SettlementFacet()), replace, FacetSelectors.settlementFacetSelectors());
        cuts[1] = IDiamondCut.FacetCut(address(new WorkerFacet()), replace, FacetSelectors.workerFacetSelectors());
        cuts[2] = IDiamondCut.FacetCut(address(new EvaluatorFacet()), replace, FacetSelectors.evalFacetSelectors());
        cuts[3] = IDiamondCut.FacetCut(address(new CampaignFacet()), replace, FacetSelectors.campaignFacetSelectors());
        cuts[4] = IDiamondCut.FacetCut(address(new RegistryFacet()), replace, FacetSelectors.registryFacetSelectors());
    }
}
