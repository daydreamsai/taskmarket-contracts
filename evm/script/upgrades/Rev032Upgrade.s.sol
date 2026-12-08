// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { IDiamondCut } from "../../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../../src/interfaces/IDiamondLoupe.sol";
import { AdminFacet } from "../../src/facets/AdminFacet.sol";
import { CampaignFacet } from "../../src/facets/CampaignFacet.sol";
import { CoreFacet } from "../../src/facets/CoreFacet.sol";
import { EvaluatorFacet } from "../../src/facets/EvaluatorFacet.sol";
import { SettlementFacet } from "../../src/facets/SettlementFacet.sol";
import { WorkerFacet } from "../../src/facets/WorkerFacet.sol";
import { CampaignBatchCap } from "../lib/CampaignBatchCap.sol";
import { DeployTarget } from "../lib/DeployTarget.sol";
import { FacetSelectors } from "../lib/FacetSelectors.sol";

/// @title Rev032Upgrade -- campaign mode
/// @dev See packages/contracts/docs/specs/erc8195/rev032-reward-hook-epoch-budget-and-campaign-mode.md.
///      Adds CampaignFacet and replaces the four facets whose behaviour changes for a campaign task:
///      CoreFacet (updateTask refuses it), EvaluatorFacet (assignEvaluator refuses it), SettlementFacet
///      (cancelTask refuses it; refundExpired waits for its settle grace and sends its completed
///      feedback) and WorkerFacet (submitWork refuses it). The other facets keep their routes: none
///      of their paths reaches a campaign task. AppStorage gains three fields at its end (campaigns,
///      campaignEntries, maxCampaignBatch). On Tempo the campaign batch cap is set to
///      CampaignBatchCap.TEMPO_MAX_CAMPAIGN_BATCH. The diamond is paused across the cut, and the
///      version is set to 32 after it. A fresh deploy stamps 32 (LibRevision.CURRENT_REVISION).
/// @dev Required env vars:
///      FORGE_DEV_PRIVATE_KEY        -- owner key (must match Diamond owner)
///      FORGE_DIAMOND_ADDRESS_<chain> -- Diamond proxy on the target chain
///      FORGE_KEEP_PAUSED            -- optional; true leaves the diamond paused after the run
/// @dev Usage:
///      make upgrade 84532 rev032
contract Rev032Upgrade is Script {
    uint256 internal constant EXPECTED_PRE_VERSION = 31;
    uint256 internal constant TARGET_VERSION = 32;

    function run() external {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address diamond = DeployTarget.diamondFor(vm);

        uint256 currentVersion = AdminFacet(diamond).diamondVersion();
        require(
            currentVersion == EXPECTED_PRE_VERSION || currentVersion == TARGET_VERSION,
            "Rev032Upgrade: diamond is not at rev031"
        );
        bool landed = cutLanded(diamond);
        require(
            currentVersion != EXPECTED_PRE_VERSION || landed || !AdminFacet(diamond).paused(),
            "Rev032Upgrade: diamond is paused at rev031, find out why before cutting"
        );
        bool keepPaused = vm.envOr("FORGE_KEEP_PAUSED", false);
        uint16 batchCap = CampaignBatchCap.forChain(block.chainid);

        vm.startBroadcast(ownerKey);
        // Resumable: after a failure part way a rerun only sends what is missing. Paused across the
        // cut and unpaused after the bump. A diamond paused at rev031 with no campaign route was paused
        // by someone else and is refused; one that already routes the campaign Add is this step's own
        // partial run and resumes paused.
        if (!AdminFacet(diamond).paused()) AdminFacet(diamond).pause();
        if (splitCut(block.chainid)) {
            if (currentVersion != TARGET_VERSION) sendSplitCut(diamond);
        } else if (!landed) {
            IDiamondCut(diamond).diamondCut(cut(), address(0), "");
        }
        if (batchCap != 0 && CampaignFacet(diamond).maxCampaignBatch() != batchCap) {
            CampaignFacet(diamond).setMaxCampaignBatch(batchCap);
        }
        if (currentVersion != TARGET_VERSION) AdminFacet(diamond).setDiamondVersion(TARGET_VERSION);
        if (!keepPaused) AdminFacet(diamond).unpause();
        vm.stopBroadcast();

        console.log(landed && currentVersion == TARGET_VERSION ? "cut already on the diamond, skipped" : "cut sent");
        console.log("Rev032 upgrade complete. Diamond:", diamond);
        console.log("CampaignFacet:   ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.selectorsAddedRev032()[0]));
        console.log("maxCampaignBatch:", CampaignFacet(diamond).maxCampaignBatch());
        console.log("diamondVersion:  ", TARGET_VERSION);
    }

    /// @notice Whether the cut goes out as one transaction per facet entry on `chainId`, as rev031's
    ///         did: deploying the five facets in one transaction would pass Tempo's 30M cap.
    function splitCut(uint256 chainId) public pure returns (bool) {
        return chainId == 4217 || chainId == 42431;
    }

    /// @notice Sends each entry of `cut()` as its own diamondCut. Replace entries are sent again on a
    ///         rerun (harmless); the Add is skipped once it landed, because the diamond refuses to add
    ///         a routed selector.
    function sendSplitCut(address diamond) internal {
        IDiamondCut.FacetCut[] memory all = cut();
        for (uint256 i = 0; i < all.length; i++) {
            IDiamondCut.FacetCut memory entry = all[i];
            if (entry.action == IDiamondCut.FacetCutAction.Add && cutLanded(diamond)) continue;
            IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
            one[0] = entry;
            IDiamondCut(diamond).diamondCut(one, address(0), "");
        }
    }

    /// @notice Whether the cut is on `diamond`: only this cut routes createCampaign. A diamond built
    ///         from this code and walked through the earlier steps routes it already and takes only
    ///         the cap and the version step.
    function cutLanded(address diamond) public view returns (bool) {
        return IDiamondLoupe(diamond).facetAddress(FacetSelectors.selectorsAddedRev032()[0]) != address(0);
    }

    /// @notice One cut: Replace the four facets rev032 changes with their whole selector sets (a
    ///         rev031 diamond routes the same sets to them), and Add CampaignFacet.
    function cut() public returns (IDiamondCut.FacetCut[] memory cuts) {
        IDiamondCut.FacetCutAction replace = IDiamondCut.FacetCutAction.Replace;
        cuts = new IDiamondCut.FacetCut[](5);
        cuts[0] = IDiamondCut.FacetCut(address(new CoreFacet()), replace, FacetSelectors.coreFacetSelectors());
        cuts[1] = IDiamondCut.FacetCut(address(new EvaluatorFacet()), replace, FacetSelectors.evalFacetSelectors());
        cuts[2] =
            IDiamondCut.FacetCut(address(new SettlementFacet()), replace, FacetSelectors.settlementFacetSelectors());
        cuts[3] = IDiamondCut.FacetCut(address(new WorkerFacet()), replace, FacetSelectors.workerFacetSelectors());
        cuts[4] = IDiamondCut.FacetCut(
            address(new CampaignFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.selectorsAddedRev032()
        );
    }
}
