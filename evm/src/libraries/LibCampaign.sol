// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { AppStorage } from "./LibAppStorage.sol";
import { LibTerms } from "./LibTerms.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";

/// @title LibCampaign -- rev032 campaign constants and the reads SettlementFacet shares
library LibCampaign {
    /// @notice Smallest net unit price: 0.10 USDC (6 decimals).
    uint256 internal constant MIN_UNIT_PRICE = 100_000;

    /// @notice Most entries one settle or reject batch may name, and the default of the owner-set
    ///         per-chain cap s.maxCampaignBatch. Measured in test/CampaignGas.t.sol: see the rev032
    ///         spec for the figures and the per-chain caps.
    uint256 internal constant MAX_CAMPAIGN_BATCH = 250;

    /// @notice The effective batch cap: the owner-set value, or MAX_CAMPAIGN_BATCH when unset.
    function maxBatch(AppStorage storage s) internal view returns (uint256) {
        uint16 configured = s.maxCampaignBatch;
        return configured == 0 ? MAX_CAMPAIGN_BATCH : configured;
    }

    /// @notice The end of a campaign's settle grace after expiry: expiryTime plus the task's
    ///         decision window. Entering closes at expiry; settling and rejecting stay open until
    ///         this time, and refundExpired opens after it.
    function graceEnd(AppStorage storage s, bytes32 taskId) internal view returns (uint256) {
        uint32 w = s.taskTerms[taskId].decisionWindowSecs;
        return s.tasks[taskId].expiryTime + (w == 0 ? LibTerms.DEFAULT_DECISION_WINDOW_SECS : w);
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
