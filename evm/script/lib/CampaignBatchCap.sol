// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice The per-chain campaign batch cap (`CampaignFacet.setMaxCampaignBatch`), shared by the
///         fresh deploy and the rev032 upgrade so a new diamond and an upgraded one get the same cap.
library CampaignBatchCap {
    /// @notice The cap on Tempo, where each payout to a recipient holding no balance writes a new
    ///         storage slot at about 250k gas; see the rev032 spec for the measurement.
    uint16 internal constant TEMPO_MAX_CAMPAIGN_BATCH = 80;

    /// @notice The cap to set on `chainId`, or 0 to keep the default (LibCampaign.MAX_CAMPAIGN_BATCH).
    function forChain(uint256 chainId) internal pure returns (uint16) {
        if (chainId == 4217 || chainId == 42431) return TEMPO_MAX_CAMPAIGN_BATCH;
        return 0;
    }
}
