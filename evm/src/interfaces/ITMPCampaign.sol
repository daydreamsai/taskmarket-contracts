// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ITMPCore } from "./ITMPCore.sol";

/// @title ITMPCampaign -- rev032 campaign mode
/// @notice A campaign pays a fixed net unit price to each qualifying entrant out of one draining
///         budget, task.reward. Each unit costs the requester unitGross = unitPrice plus the
///         protocol fee rounded up, both fixed at creation. Entries are settled or rejected in
///         batches by the requester or the task's settler. The task stays Open until the budget
///         falls below one unit (Accepted), the requester closes it (Accepted if any entry was
///         paid, otherwise Cancelled), or it expires (refundExpired, after the settle grace of
///         expiryTime + terms.decisionWindowSecs).
interface ITMPCampaign {
    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------

    /// @notice Open pays any entrant; Proven pays only an entrant whose on-chain record meets the
    ///         campaign's minimum completed tasks and minimum average rating, checked at settle.
    enum CampaignType {
        Open,
        Proven
    }

    enum EntryState {
        None,
        Entered,
        Paid
    }

    /// @notice Why a settle or reject batch passed over an entry without failing.
    enum SkipReason {
        NotEntered,
        AlreadyPaid,
        Rejected,
        NotQualified,
        TransferFailed,
        AllowanceExhausted
    }

    /// @notice The requester's choices at creation.
    /// @dev minAvgRating is on getAverageRating's scale, the requester ratings' mean times ten
    ///      (0 to 1000). Both minimums must be zero on an Open campaign, and at least one nonzero
    ///      on a Proven one.
    struct CampaignParams {
        CampaignType campaignType;
        address settler;
        uint256 unitPrice;
        uint32 settlerAllowance;
        uint32 minCompletedTasks;
        uint16 minAvgRating;
    }

    /// @notice A campaign's stored configuration and counters, two storage slots.
    /// @dev pending counts entries neither settled nor rejected. settlerAllowance caps the payouts
    ///      and rejections the settler may make (0 = no cap) and settlerPaid counts them since the
    ///      settler was last set (rejections count since rev033). closingUntil is zero until the
    ///      requester closes the campaign while entries are pending; it is then the end of the
    ///      settle grace those entries are held for.
    struct Campaign {
        address settler;
        CampaignType campaignType;
        bool paused;
        uint16 minAvgRating;
        uint32 minCompletedTasks;
        uint32 pending;
        uint48 unitPrice;
        uint48 unitGross;
        uint32 settledCount;
        uint32 settlerAllowance;
        uint32 settlerPaid;
        uint40 closingUntil;
    }

    /// @notice One worker's entry: the payout address it signed, and whether it was paid.
    ///         A rejected entry stays Entered and is recorded in taskRejectedWorkers.
    struct CampaignEntry {
        address payout;
        EntryState state;
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event CampaignCreated(
        bytes32 indexed taskId,
        CampaignType campaignType,
        address settler,
        uint256 unitPrice,
        uint256 unitGross,
        uint32 settlerAllowance,
        uint32 minCompletedTasks,
        uint16 minAvgRating
    );
    event CampaignEntered(bytes32 indexed taskId, address indexed worker, address payout, bytes32 entryHash);
    event CampaignEntrySettled(bytes32 indexed taskId, address indexed worker, address payout, uint256 amount);
    event CampaignEntrySkipped(bytes32 indexed taskId, address indexed worker, SkipReason reason);
    /// @notice After every settle batch: a snapshot of the budget left and the entries paid so far.
    event CampaignBatchSettled(bytes32 indexed taskId, uint256 paid, uint256 rewardLeft, uint256 settledCount);
    event CampaignPaused(bytes32 indexed taskId, bool paused);
    event CampaignSettlerSet(bytes32 indexed taskId, address settler, uint32 allowance);
    event CampaignToppedUp(bytes32 indexed taskId, uint256 units, uint256 reward);
    /// @notice The requester closed the campaign: `refunded` went back at once and `held` (one unit
    ///         per pending entry) stays for settlement until `settleUntil` (0 when nothing is held).
    event CampaignClosed(bytes32 indexed taskId, uint256 refunded, uint256 held, uint256 settleUntil);
    /// @notice The campaign ended in the facet (budget spent, or closed): Accepted when any entry
    ///         was paid, otherwise Cancelled. An expired campaign ends through refundExpired.
    event CampaignEnded(bytes32 indexed taskId, ITMPCore.TaskStatus status, uint256 refunded);
    event MaxCampaignBatchUpdated(uint16 maxCampaignBatch);
    /// @notice Rev033: a refund to the requester failed (for example, a USDC-blocklisted
    ///         requester) and is owed to it instead; claimCampaignRefund pays it.
    event CampaignRefundParked(bytes32 indexed taskId, address indexed requester, uint256 amount);
    event CampaignRefundClaimed(address indexed requester, uint256 amount);
    /// @notice Rev033: the owner changed the campaign minimum unit price; both are effective values.
    event CampaignMinUnitPriceSet(uint256 previous, uint256 current);

    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    error NotACampaignTask();
    error InvalidCampaignParams();
    error UnitPriceTooLow();
    error BudgetNotWholeUnits();
    error CampaignHookNotAllowed();
    error InvalidSettler();
    error InvalidPayout();
    error AlreadyEntered();
    error NotQualified();
    error CampaignIsPaused();
    error CampaignIsClosing();
    error CampaignNotClosing();
    error EmptyBatch();
    error BatchTooLarge(uint256 size, uint256 maximum);
    error DuplicateInBatch(address worker);
    error SettleGraceOver();
    error SettleGraceOpen();
    error InvalidUnits();
    error InvalidMaxCampaignBatch();
    /// @notice Rev033: the settler was weakened less than one decision window ago and entries are
    ///         pending. `closableAt` is when the close is allowed, capped at the settle grace's end;
    ///         a wait that runs past the grace means no close, and the campaign ends by refundExpired.
    error SettlerChangeTooRecent(uint256 closableAt);
    error NothingToClaim();
    /// @notice Rev033: the owner tried to set a minimum unit price above MIN_UNIT_PRICE_CEILING.
    error CampaignMinUnitPriceTooHigh();
    /// @notice Rev033: the owner tried to set a minimum unit price below MIN_UNIT_PRICE_FLOOR.
    error CampaignMinUnitPriceTooLow();

