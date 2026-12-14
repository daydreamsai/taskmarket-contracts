// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { IDiamondCut } from "../../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../../src/interfaces/IDiamondLoupe.sol";
import { AdminFacet } from "../../src/facets/AdminFacet.sol";
import { CampaignFacet } from "../../src/facets/CampaignFacet.sol";
import { SettlementFacet } from "../../src/facets/SettlementFacet.sol";
import { DeployTarget } from "../lib/DeployTarget.sol";
import { FacetSelectors } from "../lib/FacetSelectors.sol";

/// @title Rev033Upgrade -- campaign close guard and edge-case fixes
/// @dev See packages/contracts/docs/specs/erc8195/rev033-campaign-close-guard-and-edge-case-fixes.md.
///      Replaces CampaignFacet (the close guard, rejections counted against the settler's
///      allowance, completed feedback only with nothing pending, parked refunds, the owner-set
///      minimum unit price) and Adds its six rev033 selectors on the same new facet, and replaces SettlementFacet (refundExpired parks a
///      campaign refund it cannot pay and sends the completed feedback only with nothing pending).
///      The other facets keep their routes. AppStorage gains four fields at its end
///      (campaignSettlerWeakenedAt, campaignRefundsOwed, campaignRefundsParked,
///      campaignMinUnitPrice), all zero at the cut, so nothing is initialised: an unset minimum
///      reads as the rev032 floor of 100000 until the owner calls setCampaignMinUnitPrice. The diamond is paused across the cut, and the version is
///      set to 33 after it. A fresh deploy stamps 33 (LibRevision.CURRENT_REVISION).
/// @dev Required env vars:
///      FORGE_DEV_PRIVATE_KEY        -- owner key (must match Diamond owner)
///      FORGE_DIAMOND_ADDRESS_<chain> -- Diamond proxy on the target chain
///      FORGE_KEEP_PAUSED            -- optional; true leaves the diamond paused after the run
///      FORGE_RESUME_PAUSED          -- optional; true lets the run start on a paused diamond, to
///                                      resume a run that stopped part way. Without it a paused
///                                      diamond is refused, so the run never unpauses a diamond
///                                      someone else paused.
/// @dev Usage:
///      make upgrade 84532 rev033
contract Rev033Upgrade is Script {
    uint256 internal constant EXPECTED_PRE_VERSION = 32;
    uint256 internal constant TARGET_VERSION = 33;

    function run() external {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address diamond = DeployTarget.diamondFor(vm);

        uint256 currentVersion = AdminFacet(diamond).diamondVersion();
        require(
            currentVersion == EXPECTED_PRE_VERSION || currentVersion == TARGET_VERSION,
            "Rev033Upgrade: diamond is not at rev032"
        );
        bool paused = AdminFacet(diamond).paused();
        require(
            !paused || vm.envOr("FORGE_RESUME_PAUSED", false),
            "Rev033Upgrade: diamond is already paused; set FORGE_RESUME_PAUSED=true to resume a stopped run"
        );
        bool landed = cutLanded(diamond);
        bool keepPaused = vm.envOr("FORGE_KEEP_PAUSED", false);

        vm.startBroadcast(ownerKey);
        // Resumable: after a failure part way a rerun only sends what is missing. Paused across the
        // cut and unpaused after the bump unless FORGE_KEEP_PAUSED.
        if (!paused) AdminFacet(diamond).pause();
        if (splitCut(block.chainid)) {
            if (currentVersion != TARGET_VERSION && !cutComplete(diamond)) sendSplitCut(diamond);
        } else if (!landed) {
            IDiamondCut(diamond).diamondCut(cut(diamond), address(0), "");
        }
        if (currentVersion != TARGET_VERSION) AdminFacet(diamond).setDiamondVersion(TARGET_VERSION);
        if (!keepPaused) AdminFacet(diamond).unpause();
        vm.stopBroadcast();

        console.log(landed && currentVersion == TARGET_VERSION ? "cut already on the diamond, skipped" : "cut sent");
        console.log("Rev033 upgrade complete. Diamond:", diamond);
        console.log("CampaignFacet:   ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.selectorsAddedRev033()[0]));
        console.log(
            "SettlementFacet: ", IDiamondLoupe(diamond).facetAddress(FacetSelectors.settlementFacetSelectors()[0])
        );
        console.log("diamondVersion:  ", TARGET_VERSION);
    }

    /// @notice Whether the cut goes out as one transaction per facet entry on `chainId`, as on Tempo
    ///         at rev031 and rev032.
    function splitCut(uint256 chainId) public pure returns (bool) {
        return chainId == 4217 || chainId == 42431;
    }

    /// @notice Sends each entry of `cut(diamond)` as its own diamondCut. The entries are built once,
    ///         so the Replace and the Add point at the same new CampaignFacet.
    function sendSplitCut(address diamond) internal {
        IDiamondCut.FacetCut[] memory all = cut(diamond);
        for (uint256 i = 0; i < all.length; i++) {
            IDiamondCut.FacetCut[] memory one = new IDiamondCut.FacetCut[](1);
            one[0] = all[i];
            IDiamondCut(diamond).diamondCut(one, address(0), "");
        }
    }

    /// @notice Whether the rev033 selectors are on `diamond`: only this cut routes
    ///         claimCampaignRefund.
    function cutLanded(address diamond) public view returns (bool) {
        return IDiamondLoupe(diamond).facetAddress(FacetSelectors.selectorsAddedRev033()[0]) != address(0);
    }

    /// @notice Whether every entry of the cut is on `diamond`: all twenty-one campaign selectors on one
    ///         facet and every settlement selector on one facet, each running this build's code, so
    ///         the facets the cut replaces route nothing. A Tempo rerun that finds this only bumps
    ///         the version. A rerun from another build finds it false and resends the cut, which is
    ///         harmless.
    function cutComplete(address diamond) public view returns (bool) {
        return _onOneFacet(diamond, FacetSelectors.campaignFacetSelectors(), keccak256(type(CampaignFacet).runtimeCode))
            && _onOneFacet(
            diamond, FacetSelectors.settlementFacetSelectors(), keccak256(type(SettlementFacet).runtimeCode)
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

    /// @notice One cut: Replace CampaignFacet's rev032 selectors and SettlementFacet's whole set with
    ///         new facets, and route the rev033 selectors to the new CampaignFacet: an Add, or a
    ///         Replace on a rerun that finds them routed by a split cut that stopped part way, so
    ///         every campaign selector ends on one facet.
    function cut(address diamond) public returns (IDiamondCut.FacetCut[] memory cuts) {
        IDiamondCut.FacetCutAction replace = IDiamondCut.FacetCutAction.Replace;
        address campaign = address(new CampaignFacet());
        cuts = new IDiamondCut.FacetCut[](3);
        cuts[0] = IDiamondCut.FacetCut(campaign, replace, FacetSelectors.campaignFacetSelectorsRev032());
        cuts[1] = IDiamondCut.FacetCut(
            campaign,
            cutLanded(diamond) ? replace : IDiamondCut.FacetCutAction.Add,
            FacetSelectors.selectorsAddedRev033()
        );
        cuts[2] =
            IDiamondCut.FacetCut(address(new SettlementFacet()), replace, FacetSelectors.settlementFacetSelectors());
    }
}
