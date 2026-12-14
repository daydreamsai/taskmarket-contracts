// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { LibAppStorage, AppStorage } from "../libraries/LibAppStorage.sol";
import { LibCampaign } from "../libraries/LibCampaign.sol";
import { LibDiamond } from "../libraries/LibDiamond.sol";
import { LibEscrow } from "../libraries/LibEscrow.sol";
import { LibFeedback } from "../libraries/LibFeedback.sol";
import { LibGuards } from "../libraries/LibGuards.sol";
import { LibHooks } from "../libraries/LibHooks.sol";
import { LibHooksV2 } from "../libraries/LibHooksV2.sol";
import { LibProject } from "../libraries/LibProject.sol";
import { LibSettlement } from "../libraries/LibSettlement.sol";
import { LibTaskCreation } from "../libraries/LibTaskCreation.sol";
import { LibTaskMarket } from "../libraries/LibTaskMarket.sol";
import { ITMPCampaign } from "../interfaces/ITMPCampaign.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";
import { ITMPEscrow } from "../interfaces/ITMPEscrow.sol";
import { TMP_CAMPAIGN } from "../interfaces/ITMPModes.sol";

/// @title CampaignFacet -- rev032 campaign mode, with rev033's close guard, parked refunds and
///        owner-set minimum unit price
/// @notice A campaign pays a fixed net unit price to each qualifying entrant out of task.reward,
///         which is its budget. See ITMPCampaign and the rev032 spec.
/// @dev Escrow: each settle batch takes unitGross out of task.reward per paid entry, pays the net
///      price to the entry's payout address and the batch's fees in one transfer, and releases
///      the task's escrow against the balance it started with, so a batch can never pay out more
///      than the units it took from the budget. A campaign pays no ERC-8004 feedback per entry,
///      marks no award and counts no completed task, so its entries build no track record.
contract CampaignFacet is ITMPCampaign {
    /// @dev Transient slots of the duplicate check: this base XOR the worker address.
    uint256 private constant SEEN_BASE = uint256(keccak256("taskmarket.rev032.campaign.batchSeen"));

    // -------------------------------------------------------------------------
    // Creation and budget
    // -------------------------------------------------------------------------

    /// @inheritdoc ITMPCampaign
    function createCampaign(
        ITMPCore.TaskConfig calldata config,
        ITMPCore.HookConfig calldata hookConfig,
        ITMPCore.TaskContent calldata content,
        ITMPCore.TaskTerms calldata terms,
        CampaignParams calldata params
    ) external returns (bytes32 taskId) {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarder(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);

        address requester = LibGuards._effectiveSender(s);
        if (config.pitchDeadline != 0 || config.bidDeadline != 0 || config.auctionSubtype != bytes4(0)) {
            revert InvalidCampaignParams();
        }
        taskId = LibTaskCreation.recordCampaign(s, requester, config, content, terms);
        Campaign storage c = _configure(s, taskId, requester, config.reward, params);
        // The configuration is written first, so a beforeCreate hook sees the whole campaign.
        LibTaskCreation.attachAndBook(s, taskId, requester, hookConfig);
        // A transforming hook rewrites a settlement's awards; campaign settlement has none to give.
        if (LibTaskMarket._hasTransformingHook(s, taskId)) revert CampaignHookNotAllowed();
        emit CampaignCreated(
            taskId,
            params.campaignType,
            params.settler,
            c.unitPrice,
            c.unitGross,
            params.settlerAllowance,
            params.minCompletedTasks,
            params.minAvgRating
        );
        LibHooks._observe(s, taskId, LibHooksV2.A_CREATE, true);
        LibGuards._nonReentrantAfter(s);
    }

    function _configure(
        AppStorage storage s,
        bytes32 taskId,
        address requester,
        uint256 reward,
        CampaignParams calldata params
    ) private returns (Campaign storage c) {
        uint256 unitPrice = params.unitPrice;
        if (unitPrice < LibCampaign.minUnitPrice(s)) revert UnitPriceTooLow();
        // The fee is on top of the net price and rounded up, at the fee snapshotted on the task.
        uint256 unitGross = unitPrice + (unitPrice * s.tasks[taskId].feeBps + 9999) / 10000;
        if (reward % unitGross != 0) revert BudgetNotWholeUnits();
        if (params.campaignType == CampaignType.Open) {
            if (params.minCompletedTasks != 0 || params.minAvgRating != 0) revert InvalidCampaignParams();
        } else if (params.minAvgRating > 1000 || (params.minCompletedTasks == 0 && params.minAvgRating == 0)) {
            revert InvalidCampaignParams();
        }
        if (params.settler == requester) revert InvalidSettler();

        c = s.campaigns[taskId];
        c.settler = params.settler;
        c.campaignType = params.campaignType;
        c.minAvgRating = params.minAvgRating;
        c.minCompletedTasks = params.minCompletedTasks;
        c.unitPrice = SafeCast.toUint48(unitPrice);
        c.unitGross = SafeCast.toUint48(unitGross);
        c.settlerAllowance = params.settlerAllowance;
    }

    /// @inheritdoc ITMPCampaign
    function topUpCampaign(bytes32 taskId, uint256 units) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarder(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);

        address requester = LibGuards._effectiveSender(s);
        (ITMPCore.Task storage task, Campaign storage c) = _requesterCampaign(s, taskId, requester);
        if (c.closingUntil != 0) revert CampaignIsClosing();
        if (block.timestamp > task.expiryTime) revert ITMPCore.TaskIsExpired();
        if (units == 0) revert InvalidUnits();
        uint256 amount = units * c.unitGross;
        LibGuards._requireReportedPayment(amount);
        task.reward += amount;

        emit CampaignToppedUp(taskId, units, task.reward);
        LibEscrow.book(s, taskId, requester, ITMPEscrow.Component.RewardIncrease, false);
        LibGuards._nonReentrantAfter(s);
    }

    // -------------------------------------------------------------------------
    // Entries
    // -------------------------------------------------------------------------

    /// @inheritdoc ITMPCampaign
    /// @dev Forwarder-relayed only, so the platform's admission and rate limits gate entries. An
    ///      entry does not touch taskActiveSubmissionCount, which would block refundExpired.
    function enterCampaign(bytes32 taskId, bytes32 entryHash, address payout) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireForwarderNoPayment(s);
        LibGuards._requireNotPaused(s);
        LibGuards._nonReentrantBefore(s);

        address worker = LibGuards._effectiveSender(s);
        ITMPCore.Task storage task = s.tasks[taskId];
        Campaign storage c = _campaign(s, taskId, task);
        if (block.timestamp > task.expiryTime) revert ITMPCore.TaskIsExpired();
        if (c.closingUntil != 0) revert CampaignIsClosing();
        if (worker == address(0) || worker == c.settler || LibProject.isActingParty(s, taskId, worker)) {
            revert ITMPCore.InvalidWorker();
        }
        if (payout == address(0) || payout == address(this)) revert InvalidPayout();
        if (entryHash == bytes32(0)) revert ITMPCore.EmptyDeliverable();
        CampaignEntry storage e = s.campaignEntries[taskId][worker];
        if (e.state != EntryState.None) revert AlreadyEntered();
        // Fail fast; the binding check is at settle.
        if (
            c.campaignType == CampaignType.Proven
                && !LibCampaign.qualified(s, worker, c.minCompletedTasks, c.minAvgRating)
        ) revert NotQualified();

        LibHooksV2.snap(taskId, uint8(task.status));
        e.payout = payout;
        e.state = EntryState.Entered;
        ++c.pending;

        LibHooks._checkSubmitHooks(taskId, worker, entryHash, s);
        emit CampaignEntered(taskId, worker, payout, entryHash);
        LibHooks._observe(s, taskId, LibHooksV2.A_SUBMIT_WORK, true);
        LibGuards._nonReentrantAfter(s);
    }

    // -------------------------------------------------------------------------
    // Settlement
    // -------------------------------------------------------------------------

    /// @dev A settle batch's running totals, kept in memory and written once after the loop.
    struct Batch {
        uint256 reward;
        uint256 unitPrice;
        uint256 unitGross;
        uint256 paid;
        uint256 minCompleted;
        uint256 minAvg;
        uint32 pending;
        uint32 settled;
        uint32 settlerPaid;
        uint32 allowance;
        bool bySettler;
        bool proven;
    }

    /// @inheritdoc ITMPCampaign
    function settleCampaign(bytes32 taskId, address[] calldata workers) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);

        (ITMPCore.Task storage task, Campaign storage c, bool bySettler) = _startBatch(s, taskId, workers);
        if (c.paused) revert CampaignIsPaused();
        LibHooksV2.snap(taskId, uint8(task.status));
        uint256 balanceBefore = LibEscrow.balance(s);

        Batch memory b = _loadBatch(task, c, bySettler);
        _settleEntries(s, taskId, workers, b);

        if (b.paid != 0) {
            task.reward = b.reward;
            c.pending = b.pending;
            c.settledCount = b.settled;
            c.settlerPaid = b.settlerPaid;
            _payFees(s, taskId, b);
        }
        emit CampaignBatchSettled(taskId, b.paid, b.reward, b.settled);
        _afterBatch(s, taskId, task, c, b.paid != 0, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    function _loadBatch(ITMPCore.Task storage task, Campaign storage c, bool bySettler)
        private
        view
        returns (Batch memory b)
    {
        b.reward = task.reward;
        b.unitPrice = c.unitPrice;
        b.unitGross = c.unitGross;
        b.pending = c.pending;
        b.settled = c.settledCount;
        b.settlerPaid = c.settlerPaid;
        b.allowance = c.settlerAllowance;
        b.bySettler = bySettler;
        b.proven = c.campaignType == CampaignType.Proven;
        b.minCompleted = c.minCompletedTasks;
        b.minAvg = c.minAvgRating;
    }

    /// @dev Pays each payable entry in order until the budget is below one unit; the rest of the
    ///      batch is left untouched. An entry whose transfer fails (a USDC transfer to a blocklisted
    ///      address reverts) stays unpaid and costs nothing.
    function _settleEntries(AppStorage storage s, bytes32 taskId, address[] calldata workers, Batch memory b) private {
        IERC20 token = s.usdcToken;
        uint256 n = workers.length;
        // One transfer per entry is the point of a batch; the lock is held and state is written
        // before each transfer and undone only if it fails.
        // slither-disable-next-line calls-loop
        for (uint256 i; i < n; ++i) {
            if (b.reward < b.unitGross) break;
            address worker = workers[i];
            CampaignEntry storage e = s.campaignEntries[taskId][worker];
            (bool payable_, SkipReason why) = _payable(s, taskId, worker, e, b);
            if (!payable_) {
                emit CampaignEntrySkipped(taskId, worker, why);
                continue;
            }
            address payout = e.payout;
            e.state = EntryState.Paid;
            if (!LibCampaign.transfer(token, payout, b.unitPrice)) {
                e.state = EntryState.Entered;
                emit CampaignEntrySkipped(taskId, worker, SkipReason.TransferFailed);
                continue;
            }
            b.reward -= b.unitGross;
            ++b.paid;
            --b.pending;
            ++b.settled;
            if (b.bySettler) ++b.settlerPaid;
            emit CampaignEntrySettled(taskId, worker, payout, b.unitPrice);
        }
    }

    function _payable(AppStorage storage s, bytes32 taskId, address worker, CampaignEntry storage e, Batch memory b)
        private
        view
        returns (bool, SkipReason)
    {
        EntryState st = e.state;
        if (st == EntryState.None) return (false, SkipReason.NotEntered);
        if (st == EntryState.Paid) return (false, SkipReason.AlreadyPaid);
        if (s.taskRejectedWorkers[taskId][worker]) return (false, SkipReason.Rejected);
        if (b.proven && !LibCampaign.qualified(s, worker, b.minCompleted, b.minAvg)) {
            return (false, SkipReason.NotQualified);
        }
        if (b.bySettler && b.allowance != 0 && b.settlerPaid >= b.allowance) {
            return (false, SkipReason.AllowanceExhausted);
        }
        return (true, SkipReason.NotEntered);
    }

    function _payFees(AppStorage storage s, bytes32 taskId, Batch memory b) private {
        uint256 fee = b.paid * (b.unitGross - b.unitPrice);
        if (fee != 0) {
            s.totalFeesCollected += fee;
            if (!s.usdcToken.transfer(s.feeRecipient, fee)) revert ITMPCore.FeeTransferFailed();
        }
        LibSettlement.add(taskId, LibSettlement.WORKER, b.paid * b.unitPrice);
        LibSettlement.add(taskId, LibSettlement.PROTOCOL_FEE, fee);
    }

    /// @inheritdoc ITMPCampaign
    /// @dev Records each worker in taskRejectedWorkers and emits SubmissionRejected. Allowed while
    ///      settlement is paused. Rev033: a settler's rejections count against its allowance with
    ///      its payouts, so a capped settler, even a compromised one, can turn down at most the
    ///      allowance less what it has used.
    function rejectCampaignEntries(bytes32 taskId, address[] calldata workers) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);

        (ITMPCore.Task storage task, Campaign storage c, bool bySettler) = _startBatch(s, taskId, workers);
        LibHooksV2.snap(taskId, uint8(task.status));
        uint256 balanceBefore = LibEscrow.balance(s);

        uint32 pending = c.pending;
        uint32 used = c.settlerPaid;
        uint32 allowance = bySettler ? c.settlerAllowance : 0;
        uint256 n = workers.length;
        for (uint256 i; i < n; ++i) {
            address worker = workers[i];
            EntryState st = s.campaignEntries[taskId][worker].state;
            SkipReason why;
            if (st == EntryState.None) {
                why = SkipReason.NotEntered;
            } else if (st == EntryState.Paid) {
                why = SkipReason.AlreadyPaid;
            } else if (s.taskRejectedWorkers[taskId][worker]) {
                why = SkipReason.Rejected;
            } else if (allowance != 0 && used >= allowance) {
                why = SkipReason.AllowanceExhausted;
            } else {
                s.taskRejectedWorkers[taskId][worker] = true;
                --pending;
                if (bySettler) ++used;
                emit ITMPCore.SubmissionRejected(taskId, worker);
                continue;
            }
            emit CampaignEntrySkipped(taskId, worker, why);
        }
        c.pending = pending;
        if (bySettler) c.settlerPaid = used;
        _afterBatch(s, taskId, task, c, false, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @dev The checks every settle and reject batch makes before touching an entry: the task is
    ///      an open campaign, the caller is its settler or acts for its requester, the batch is
    ///      within the cap and names no worker twice, and the settle grace has not passed.
    function _startBatch(AppStorage storage s, bytes32 taskId, address[] calldata workers)
        private
        returns (ITMPCore.Task storage task, Campaign storage c, bool bySettler)
    {
        task = s.tasks[taskId];
        c = _campaign(s, taskId, task);
        address caller = LibGuards._effectiveSender(s);
        bySettler = caller != address(0) && caller == c.settler;
        if (!bySettler) LibGuards._requireRequester(s, taskId, caller);
        uint256 n = workers.length;
        if (n == 0) revert EmptyBatch();
        uint256 maximum = LibCampaign.maxBatch(s);
        if (n > maximum) revert BatchTooLarge(n, maximum);
        if (block.timestamp > _settleUntil(s, taskId, c)) revert SettleGraceOver();
        _requireUnique(workers);
    }

    /// @dev Marks each worker in transient storage and clears the marks again, so two batches in
    ///      one transaction do not see each other's.
    function _requireUnique(address[] calldata workers) private {
        uint256 n = workers.length;
        for (uint256 i; i < n; ++i) {
            address w = workers[i];
            uint256 slot = SEEN_BASE ^ uint256(uint160(w));
            uint256 seen;
            // Memory-safe: transient storage only.
            assembly ("memory-safe") {
                seen := tload(slot)
                tstore(slot, 1)
            }
            if (seen != 0) revert DuplicateInBatch(w);
        }
        for (uint256 i; i < n; ++i) {
            uint256 slot = SEEN_BASE ^ uint256(uint160(workers[i]));
            // Memory-safe: transient storage only.
            assembly ("memory-safe") {
                tstore(slot, 0)
            }
        }
    }

    /// @dev The last time a batch may run: the close's grace when the campaign is closing,
    ///      otherwise the settle grace after expiry.
    function _settleUntil(AppStorage storage s, bytes32 taskId, Campaign storage c) private view returns (uint256) {
        uint256 closing = c.closingUntil;
        return closing != 0 ? closing : LibCampaign.graceEnd(s, taskId);
    }

    /// @dev Ends the campaign when its budget is below one unit, or when a closed campaign has no
    ///      pending entry left; otherwise adds what this transition moved to the settlement record.
    ///      Then releases the escrow the batch paid out.
    function _afterBatch(
        AppStorage storage s,
        bytes32 taskId,
        ITMPCore.Task storage task,
        Campaign storage c,
        bool moved,
        uint256 balanceBefore
    ) private {
        if (task.reward < c.unitGross || (c.closingUntil != 0 && c.pending == 0)) {
            _end(s, taskId, task, c);
        } else if (moved) {
            // A settle batch is a partial draw on the budget, not a forfeit: it only joins the task's
            // running settlement totals. No afterForfeit is due; _end dispatches afterComplete or
            // afterCancel with the whole record, so the returned totals are not needed here.
            // slither-disable-next-line unused-return
            LibSettlement.forfeit(s, taskId);
        }
        LibEscrow.release(s, taskId, balanceBefore);
    }

    // -------------------------------------------------------------------------
    // Requester controls
    // -------------------------------------------------------------------------

    /// @inheritdoc ITMPCampaign
    /// @dev While closing, settlement may not be paused, so the held units reach the pending entries.
    function setCampaignPaused(bytes32 taskId, bool paused_) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);
        (, Campaign storage c) = _requesterCampaign(s, taskId, LibGuards._effectiveSender(s));
        if (paused_ && c.closingUntil != 0) revert CampaignIsClosing();
        c.paused = paused_;
        emit CampaignPaused(taskId, paused_);
        LibGuards._nonReentrantAfter(s);
    }

    /// @inheritdoc ITMPCampaign
    /// @dev Zero revokes the settler, leaving the requester as the only one who settles. The
    ///      allowance counts the new settler's payouts from zero. Fixed while closing, so the
    ///      requester cannot take settlement of the held units away from the settler. Rev033: a
    ///      change that weakens the settler records its time, and closeCampaign waits a decision
    ///      window after it. It weakens when it replaces or revokes the settler, or keeps it with
    ///      less room than it had: a cap where there was none, or a cap below the old cap less
    ///      what the settler had used of it.
    function setCampaignSettler(bytes32 taskId, address settler, uint32 allowance) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);
        (ITMPCore.Task storage task, Campaign storage c) = _requesterCampaign(s, taskId, LibGuards._effectiveSender(s));
        if (c.closingUntil != 0) revert CampaignIsClosing();
        // The settler may not be the requester, nor a worker with an entry it could pay itself.
        if (
            settler != address(0)
                && (settler == task.requester || s.campaignEntries[taskId][settler].state != EntryState.None)
        ) revert InvalidSettler();
        address previous = c.settler;
        if (previous != address(0) && (settler != previous || _lessRoom(c, allowance))) {
            s.campaignSettlerWeakenedAt[taskId] = block.timestamp;
        }
        c.settler = settler;
        c.settlerAllowance = allowance;
        c.settlerPaid = 0;
        emit CampaignSettlerSet(taskId, settler, allowance);
        LibGuards._nonReentrantAfter(s);
    }

    /// @dev Whether re-setting the same settler with `allowance` (counted from zero) leaves it fewer
    ///      payouts and rejections than it has left now. Zero is no cap.
    function _lessRoom(Campaign storage c, uint32 allowance) private view returns (bool) {
        if (allowance == 0) return false;
        uint32 cap = c.settlerAllowance;
        if (cap == 0) return true;
        uint32 used = c.settlerPaid;
        if (used >= cap) return false;
        return allowance < cap - used;
    }

    /// @inheritdoc ITMPCampaign
    /// @dev Ends entry at once and refunds the budget except one unit for each pending entry. With
    ///      none pending the campaign ends now; otherwise those units stay for settlement and
    ///      rejection for terms.decisionWindowSecs (to the settle grace after expiry at the
    ///      latest), after which finishCampaign refunds what is left. Rev033: while entries are
    ///      pending, refused until a decision window after the settler was last weakened, so the
    ///      settler of record is the one the held units wait for. Restoring a settler within the
    ///      window does not clear the wait. The time the revert reports is capped at the settle
    ///      grace: a wait that runs past it means no close, and the campaign ends by refundExpired.
    function closeCampaign(bytes32 taskId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);

        (ITMPCore.Task storage task, Campaign storage c) = _requesterCampaign(s, taskId, LibGuards._effectiveSender(s));
        if (c.closingUntil != 0) revert CampaignIsClosing();
        uint256 graceEnd = LibCampaign.graceEnd(s, taskId);
        if (block.timestamp > graceEnd) revert SettleGraceOver();
        uint256 window = LibCampaign.decisionWindow(s, taskId);
        uint256 pending = c.pending;
        uint256 weakenedAt = s.campaignSettlerWeakenedAt[taskId];
        if (pending != 0 && weakenedAt != 0 && block.timestamp < weakenedAt + window) {
            uint256 closableAt = weakenedAt + window;
            revert SettlerChangeTooRecent(closableAt < graceEnd ? closableAt : graceEnd);
        }
        LibHooksV2.snap(taskId, uint8(task.status));
        uint256 balanceBefore = LibEscrow.balance(s);

        uint256 unitGross = c.unitGross;
        // Floors the reward to whole units on purpose; the remainder is refunded below.
        // slither-disable-next-line divide-before-multiply
        uint256 units = task.reward / unitGross;
        uint256 held = (pending < units ? pending : units) * unitGross;
        uint256 refund = task.reward - held;
        task.reward = held;
        LibCampaign.refundRequester(s, taskId, refund);

        // Stays 0 when nothing is held, which CampaignClosed reports as no settle window.
        // slither-disable-next-line uninitialized-local
        uint256 settleUntil;
        if (held != 0) {
            settleUntil = block.timestamp + window;
            if (settleUntil > graceEnd) settleUntil = graceEnd;
            c.closingUntil = SafeCast.toUint40(settleUntil);
            if (c.paused) {
                c.paused = false;
                emit CampaignPaused(taskId, false);
            }
        }
        emit CampaignClosed(taskId, refund, held, settleUntil);
        if (held == 0) {
            _end(s, taskId, task, c);
        } else if (refund != 0) {
            // A close that holds units back refunds part of the budget without ending the task: it
            // only joins the running settlement totals. No afterForfeit is due; _end dispatches
            // afterComplete or afterCancel with the whole record, so the returned totals are unused.
            // slither-disable-next-line unused-return
            LibSettlement.forfeit(s, taskId);
        }
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @inheritdoc ITMPCampaign
    function finishCampaign(bytes32 taskId) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);

        ITMPCore.Task storage task = s.tasks[taskId];
        Campaign storage c = _campaign(s, taskId, task);
        uint256 closing = c.closingUntil;
        if (closing == 0) revert CampaignNotClosing();
        if (block.timestamp <= closing) revert SettleGraceOpen();
        LibHooksV2.snap(taskId, uint8(task.status));
        uint256 balanceBefore = LibEscrow.balance(s);
        _end(s, taskId, task, c);
        LibEscrow.release(s, taskId, balanceBefore);
        LibGuards._nonReentrantAfter(s);
    }

    /// @dev Refunds what is left of the budget (parked if the transfer fails) and ends the task:
    ///      Accepted when any entry was paid, otherwise Cancelled. Then the settlement record and the
    ///      after-callbacks, best effort, as at any exit. Rev033: the requester's one completed
    ///      feedback only when no entry is left pending; with entries left undecided it gets none.
    function _end(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task, Campaign storage c) private {
        uint256 refund = task.reward;
        task.reward = 0;
        bool paidAny = c.settledCount != 0;
        ITMPCore.TaskStatus status = paidAny ? ITMPCore.TaskStatus.Accepted : ITMPCore.TaskStatus.Cancelled;
        task.status = status;
        LibCampaign.refundRequester(s, taskId, refund);
        emit CampaignEnded(taskId, status, refund);
        if (paidAny) {
            if (c.pending == 0) {
                LibFeedback.requester(s, taskId, task.requester, 0, LibFeedback.COMPLETED, TMP_CAMPAIGN);
            }
            // A campaign ends without a verdict; completion hooks get the empty one.
            // slither-disable-next-line uninitialized-local
            ITMPCore.Verdict memory none;
            LibHooks._onCompleteHooks(taskId, s, none);
        } else {
            LibHooks._onCancelHooks(taskId, s);
        }
    }

    // -------------------------------------------------------------------------
    // Lookups
    // -------------------------------------------------------------------------

    /// @dev An open campaign task, or a revert naming why not.
    function _campaign(AppStorage storage s, bytes32 taskId, ITMPCore.Task storage task)
        private
        view
        returns (Campaign storage)
    {
        if (task.requester == address(0)) revert ITMPCore.TaskDoesNotExist();
        if (task.mode != TMP_CAMPAIGN) revert NotACampaignTask();
        if (task.status != ITMPCore.TaskStatus.Open) revert ITMPCore.TaskNotOpen();
        return s.campaigns[taskId];
    }

    function _requesterCampaign(AppStorage storage s, bytes32 taskId, address caller)
        private
        view
        returns (ITMPCore.Task storage task, Campaign storage c)
    {
        task = s.tasks[taskId];
        c = _campaign(s, taskId, task);
        LibGuards._requireRequester(s, taskId, caller);
    }

    // -------------------------------------------------------------------------
    // Views and the per-chain batch cap
    // -------------------------------------------------------------------------

    /// @inheritdoc ITMPCampaign
    function getCampaign(bytes32 taskId) external view returns (Campaign memory) {
        return LibAppStorage.appStorage().campaigns[taskId];
    }

    /// @inheritdoc ITMPCampaign
    function getCampaignEntry(bytes32 taskId, address worker) external view returns (CampaignEntry memory) {
        return LibAppStorage.appStorage().campaignEntries[taskId][worker];
    }

    /// @inheritdoc ITMPCampaign
    function campaignUnitsLeft(bytes32 taskId) external view returns (uint256) {
        AppStorage storage s = LibAppStorage.appStorage();
        uint256 gross = s.campaigns[taskId].unitGross;
        if (gross == 0 || s.campaigns[taskId].closingUntil != 0 || s.tasks[taskId].status != ITMPCore.TaskStatus.Open) {
            return 0;
        }
        return s.tasks[taskId].reward / gross;
    }

    /// @inheritdoc ITMPCampaign
    // solhint-disable-next-line func-name-mixedcase
    function MAX_CAMPAIGN_BATCH() external pure returns (uint256) {
        return LibCampaign.MAX_CAMPAIGN_BATCH;
    }

    /// @inheritdoc ITMPCampaign
    function maxCampaignBatch() external view returns (uint256) {
        return LibCampaign.maxBatch(LibAppStorage.appStorage());
    }

    /// @inheritdoc ITMPCampaign
    function campaignMinUnitPrice() external view returns (uint256) {
        return LibCampaign.minUnitPrice(LibAppStorage.appStorage());
    }

    /// @inheritdoc ITMPCampaign
    function campaignRefundOwed(address requester) external view returns (uint256) {
        return LibAppStorage.appStorage().campaignRefundsOwed[requester];
    }

    /// @inheritdoc ITMPCampaign
    function campaignRefundsParked() external view returns (uint256) {
        return LibAppStorage.appStorage().campaignRefundsParked;
    }

    /// @inheritdoc ITMPCampaign
    function campaignSettlerWeakenedAt(bytes32 taskId) external view returns (uint256) {
        return LibAppStorage.appStorage().campaignSettlerWeakenedAt[taskId];
    }

    /// @inheritdoc ITMPCampaign
    /// @dev Anyone may push the payment, and only to the requester it is owed to, so a blocklisted
    ///      requester is paid if and when its address can receive again. A failed transfer reverts
    ///      and leaves the amount owed.
    function claimCampaignRefund(address requester) external {
        AppStorage storage s = LibAppStorage.appStorage();
        LibGuards._requireNotPaused(s);
        LibGuards._requireNoRelayedPayment(s);
        LibGuards._nonReentrantBefore(s);
        uint256 amount = s.campaignRefundsOwed[requester];
        if (amount == 0) revert NothingToClaim();
        s.campaignRefundsOwed[requester] = 0;
        s.campaignRefundsParked -= amount;
        s.totalLiabilities -= amount;
        if (!s.usdcToken.transfer(requester, amount)) revert ITMPCore.RefundFailed();
        emit CampaignRefundClaimed(requester, amount);
        LibEscrow.requireSolvent(s);
        LibGuards._nonReentrantAfter(s);
    }

    /// @inheritdoc ITMPCampaign
    /// @dev Owner only, from 1 to MAX_CAMPAIGN_BATCH. A chain whose new storage slots cost more gas
    ///      sets it lower, so a full batch to fresh recipients fits its relay ceiling.
    function setMaxCampaignBatch(uint16 newMaximum) external {
        LibDiamond.enforceIsContractOwner();
        if (newMaximum == 0 || newMaximum > LibCampaign.MAX_CAMPAIGN_BATCH) revert InvalidMaxCampaignBatch();
        LibAppStorage.appStorage().maxCampaignBatch = newMaximum;
        emit MaxCampaignBatchUpdated(newMaximum);
    }

    /// @inheritdoc ITMPCampaign
    /// @dev Owner only. A chain whose settle gas costs more keeps a higher minimum, so a payout is
    ///      worth its settler's gas.
    function setCampaignMinUnitPrice(uint256 newMinimum) external {
        LibDiamond.enforceIsContractOwner();
        if (newMinimum < LibCampaign.MIN_UNIT_PRICE_FLOOR) revert CampaignMinUnitPriceTooLow();
        if (newMinimum > LibCampaign.MIN_UNIT_PRICE_CEILING) revert CampaignMinUnitPriceTooHigh();
        AppStorage storage s = LibAppStorage.appStorage();
        uint256 previous = LibCampaign.minUnitPrice(s);
        s.campaignMinUnitPrice = newMinimum;
        emit CampaignMinUnitPriceSet(previous, newMinimum);
    }
}