    // -------------------------------------------------------------------------
    // Functions
    // -------------------------------------------------------------------------

    /// @notice Create a campaign funded with config.reward, a whole number of units. config.mode
    ///         must be TMP_CAMPAIGN; the pitch, bid and auction fields must be zero. Relayed by a
    ///         trusted forwarder that reports the reward as its payment.
    function createCampaign(
        ITMPCore.TaskConfig calldata config,
        ITMPCore.HookConfig calldata hookConfig,
        ITMPCore.TaskContent calldata content,
        ITMPCore.TaskTerms calldata terms,
        CampaignParams calldata params
    ) external returns (bytes32 taskId);

    /// @notice Enter a campaign once, naming the address the unit is paid to. The worker is the
    ///         authenticated actor of a forwarder-relayed call.
    function enterCampaign(bytes32 taskId, bytes32 entryHash, address payout) external;

    /// @notice Pay the listed entries, in order, until the budget falls below one unit.
    function settleCampaign(bytes32 taskId, address[] calldata workers) external;

    /// @notice Turn down the listed pending entries.
    function rejectCampaignEntries(bytes32 taskId, address[] calldata workers) external;

    function setCampaignPaused(bytes32 taskId, bool paused) external;

    function setCampaignSettler(bytes32 taskId, address settler, uint32 allowance) external;

    /// @notice Add whole units to the budget. Relayed with a payment of units * unitGross.
    function topUpCampaign(bytes32 taskId, uint256 units) external;

    function closeCampaign(bytes32 taskId) external;

    /// @notice End a closed campaign once its settle grace has passed (permissionless).
    function finishCampaign(bytes32 taskId) external;

    function getCampaign(bytes32 taskId) external view returns (Campaign memory);

    function getCampaignEntry(bytes32 taskId, address worker) external view returns (CampaignEntry memory);

    function campaignUnitsLeft(bytes32 taskId) external view returns (uint256);

    // solhint-disable-next-line func-name-mixedcase
    function MAX_CAMPAIGN_BATCH() external pure returns (uint256);

    function maxCampaignBatch() external view returns (uint256);

    function setMaxCampaignBatch(uint16 newMaximum) external;

    /// @notice Rev033: pay `requester` the campaign refunds parked for it (permissionless; the
    ///         funds go only to `requester`).
    function claimCampaignRefund(address requester) external;

    function campaignRefundOwed(address requester) external view returns (uint256);

    /// @notice Rev033: the sum of every parked refund not yet claimed, which totalLiabilities includes.
    function campaignRefundsParked() external view returns (uint256);

    /// @notice Rev033: the last time the campaign's settler was replaced, revoked or had its
    ///         allowance cut (0 for never).
    function campaignSettlerWeakenedAt(bytes32 taskId) external view returns (uint256);

    /// @notice Rev033: the smallest net unit price createCampaign accepts on this chain: the
    ///         owner-set value, or 100000 (0.10 USDC) while unset.
    function campaignMinUnitPrice() external view returns (uint256);

    /// @notice Rev033: owner only. Set the minimum net unit price for campaigns created from now on,
    ///         at least 1 base unit. Running campaigns keep their unit price.
    function setCampaignMinUnitPrice(uint256 newMinimum) external;
}
