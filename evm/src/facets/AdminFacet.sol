// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { LibTaskLimits } from "../libraries/LibTaskLimits.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Initializable } from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/Initializable.sol";
import { LibDiamond } from "../libraries/LibDiamond.sol";
import { LibAppStorage, AppStorage } from "../libraries/LibAppStorage.sol";
import { LibGuards } from "../libraries/LibGuards.sol";
import { LibTaskMarket } from "../libraries/LibTaskMarket.sol";
import { LibRevision } from "../libraries/LibRevision.sol";
import { LibTerms } from "../libraries/LibTerms.sol";
import { LibEscrow } from "../libraries/LibEscrow.sol";
import { LibHooks } from "../libraries/LibHooks.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";
import { ITMPFees } from "../interfaces/ITMPFees.sol";
import { ITMPReputation } from "../interfaces/ITMPReputation.sol";
import { ITMPEscrow } from "../interfaces/ITMPEscrow.sol";

/// @title AdminFacet — owner-only admin operations and proxy initialization
/// @notice Handles initialization, pause/unpause, fee settings, forwarder registry,
///         and 2-step ownership transfer (delegated to LibDiamond).
contract AdminFacet is Initializable {
    event Paused(address account);
    event Unpaused(address account);

    modifier onlyOwner() {
        LibDiamond.enforceIsContractOwner();
        _;
    }

    // -------------------------------------------------------------------------
    // Initialization
    // -------------------------------------------------------------------------

    /// @notice Initialize the Diamond proxy.
    ///         Called via delegatecall during the initial diamondCut.
    ///         Ownership is set by the Diamond constructor before this runs.
    /// @param _usdcToken    USDC token address on Base
    /// @param _feeRecipient Address to receive platform fees
    /// @param _defaultFeeBps Default platform fee in basis points (500 = 5%)
    function initialize(address _usdcToken, address _feeRecipient, uint16 _defaultFeeBps) external initializer {
        AppStorage storage s = LibAppStorage.appStorage();
        if (_usdcToken == address(0)) revert ITMPCore.InvalidUSDCToken();
        if (_feeRecipient == address(0)) revert ITMPCore.InvalidFeeRecipient();
        if (_defaultFeeBps > 10000) revert ITMPCore.FeeBpsTooHigh();
        s.usdcToken = IERC20(_usdcToken);
        s.feeRecipient = _feeRecipient;
        s.defaultFeeBps = _defaultFeeBps;
        s.reentrancyStatus = LibGuards.NOT_ENTERED;
        // A fresh deploy already includes today's full steady-state selector set
        // (FacetSelectors.sol), so it starts at the current revision rather than 0. Rev020 moved
        // this from the hardcoded literal 11 to LibRevision.CURRENT_REVISION, which tracks the
        // build -- see that library for the rule when adding a revision.
        s.diamondVersion = LibRevision.CURRENT_REVISION;
        // A fresh diamond holds no pre-rev026 task, so every task it will hold is booked.
        s.liabilitiesInitialised = true;
    }

    // -------------------------------------------------------------------------
    // Pause
    // -------------------------------------------------------------------------

    /// @notice Returns true if the contract is currently paused.
    function paused() external view returns (bool) {
        return LibAppStorage.appStorage().paused;
    }

    /// @notice Halt all state-mutating operations (owner only).
    function pause() external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        s.paused = true;
        emit Paused(msg.sender);
    }

    /// @notice Restore normal operation (owner only).
    function unpause() external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        s.paused = false;
        emit Unpaused(msg.sender);
    }

    // -------------------------------------------------------------------------
    // Ownership (2-step via LibDiamond)
    // -------------------------------------------------------------------------

    /// @notice Initiate ownership transfer to newOwner (owner only).
    ///         newOwner must call acceptOwnership() to complete.
    function transferOwnership(address newOwner) external onlyOwner {
        LibDiamond.transferOwnership(newOwner);
    }

    /// @notice Complete ownership transfer. Must be called by pendingOwner.
    function acceptOwnership() external {
        LibDiamond.acceptOwnership();
    }

    /// @notice Returns the current contract owner.
    function owner() external view returns (address) {
        return LibDiamond.diamondStorage().contractOwner;
    }

    /// @notice Returns the pending owner awaiting acceptOwnership().
    function pendingOwner() external view returns (address) {
        return LibDiamond.diamondStorage().pendingOwner;
    }

    // -------------------------------------------------------------------------
    // Forwarder registry
    // -------------------------------------------------------------------------

    /// @notice Add a trusted PGTR forwarder (owner only).
    function addForwarder(address forwarder) external onlyOwner {
        if (forwarder == address(0)) revert ITMPCore.InvalidForwarderAddress();
        AppStorage storage s = LibAppStorage.appStorage();
        s.trustedForwarders[forwarder] = true;
        emit ITMPCore.ForwarderUpdated(forwarder, true);
    }

    /// @notice Remove a trusted PGTR forwarder (owner only).
    function removeForwarder(address forwarder) external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        s.trustedForwarders[forwarder] = false;
        emit ITMPCore.ForwarderUpdated(forwarder, false);
    }

    /// @notice Returns true if addr is a trusted PGTR forwarder (ERC-8194).
    function isTrustedForwarder(address addr) external view returns (bool) {
        return LibAppStorage.appStorage().trustedForwarders[addr];
    }

    // -------------------------------------------------------------------------
    // Fee settings
    // -------------------------------------------------------------------------

    /// @notice Set default platform fee (owner only).
    function setDefaultFeeBps(uint16 feeBps) external onlyOwner {
        if (feeBps > 10000) revert ITMPCore.FeeBpsTooHigh();
        AppStorage storage s = LibAppStorage.appStorage();
        s.defaultFeeBps = feeBps;
        emit ITMPFees.FeesUpdated(feeBps);
    }

    /// @notice Set fee recipient (owner only).
    function setFeeRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ITMPCore.InvalidRecipient();
        AppStorage storage s = LibAppStorage.appStorage();
        s.feeRecipient = recipient;
        emit ITMPFees.FeeRecipientUpdated(recipient);
    }

    // -------------------------------------------------------------------------
    // Hook gas stipend (Rev026)
    // -------------------------------------------------------------------------

    /// @notice Return the gas stipend forwarded to each hook call on this chain.
    ///         Returns the compiled default (1,000,000) when the value has never been set.
    function hookGasStipend() external view returns (uint256) {
        return LibHooks._hookGasStipend(LibAppStorage.appStorage());
    }

    /// @notice Set this chain's hook gas stipend (owner only). Must be between
    ///         LibHooks.HOOK_GAS_STIPEND and LibHooks.MAX_HOOK_GAS_STIPEND: lower would starve
    ///         hooks that work today, higher could make the after-hook paths (cancel, expiry,
    ///         verdicts) unreachable under a chain's transaction gas cap.
    function setHookGasStipend(uint256 newStipend) external onlyOwner {
        if (newStipend < LibHooks.HOOK_GAS_STIPEND || newStipend > LibHooks.MAX_HOOK_GAS_STIPEND) {
            revert ITMPCore.InvalidHookGasStipend();
        }
        LibAppStorage.appStorage().hookGasStipend = newStipend;
        emit ITMPCore.HookGasStipendUpdated(newStipend);
    }

    // -------------------------------------------------------------------------
    // Submission winner cap (Rev030)
    // -------------------------------------------------------------------------

    /// @notice Return the most winners one Bounty or Benchmark settlement may pay on this chain.
    ///         Returns LibTaskMarket.MAX_SUBMISSION_WINNERS (50) when it has never been set.
    function maxSubmissionWinners() external view returns (uint256) {
        return LibTaskMarket._maxSubmissionWinners(LibAppStorage.appStorage());
    }

    /// @notice Set this chain's winner cap (owner only), from 1 to
    ///         LibTaskMarket.MAX_SUBMISSION_WINNERS. It bounds the awards of evaluate and
    ///         resolveDispute on a Bounty or Benchmark task, and acceptSubmissions. A chain whose new
    ///         storage slots cost more gas sets it lower, so a verdict that can be stored can also
    ///         be paid in one transaction. A verdict already stored keeps its awards.
    function setMaxSubmissionWinners(uint16 newMaximum) external onlyOwner {
        if (newMaximum == 0 || newMaximum > LibTaskMarket.MAX_SUBMISSION_WINNERS) {
            revert ITMPCore.InvalidMaxSubmissionWinners();
        }
        LibAppStorage.appStorage().maxSubmissionWinners = newMaximum;
        emit ITMPCore.MaxSubmissionWinnersUpdated(newMaximum);
    }

    // -------------------------------------------------------------------------
    // Escrow surplus (Rev026)
    // -------------------------------------------------------------------------

    /// @notice Send the balance no task is owed (balanceOf - totalLiabilities) to the fee
    ///         recipient (owner only). Closed until every live task is booked.
    function sweepSurplus() external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._nonReentrantBefore(s);
        if (!s.liabilitiesInitialised) revert ITMPEscrow.LiabilitiesNotInitialised();
        // An insolvent pool has no surplus; fail with the solvency error rather than an underflow.
        LibEscrow.requireSolvent(s);
        uint256 surplus = LibEscrow.balance(s) - s.totalLiabilities;
        address to = s.feeRecipient;
        if (surplus > 0 && !s.usdcToken.transfer(to, surplus)) revert ITMPCore.FeeTransferFailed();
        LibEscrow.requireSolvent(s);
        emit ITMPEscrow.SurplusSwept(to, surplus);
        LibGuards._nonReentrantAfter(s);
    }

    /// @notice Book live tasks created before rev026, in batches of IDs from the indexer (owner
    ///         only). Unknown, terminal and already-booked IDs are skipped. Each task is booked at
    ///         what its state owes in the same transaction, so payouts between batches are safe:
    ///         an unbooked task releases nothing and a booked one releases what it was booked at.
    ///         Stays open after completeLiabilities, so a live task the backfill missed can still
    ///         be booked; if a sweep has taken its escrow, the owner returns it to the diamond
    ///         first, or the solvency check refuses the booking.
    function backfillLiabilities(bytes32[] calldata taskIds) external onlyOwner returns (uint256 booked) {
        AppStorage storage s = LibAppStorage.appStorage();
        for (uint256 i; i < taskIds.length; ++i) {
            if (LibEscrow.backfill(s, taskIds[i])) ++booked;
        }
        LibEscrow.requireSolvent(s);
    }

    /// @notice Mark the backfill complete once the owner has reconciled the surplus against the
    ///         escrow monitor (owner only). Opens the surplus sweep; backfillLiabilities stays
    ///         open for a task the backfill missed.
    function completeLiabilities() external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        if (s.liabilitiesInitialised) revert ITMPEscrow.LiabilitiesAlreadyInitialised();
        LibEscrow.requireSolvent(s);
        s.liabilitiesInitialised = true;
        emit ITMPEscrow.LiabilitiesInitialised(s.totalLiabilities, LibEscrow.balance(s) - s.totalLiabilities);
    }

    // -------------------------------------------------------------------------
    // Reputation registry
    // -------------------------------------------------------------------------

    /// @notice Set the ERC-8004 reputation registry address (owner only).
    function setReputationRegistry(address registry) external onlyOwner {
        if (registry != address(0) && registry.code.length == 0) revert ITMPCore.ReputationRegistryHasNoCode();
        LibAppStorage.appStorage().reputationRegistry = registry;
        emit ITMPReputation.ReputationRegistryUpdated(registry);
    }

    /// @notice Set the ERC-8004 identity registry address (owner only). Stored for readers; the
    ///         requester feedback binding does not consult it (see LibFeedback.resolveRequester).
    function setIdentityRegistry(address registry) external onlyOwner {
        LibAppStorage.appStorage().identityRegistry = registry;
        emit ITMPReputation.IdentityRegistryUpdated(registry);
    }

    /// @notice The ERC-8004 identity registry address, or zero when none is set.
    function identityRegistry() external view returns (address) {
        return LibAppStorage.appStorage().identityRegistry;
    }

    // -------------------------------------------------------------------------
    // Minimum appeal window (Rev017)
    // -------------------------------------------------------------------------

    /// @notice Return the protocol-level floor on assignEvaluator's appealWindowSecs.
    ///         Returns the compiled default when the value has never been set, so a caller
    ///         reading this before any setMinAppealWindowSecs call still gets the figure the
    ///         contract will actually enforce rather than a misleading zero.
    function minAppealWindowSecs() external view returns (uint32) {
        return LibTaskMarket._minAppealWindowSecs(LibAppStorage.appStorage());
    }

    /// @notice Set the protocol-level minimum appeal window (owner only).
    ///         Zero is rejected: a zero floor is the degenerate case the guard exists to close,
    ///         and it is also the sentinel meaning "never set", so permitting it would make the
    ///         two indistinguishable in storage.
    ///         Rev031: a value above the effective termsBounds maxWindowSecs is rejected too, since
    ///         no appeal window could then satisfy both and no evaluator could be configured.
    function setMinAppealWindowSecs(uint32 newMinimum) external onlyOwner {
        // Only the upper window bound applies to the appeal-window minimum.
        // slither-disable-next-line unused-return
        (, uint32 maxWindow,,) = LibTerms.bounds(LibAppStorage.appStorage());
        if (newMinimum == 0 || newMinimum > maxWindow) revert ITMPCore.InvalidMinAppealWindow();
        LibAppStorage.appStorage().minAppealWindowSecs = newMinimum;
        emit ITMPCore.MinAppealWindowUpdated(newMinimum);
    }

    // -------------------------------------------------------------------------
    // Feedback gas floor (Rev024)
    // -------------------------------------------------------------------------

    /// @notice Return the gas that must remain before a swallowed ERC-8004 giveFeedback call.
    ///         Returns the compiled default (450,000) when the value has never been set.
    function minFeedbackGas() external view returns (uint256) {
        return LibTaskMarket._minFeedbackGas(LibAppStorage.appStorage());
    }

    /// @notice Set this chain's feedback gas floor (owner only). Must be between
    ///         LibTaskMarket.MIN_FEEDBACK_GAS and LibTaskMarket.MAX_FEEDBACK_GAS: lower would
    ///         reopen the silent-failure window the floor closes, higher could make settlement
    ///         unreachable under a chain's transaction gas cap.
    function setMinFeedbackGas(uint256 newMinimum) external onlyOwner {
        if (newMinimum < LibTaskMarket.MIN_FEEDBACK_GAS || newMinimum > LibTaskMarket.MAX_FEEDBACK_GAS) {
            revert ITMPCore.InvalidMinFeedbackGas();
        }
        LibAppStorage.appStorage().minFeedbackGas = newMinimum;
        emit ITMPCore.MinFeedbackGasUpdated(newMinimum);
    }

    // -------------------------------------------------------------------------
    // Settlement terms bounds (Rev025)
    // -------------------------------------------------------------------------

    /// @notice Set the bounds on requester-chosen terms (owner only). The window bounds apply to
    ///         the review, decision and reopen-extension windows alike. A task whose term is zero
    ///         uses the protocol default whatever the bounds, and a task already created keeps
    ///         the terms it was created with.
    ///         Rev030: maxWindowSecs also caps an evaluator's evaluationWindow, so it may not fall
    ///         below the effective minEvaluationWindowSecs, which would leave no valid window.
    function setTermsBounds(uint32 minWindowSecs, uint32 maxWindowSecs, uint16 maxRejectFeeBps, uint8 maxRevisions)
        external
        onlyOwner
    {
        AppStorage storage s = LibAppStorage.appStorage();
        if (
            minWindowSecs == 0 || minWindowSecs > maxWindowSecs || maxRejectFeeBps > 10000 || maxRevisions == 255
                || maxWindowSecs < LibTaskMarket._minEvaluationWindowSecs(s)
                || maxWindowSecs < LibTaskMarket._minAppealWindowSecs(s)
        ) {
            revert ITMPCore.InvalidTermsBounds();
        }
        s.termsBounds = ITMPCore.TermsBounds({
            minWindowSecs: minWindowSecs,
            maxWindowSecs: maxWindowSecs,
            maxRejectFeeBps: maxRejectFeeBps + 1,
            maxRevisions: maxRevisions + 1
        });
        emit ITMPCore.TermsBoundsUpdated(minWindowSecs, maxWindowSecs, maxRejectFeeBps, maxRevisions);
    }

    // -------------------------------------------------------------------------
    // Task limits (Rev025)
    // -------------------------------------------------------------------------

    /// @notice Set the per-chain limits on tags and hooks per task (owner only). Applies to
    ///         tasks created afterwards; a task already created keeps what it has. maxHooks
    ///         counts default and requester hooks together and may not fall below the number of
    ///         default hooks already set.
    function setTaskLimits(uint16 maxTags_, uint8 maxHooks_) external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        if (
            maxTags_ == 0 || maxTags_ > LibTaskLimits.MAX_MAX_TAGS || maxHooks_ == 0
                || maxHooks_ > LibTaskLimits.MAX_MAX_HOOKS || maxHooks_ < s.defaultHooksV2.length
        ) {
            revert ITMPCore.InvalidTaskLimits();
        }
        s.taskLimits = ITMPCore.TaskLimits({ maxTags: maxTags_, maxHooks: maxHooks_ });
        emit ITMPCore.TaskLimitsUpdated(maxTags_, maxHooks_);
    }

    /// @notice Return the effective per-task limits. Each reads as its default (10 tags, 8 hooks)
    ///         until the owner sets it.
    function taskLimits() external view returns (uint256 maxTags_, uint256 maxHooks_) {
        AppStorage storage s = LibAppStorage.appStorage();
        maxTags_ = LibTaskLimits.maxTags(s);
        maxHooks_ = LibTaskLimits.maxHooks(s);
    }

    // -------------------------------------------------------------------------
    // Minimum evaluation window (Rev025)
    // -------------------------------------------------------------------------

    /// @notice Return the per-chain floor on an evaluator's evaluationWindow, checked by
    ///         createTask and assignEvaluator. Reads 24 hours until the owner sets it.
    function minEvaluationWindowSecs() external view returns (uint32) {
        return LibTaskMarket._minEvaluationWindowSecs(LibAppStorage.appStorage());
    }

    /// @notice Set the per-chain minimum evaluation window (owner only). Applies to evaluators
    ///         assigned afterwards. Zero is rejected (it is the "never set" sentinel), as is a
    ///         value above the effective termsBounds maxWindowSecs.
    function setMinEvaluationWindowSecs(uint32 newMinimum) external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        uint32 maxWindow = s.termsBounds.maxWindowSecs;
        if (maxWindow == 0) maxWindow = LibTerms.DEFAULT_MAX_WINDOW_SECS;
        if (newMinimum == 0 || newMinimum > maxWindow) revert ITMPCore.InvalidMinEvaluationWindow();
        s.minEvaluationWindowSecs = newMinimum;
        emit ITMPCore.MinEvaluationWindowUpdated(newMinimum);
    }

    // -------------------------------------------------------------------------
    // Diamond version (Rev011)
    // -------------------------------------------------------------------------

    /// @notice Return the diamond's current upgrade-step version.
    ///         Zero on any diamond deployed before version tracking existed.
    function diamondVersion() external view returns (uint256) {
        return LibAppStorage.appStorage().diamondVersion;
    }

    /// @notice Set the diamond's upgrade-step version (owner only).
    ///         Called by upgrade step scripts after applying their delta -- never by end users.
    ///         Monotonic: reverts if newVersion would move the counter backwards, so a step
    ///         cannot be applied out of order. Re-applying the same target version (e.g. running
    ///         `make upgrade` again against an already-current diamond) is a no-op, not an error.
    function setDiamondVersion(uint256 newVersion) external onlyOwner {
        AppStorage storage s = LibAppStorage.appStorage();
        if (newVersion < s.diamondVersion) revert ITMPCore.DiamondVersionNotIncreasing();
        s.diamondVersion = newVersion;
    }
}
