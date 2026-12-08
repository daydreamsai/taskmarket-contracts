// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {
    Ownable2StepUpgradeable
} from "openzeppelin-contracts-upgradeable/contracts/access/Ownable2StepUpgradeable.sol";
import { OwnableUpgradeable } from "openzeppelin-contracts-upgradeable/contracts/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import { ITMPCore } from "../../interfaces/ITMPCore.sol";
import { ITMPDiamond } from "../../interfaces/ITMPDiamond.sol";
import { ITMPProject } from "../../interfaces/ITMPProject.sol";
import { TMP_AUCTION, TMP_CLAIM, TMP_PITCH } from "../../interfaces/ITMPModes.sol";
import { BaseTMPHookV2 } from "../base/BaseTMPHookV2.sol";
import { LibSettledAwards } from "../base/LibSettledAwards.sol";
import { SponsoredTaskTypes } from "./SponsoredTaskTypes.sol";
import { ISponsoredTasksVault } from "./interfaces/ISponsoredTasksVault.sol";
import { ISponsoredTaskRegistry } from "./interfaces/ISponsoredTaskRegistry.sol";
import { SponsoredTaskSettlement } from "./libraries/SponsoredTaskSettlement.sol";
import { SponsoredTaskTerms } from "./libraries/SponsoredTaskTerms.sol";

