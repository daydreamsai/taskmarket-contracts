// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AppStorage } from "./LibAppStorage.sol";
import { LibSettlement } from "./LibSettlement.sol";
import { LibTerms } from "./LibTerms.sol";
import { ITMPCampaign } from "../interfaces/ITMPCampaign.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";

/// @title LibCampaign -- campaign constants and the reads and refund SettlementFacet shares
library LibCampaign {
    /// @notice The minimum net unit price while the owner has not set one: 0.10 USDC (6 decimals),
    ///         the rev032 floor, so a diamond upgraded into rev033 keeps it.
    uint256 internal constant DEFAULT_MIN_UNIT_PRICE = 100_000;

    /// @notice The lowest minimum the owner may set: one base unit, so the minimum is never zero.
    uint256 internal constant MIN_UNIT_PRICE_FLOOR = 1;

    /// @notice The highest minimum the owner may set: 1 USDC, ten times the default. A sanity bound, so a
    ///         decimals slip or a stolen owner key cannot price every new campaign out of the chain.
    uint256 internal constant MIN_UNIT_PRICE_CEILING = 1_000_000;

    /// @notice Most entries one settle or reject batch may name, and the default of the owner-set
    ///         per-chain cap s.maxCampaignBatch. Measured in test/CampaignGas.t.sol: see the rev032
    ///         spec for the figures and the per-chain caps.
    uint256 internal constant MAX_CAMPAIGN_BATCH = 250;

    /// @notice The effective batch cap: the owner-set value, or MAX_CAMPAIGN_BATCH when unset.
    function maxBatch(AppStorage storage s) internal view returns (uint256) {
        uint16 configured = s.maxCampaignBatch;
        return configured == 0 ? MAX_CAMPAIGN_BATCH : configured;
    }

    /// @notice The effective minimum net unit price: the owner-set value, or DEFAULT_MIN_UNIT_PRICE
    ///         when unset.
    function minUnitPrice(AppStorage storage s) internal view returns (uint256) {
        uint256 configured = s.campaignMinUnitPrice;
        return configured == 0 ? DEFAULT_MIN_UNIT_PRICE : configured;
    }

    /// @notice The end of a campaign's settle grace after expiry: expiryTime plus the task's
    ///         decision window. Entering closes at expiry; settling and rejecting stay open until
    ///         this time, and refundExpired opens after it.
    function graceEnd(AppStorage storage s, bytes32 taskId) internal view returns (uint256) {
        return s.tasks[taskId].expiryTime + decisionWindow(s, taskId);
    }

    /// @notice The campaign's terms.decisionWindowSecs, or the seven-day default when zero.
    function decisionWindow(AppStorage storage s, bytes32 taskId) internal view returns (uint256) {
        uint32 w = s.taskTerms[taskId].decisionWindowSecs;
        return w == 0 ? LibTerms.DEFAULT_DECISION_WINDOW_SECS : w;
    }

    /// @notice Rev033: pays a campaign's refund to its requester. A campaign has no project, so
    ///         this is payRequester's direct transfer, except that a failed transfer (a
    ///         USDC-blocklisted requester) does not revert: the amount is parked in
    ///         campaignRefundsOwed for claimCampaignRefund, so the batch, close, finish or expiry
    ///         that ends the campaign still goes through. The task's escrow record releases the
    ///         amount as usual; adding it to totalLiabilities here keeps it owed until claimed.
    function refundRequester(AppStorage storage s, bytes32 taskId, uint256 amount) internal {
        if (amount == 0) return;
        LibSettlement.add(taskId, LibSettlement.REFUND, amount);
        address requester = s.tasks[taskId].requester;
        // A caller cannot starve the transfer into parking: parking and the work after it need far
        // more than the 1/64 of gas the 63/64 rule keeps back from the transfer.
        if (transfer(s.usdcToken, requester, amount)) return;
        s.campaignRefundsOwed[requester] += amount;
        s.campaignRefundsParked += amount;
        s.totalLiabilities += amount;
        emit ITMPCampaign.CampaignRefundParked(taskId, requester, amount);
    }

    /// @notice A USDC transfer that reports failure instead of reverting: a transfer to a
    ///         blocklisted address reverts.
    function transfer(IERC20 token, address to, uint256 amount) internal returns (bool ok) {
        try token.transfer(to, amount) returns (bool r) {
            ok = r;
        } catch {
            ok = false;
        }
    }

    /// @notice Whether `worker` meets a Proven campaign's thresholds, from its WorkerStats: at
    ///         least `minCompleted` completed tasks and, when `minAvg` is nonzero, a rated record
    ///         whose mean rating times ten (getAverageRating's 0-1000 scale) is at least `minAvg`.
    function qualified(AppStorage storage s, address worker, uint256 minCompleted, uint256 minAvg)
        internal
        view
        returns (bool)
    {
        ITMPCore.WorkerStats storage ws = s.workerStats[worker];
        if (ws.completedTasks < minCompleted) return false;
        if (minAvg == 0) return true;
        uint256 rated = ws.ratedTasks;
        return rated != 0 && (ws.totalStars * 10) / rated >= minAvg;
    }
}