/// @title SponsoredTaskHookV2
/// @notice rev028 Task Hook V2 port of SponsoredTaskHook, deployed beside it. Every task created
///         after the rev028 cut is a V2 task, so new sponsored tasks attach this hook; tasks created
///         before the cut keep the V1 SponsoredTaskHook. Behaviour is the V1 hook's: the same
///         reservation, completion commitment, release and settlement code, reached through the V2
///         callbacks below. Its configuration is the V1 hookData unchanged:
///         `abi.encode(uint8 HOOK_DATA_VERSION, FundingRequest)` (see encodeHookData).
/// @notice Binds a fixed vault-token allocation to a Taskmarket task on Base.
/// @dev Mandatory Taskmarket callbacks only reserve funds and commit compact outcome data.
///      Settlement installation remains a permissionless, resumable operation outside the hook gas
///      boundary. Taskmarket's independent USDC payout is never transferred by this contract.
///
///      V1 is Base-local only. This is the single canonical, protocol-owned deployment of this
///      hook -- UUPS-upgradeable so an in-place logic fix can ship without redeploying, the same
///      pattern already used by this protocol's default token reward hook. Vaults it talks
///      to are immutable EIP-1167 clones; this hook holds no upgrade authority over a vault
///      owner's tokens.
contract SponsoredTaskHookV2 is BaseTMPHookV2, ReentrancyGuard, Ownable2StepUpgradeable, UUPSUpgradeable {
    using Math for uint256;

    uint8 public constant HOOK_DATA_VERSION = 1;
    uint8 public constant ROUTE_BASE_LOCAL = 0;
    /// @dev Gas-safety threshold, not a product cap: `_commitCompletion` loops over awards to build
    /// `awardsDigest` inside the mandatory `checkComplete` callback, under the Diamond's fixed
    /// 1,000,000 gas hook stipend. Above this count, the sponsor reservation is released and the
    /// allocation is marked unsettleable rather than risking out-of-gas -- Taskmarket's own USDC
    /// settlement is never blocked by this hook. Shared ceiling with Taskmarket's default
    /// TaskTokenRewardHook: live-fork measurements with aged wallets and claimable writes used
    /// ~754k gas on Base Mainnet and ~765k on Base Sepolia for eight awards, leaving ~22% headroom.
    uint32 public constant MAX_AWARDS = 8;

    enum HookStatus {
        None,
        Reserved,
        CompletionCommitted,
        ReleaseCommitted,
        SettlementPrepared,
        Released,
        DefaultedByOwner,
        AwardCountExceeded
    }

    struct FundingRequest {
        uint8 route;
        address vault;
        bytes32 vaultId;
        bytes32 allocationId;
        uint64 epoch;
        uint16 feeBps;
        address feeRecipient;
        uint256 grossAmount;
        bytes32 taskTermsHash;
    }

    struct TaskAllocation {
        uint8 route;
        address vault;
        bytes32 vaultId;
        bytes32 allocationId;
        address manager;
        uint64 epoch;
        uint16 feeBps;
        address feeRecipient;
        uint256 grossAmount;
        uint256 nativePayoutPool;
        ITMPCore.VerdictType verdictType;
        bytes32 awardsDigest;
        uint32 awardCount;
        bytes32 rewardsRoot;
        uint32 leafCount;
        uint256 sponsoredTaskTotal;
        uint256 feeTotal;
        uint256 distributedGross;
        HookStatus status;
        /// @dev Rev028: the task's requester of record. `manager` is the account the vault charges,
        ///      which differs from it for a project task an operator created. Appended last.
        address requester;
    }

    IERC20 public immutable usdc;
    ISponsoredTaskRegistry public immutable registry;

    /// @dev Fixed-slot storage, the same pattern `TaskTokenRewardHook` uses and the Diamond's own
    ///      `AppStorage` established: this contract sits behind a proxy, so ordinary sequential
    ///      state variables would have their slots repointed by any later insertion above them.
    ///      Fields must only ever be APPENDED, never inserted, reordered, or removed.
    struct HookStorage {
        mapping(bytes32 taskId => TaskAllocation allocation) taskAllocations;
        mapping(address vault => mapping(bytes32 allocationId => bytes32 taskId)) taskByAllocation;
    }

    bytes32 private constant HOOK_STORAGE_SLOT = keccak256("taskmarket.sponsoredtaskhookv2.storage.v1");

    function _s() private pure returns (HookStorage storage hs) {
        bytes32 slot = HOOK_STORAGE_SLOT;
        assembly {
            hs.slot := slot
        }
    }

    error ZeroAddress();
    error InvalidContract(address account);
    error InvalidHookDataVersion(uint8 version);
    error InvalidRoute(uint8 route);
    error InvalidHookContext(bytes32 taskId);
    error InvalidFundingRequest();
    error WrongPaymentToken(address expected, address actual);
    error AllocationAlreadyExists(bytes32 taskId);
    error AllocationNotFound(bytes32 taskId);
    error AllocationBindingConflict(address vault, bytes32 allocationId, bytes32 taskId);
    error AllocationWrongStatus(bytes32 taskId, HookStatus status);
    error VaultMismatch();
    error VaultExited(bytes32 vaultId, uint64 epoch);
    error TaskTermsMismatch(bytes32 expected, bytes32 actual);
    error SponsorshipTermsFrozen();
    error TaskNotTerminal(bytes32 taskId, ITMPCore.TaskStatus status);
    error VerdictNotIssued();
    error VerdictCommitmentMismatch(bytes32 taskId);
    error AwardsRequired(bytes32 taskId);
    error SettlementMismatch(bytes32 taskId);

    error OwnershipRenunciationDisabled();
    event SponsoredTaskFunded(
        bytes32 indexed taskId,
        bytes32 indexed vaultId,
        bytes32 indexed allocationId,
        address vault,
        address manager,
        uint8 route,
        uint64 epoch,
        uint256 grossAmount,
        uint16 feeBps,
        address feeRecipient,
        bytes32 taskTermsHash
    );
    event CompletionCommitted(
        bytes32 indexed taskId,
        bytes32 indexed allocationId,
        ITMPCore.VerdictType verdictType,
        bytes32 awardsDigest,
        uint32 awardCount,
        uint256 nativePayoutPool
    );
    event TerminalReleaseCommitted(bytes32 indexed taskId, bytes32 indexed allocationId);
    event ForfeitReservationRetained(bytes32 indexed taskId, bytes32 indexed allocationId, address indexed worker);
    event SponsoredTaskEntitlement(
        bytes32 indexed taskId,
        uint256 indexed leafIndex,
        address indexed worker,
        uint256 awardIndex,
        uint256 grossAmount,
        uint256 feeAmount,
        uint256 netAmount,
        bytes32 leaf
    );
    event SettlementPrepared(
        bytes32 indexed taskId,
        bytes32 indexed allocationId,
        bytes32 rewardsRoot,
        uint32 leafCount,
        uint256 sponsoredTaskTotal,
        uint256 feeTotal,
        uint256 distributedGross,
        uint256 releasedGross,
        uint8 route
    );
    event ReservationReleased(bytes32 indexed taskId, bytes32 indexed allocationId, uint8 route);
    event SponsoredTaskDefaultedByOwner(bytes32 indexed taskId, bytes32 indexed vaultId, bytes32 indexed allocationId);
    event SponsoredTaskUnsettleableAwardCount(bytes32 indexed taskId, bytes32 indexed allocationId, uint256 awardCount);
    event SponsoredTaskDefaultedByRequester(
        bytes32 indexed taskId, bytes32 indexed allocationId, address indexed requester
    );

    /// @dev Immutable dependencies are fixed for the life of this implementation contract and are
    ///      shared by every proxy that ever points at it -- correct only because there is exactly
    ///      one canonical deployment of this hook. `_disableInitializers` prevents anyone from
    ///      calling `initialize` directly on the implementation, per the same pattern documented
    ///      on `TaskTokenRewardHook`.
    constructor(address taskmarket_, IERC20 usdc_, ISponsoredTaskRegistry registry_) BaseTMPHookV2(taskmarket_) {
        if (address(usdc_) == address(0) || address(registry_) == address(0)) revert ZeroAddress();
        if (address(usdc_).code.length == 0) revert InvalidContract(address(usdc_));
        if (address(registry_).code.length == 0) revert InvalidContract(address(registry_));
        usdc = usdc_;
        registry = registry_;
        _disableInitializers();
    }

    function initialize(address owner_) external initializer {
        __Ownable_init(owner_);
    }

    function _authorizeUpgrade(address) internal override onlyOwner { }

    /// @dev Ownership moves in two steps and is never renounced: a one-step transfer to a wrong
    ///      address, or a renounce, would permanently lose upgrade authority.
    function renounceOwnership() public pure override {
        revert OwnershipRenunciationDisabled();
    }

    /// @dev Split into two getters rather than one returning the full 19-field `TaskAllocation`
    ///      -- a single external function returning the whole struct trips `forge coverage
    ///      --ir-minimum`'s stack-too-deep limit purely on its own ABI-encoded return (the
    ///      unoptimized encoder cannot pack that many fields into available stack slots), a
    ///      failure this repo has already hit once for this exact struct (see
    ///      `_recordAllocation`'s own doc comment) but never before for a *return value* rather
    ///      than a local. Callers needing the full allocation combine both.
    function taskAllocationFunding(bytes32 taskId)
        external
        view
        returns (
            uint8 route,
            address vault,
            bytes32 vaultId,
            bytes32 allocationId,
            address manager,
            uint64 epoch,
            uint16 feeBps,
            address feeRecipient,
            uint256 grossAmount,
            uint256 nativePayoutPool
        )
    {
        TaskAllocation storage a = _s().taskAllocations[taskId];
        return (
            a.route,
            a.vault,
            a.vaultId,
            a.allocationId,
            a.manager,
            a.epoch,
            a.feeBps,
            a.feeRecipient,
            a.grossAmount,
            a.nativePayoutPool
        );
    }

    function taskAllocationSettlement(bytes32 taskId)
        external
        view
        returns (
            ITMPCore.VerdictType verdictType,
            bytes32 awardsDigest,
            uint32 awardCount,
            bytes32 rewardsRoot,
            uint32 leafCount,
            uint256 sponsoredTaskTotal,
            uint256 feeTotal,
            uint256 distributedGross,
            HookStatus status
        )
    {
        TaskAllocation storage a = _s().taskAllocations[taskId];
        return (
            a.verdictType,
            a.awardsDigest,
            a.awardCount,
            a.rewardsRoot,
            a.leafCount,
            a.sponsoredTaskTotal,
            a.feeTotal,
            a.distributedGross,
            a.status
        );
    }

    function taskByAllocation(address vault, bytes32 allocationId) external view returns (bytes32) {
        return _s().taskByAllocation[vault][allocationId];
    }

    function encodeHookData(FundingRequest calldata request) external pure returns (bytes memory) {
        return abi.encode(HOOK_DATA_VERSION, request);
    }

    function currentTaskTermsHash(bytes32 taskId) external view returns (bytes32) {
        ITMPCore.TaskContext memory context = ITMPDiamond(diamond).getTaskContext(taskId);
        return _currentTermsHash(taskId, context);
    }

    /// @notice Permissionlessly installs or queues the committed multi-winner settlement.
    function finalizeSettlement(bytes32 taskId, ITMPCore.Award[] calldata awards)
        external
        nonReentrant
        returns (bytes32 rewardsRoot)
    {
        TaskAllocation storage allocation = _requireAllocation(taskId);
        // Rev030: a stored verdict is the awards the diamond paid; a provisional commitment from the
        // core awards gives way to it first, so only the paid awards can settle.
        if (allocation.status == HookStatus.CompletionCommitted) _adoptStoredVerdict(taskId, allocation);
        ITMPCore.Award[] memory awardsMemory = awards;
        rewardsRoot = _finalizeSettlement(taskId, allocation, awardsMemory);
    }

    /// @notice Permissionlessly resolves a terminal cancellation or expiry after a missed callback.
    function finalizeRelease(bytes32 taskId) external nonReentrant returns (HookStatus) {
        TaskAllocation storage allocation = _requireAllocation(taskId);
        ITMPCore.Task memory task = ITMPCore(diamond).getTask(taskId);
        if (task.status != ITMPCore.TaskStatus.Cancelled && task.status != ITMPCore.TaskStatus.Expired) {
            revert TaskNotTerminal(taskId, task.status);
        }
        if (allocation.status == HookStatus.Reserved) allocation.status = HookStatus.ReleaseCommitted;
        _executeRelease(taskId, allocation);
        return allocation.status;
    }

    /// @notice Repairs a swallowed after-hook using Taskmarket's authoritative terminal state.
    /// @dev Evaluator verdicts are persisted and can be finalized here. Manual split awards must be
    ///      supplied to `finalizeSettlement`; their mandatory checkComplete commitment proves them.
    function reconcile(bytes32 taskId) external nonReentrant returns (HookStatus) {
        TaskAllocation storage allocation = _requireAllocation(taskId);
        if (
            allocation.status == HookStatus.SettlementPrepared || allocation.status == HookStatus.Released
                || allocation.status == HookStatus.DefaultedByOwner
                || allocation.status == HookStatus.AwardCountExceeded
        ) return allocation.status;

        ITMPCore.Task memory task = ITMPCore(diamond).getTask(taskId);
        if (task.id != taskId || task.requester != allocation.requester) revert InvalidHookContext(taskId);

        if (task.status == ITMPCore.TaskStatus.Cancelled || task.status == ITMPCore.TaskStatus.Expired) {
            if (allocation.status == HookStatus.Reserved) allocation.status = HookStatus.ReleaseCommitted;
            _executeRelease(taskId, allocation);
            return allocation.status;
        }
        if (task.status != ITMPCore.TaskStatus.Accepted) revert TaskNotTerminal(taskId, task.status);

        if (allocation.status == HookStatus.CompletionCommitted) {
            HookStatus settled = _reconcileCommittedCompletion(taskId, allocation);
            if (settled != HookStatus.CompletionCommitted) return settled;
        }

        // An accepted task with no completion commitment: Taskmarket accepted it without running
        // checkComplete (a verdict finalized after the task's expiry skips the check hooks), in any
        // mode. A stored evaluator verdict is committed as issued; an auction with none pays its
        // sole worker the accepted price. Any other mode with no verdict has nothing to rebuild.
        if (allocation.status == HookStatus.Reserved) return _reconcileUncommitted(taskId, allocation, task);

        revert AwardsRequired(taskId);
    }

    /// @notice Updates local discovery state after an owner emergency exit.
    function refreshOwnerDefault(bytes32 taskId) external returns (bool changed) {
        TaskAllocation storage allocation = _requireAllocation(taskId);
        if (allocation.route != ROUTE_BASE_LOCAL) return false;
        if (allocation.status == HookStatus.Released || allocation.status == HookStatus.DefaultedByOwner) return false;
        ISponsoredTasksVault vault = ISponsoredTasksVault(allocation.vault);
        if (
            vault.effectiveAllocationStatus(allocation.allocationId)
                != SponsoredTaskTypes.AllocationStatus.DefaultedByOwner
        ) {
            return false;
        }
        allocation.status = HookStatus.DefaultedByOwner;
        emit SponsoredTaskDefaultedByOwner(taskId, allocation.vaultId, allocation.allocationId);
        return true;
    }

    function _checkFund(bytes32 taskId, ITMPCore.TaskContext memory ctx, bytes memory hookData)
        internal
        returns (bool)
    {
        if (
            taskId == bytes32(0) || taskId != ctx.taskId || ctx.requester == address(0) || ctx.reward == 0
                || ctx.currentState != ITMPCore.TaskStatus.Open
        ) revert InvalidHookContext(taskId);
        if (ctx.paymentToken != address(usdc)) revert WrongPaymentToken(address(usdc), ctx.paymentToken);
        if (_s().taskAllocations[taskId].status != HookStatus.None) revert AllocationAlreadyExists(taskId);

        (uint8 version, FundingRequest memory request) = abi.decode(hookData, (uint8, FundingRequest));
        if (version != HOOK_DATA_VERSION) revert InvalidHookDataVersion(version);
        _validateFundingRequest(request);

        bytes32 termsHash = _currentTermsHash(taskId, ctx);
        if (request.taskTermsHash != termsHash) revert TaskTermsMismatch(request.taskTermsHash, termsHash);

        if (request.allocationId != bytes32(0)) revert InvalidFundingRequest();
        bytes32 allocationId = taskId;
        address manager = _chargedManager(taskId, ctx.requester);
        _reserveLocal(taskId, manager, request, termsHash);

        bytes32 existingTask = _s().taskByAllocation[request.vault][allocationId];
        if (existingTask != bytes32(0)) {
            revert AllocationBindingConflict(request.vault, allocationId, existingTask);
        }

        _recordAllocation(taskId, allocationId, manager, ctx.requester, request, termsHash);
        return true;
    }

    /// @dev Split out of `_checkFund` so the 19-field `TaskAllocation` struct literal doesn't
    ///      share a stack frame with `_checkFund`'s other locals -- the combined version tripped
    ///      `forge coverage --ir-minimum`'s stack-too-deep limit (unoptimized IR keeps every
    ///      local live, unlike the default optimized build).
    function _recordAllocation(
        bytes32 taskId,
        bytes32 allocationId,
        address manager,
        address requester,
        FundingRequest memory request,
        bytes32 termsHash
    ) private {
        _s().taskAllocations[taskId] = TaskAllocation({
            route: request.route,
            vault: request.vault,
            vaultId: request.vaultId,
            allocationId: allocationId,
            manager: manager,
            epoch: request.epoch,
            feeBps: request.feeBps,
            feeRecipient: request.feeRecipient,
            grossAmount: request.grossAmount,
            nativePayoutPool: 0,
            verdictType: ITMPCore.VerdictType.APPROVE,
            awardsDigest: bytes32(0),
            awardCount: 0,
            rewardsRoot: bytes32(0),
            leafCount: 0,
            sponsoredTaskTotal: 0,
            feeTotal: 0,
            distributedGross: 0,
            status: HookStatus.Reserved,
            requester: requester
        });
        _s().taskByAllocation[request.vault][allocationId] = taskId;

        emit SponsoredTaskFunded(
            taskId,
            request.vaultId,
            allocationId,
            request.vault,
            manager,
            request.route,
            request.epoch,
            request.grossAmount,
            request.feeBps,
            request.feeRecipient,
            termsHash
        );
    }

    function _checkComplete(bytes32 taskId, ITMPCore.TaskContext memory ctx, ITMPCore.Verdict memory verdict)
        internal
        returns (bool)
    {
        TaskAllocation storage allocation = _requireMatchingAllocation(taskId, ctx);
        HookStatus prior = allocation.status;
        // A full owner exit terminates only the project-token sponsor. Once its default has been
        // reflected locally, this mandatory hook must not block Taskmarket's independent USDC rail.
        if (prior == HookStatus.DefaultedByOwner) return true;
        _commitCompletion(taskId, allocation, ctx, verdict);
        // Rev031: a task with no evaluator reaches this callback only through the requester's
        // acceptSubmission(s) (an evaluator verdict, and so an appeal and a dispute, needs an
        // evaluator), so an award list over the ceiling is the requester's own. No balance effect:
        // the release stands; the event records who caused it.
        if (
            prior == HookStatus.Reserved && allocation.status == HookStatus.AwardCountExceeded
                && ctx.evaluator == address(0)
        ) emit SponsoredTaskDefaultedByRequester(taskId, allocation.allocationId, ctx.requester);
        return true;
    }

    /// @dev Award-count overflow is handled at the mandatory completion boundary (`_commitCompletion`),
    ///      which releases the sponsor reservation and marks it unsettleable rather than reverting
    ///      `evaluate()` -- Taskmarket's own USDC lifecycle must never be blocked by this hook.
    function _checkEvaluate(bytes32 taskId, ITMPCore.TaskContext memory ctx, address) internal view returns (bool) {
        TaskAllocation storage allocation = _requireMatchingAllocation(taskId, ctx);
        // Evaluation is part of Taskmarket's independent USDC lifecycle. There is no sponsor award
        // commitment left to protect after the owner has terminally defaulted the vault.
        if (allocation.status == HookStatus.DefaultedByOwner) return true;
        if (allocation.status != HookStatus.Reserved) revert AllocationWrongStatus(taskId, allocation.status);
        return true;
    }

    function _onComplete(bytes32 taskId, ITMPCore.TaskContext memory ctx, ITMPCore.Verdict memory verdict) internal {
        TaskAllocation storage allocation = _s().taskAllocations[taskId];
        if (allocation.status == HookStatus.None || allocation.requester != ctx.requester) return;
        if (allocation.status == HookStatus.Reserved) _commitCompletion(taskId, allocation, ctx, verdict);
    }

    function _onCancel(bytes32 taskId, ITMPCore.TaskContext memory ctx) internal {
        _commitAndTryRelease(taskId, ctx, ITMPCore.TaskStatus.Cancelled);
    }

    function _onExpire(bytes32 taskId, ITMPCore.TaskContext memory ctx) internal {
        _commitAndTryRelease(taskId, ctx, ITMPCore.TaskStatus.Expired);
    }

    /// @dev A forfeit that ends the task (a rejected delivery whose outcome is a refund leaves it
    ///      Expired, and the diamond dispatches only afterForfeit) releases the reservation as
    ///      afterExpire would. A forfeit that reopens the task keeps the reservation for the next
    ///      worker.
    function _onForfeit(bytes32 taskId, ITMPCore.TaskContext memory ctx, address worker) internal {
        if (ctx.currentState == ITMPCore.TaskStatus.Expired) {
            _commitAndTryRelease(taskId, ctx, ITMPCore.TaskStatus.Expired);
            return;
        }
        TaskAllocation storage allocation = _s().taskAllocations[taskId];
        if (allocation.status != HookStatus.Reserved || allocation.requester != ctx.requester) return;
        emit ForfeitReservationRetained(taskId, allocation.allocationId, worker);
    }

    /// @dev Rev030: the commitment `beforeAccept` makes from the core verdict is provisional. When
    ///      a transforming hook replaces the awards, the diamond stores the awards it paid as the
    ///      task's verdict, and `afterComplete`, `reconcile` and `finalizeSettlement` recommit from
    ///      it (`_adoptStoredVerdict`). An accept no hook changed stores no verdict, so this
    ///      commitment stands, and settlement proves the awards against it as before.
    function _commitCompletion(
        bytes32 taskId,
        TaskAllocation storage allocation,
        ITMPCore.TaskContext memory ctx,
        ITMPCore.Verdict memory verdict
    ) private {
        if (!verdict.issued) revert VerdictNotIssued();
        HookStatus status = allocation.status;
        if (status != HookStatus.Reserved && status != HookStatus.AwardCountExceeded) {
            revert AllocationWrongStatus(taskId, status);
        }
        _commit(
            taskId,
            allocation,
            verdict.verdictType,
            verdict.awards,
            _nativePayoutPool(taskId, ctx.mode, ctx.reward, ctx.evaluatorFeeBps)
        );
    }

    /// @dev Rev030: the settled awards, when the diamond stored them, replace the commitment. The
    ///      native payout pool depends only on the task's terms, so it is kept. Never reverts on the
    ///      award count (an oversized stored verdict releases the reservation), so it is safe in
    ///      `afterComplete`.
    function _adoptStoredVerdict(bytes32 taskId, TaskAllocation storage allocation) private {
        ITMPCore.Verdict memory verdict = ITMPDiamond(diamond).getTaskVerdict(taskId);
        if (verdict.issued) {
            _commit(taskId, allocation, verdict.verdictType, verdict.awards, allocation.nativePayoutPool);
        }
    }

    /// @dev Commits the completion of a `Reserved` allocation, or recommits a `CompletionCommitted`
    ///      one; an unchanged recommitment writes nothing. The count guard runs before the digest is
    ///      built, so an oversized verdict releases the sponsorship without spending more of the
    ///      hook's gas first. Only awards that pay something count toward `MAX_AWARDS`: a
    ///      zero-amount entry gets no leaf, so padding a verdict with them cannot void the
    ///      sponsorship. The digest and the stored `awardCount` still cover every entry.
    function _commit(
        bytes32 taskId,
        TaskAllocation storage allocation,
        ITMPCore.VerdictType verdictType,
        ITMPCore.Award[] memory awards,
        uint256 payoutPool
    ) private {
        uint256 count = awards.length;
        uint256 paying = SponsoredTaskSettlement.payingAwardCount(awards);
        if (paying > MAX_AWARDS) {
            _releaseForAwardOverflow(taskId, allocation, paying);
            return;
        }
        // An AwardCountExceeded allocation is already released and stays so.
        if (allocation.status == HookStatus.AwardCountExceeded) return;
        bytes32 digest = SponsoredTaskSettlement.awardsDigestMemory(taskId, verdictType, awards);
        // The digest binds the verdict type, the count and every award.
        if (allocation.status == HookStatus.CompletionCommitted && allocation.awardsDigest == digest) return;

        allocation.verdictType = verdictType;
        allocation.awardsDigest = digest;
        allocation.awardCount = uint32(count);
        allocation.nativePayoutPool = payoutPool;
        allocation.status = HookStatus.CompletionCommitted;
        emit CompletionCommitted(taskId, allocation.allocationId, verdictType, digest, uint32(count), payoutPool);
    }

    /// @dev The native pool PARTIAL awards scale against: the task's payment base minus the
    ///      evaluator fee taken on that same base, matching how Taskmarket pays the awards. An
    ///      auction escrows its price cap in `reward`, but pays out of the accepted price
    ///      (`stakeAmount`), so the pool is built from the accepted price.
    function _nativePayoutPool(bytes32 taskId, bytes4 mode, uint256 reward, uint256 evaluatorFeeBps)
        private
        view
        returns (uint256)
    {
        uint256 base = mode == TMP_AUCTION ? ITMPCore(diamond).getTask(taskId).stakeAmount : reward;
        return base - Math.mulDiv(base, evaluatorFeeBps, 10_000);
    }

    /// @dev Split out of `reconcile` to stay under `forge coverage --ir-minimum`'s stack limit.
    ///      A stored verdict is recommitted from first (rev030). Requester `acceptSubmission` stores
    ///      no verdict unless a transforming hook replaced the awards; its single award is rebuilt
    ///      from the task, and a wrong reconstruction reverts on the commitment digest. Returns the status
    ///      unchanged (`CompletionCommitted`) when nothing could be reconstructed.
    function _reconcileCommittedCompletion(bytes32 taskId, TaskAllocation storage allocation)
        private
        returns (HookStatus)
    {
        ITMPCore.Verdict memory verdict = ITMPDiamond(diamond).getTaskVerdict(taskId);
        ITMPCore.Award[] memory awards = verdict.awards;
        if (verdict.issued) {
            // Rev030: the stored verdict is what the diamond paid; recommit from it first. An
            // oversized one releases the sponsorship, and the settlement below then does nothing.
            _commit(taskId, allocation, verdict.verdictType, awards, allocation.nativePayoutPool);
        } else {
            if (allocation.awardCount != 1) return allocation.status;
            ITMPCore.Task memory task = ITMPCore(diamond).getTask(taskId);
            awards = new ITMPCore.Award[](1);
            // Acceptance reports an auction's accepted price (stakeAmount), not its cap.
            uint256 amount = task.mode == TMP_AUCTION ? task.stakeAmount : task.reward;
            awards[0] = ITMPCore.Award({ worker: task.worker, amount: amount, rank: 1 });
        }
        _finalizeSettlement(taskId, allocation, awards);
        return allocation.status;
    }

    /// @dev Split out of `reconcile` to stay under `forge coverage --ir-minimum`'s stack limit.
    ///      Commits what checkComplete would have committed: a stored evaluator verdict is used
    ///      as issued (its type and awards, against the same native pool), so a PARTIAL verdict
    ///      scales the sponsorship exactly as it would have at checkComplete. Without a stored
    ///      verdict the sole worker is paid the accepted price (stakeAmount), as an APPROVE.
    function _reconcileUncommitted(bytes32 taskId, TaskAllocation storage allocation, ITMPCore.Task memory task)
        private
        returns (HookStatus)
    {
        ITMPCore.Verdict memory verdict = ITMPDiamond(diamond).getTaskVerdict(taskId);
        // Nothing to rebuild without a stored verdict, unless the mode pays a single worker (Claim,
        // Pitch or Auction) and the task has one. Rev030: Claim and Pitch included, so a completion
        // whose afterComplete was swallowed still settles.
        bool singlePayee =
            task.worker != address(0) && (task.mode == TMP_AUCTION || task.mode == TMP_CLAIM || task.mode == TMP_PITCH);
        if (!verdict.issued && !singlePayee) revert AwardsRequired(taskId);
        ITMPCore.VerdictType verdictType = ITMPCore.VerdictType.APPROVE;
        ITMPCore.Award[] memory awards;
        if (verdict.issued) {
            verdictType = verdict.verdictType;
            awards = verdict.awards;
        } else {
            awards = LibSettledAwards.singlePayee(diamond, taskId);
        }
        // An oversized stored verdict releases the sponsorship; the settlement below then does nothing.
        _commit(
            taskId,
            allocation,
            verdictType,
            awards,
            _nativePayoutPool(
                taskId, task.mode, task.reward, ITMPDiamond(diamond).getTaskEvaluatorConfig(taskId).evaluatorFeeBps
            )
        );
        _finalizeSettlement(taskId, allocation, awards);
        return allocation.status;
    }

    function _finalizeSettlement(bytes32 taskId, TaskAllocation storage allocation, ITMPCore.Award[] memory awards)
        private
        returns (bytes32 rewardsRoot)
    {
        if (allocation.status == HookStatus.DefaultedByOwner || allocation.status == HookStatus.AwardCountExceeded) {
            return bytes32(0);
        }
        if (allocation.status == HookStatus.SettlementPrepared) {
            return allocation.rewardsRoot;
        }
        if (allocation.status != HookStatus.CompletionCommitted) {
            revert AllocationWrongStatus(taskId, allocation.status);
        }

        ITMPCore.Task memory task = ITMPCore(diamond).getTask(taskId);
        if (task.status != ITMPCore.TaskStatus.Accepted) revert TaskNotTerminal(taskId, task.status);
        bytes32 suppliedDigest = SponsoredTaskSettlement.awardsDigestMemory(taskId, allocation.verdictType, awards);
        if (suppliedDigest != allocation.awardsDigest || awards.length != allocation.awardCount) {
            revert VerdictCommitmentMismatch(taskId);
        }

        SponsoredTaskSettlement.Result memory result = SponsoredTaskSettlement.calculate(
            SponsoredTaskSettlement.SettlementIdentity({
                vaultId: allocation.vaultId,
                vaultEpoch: allocation.epoch,
                allocationId: allocation.allocationId,
                taskId: taskId
            }),
            allocation.grossAmount,
            allocation.nativePayoutPool,
            allocation.feeBps,
            allocation.verdictType,
            awards
        );

        if (_defaultIfOwnerExited(taskId, allocation)) return bytes32(0);
        ISponsoredTasksVault vault = ISponsoredTasksVault(allocation.vault);

        return _installSettlementAndEmit(taskId, allocation, vault, result);
    }

    /// @dev Split out of `_finalizeSettlement` so each function holds fewer simultaneously-live
    ///      locals -- the combined version tripped `forge coverage --ir-minimum`'s stack-too-deep
    ///      limit (unoptimized IR keeps every local live, unlike the default optimized build).
    function _installSettlementAndEmit(
        bytes32 taskId,
        TaskAllocation storage allocation,
        ISponsoredTasksVault vault,
        SponsoredTaskSettlement.Result memory result
    ) private returns (bytes32 rewardsRoot) {
        // `changed` is false only when this exact settlement was already installed (idempotent
        // retry) -- installSettlement() reverts on every real conflict, so the flag needs no check.
        // slither-disable-next-line unused-return
        vault.installSettlement(
            allocation.allocationId,
            taskId,
            result.rewardsRoot,
            result.leafCount,
            result.sponsoredTaskTotal,
            result.feeTotal,
            result.distributedGross
        );

        allocation.rewardsRoot = result.rewardsRoot;
        allocation.leafCount = result.leafCount;
        allocation.sponsoredTaskTotal = result.sponsoredTaskTotal;
        allocation.feeTotal = result.feeTotal;
        allocation.distributedGross = result.distributedGross;
        allocation.status = HookStatus.SettlementPrepared;

        uint256 entitlementCount = result.entitlements.length;
        for (uint256 i; i < entitlementCount; ++i) {
            SponsoredTaskSettlement.Entitlement memory entitlement = result.entitlements[i];
            emit SponsoredTaskEntitlement(
                taskId,
                entitlement.leafIndex,
                entitlement.worker,
                entitlement.awardIndex,
                entitlement.grossAmount,
                entitlement.feeAmount,
                entitlement.netAmount,
                entitlement.leaf
            );
        }
        emit SettlementPrepared(
            taskId,
            allocation.allocationId,
            result.rewardsRoot,
            result.leafCount,
            result.sponsoredTaskTotal,
            result.feeTotal,
            result.distributedGross,
            result.releasedGross,
            allocation.route
        );
        return result.rewardsRoot;
    }

    /// @dev Reached from the mandatory `checkComplete` boundary and, rev030, from `afterComplete`
    ///      (both through `_commit`), so it must never revert: an oversized verdict releases the reservation back to `available`
    ///      and marks the sponsor terminally unsettleable, while Taskmarket's own USDC settlement
    ///      proceeds unaffected in the same transaction.
    function _releaseForAwardOverflow(bytes32 taskId, TaskAllocation storage allocation, uint256 count) private {
        if (
            allocation.status == HookStatus.AwardCountExceeded || allocation.status == HookStatus.DefaultedByOwner
                || allocation.status == HookStatus.Released
        ) return;
        // Rev030: a provisional commitment (CompletionCommitted) is released too, when the awards the
        // diamond settled exceed the bound.
        if (allocation.status != HookStatus.Reserved && allocation.status != HookStatus.CompletionCommitted) {
            revert AllocationWrongStatus(taskId, allocation.status);
        }

        if (_defaultIfOwnerExited(taskId, allocation)) return;
        ISponsoredTasksVault vault = ISponsoredTasksVault(allocation.vault);
        // `changed` is false only when this allocation was already released (idempotent retry) --
        // safe to ignore, the caller only needs the release to have happened by return.
        // slither-disable-next-line unused-return
        vault.releaseTask(allocation.allocationId);
        allocation.status = HookStatus.AwardCountExceeded;
        emit SponsoredTaskUnsettleableAwardCount(taskId, allocation.allocationId, count);
    }

    /// @dev Marks the allocation DefaultedByOwner when its vault exited after it was reserved (the
    ///      vault's epoch moved on). Shared by the settlement and release paths, which each stop
    ///      when it returns true.
    function _defaultIfOwnerExited(bytes32 taskId, TaskAllocation storage allocation) private returns (bool) {
        ISponsoredTasksVault vault = ISponsoredTasksVault(allocation.vault);
        if (vault.status() != SponsoredTaskTypes.VaultStatus.Exited || vault.epoch() == allocation.epoch) {
            return false;
        }
        allocation.status = HookStatus.DefaultedByOwner;
        emit SponsoredTaskDefaultedByOwner(taskId, allocation.vaultId, allocation.allocationId);
        return true;
    }

    function _commitAndTryRelease(bytes32 taskId, ITMPCore.TaskContext memory ctx, ITMPCore.TaskStatus expected)
        private
    {
        TaskAllocation storage allocation = _s().taskAllocations[taskId];
        if (
            allocation.status == HookStatus.None || allocation.requester != ctx.requester || ctx.taskId != taskId
                || ctx.currentState != expected
        ) return;
        if (allocation.status == HookStatus.Released || allocation.status == HookStatus.DefaultedByOwner) return;
        if (allocation.status != HookStatus.Reserved && allocation.status != HookStatus.ReleaseCommitted) return;
        allocation.status = HookStatus.ReleaseCommitted;
        emit TerminalReleaseCommitted(taskId, allocation.allocationId);
        _executeRelease(taskId, allocation);
    }

    function _executeRelease(bytes32 taskId, TaskAllocation storage allocation) private {
        if (allocation.status == HookStatus.Released || allocation.status == HookStatus.DefaultedByOwner) return;
        if (allocation.status != HookStatus.ReleaseCommitted) {
            revert AllocationWrongStatus(taskId, allocation.status);
        }

        if (_defaultIfOwnerExited(taskId, allocation)) return;
        ISponsoredTasksVault vault = ISponsoredTasksVault(allocation.vault);
        // `changed` is false only when this allocation was already released (idempotent retry) --
        // safe to ignore, the caller only needs the release to have happened by return.
        // slither-disable-next-line unused-return
        vault.releaseTask(allocation.allocationId);
        allocation.status = HookStatus.Released;
        emit ReservationReleased(taskId, allocation.allocationId, allocation.route);
    }

    /// @dev Sequential single-condition checks rather than one large OR-chain, and the vault
    ///      re-derived per check rather than held live throughout -- the combined form tripped
    ///      `forge coverage --ir-minimum`'s stack-too-deep limit (unoptimized IR keeps every one
    ///      of six external-call return values plus the request/termsHash locals live at once).
    function _reserveLocal(bytes32 taskId, address manager, FundingRequest memory request, bytes32 termsHash) private {
        if (request.vault.code.length == 0) revert InvalidContract(request.vault);
        _requireMatchingVault(request);
        ISponsoredTasksVault(request.vault)
            .reserveTask(
                taskId,
                taskId,
                manager,
                request.grossAmount,
                request.epoch,
                request.feeBps,
                request.feeRecipient,
                termsHash
            );
    }

    function _requireMatchingVault(FundingRequest memory request) private view {
        if (!registry.isVault(request.vault)) revert VaultMismatch();
        if (registry.vaultIdOf(request.vault) != request.vaultId) revert VaultMismatch();
        ISponsoredTasksVault vault = ISponsoredTasksVault(request.vault);
        if (vault.vaultId() != request.vaultId) revert VaultMismatch();
        if (vault.settlementChain() != block.chainid) revert VaultMismatch();
        if (vault.epoch() != request.epoch) revert VaultMismatch();
        if (vault.status() != SponsoredTaskTypes.VaultStatus.Active) revert VaultMismatch();
        if (vault.controller() != address(this)) revert VaultMismatch();
    }

    function _validateFundingRequest(FundingRequest memory request) private pure {
        if (request.route != ROUTE_BASE_LOCAL) revert InvalidRoute(request.route);
        if (
            request.vault == address(0) || request.vaultId == bytes32(0) || request.epoch == 0
                || request.grossAmount == 0 || request.feeBps > 10_000 || request.taskTermsHash == bytes32(0)
                || (request.feeBps != 0 && request.feeRecipient == address(0))
        ) revert InvalidFundingRequest();
    }

    function _requireAllocation(bytes32 taskId) private view returns (TaskAllocation storage allocation) {
        allocation = _s().taskAllocations[taskId];
        if (allocation.status == HookStatus.None) revert AllocationNotFound(taskId);
    }

    function _requireMatchingAllocation(bytes32 taskId, ITMPCore.TaskContext memory ctx)
        private
        view
        returns (TaskAllocation storage allocation)
    {
        allocation = _requireAllocation(taskId);
        if (ctx.taskId != taskId || ctx.requester != allocation.requester) revert InvalidHookContext(taskId);
    }

    /// @dev Who a funded task charges: the account that actually created it. See
    ///      `SponsoredTaskHook._chargedManager`.
    function _chargedManager(bytes32 taskId, address requester) private view returns (address) {
        address creator = ITMPProject(diamond).taskCreatedBy(taskId);
        return creator == address(0) ? requester : creator;
    }

    /// @dev Inlines what `SponsoredTaskTerms.currentHash`/`.hash` used to do, rather than calling
    ///      them as library functions -- an internal call across the library boundary, however
    ///      trivial the callee, tripped `forge coverage --ir-minimum`'s stack-too-deep limit for
    ///      every caller tried (this contract's full hook dispatcher, a bare wrapper with no other
    ///      code, the library's own test contract). Confirmed by isolating the two variants
    ///      against solc directly: swapping only the call-vs-inline boundary was the entire
    ///      difference between crashing and compiling clean. Neither library function exists
    ///      anymore; `test/SponsoredTaskTerms.t.sol`'s pinned cross-language vector check computes
    ///      the same `keccak256(abi.encode(TASK_TERMS_TYPEHASH, terms))` inline too.
    function _currentTermsHash(bytes32 taskId, ITMPCore.TaskContext memory ctx) private view returns (bytes32) {
        ITMPDiamond market = ITMPDiamond(diamond);
        ITMPCore.Task memory task = market.getTask(taskId);
        ITMPCore.TaskMetadata memory metadata = market.getTaskMetadata(taskId);
        ITMPCore.TaskEvaluatorConfig memory evaluator = market.getTaskEvaluatorConfig(taskId);
        ITMPCore.TaskAuctionConfig memory auction = market.getTaskAuctionConfig(taskId);
        ITMPCore.TaskPitchConfig memory pitch = market.getTaskPitchConfig(taskId);
        address[] memory hooks = market.getTaskHooks(taskId);

        if (
            task.id != taskId || ctx.taskId != taskId || task.requester != ctx.requester || task.reward != ctx.reward
                || task.mode != ctx.mode || task.expiryTime < metadata.createdAt
                || (pitch.pitchDeadline != 0 && pitch.pitchDeadline < metadata.createdAt)
                || (auction.bidDeadline != 0 && auction.bidDeadline < metadata.createdAt)
        ) revert SponsoredTaskTerms.InvalidTaskContext(taskId);

        SponsoredTaskTerms.Terms memory terms = SponsoredTaskTerms.Terms({
            reward: task.reward,
            duration: task.expiryTime - metadata.createdAt,
            mode: task.mode,
            pitchDuration: pitch.pitchDeadline == 0 ? 0 : pitch.pitchDeadline - metadata.createdAt,
            bidDuration: auction.bidDeadline == 0 ? 0 : auction.bidDeadline - metadata.createdAt,
            auctionSubtype: auction.auctionSubtype,
            stakeRequired: task.stakeRequired,
            stakeBps: task.stakeBps,
            feeBps: task.feeBps,
            evaluator: evaluator.evaluator,
            evaluatorStake: evaluator.evaluatorStake,
            evaluatorFeeBps: evaluator.evaluatorFeeBps,
            evaluationWindow: evaluator.evaluationWindow,
            appealWindow: evaluator.appealWindow,
            disputeResolver: evaluator.disputeResolver,
            contentHash: metadata.contentHash,
            contentURIHash: keccak256(bytes(metadata.contentURI)),
            tagsHash: keccak256(abi.encode(ctx.tags)),
            hooksHash: keccak256(abi.encode(hooks))
        });
        bytes32 h = keccak256(
            abi.encode(
                SponsoredTaskTerms.TERMS_HASH_TYPEHASH,
                keccak256(abi.encode(SponsoredTaskTerms.TASK_TERMS_TYPEHASH, terms)),
                _settlementTermsHash(market, taskId)
            )
        );
        // The terms hash binds who holds the reservation, not its accept-by deadline.
        // slither-disable-next-line unused-return
        (address reserved,) = market.getReservation(taskId);
        return reserved == address(0)
            ? h
            : keccak256(abi.encode(SponsoredTaskTerms.RESERVED_TERMS_HASH_TYPEHASH, h, reserved));
    }

    /// @dev The second half of the terms commitment: the task's settlement policy as stored by the
    ///      Diamond. See `SponsoredTaskTerms.SETTLEMENT_TERMS_TYPEHASH`.
    function _settlementTermsHash(ITMPDiamond market, bytes32 taskId) private view returns (bytes32) {
        // The Diamond returns TaskTerms as 14 static words (version, stakeRequired, stakeBps, then the
        // settlement terms). Words 3 to 13 are exactly the settlement fields, in the order of
        // SETTLEMENT_TERMS_TYPEHASH, so they are hashed from the raw return data: decoding the whole
        // struct would only add range checks (and bytes) for values the Diamond itself produced.
        (bool ok, bytes memory ret) = address(market).staticcall(abi.encodeCall(ITMPDiamond.getTaskTerms, (taskId)));
        if (!ok || ret.length != 14 * 32) revert InvalidHookContext(taskId);
        bytes memory data = new bytes(12 * 32);
        bytes32 typehash = SponsoredTaskTerms.SETTLEMENT_TERMS_TYPEHASH;
        assembly ("memory-safe") {
            mstore(add(data, 32), typehash)
            for { let i := 0 } lt(i, 11) { i := add(i, 1) } {
                mstore(add(data, add(64, mul(i, 32))), mload(add(ret, add(128, mul(i, 32)))))
            }
        }
        return keccak256(data);
    }

    // -------------------------------------------------------------------------
    // rev028 Task Hook V2 callbacks
    // -------------------------------------------------------------------------

    /// @notice beforeCreate (0), beforeAssignEvaluator (1), beforeUpdate (2), beforeEvaluate (11),
    ///         beforeAccept (13), afterComplete (21), afterCancel (22), afterExpire (23),
    ///         afterForfeit (24). No result power. Rev030: bits 1 and 2 freeze the terms the sponsor
    ///         funded. The diamond snapshots capabilities at attach, so tasks created before the
    ///         upgrade keep their old bits and only new tasks are covered.
    uint32 public constant CAPABILITIES = (uint32(1) << 0) | (uint32(1) << 1) | (uint32(1) << 2) | (uint32(1) << 11)
        | (uint32(1) << 13) | (uint32(1) << 21) | (uint32(1) << 22) | (uint32(1) << 23) | (uint32(1) << 24);

    function hookCapabilities() external pure override returns (uint32) {
        return CAPABILITIES;
    }

    /// @dev V1 checkFund: `config` is the V1 hookData.
    function beforeCreate(bytes32 taskId, TaskContextV2 calldata ctx, bytes calldata config, bytes calldata)
        external
        override
        onlyDiamond
        returns (bytes4)
    {
        _checkFund(taskId, _v1(taskId, ctx), config);
        return this.beforeCreate.selector;
    }

    /// @dev Rev030: the evaluator is part of the funded terms hash, so it cannot change while the
    ///      sponsorship is active (any status but None, Released and DefaultedByOwner).
    function beforeAssignEvaluator(bytes32 taskId, TaskContextV2 calldata, address, bytes calldata)
        external
        view
        override
        returns (bytes4)
    {
        _requireNoActiveSponsorship(taskId);
        return this.beforeAssignEvaluator.selector;
    }

    /// @dev Rev030: the reward and other terms cannot change while the sponsorship is active.
    function beforeUpdate(bytes32 taskId, TaskContextV2 calldata, bytes calldata)
        external
        view
        override
        returns (bytes4)
    {
        _requireNoActiveSponsorship(taskId);
        return this.beforeUpdate.selector;
    }

    function _requireNoActiveSponsorship(bytes32 taskId) private view {
        _onlyDiamond();
        // None (0), Released (5) and DefaultedByOwner (6) are the inactive statuses (mask 0x61).
        if ((0x61 >> uint8(_s().taskAllocations[taskId].status)) & 1 == 0) revert SponsorshipTermsFrozen();
    }

    /// @dev V1 checkEvaluate.
    function beforeEvaluate(bytes32 taskId, TaskContextV2 calldata ctx, ITMPCore.Verdict calldata, bytes calldata)
        external
        view
        override
        onlyDiamond
        returns (bytes4)
    {
        _checkEvaluate(taskId, _v1(taskId, ctx), ctx.actor);
        return this.beforeEvaluate.selector;
    }

    /// @dev V1 checkComplete. Also called, best effort, on dispute resolution and after expiry.
    function beforeAccept(bytes32 taskId, TaskContextV2 calldata ctx, ITMPCore.Verdict calldata verdict, bytes calldata)
        external
        override
        onlyDiamond
        returns (bytes4, SettlementDelta memory, ITMPCore.Award[] memory)
    {
        _checkComplete(taskId, _v1(taskId, ctx), verdict);
        return _allowAccept();
    }

    /// @dev V1 onComplete, sized from the awards the diamond settled (LibSettledAwards).
    ///      afterComplete carries no verdict, so a completion not yet committed (lapsed-review
    ///      settlement) is committed from the diamond's verdict, or the single award a single-payee
    ///      settlement pays. Rev030: a provisional commitment from `beforeAccept` is recommitted
    ///      from the stored verdict, which holds the awards a transforming hook made the diamond
    ///      pay; with none stored the core awards were paid and the commitment stands. Every other
    ///      status is left alone.
    function afterComplete(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        override
        onlyDiamond
    {
        TaskAllocation storage allocation = _s().taskAllocations[taskId];
        HookStatus status = allocation.status;
        if (status == HookStatus.CompletionCommitted) {
            _adoptStoredVerdict(taskId, allocation);
        } else if (status == HookStatus.Reserved) {
            _onComplete(taskId, _v1(taskId, ctx), LibSettledAwards.settledVerdict(diamond, taskId));
        }
    }

    function afterCancel(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        override
        onlyDiamond
    {
        _onCancel(taskId, _v1(taskId, ctx));
    }

    function afterExpire(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        override
        onlyDiamond
    {
        _onExpire(taskId, _v1(taskId, ctx));
    }

    function afterForfeit(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        override
        onlyDiamond
    {
        _onForfeit(taskId, _v1(taskId, ctx), ctx.worker);
    }

    /// @dev The V1 context the shared logic reads, from the diamond, with the status the V2 callback
    ///      reports (Disputed on a dispute resolution).
    function _v1(bytes32 taskId, TaskContextV2 calldata ctx) private view returns (ITMPCore.TaskContext memory c) {
        c = ITMPDiamond(diamond).getTaskContext(taskId);
        c.currentState = ctx.currentState;
    }
}
