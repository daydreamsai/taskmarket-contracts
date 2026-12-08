// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {
    Ownable2StepUpgradeable
} from "openzeppelin-contracts-upgradeable/contracts/access/Ownable2StepUpgradeable.sol";
import { OwnableUpgradeable } from "openzeppelin-contracts-upgradeable/contracts/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import { ITMPHookV2 } from "../interfaces/ITMPHookV2.sol";
import { ITMPCore } from "../interfaces/ITMPCore.sol";
import { ITMPDiamond } from "../interfaces/ITMPDiamond.sol";
import { ITMPHooksV2 } from "../interfaces/ITMPHooksV2.sol";

import { TMP_AUCTION, TMP_BENCHMARK, TMP_BOUNTY, TMP_CLAIM, TMP_PITCH } from "../interfaces/ITMPModes.sol";
import { IRewardVault } from "../interfaces/IRewardVault.sol";
import { IRewardVaultToken } from "../interfaces/IRewardVaultToken.sol";
import { EpochBudget } from "./EpochBudget.sol";
import { LibSettledAwards } from "./base/LibSettledAwards.sol";
import { LibWithdrawAuthorization } from "./base/LibWithdrawAuthorization.sol";

interface ISettlementStatus {
    function isSettling() external view returns (bool);
}

/// @title TaskTokenRewardHook
/// @notice Hook that credits DREAMS tokens to workers and requesters on task completion.
///         Two independent admin-set knobs determine the payout:
///           1. `bonusBps`     — the reward INTENSITY, expressed as a % of a task's USD
///                               value (e.g. 500 = 5%). This is the tokenomics decision
///                               (how generous the incentive is) and should stay stable.
///           2. `dreamsPerUsdc` — the pure DREAMS/USDC EXCHANGE RATE, tracking market
///                               price. Updating this to stay accurate as DREAMS' price
///                               moves does NOT change the effective bonus %, because the
///                               two are applied as separate steps:
///
///                                 usdBonusValue = rewardUsd * bonusBps / 10000
///                                 tokenReward   = usdBonusValue * dreamsPerUsdc / 1e6
///
///         Tokens are held in the hook as claimable escrow rather than pushed to wallets
///         immediately. Workers and requesters withdraw via `withdrawFor` called by the
///         trusted authorizedRelayer server wallet.
///
///         A wallet-age ramp limits rewards for new wallets, reducing incentive for Sybil
///         farming. Workers receive `workerSplitBps / 10000` of the reward; requesters
///         receive the remainder.
///
///         For Claim / Pitch / Auction tasks: bonusBps and rate both lock when the worker
///         is selected, tokens are reserved from the vault, and credited atomically at
///         completion.
///
///         For Bounty tasks: bonusBps, rate, and payment all happen atomically at
///         completion with no pre-reservation.
/// @title TaskTokenRewardHookV2
/// @notice rev028 Task Hook V2 port of TaskTokenRewardHook (the DREAMS reward hook), deployed beside
///         it behind its own proxy. Every task created after the rev028 cut is a V2 task, so the
///         reward hook for new tasks is this one; tasks created before the cut keep the V1 hook.
///         The reward logic is the V1 hook's, reached through the V2 callbacks at the end of this
///         file. Its configuration is empty (all configuration lives on this contract, as in V1).
///         Rev030: the completion bonus is paid in afterComplete from the awards the diamond
///         settled, not in beforeAccept, so it follows a transforming hook's result.
contract TaskTokenRewardHookV2 is ITMPHookV2, Ownable2StepUpgradeable, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    struct RewardState {
        uint256 rewardUsd; // USDC 6-decimal amount (= task reward)
        uint256 usdBonusValue; // rewardUsd * bonusBps/10000 at lock time; the USD basis
        // actually converted to tokens and consumed against EpochBudget caps
        uint256 startPrice; // dreamsPerUsdc snapshot at lock time (DREAMS wei per 1 USDC); 0 for bounty/unreserved
        uint256 reservedTokenAmount; // tokens reserved from vault (Path A only)
        address requester;
        address worker;
        bool reserved; // true for Claim/Pitch/Auction (pre-reserved)
        bool paid;
        uint64 consumedEpoch;
    }

    /// @notice A reserve release that was due, kept until both dependencies have released it.
    /// @dev A snapshot rather than a view of `RewardState`, because a reopened task can be
    ///      reserved again for a new worker, which rewrites `RewardState` before an earlier
    ///      failed release has been retried.
    struct ReleaseProgress {
        uint256 tokenAmount;
        uint256 usdAmount;
        address requester;
        address worker;
        uint64 consumedEpoch;
        bool vaultReleased;
        bool budgetReleased;
    }

    enum ReleaseDependency {
        Vault,
        Budget
    }

    /// @notice All hook state, held at a fixed slot rather than in sequential storage.
    /// @dev This contract sits behind a proxy, so its storage has to survive every future
    ///      upgrade. Declared normally, Solidity assigns state to slots 0, 1, 2... in
    ///      declaration order, and inserting, reordering or removing a field silently
    ///      repoints every field after it -- including `claimable`, which is real money.
    ///
    ///      Holding it all in one struct at a fixed `keccak256` slot removes that hazard
    ///      rather than guarding it: the struct's base never moves, so appending is always
    ///      safe and there is no slot budget to track. Same pattern and same reasoning as
    ///      `AppStorage` in LibAppStorage.sol -- the Diamond adopted it because facets share
    ///      one proxy's storage, and the upgrade safety it provides is exactly what this
    ///      contract needs now that it is upgradeable.
    ///
    ///      Fields must only ever be APPENDED. Never insert, reorder, or remove.
    struct HookStorage {
        IRewardVault vault;
        EpochBudget epochBudget;
        address diamond; // TaskMarket Diamond proxy for registry lookups
        // Storage rather than immutable: an immutable lives in the implementation's code
        // rather than in proxy storage, so every upgrade would have to re-supply it
        // identically and a mismatch would be silent.
        uint8 tokenDecimals;
        // DREAMS wei per 1 USDC (1e6 base units). Pure exchange rate -- tracks market price,
        // independent of the bonus % below.
        uint256 dreamsPerUsdc;
        // USD bonus intensity in bps of task value; e.g. 500 = 5%. The tokenomics knob,
        // independent of dreamsPerUsdc.
        uint16 bonusBps;
        // Claimable escrow -- pushed here from the vault, then claimed via withdrawFor().
        mapping(address => uint256) claimable;
        // Set once on a wallet's first hook interaction, never updated. Basis for the ramp.
        mapping(address => uint40) firstSeen;
        mapping(address => bool) banned;
        // Running sum of all claimable values; guards sweepUnclaimed against over-sweeping.
        uint256 totalClaimable;
        address token; // DREAMS token
        uint16 workerSplitBps; // worker's share in bps; default 8000 = 80%
        // The server key authorized to relay withdrawals. Named to match
        // TaskMarketForwarder's `authorizedRelayer`, because it is the same address: the
        // deploy scripts read it straight off the forwarder.
        address authorizedRelayer;
        uint40[3] rampThresholds; // age breakpoints: [2 weeks, 4 weeks, 8 weeks]
        uint16[4] rampMultipliers; // multipliers in bps: [0, 2500, 5000, 10000]
        mapping(bytes32 => RewardState) rewardStates;
        // Withdrawal authorizations already spent, keyed by keccak256(wallet, nonce). Keyed
        // by wallet as well as nonce so two wallets cannot collide on a shared nonce.
        mapping(bytes32 => bool) usedWithdrawNonce;
        // One-way: once true, wallet history can never be seeded again.
        bool walletHistorySealed;
        // One-way: once true, in-flight reward state can never be seeded again.
        bool rewardStateSealed;
        mapping(bytes32 => ReleaseProgress) releaseProgress;
        // Rev028: the vault and budget a task's reservation was made against, so replacing either
        // cannot retarget a release or payout still owed on the old one. Zero means not recorded
        // and the current dependency is used.
        mapping(bytes32 => Dependencies) reserveDependencies;
        mapping(bytes32 => Dependencies) releaseDependencies;
        // Rev031: the share of an epoch's global budget, in bps, below which a reservation whose
        // requester and worker both have a zero age multiplier may still be made. Stored plus one,
        // so zero (never set) reads as the default; see `zeroAgeReserveShareBps()`.
        uint16 zeroAgeShareBpsPlusOne;
        // Rev031: the paying awards beforeAccept kept for an unreserved task, worker in the low
        // 160 bits and amount above, for recoverReserve after a missed afterComplete.
        mapping(bytes32 => uint256[]) keptAwards;
    }

    struct Dependencies {
        address vault;
        address budget;
    }

    /// @notice Most nonzero Bounty awards that earn a bonus in one verdict.
    uint256 public constant MAX_BONUS_AWARDS = 8;
    /// @notice Gas below which the Bounty loop stops paying bonuses, so checkComplete always
    ///         returns inside the diamond's check-hook stipend.
    uint256 public constant BONUS_AWARD_GAS_FLOOR = 200_000;
    /// @notice Least gas recoverReserve must have left when it reaches the unreserved Bounty or
    ///         Benchmark payout path. The check runs after isSettling(), getTask() and the
    ///         reward-state reads, so a transaction gas limit of exactly this constant reverts
    ///         InsufficientRecoveryGas; eth_estimateGas finds a limit that clears it.
    /// @dev The recovery runs outside the diamond's hook stipend and sets `paid` before paying,
    ///      so a caller who supplied too little gas would make the loop stop at
    ///      BONUS_AWARD_GAS_FLOOR and forfeit every unpaid winner's bonus for good. Measured cost
    ///      of a full recovery paying MAX_BONUS_AWARDS first-time winners (cold wallets, cold
    ///      vault, budget and token) is about 1.07M gas. The loop needs BONUS_AWARD_GAS_FLOOR
    ///      left before the last winner, so the exact need is about 1.16M; 1.5M leaves headroom
    ///      for a costlier production token. It is above the diamond's 1M hook stipend, which
    ///      pays only seven first-time winners before reaching the floor.
    uint256 public constant RECOVER_BOUNTY_MIN_GAS = 1_500_000;
    /// @notice Rev031: the default zero-age reservation share, 10% of the epoch's global budget.
    uint16 public constant DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS = 1000;

    bytes32 private constant HOOK_STORAGE_SLOT = keccak256("taskmarket.tokenrewardhookv2.storage.v1");

    function _s() private pure returns (HookStorage storage hs) {
        bytes32 slot = HOOK_STORAGE_SLOT;
        assembly {
            hs.slot := slot
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Public getters
    //
    // Hand-written because struct fields generate none. Signatures are exactly those the
    // compiler produced for the previous public variables, so the ABI is unchanged and no
    // caller -- backend, script, or test -- has to know the storage moved.
    // ─────────────────────────────────────────────────────────────────────────

    function vault() external view returns (IRewardVault) {
        return _s().vault;
    }

    function epochBudget() external view returns (EpochBudget) {
        return _s().epochBudget;
    }

    function diamond() external view returns (address) {
        return _s().diamond;
    }

    function tokenDecimals() external view returns (uint8) {
        return _s().tokenDecimals;
    }

    function dreamsPerUsdc() external view returns (uint256) {
        return _s().dreamsPerUsdc;
    }

    function bonusBps() external view returns (uint16) {
        return _s().bonusBps;
    }

    function claimable(address wallet) external view returns (uint256) {
        return _s().claimable[wallet];
    }

    function firstSeen(address wallet) external view returns (uint40) {
        return _s().firstSeen[wallet];
    }

    function banned(address wallet) external view returns (bool) {
        return _s().banned[wallet];
    }

    function totalClaimable() external view returns (uint256) {
        return _s().totalClaimable;
    }

    function token() external view returns (address) {
        return _s().token;
    }

    function workerSplitBps() external view returns (uint16) {
        return _s().workerSplitBps;
    }

    function authorizedRelayer() external view returns (address) {
        return _s().authorizedRelayer;
    }

    function rampThresholds(uint256 index) external view returns (uint40) {
        return _s().rampThresholds[index];
    }

    function rampMultipliers(uint256 index) external view returns (uint16) {
        return _s().rampMultipliers[index];
    }

    function rewardStates(bytes32 taskId)
        external
        view
        returns (
            uint256 rewardUsd,
            uint256 usdBonusValue,
            uint256 startPrice,
            uint256 reservedTokenAmount,
            address requester,
            address worker,
            bool reserved,
            bool paid,
            uint64 consumedEpoch
        )
    {
        RewardState storage state = _s().rewardStates[taskId];
        return (
            state.rewardUsd,
            state.usdBonusValue,
            state.startPrice,
            state.reservedTokenAmount,
            state.requester,
            state.worker,
            state.reserved,
            state.paid,
            state.consumedEpoch
        );
    }

    function releaseProgress(bytes32 taskId) external view returns (ReleaseProgress memory) {
        return _s().releaseProgress[taskId];
    }

    function usedWithdrawNonce(bytes32 key) external view returns (bool) {
        return _s().usedWithdrawNonce[key];
    }

    /// @notice Rev031: a reservation whose requester and worker both have a zero age multiplier is
    ///         made only while the epoch's global usage, with it, stays within this share (bps) of
    ///         the global cap, so such reservations never hold more than that share.
    function zeroAgeReserveShareBps() public view returns (uint16) {
        uint16 stored = _s().zeroAgeShareBpsPlusOne;
        return stored == 0 ? DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS : stored - 1;
    }

    function walletHistorySealed() external view returns (bool) {
        return _s().walletHistorySealed;
    }

    function rewardStateSealed() external view returns (bool) {
        return _s().rewardStateSealed;
    }

    error OwnershipRenunciationDisabled();
    event RewardConfigured(bytes32 indexed taskId, uint256 rewardUsd);
    event RewardReserved(bytes32 indexed taskId, address indexed worker, uint256 startPrice, uint256 reservedAmount);
    event RewardPaid(
        bytes32 indexed taskId,
        address indexed worker,
        uint256 rewardUsd,
        uint256 usdBonusValue,
        uint256 price,
        uint256 tokenAmount
    );
    event RewardReserveReleased(bytes32 indexed taskId, uint256 releasedAmount);
    event RewardVaultReleased(bytes32 indexed taskId, uint256 tokenAmount);
    event RewardBudgetReleased(bytes32 indexed taskId, uint256 usdAmount);
    event RewardReleaseFailed(bytes32 indexed taskId, ReleaseDependency dependency);
    event RewardsWithdrawn(address indexed wallet, address indexed destination, uint256 amount);
    event WalletBanned(address indexed wallet);
    event WalletUnbanned(address indexed wallet);
    /// Emitted once per wallet seeded from a previous hook deployment.
    event WalletHistorySeeded(address indexed wallet, uint40 firstSeenAt, bool banned);
    /// Emitted when seeding is permanently disabled. One-way.
    event WalletHistorySealed();
    /// Emitted once per task whose in-flight reward state was carried over from a previous hook.
    event RewardStateSeeded(bytes32 indexed taskId, address indexed worker, uint256 reservedTokenAmount);
    /// Emitted when reward-state seeding is permanently disabled. One-way.
    event RewardStateSealed();
    event PriceUpdated(uint256 dreamsPerUsdc);
    event BonusBpsUpdated(uint16 bonusBps);

    error ZeroAddress();
    error VaultTokenMismatch(address expected, address actual);
    error ZeroRate();
    error RewardAlreadyPaid(bytes32 taskId);
    error RewardNotReserved(bytes32 taskId);
    error WorkerMismatch(bytes32 taskId, address expected, address got);
    error NoWorkerFound(bytes32 taskId);
    error CallerNotDiamond();
    error UnauthorizedRelayer();
    error NothingToClaim();
    error InvalidWithdrawSignature();
    error WithdrawAuthorizationExpired();
    error WithdrawNonceUsed();
    error WalletHistoryAlreadySealed();
    error SeedLengthMismatch();
    error FutureFirstSeen();
    error RewardStateAlreadySealed();
    error RewardStateAlreadySettled(bytes32 taskId);
    error InvalidBps();
    error InvalidRamp();
    error InsufficientSweepable();
    error ReleaseNotDue(bytes32 taskId);
    error NothingToRecover(bytes32 taskId);
    error InsufficientRecoveryGas(bytes32 taskId);
    error NotAContract(address target);
    error EpochBudgetHookMismatch(address hook);
    error SettlementTimeUnknown(bytes32 taskId);

    /// @dev The check is a function rather than inline modifier code: the modifier guards every V2
    ///      callback, and one shared copy keeps the hook under EIP-170's size limit (rev031).
    modifier onlyDiamond() {
        _onlyDiamond();
        _;
    }

    function _onlyDiamond() private view {
        if (msg.sender != _s().diamond) revert CallerNotDiamond();
    }

    /// @dev The implementation is never used directly -- all state lives behind the proxy -- so
    ///      its own initializers are disabled at construction. Without this, anyone could
    ///      initialize the implementation and take ownership of it, which is harmless for state
    ///      but is a foothold for `upgradeToAndCall` on some proxy patterns.
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _vault,
        address _epochBudget,
        address _diamond,
        uint8 _tokenDecimals,
        uint256 _dreamsPerUsdc,
        uint16 _bonusBps,
        address _token,
        uint16 _workerSplitBps,
        address _authorizedRelayer,
        address _owner
    ) external initializer {
        // UUPSUpgradeable holds no state of its own in this OpenZeppelin version, so it has no
        // initializer to call -- upgrade authorization is the `_authorizeUpgrade` override below.
        __Ownable_init(_owner);
        if (
            _vault == address(0) || _epochBudget == address(0) || _diamond == address(0) || _token == address(0)
                || _authorizedRelayer == address(0)
        ) revert ZeroAddress();
        if (_dreamsPerUsdc == 0) revert ZeroRate();
        if (_bonusBps > 10000) revert InvalidBps();
        if (_workerSplitBps > 10000) revert InvalidBps();
        // Rev030: the vault must pay the token this hook credits, as `setVault` requires.
        address vaultToken = IRewardVaultToken(_vault).token();
        if (vaultToken != _token) revert VaultTokenMismatch(_token, vaultToken);

        _s().vault = IRewardVault(_vault);
        _s().epochBudget = EpochBudget(_epochBudget);
        _s().diamond = _diamond;
        _s().tokenDecimals = _tokenDecimals;
        _s().dreamsPerUsdc = _dreamsPerUsdc;
        _s().bonusBps = _bonusBps;
        _s().token = _token;
        _s().workerSplitBps = _workerSplitBps;
        _s().authorizedRelayer = _authorizedRelayer;
        _s().rampThresholds = [uint40(2 weeks), uint40(4 weeks), uint40(8 weeks)];
        _s().rampMultipliers = [uint16(0), uint16(2500), uint16(5000), uint16(10000)];
    }

    // ─────────────────────────────────────────────────────────────────────────
    // ITMPHook — check hooks (revert to block, return false not used)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Validate config at task creation and store initial state.
    ///         hookData is ignored — all config lives on this contract.
    function _v1CheckFund(
        bytes32 taskId,
        ITMPCore.TaskContext memory ctx,
        bytes memory /* hookData */
    )
        internal
        returns (bool)
    {
        _touchFirstSeen(ctx.requester);

        _s().rewardStates[taskId] = RewardState({
            rewardUsd: ctx.reward,
            usdBonusValue: 0,
            startPrice: 0,
            reservedTokenAmount: 0,
            requester: ctx.requester,
            worker: address(0),
            reserved: false,
            paid: false,
            consumedEpoch: 0
        });

        emit RewardConfigured(taskId, ctx.reward);
        return true;
    }

    /// @notice Lock price and reserve max tokens when a worker claims (Claim mode).
    function _v1CheckClaim(bytes32 taskId, ITMPCore.TaskContext memory ctx, address worker) internal returns (bool) {
        _touchFirstSeen(worker);
        return _reserveForWorker(taskId, ctx.requester, worker, ctx.reward);
    }

    /// @notice Lock price and reserve max tokens when a worker is selected (Pitch/Auction).
    function _v1CheckSelectWorker(bytes32 taskId, ITMPCore.TaskContext memory ctx, address worker)
        internal
        returns (bool)
    {
        _touchFirstSeen(worker);
        // An auction escrows its price cap in `reward` but pays the accepted price, which the
        // diamond has already written to `stakeAmount` when it selects the worker. The bonus
        // follows what the worker is paid, so it is sized on the accepted price.
        uint256 basis = ctx.mode == TMP_AUCTION ? ITMPCore(_s().diamond).getTask(taskId).stakeAmount : ctx.reward;
        return _reserveForWorker(taskId, ctx.requester, worker, basis);
    }

    /// @notice For reserved tasks, verify the submitting worker matches the locked worker.
    function _v1CheckSubmit(
        bytes32 taskId,
        ITMPCore.TaskContext memory,
        /* ctx */
        address worker,
        bytes32 /* deliverableHash */
    )
        internal
        view
        returns (bool)
    {
        RewardState storage state = _s().rewardStates[taskId];
        if (state.reserved && state.worker != worker) {
            revert WorkerMismatch(taskId, state.worker, worker);
        }
        return true;
    }

    /// @notice Not used — return true.
    function _v1CheckEvaluate(
        bytes32,
        /* taskId */
        ITMPCore.TaskContext memory,
        /* ctx */
        address /* evaluator */
    )
        internal
        view
        returns (bool)
    {
        return true;
    }

    // ─────────────────────────────────────────────────────────────────────────
    // ITMPHook — on hooks (try-catch wrapped by Diamond, must not revert)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Atomic _s().token credit at task completion, sized from the awards the diamond
    ///         actually paid. Tokens are transferred from the _s().vault to this hook, then
    ///         credited to _s().claimable balances for the worker and requester according to
    ///         _s().workerSplitBps and the wallet-age ramp. Ramp-discounted tokens remain in hook
    ///         balance and are recoverable via sweepUnclaimed.
    ///
    ///         Path A (reserved): the rate and bonus % were locked at reserve time. Pay the
    ///                            reservation scaled by the reserved worker's paid award and
    ///                            release the rest; a zero award releases all of it.
    ///         Path B (Bounty):   pay each winner proportionally to its paid award, at the
    ///                            current _s().dreamsPerUsdc rate and _s().bonusBps. Skips the _s().token
    ///                            bonus gracefully if no rate/bonus is configured or
    ///                            _s().vault/budget is exhausted — the USDC payout is never blocked.
    /// @dev Rev030: this runs from afterComplete on every completion path, never from beforeAccept.
    ///      A transforming hook attached after this one (a protocol default runs first) can change
    ///      the awards after beforeAccept, so a bonus sized there could follow an award the worker
    ///      was never paid. `paid` makes it pay at most once per task; a completion whose
    ///      afterComplete was skipped or failed is paid by recoverReserve.
    function _v1OnComplete(bytes32 taskId, ITMPCore.TaskContext memory ctx, ITMPCore.Award[] memory awards) internal {
        RewardState storage state = _s().rewardStates[taskId];
        // A reservation that holds no tokens is marked paid and pays nothing, as before rev030.
        if (state.reserved && !state.paid && !_releasePending(taskId)) {
            // Effects before interactions: mark paid up front so a _s().token-transfer callback
            // cannot re-enter and double-pay.
            state.paid = true;
            _payReserved(taskId, ctx, _awardTo(awards, state.worker));
            return;
        }
        // A Bounty or Benchmark has no reservation. `rewardUsd` is nonzero once checkFund has run,
        // and `paid` is set here, so a completion is never paid twice. The gas stipend is the
        // diamond's hook stipend, so the MAX_BONUS_AWARDS and BONUS_AWARD_GAS_FLOOR bounds apply.
        if (
            (ctx.mode == TMP_BOUNTY || ctx.mode == TMP_BENCHMARK) && !state.reserved && !state.paid
                && state.rewardUsd != 0
        ) {
            state.paid = true;
            _payBounty(taskId, ctx.requester, awards, block.timestamp);
            return;
        }
        _releaseReserve(taskId);
    }

    function _v1OnForfeit(
        bytes32 taskId,
        ITMPCore.TaskContext memory,
        /* ctx */
        address worker
    )
        internal
    {
        // Rev030: an evaluator timeout on a delivered Claim, Pitch or Auction task also reports a
        // forfeit, but the worker stays on the task and the reservation is still owed to them.
        if (worker != address(0)) return;
        _releaseReserve(taskId);
    }

    function _v1OnCancel(
        bytes32 taskId,
        ITMPCore.TaskContext memory /* ctx */
    )
        internal
    {
        _releaseReserve(taskId);
    }

    function _v1OnExpire(
        bytes32 taskId,
        ITMPCore.TaskContext memory /* ctx */
    )
        internal
    {
        _releaseReserve(taskId);
    }

    /// @notice Finish a reserve release that a failed dependency call or a failed after-hook
    ///         left incomplete. Permissionless: it only ever releases what the task's own
    ///         state on the Diamond shows is due, and each dependency at most once.
    /// @dev Due means the task is Cancelled or Expired, is a Claim or Pitch task back in Open
    ///      with no worker, or is Accepted with the reservation unpaid (an onComplete that failed
    ///      or could not pay). An Accepted task whose reservation is still held is paid rather
    ///      than released when the vault can pay. A task that is claimed, selected, under review
    ///      or paid out is never released.
    ///      A bonus paid here is sized with the wallets' ages as of the diamond's settlement time, as
    ///      the skipped afterComplete would have sized it; without a readable settlement time an
    ///      unreserved bonus is refused and a reservation is released rather than paid.
    function recoverReserve(bytes32 taskId) external {
        // A settlement still dispatching hooks holds the diamond's lock and has set Accepted before
        // checkComplete runs, so its reservation is not yet due; a finished one has released it.
        if (_diamondSettling()) revert ReleaseNotDue(taskId);
        ITMPCore.Task memory task = ITMPCore(_s().diamond).getTask(taskId);
        RewardState storage state = _s().rewardStates[taskId];
        ITMPCore.TaskStatus status = task.status;
        bool reopened = (task.mode == TMP_CLAIM || task.mode == TMP_PITCH) && status == ITMPCore.TaskStatus.Open
            && task.worker == address(0);
        bool unpaidAccept = status == ITMPCore.TaskStatus.Accepted && (!state.paid || _releasePending(taskId));
        bool due = status == ITMPCore.TaskStatus.Cancelled || status == ITMPCore.TaskStatus.Expired || reopened
            || unpaidAccept;
        if (!due) revert ReleaseNotDue(taskId);
        uint256 settledAt = status == ITMPCore.TaskStatus.Accepted ? _settledAt(taskId) : 0;

        if (
            status == ITMPCore.TaskStatus.Accepted && (task.mode == TMP_BOUNTY || task.mode == TMP_BENCHMARK)
                && !state.reserved && !state.paid && state.rewardUsd != 0
        ) {
            // An unreserved Bounty or Benchmark whose onComplete failed: the diamond swallowed the
            // revert, so `paid` rolled back. Pay the winners from the stored verdict through the
            // same budget path onComplete uses. `paid` is set first, so this pays at most once.
            // This call has no diamond stipend behind it, so refuse to start without enough gas to
            // pay every winner: a short-gassed call would set `paid` and pay no one.
            if (gasleft() < RECOVER_BOUNTY_MIN_GAS) revert InsufficientRecoveryGas(taskId);
            ITMPCore.Verdict memory bv = ITMPDiamond(_s().diamond).getTaskVerdict(taskId);
            if (!bv.issued) {
                uint256[] storage kept = _s().keptAwards[taskId];
                bv.awards = new ITMPCore.Award[](kept.length);
                for (uint256 i; i < kept.length; ++i) {
                    bv.awards[i] = ITMPCore.Award(address(uint160(kept[i])), kept[i] >> 160, 0);
                }
            }
            if (bv.awards.length != 0) {
                if (settledAt == 0) revert SettlementTimeUnknown(taskId);
                state.paid = true;
                _payBounty(taskId, task.requester, bv.awards, settledAt);
                return;
            }
        }
        bool stale = state.reserved && !state.paid && state.reservedTokenAmount > 0;
        if (!_releasePending(taskId) && !stale) revert NothingToRecover(taskId);
        if (stale && settledAt != 0 && !_releasePending(taskId)) {
            // The task completed but no after-hook paid the reservation (an onComplete that
            // failed). Pay it as onComplete would have, from what the diamond recorded: the stored
            // verdict's award to the reserved worker (an evaluator verdict, or the awards a
            // transforming hook made a requester acceptance pay), or the whole awardable basis for
            // a requester acceptance with no stored verdict. A vault that cannot pay now releases
            // the reservation through the progress record instead.
            ITMPCore.TaskEvaluatorConfig memory ec = ITMPDiamond(_s().diamond).getTaskEvaluatorConfig(taskId);
            uint256 awardable = state.rewardUsd;
            if (ec.evaluator != address(0)) awardable -= awardable * ec.evaluatorFeeBps / 10000;
            ITMPCore.Verdict memory v = ITMPDiamond(_s().diamond).getTaskVerdict(taskId);
            uint256 award = v.issued ? _awardTo(v.awards, state.worker) : awardable;
            state.paid = true;
            _payReservedAward(taskId, awardable, award, settledAt);
            return;
        }
        _releaseReserve(taskId);
    }

    /// @dev When the diamond last wrote the task's settlement record (`getTaskSettlement`), which for
    ///      a task now Accepted (terminal) is its acceptance; zero when the record cannot be read or is
    ///      not written. Read by word (settledAt and recorded are words 8 and 9 of the static struct)
    ///      to keep the hook under the code size limit.
    function _settledAt(bytes32 taskId) private view returns (uint256 at) {
        address d = _s().diamond;
        bytes4 sel = ITMPHooksV2.getTaskSettlement.selector;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, sel)
            mstore(add(p, 4), taskId)
            let ok := staticcall(gas(), d, p, 36, 0, 0)
            if and(ok, gt(returndatasize(), 319)) {
                returndatacopy(p, 256, 64)
                if eq(mload(add(p, 32)), 1) { at := mload(p) }
            }
        }
    }

    /// @dev A diamond without isSettling (before rev025) reads as not settling.
    function _diamondSettling() internal view returns (bool) {
        try ISettlementStatus(_s().diamond).isSettling() returns (bool settling) {
            return settling;
        } catch {
            return false;
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    // ERC-165
    // ─────────────────────────────────────────────────────────────────────────

    function supportsInterface(bytes4 interfaceId) external pure override returns (bool) {
        return interfaceId == type(ITMPHookV2).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Claimable escrow
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Transfer a wallet's accumulated DREAMS rewards to `destination`.
    ///         Only callable by the trusted _s().authorizedRelayer address.
    /// @notice Withdraw a wallet's _s().claimable balance to `destination`, relayed by the _s().authorizedRelayer.
    /// @dev The _s().authorizedRelayer relays and pays gas, so `msg.sender` is never the wallet and cannot
    ///      authorize anything on its own. Authorization is the wallet's own signature over
    ///      (destination, nonce, validBefore), verified here rather than taken on trust.
    ///
    ///      Before this, `msg.sender == _s().authorizedRelayer` was the only check: the contract never
    ///      verified that `destination` had anything to do with `wallet`. The _s().authorizedRelayer did
    ///      enforce that binding off-chain, so this was not exploitable, but it meant the
    ///      whole _s().claimable ledger rested on one hot key being correct forever -- including
    ///      in every future code path that might call this without replicating the check.
    ///
    ///      The signed message is EIP-191 personal_sign text,
    ///      `taskmarket:withdraw-dreams:<wallet>:<destination>:<nonce>:<validBefore>:<chainId>:<hook>`,
    ///      with addresses lowercase hex. Naming the wallet stops one ERC-1271 owner signature
    ///      authorising every contract wallet that owner controls; naming the chain id and this
    ///      hook (the proxy address) stops a signature replaying on another chain or deployment.
    ///      Keeping it a text message lets every existing signer (CLI keystore, browser wallet)
    ///      produce it without EIP-712 support.
    ///
    ///      `_s().usedWithdrawNonce` makes replay protection on-chain rather than solely in the
    ///      _s().authorizedRelayer's database, which is the same argument one layer down: a captured
    ///      signature must not be replayable by whoever holds the relaying key.
    function withdrawFor(
        address wallet,
        address destination,
        string calldata nonce,
        uint256 validBefore,
        bytes calldata signature
    ) external {
        if (msg.sender != _s().authorizedRelayer) revert UnauthorizedRelayer();
        if (block.timestamp >= validBefore) revert WithdrawAuthorizationExpired();

        bytes32 nonceKey = keccak256(abi.encodePacked(wallet, nonce));
        if (_s().usedWithdrawNonce[nonceKey]) revert WithdrawNonceUsed();

        if (!LibWithdrawAuthorization.isAuthorized(wallet, destination, nonce, validBefore, signature)) {
            revert InvalidWithdrawSignature();
        }

        _s().usedWithdrawNonce[nonceKey] = true;

        uint256 amount = _s().claimable[wallet];
        if (amount == 0) revert NothingToClaim();
        _s().claimable[wallet] = 0;
        _s().totalClaimable -= amount;
        IERC20(_s().token).safeTransfer(destination, amount);
        emit RewardsWithdrawn(wallet, destination, amount);
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Owner config
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Copy `_s().firstSeen` and `_s().banned` for wallets from a previous hook deployment.
    /// @dev A swapped-in hook starts with empty storage. `_s().firstSeen` is the basis for the
    ///      wallet-age ramp, and `_s().rampMultipliers[0]` is 0, so without this every existing
    ///      wallet looks brand new and earns nothing until it ages past the first threshold
    ///      again. Bans reset the other way, which is worse: a _s().banned wallet would come back
    ///      unbanned.
    ///
    ///      Three guards, because this function writes user-visible history by decree:
    ///
    ///      1. It only ever writes where `_s().firstSeen` is still 0. A wallet that has already
    ///         interacted with this hook has real history, and real history always wins over
    ///         seeded history -- so a late or repeated seed cannot rewrite it. A ban is the
    ///         exception: it is applied even for a wallet with history or none, and a
    ///         `firstSeenAt` in the future is refused.
    ///      2. `sealWalletHistory()` disables it permanently. Migration is a phase, not a
    ///         standing capability, and an owner key that can backdate wallet age forever is
    ///         a bigger power than the migration needs.
    ///      3. Every seeded wallet is logged, so the migration is auditable after the fact
    ///         rather than inferred from balances.
    function seedWalletHistory(address[] calldata wallets, uint40[] calldata firstSeenAt, bool[] calldata isBanned)
        external
        onlyOwner
    {
        if (_s().walletHistorySealed) revert WalletHistoryAlreadySealed();
        if (wallets.length != firstSeenAt.length || wallets.length != isBanned.length) {
            revert SeedLengthMismatch();
        }

        for (uint256 i = 0; i < wallets.length; i++) {
            address wallet = wallets[i];
            uint40 seen = firstSeenAt[i];
            // A future date would put a wallet's age below zero.
            if (seen > block.timestamp) revert FutureFirstSeen();

            // A ban is applied first, whether or not the wallet has history to seed.
            if (isBanned[i]) _s().banned[wallet] = true;

            // Real history wins; never overwrite. 0 is the "never seen" sentinel, not a value.
            // slither-disable-next-line incorrect-equality
            if (seen != 0 && _s().firstSeen[wallet] == 0) _s().firstSeen[wallet] = seen;

            emit WalletHistorySeeded(wallet, _s().firstSeen[wallet], isBanned[i]);
        }
    }

    /// @notice Carry in-flight reward state for tasks reserved against a previous hook.
    /// @dev This is what makes a hook replacement possible without stranding money.
    ///
    ///      A reservation in the `RewardVault` is only ever settled by the hook calling
    ///      `_s().vault.release` or `_s().vault.pay`, and the hook only does that from a lifecycle path
    ///      that reads `_s().rewardStates[taskId]`. A replacement hook starts empty, so a task
    ///      reserved against the old hook becomes unsettleable: its tokens stay counted in
    ///      `totalReserved` forever, and because that figure gates the next swap, one stranded
    ///      reservation blocks every future one. That has already happened once on testnet --
    ///      five reservations orphaned by an earlier cutover, permanently.
    ///
    ///      Seeding the state closes that. The new hook can then settle those tasks exactly as
    ///      the old one would have, so a cutover no longer has to wait for a quiet moment that a
    ///      live marketplace never provides: pause, seed whatever is in flight, cut over, unpause.
    ///
    ///      The same three guards as `seedWalletHistory`, for the same reasons: never overwrite
    ///      a task this hook already knows about, sealable so the capability is a phase rather
    ///      than a standing power, and logged so the migration is auditable afterwards.
    ///
    ///      A `paid` state is rejected rather than skipped. Seeding one would be inert at best --
    ///      every settlement path checks `paid` first -- and at worst it is a sign the operator is
    ///      replaying the wrong set, which is worth stopping on rather than silently ignoring.
    ///
    ///      WARNING: seed only tasks the previous implementation has not settled. An unpaid
    ///      Bounty or Benchmark state seeded for an Accepted task that the old hook already paid
    ///      looks to `recoverReserve` like a failed onComplete, and it would pay the winners again.
    ///
    ///      It carries `RewardState` only, never `releaseProgress`, so a reserve release the
    ///      previous hook left pending (a `RewardReleaseFailed` not yet retried) cannot follow the
    ///      task here. Drain every pending release on the previous hook before seeding, then seal.
    function seedRewardStates(bytes32[] calldata taskIds, RewardState[] calldata states) external onlyOwner {
        if (_s().rewardStateSealed) revert RewardStateAlreadySealed();
        if (taskIds.length != states.length) revert SeedLengthMismatch();

        for (uint256 i = 0; i < taskIds.length; i++) {
            bytes32 taskId = taskIds[i];
            RewardState calldata incoming = states[i];

            // Real state wins over seeded state, exactly as in seedWalletHistory. `rewardUsd`
            // is the discriminator: every configured task has a non-zero reward.
            if (_s().rewardStates[taskId].rewardUsd != 0) continue;
            if (incoming.rewardUsd == 0) continue; // nothing to carry
            if (incoming.paid) revert RewardStateAlreadySettled(taskId);

            _s().rewardStates[taskId] = incoming;
            // Rev030: pin the vault and budget the carried reservation settles against, so a later
            // `setVault` or `setEpochBudget` cannot retarget its release or payout.
            if (incoming.reservedTokenAmount != 0) _pinReserveDependencies(taskId);
            _touchFirstSeen(incoming.requester);
            if (incoming.worker != address(0)) _touchFirstSeen(incoming.worker);

            emit RewardStateSeeded(taskId, incoming.worker, incoming.reservedTokenAmount);
        }
    }

    /// @notice Permanently disable `seedRewardStates`. One-way.
    function sealRewardState() external onlyOwner {
        _s().rewardStateSealed = true;
        emit RewardStateSealed();
    }

    /// @notice Permanently disable `seedWalletHistory`. One-way.
    function sealWalletHistory() external onlyOwner {
        _s().walletHistorySealed = true;
        emit WalletHistorySealed();
    }

    /// @dev Only the owner may replace the logic that governs every wallet's balance. That is a
    ///      real concentration of power and the reason this contract was not upgradeable before:
    ///      it should sit behind whatever multisig or timelock the owner key sits behind.
    function _authorizeUpgrade(address) internal override onlyOwner { }

    /// @dev Ownership moves in two steps and is never renounced: a one-step transfer to a wrong
    ///      address, or a renounce, would permanently lose upgrade authority.
    function renounceOwnership() public pure override {
        revert OwnershipRenunciationDisabled();
    }

    function banWallet(address wallet) external onlyOwner {
        _s().banned[wallet] = true;
        emit WalletBanned(wallet);
    }

    function unbanWallet(address wallet) external onlyOwner {
        _s().banned[wallet] = false;
        emit WalletUnbanned(wallet);
    }

    function setAuthorizedRelayer(address _authorizedRelayer) external onlyOwner {
        if (_authorizedRelayer == address(0)) revert ZeroAddress();
        _s().authorizedRelayer = _authorizedRelayer;
    }

    function setWorkerSplitBps(uint16 bps) external onlyOwner {
        if (bps > 10000) revert InvalidBps();
        _s().workerSplitBps = bps;
    }

    /// @notice Rev031: set the zero-age reservation share (bps of the global cap). 10000 lifts the
    ///         cap; 0 refuses every reservation whose requester and worker both earn nothing yet.
    function setZeroAgeReserveShareBps(uint16 shareBps) external onlyOwner {
        if (shareBps > 10000) revert InvalidBps();
        _s().zeroAgeShareBpsPlusOne = shareBps + 1;
    }

    function setRamp(uint40[3] calldata thresholds, uint16[4] calldata multipliers) external onlyOwner {
        if (thresholds[0] >= thresholds[1] || thresholds[1] >= thresholds[2]) revert InvalidRamp();
        if (
            multipliers[0] > multipliers[1] || multipliers[1] > multipliers[2] || multipliers[2] > multipliers[3]
                || multipliers[3] > 10000
        ) revert InvalidRamp();
        _s().rampThresholds = thresholds;
        _s().rampMultipliers = multipliers;
    }

    /// @notice Sweep ramp-discounted excess tokens (not owed to any wallet) to `destination`.
    ///         Cannot sweep tokens that are credited in any wallet's _s().claimable balance.
    function sweepUnclaimed(address destination, uint256 amount) external onlyOwner {
        uint256 balance = IERC20(_s().token).balanceOf(address(this));
        if (balance < _s().totalClaimable + amount) revert InsufficientSweepable();
        IERC20(_s().token).safeTransfer(destination, amount);
    }

    function setDreamsPerUsdc(uint256 _rate) external onlyOwner {
        if (_rate == 0) revert ZeroRate();
        _s().dreamsPerUsdc = _rate;
        emit PriceUpdated(_rate);
    }

    /// @notice Set the USD bonus intensity in bps of task value (e.g. 500 = 5%). This is
    ///         the tokenomics decision — independent of _s().dreamsPerUsdc, which only tracks
    ///         market price. Set to 0 to pause the DREAMS bonus without touching the rate.
    function setBonusBps(uint16 _bonusBps) external onlyOwner {
        if (_bonusBps > 10000) revert InvalidBps();
        _s().bonusBps = _bonusBps;
        emit BonusBpsUpdated(_bonusBps);
    }

    /// @notice Points the hook at a new reward vault, which must pay the token this hook credits.
    ///         A reservation made on the previous vault is still released or paid against it.
    function setVault(address _vault) external onlyOwner {
        if (_vault == address(0)) revert ZeroAddress();
        address vaultToken = IRewardVaultToken(_vault).token();
        if (vaultToken != _s().token) revert VaultTokenMismatch(_s().token, vaultToken);
        _s().vault = IRewardVault(_vault);
    }

    /// @notice Points the hook at a new epoch budget, which must already name this hook as its own.
    function setEpochBudget(address _epochBudget) external onlyOwner {
        if (_epochBudget.code.length == 0) revert NotAContract(_epochBudget);
        address budgetHook = EpochBudget(_epochBudget).hook();
        if (budgetHook != address(this)) revert EpochBudgetHookMismatch(budgetHook);
        _s().epochBudget = EpochBudget(_epochBudget);
    }

    function setDiamond(address _diamond) external onlyOwner {
        if (_diamond.code.length == 0) revert NotAContract(_diamond);
        _s().diamond = _diamond;
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Internal helpers
    // ─────────────────────────────────────────────────────────────────────────

    function _touchFirstSeen(address wallet) internal {
        // uint40 sentinel: 0 means "never seen"; equality is the only correct check
        // slither-disable-next-line incorrect-equality
        if (_s().firstSeen[wallet] == 0) _s().firstSeen[wallet] = uint40(block.timestamp);
    }

    /// @dev The wallet's ramp multiplier at time `asOf`.
    function _ageMultiplierBps(address wallet, uint256 asOf) internal view returns (uint256) {
        uint40 seen = _s().firstSeen[wallet];
        // uint40 sentinel: 0 means "never seen"; equality is the only correct check
        // slither-disable-next-line incorrect-equality
        if (seen == 0) return 0;
        // Rev030: a first-seen time in the future counts as age zero.
        uint256 age = asOf > seen ? asOf - uint256(seen) : 0;
        if (age < _s().rampThresholds[0]) return _s().rampMultipliers[0];
        if (age < _s().rampThresholds[1]) return _s().rampMultipliers[1];
        if (age < _s().rampThresholds[2]) return _s().rampMultipliers[2];
        return _s().rampMultipliers[3];
    }

    function _creditWithSplit(address requester, address worker, uint256 total, uint256 asOf) internal {
        uint256 workerAmt = total * _s().workerSplitBps / 10000;
        uint256 requesterAmt = total - workerAmt;
        uint256 credited = 0;
        if (!_s().banned[worker]) {
            // intentional two-step bps scaling: split first, then apply age multiplier
            // slither-disable-next-line divide-before-multiply
            uint256 w = workerAmt * _ageMultiplierBps(worker, asOf) / 10000;
            _s().claimable[worker] += w;
            credited += w;
        }
        if (!_s().banned[requester]) {
            // intentional two-step bps scaling: split first, then apply age multiplier
            // slither-disable-next-line divide-before-multiply
            uint256 r = requesterAmt * _ageMultiplierBps(requester, asOf) / 10000;
            _s().claimable[requester] += r;
            credited += r;
        }
        _s().totalClaimable += credited;
        // ramp-discounted remainder (total - credited) stays in hook balance;
        // recoverable by owner via sweepUnclaimed.
    }

    function _reserveForWorker(bytes32 taskId, address requester, address worker, uint256 rewardUsd)
        internal
        returns (bool)
    {
        RewardState storage state = _s().rewardStates[taskId];

        // Guard against double-reservation: a task can return to Open after already
        // being reserved once (e.g. SettlementFacet.forfeitAndReopen or releaseClaim
        // reopens a claimed task), and then be claimed/selected again. Release any stale reservation first so the
        // _s().vault and EpochBudget accounting for the old worker never gets orphaned or
        // double-consumed when this function reserves fresh for the new worker below.
        // _s().vault.release/_s().epochBudget.release are pure internal-accounting calls on
        // trusted owner-set contracts (no _s().token transfer, no calls to attacker-
        // controlled addresses), so the state writes further below in this function
        // being "after" this external call is not an exploitable reentrancy path.
        // Also retries an earlier release still pending for this task, before the vault holds a
        // second reservation under the same taskId.
        if ((state.reserved && !state.paid) || _releasePending(taskId)) {
            // slither-disable-next-line reentrancy-no-eth
            _releaseReserve(taskId);
        }

        // The task reward can change while the task is still Open. Refresh the USD basis from
        // the current Diamond-built context at the moment the worker is locked in so a prior
        // reward decrease and refund cannot remain part of the DREAMS reservation. From this
        // point onward rewardUsd, bonusUsd, and rate are intentionally locked for settlement.
        state.rewardUsd = rewardUsd;
        uint256 rate = _s().dreamsPerUsdc;
        // intentional two-step bps scaling: bonusUsd is a real checkpoint value (stored
        // in state.usdBonusValue and consumed against EpochBudget independently of the
        // _s().token conversion below), not an algebraic simplification opportunity.
        // slither-disable-next-line divide-before-multiply
        uint256 bonusUsd = rewardUsd * _s().bonusBps / 10000;
        // While an earlier release is still pending the progress record is occupied, so a fresh
        // reservation could not be moved there on the next reopen and would be orphaned when a
        // later worker overwrote it. The new worker reserves nothing until the release completes.
        bool releaseStillPending = _releasePending(taskId);
        if (releaseStillPending) bonusUsd = 0;
        state.startPrice = rate;
        state.usdBonusValue = bonusUsd;
        state.worker = worker;
        state.reserved = true;
        state.reservedTokenAmount = 0;

        // A bonus that converts to zero tokens reserves nothing, so it must not consume epoch budget
        // either: with no reserved tokens a later cancel or expiry has no release to hand it back.
        uint256 tokenAmount = bonusUsd * rate / 1e6;
        // No rate/bonus configured, or (rev031) a zero-multiplier pair past its share of the epoch
        // budget: no _s().token reward is reserved, but the USDC flow is never blocked.
        // One emit below serves both outcomes (size, rev031): reservedTokenAmount is still 0 here.
        if (rate != 0 && bonusUsd != 0 && tokenAmount != 0 && !_zeroAgeOverShare(requester, worker, bonusUsd)) {
            // TOCTOU guard: budget may be exhausted between remaining() and checkAndConsume.
            // reservedTokenAmount stays 0 on failure so no _s().token reward is owed without
            // blocking USDC payout. _s().epochBudget is a trusted owner-set contract with no
            // callback mechanism, so the reentrancy-no-eth finding is a false positive.
            // slither-disable-next-line reentrancy-no-eth
            try _s().epochBudget.checkAndConsume(taskId, requester, worker, bonusUsd) returns (uint64 epoch) {
                // The Diamond turns any check-hook revert into HookCheckClaimRejected, so a short
                // vault must skip the bonus rather than block claimTask/selectWorker. The consumed
                // budget is handed back, leaving the same state as the budget-exhausted branch.
                try _s().vault.reserve(taskId, tokenAmount) {
                    state.reservedTokenAmount = tokenAmount;
                    state.consumedEpoch = epoch;
                    _pinReserveDependencies(taskId);
                } catch {
                    _tryBudgetRelease(taskId, requester, worker, bonusUsd, epoch);
                }
            } catch { }
        }

        emit RewardReserved(taskId, worker, rate, state.reservedTokenAmount);
        return true;
    }

    /// @dev Rev031: true when neither wallet would be credited now (see `_bothZeroAge`) and
    ///      the reservation would take the epoch's global usage past the zero-age share. Such a
    ///      reservation reserves nothing, as for an exhausted budget. Crediting still follows the
    ///      wallets' age at payout.
    function _zeroAgeOverShare(address requester, address worker, uint256 usd) private view returns (bool) {
        if (!_bothZeroAge(requester, worker, block.timestamp)) return false;
        EpochBudget budget = _s().epochBudget;
        return budget.globalUsed() + usd > budget.globalCapUsd() * zeroAgeReserveShareBps() / 10000;
    }

    /// @dev Rev031: neither wallet would be credited anything at `asOf`. A banned wallet, or a side
    ///      whose split share is zero, counts as a zero multiplier, as `_creditWithSplit` credits it.
    function _bothZeroAge(address requester, address worker, uint256 asOf) private view returns (bool) {
        uint16 split = _s().workerSplitBps;
        return _creditedBps(requester, 10000 - split, asOf) == 0 && _creditedBps(worker, split, asOf) == 0;
    }

    function _creditedBps(address wallet, uint256 shareBps, uint256 asOf) private view returns (uint256) {
        if (shareBps == 0 || _s().banned[wallet]) return 0;
        return _ageMultiplierBps(wallet, asOf);
    }

    /// @dev Hands back budget consumed for a bonus that was not reserved or paid; never reverts.
    ///      One shared copy of the call (size, rev031).
    function _tryBudgetRelease(bytes32 taskId, address requester, address worker, uint256 usd, uint64 epoch) private {
        try _s().epochBudget.release(taskId, requester, worker, usd, epoch) { } catch { }
    }

    /// @dev Moves a due reservation into `releaseProgress` and attempts each dependency.
    ///      An earlier incomplete release is retried first; while it is still incomplete the
    ///      current reservation stays in `RewardState`, because one task has one progress
    ///      record and overwriting it would orphan the earlier amounts.
    function _releaseReserve(bytes32 taskId) internal {
        if (_releasePending(taskId)) {
            _attemptRelease(taskId);
            if (_releasePending(taskId)) return;
        }
        RewardState storage state = _s().rewardStates[taskId];
        if (!state.reserved || state.paid || state.reservedTokenAmount == 0) return;
        _s().releaseProgress[taskId] = ReleaseProgress({
            tokenAmount: state.reservedTokenAmount,
            usdAmount: state.usdBonusValue,
            requester: state.requester,
            worker: state.worker,
            consumedEpoch: state.consumedEpoch,
            vaultReleased: false,
            budgetReleased: false
        });
        _s().releaseDependencies[taskId] = _s().reserveDependencies[taskId];
        state.reserved = false;
        state.reservedTokenAmount = 0;
        _attemptRelease(taskId);
    }

    /// @dev The vault a reservation was made against, or the current one if not recorded.
    function _pinReserveDependencies(bytes32 taskId) private {
        _s().reserveDependencies[taskId] =
            Dependencies({ vault: address(_s().vault), budget: address(_s().epochBudget) });
    }

    function _vaultFor(Dependencies storage deps) internal view returns (IRewardVault) {
        return deps.vault == address(0) ? _s().vault : IRewardVault(deps.vault);
    }

    function _budgetFor(Dependencies storage deps) internal view returns (EpochBudget) {
        return deps.budget == address(0) ? _s().epochBudget : EpochBudget(deps.budget);
    }

    function _releasePending(bytes32 taskId) internal view returns (bool) {
        ReleaseProgress storage p = _s().releaseProgress[taskId];
        return p.tokenAmount != 0 && !(p.vaultReleased && p.budgetReleased);
    }

    /// @dev Each flag is set before its call so a re-entrant attempt cannot release twice, and
    ///      cleared again if the call fails. `RewardVault.release` reverts on over-release, so
    ///      a retry can never release more than was reserved. `EpochBudget.release` returns
    ///      without effect once the epoch has rolled, which counts as done: the usage it
    ///      would have returned has already reset.
    function _attemptRelease(bytes32 taskId) internal {
        ReleaseProgress storage p = _s().releaseProgress[taskId];
        Dependencies storage deps = _s().releaseDependencies[taskId];
        if (!p.vaultReleased) {
            p.vaultReleased = true;
            try _vaultFor(deps).release(taskId, p.tokenAmount) {
                emit RewardVaultReleased(taskId, p.tokenAmount);
            } catch {
                p.vaultReleased = false;
                emit RewardReleaseFailed(taskId, ReleaseDependency.Vault);
            }
        }
        if (!p.budgetReleased) {
            p.budgetReleased = true;
            try _budgetFor(deps).release(taskId, p.requester, p.worker, p.usdAmount, p.consumedEpoch) {
                emit RewardBudgetReleased(taskId, p.usdAmount);
            } catch {
                p.budgetReleased = false;
                emit RewardReleaseFailed(taskId, ReleaseDependency.Budget);
            }
        }
        if (p.vaultReleased && p.budgetReleased) emit RewardReserveReleased(taskId, p.tokenAmount);
    }

    /// @dev Path A payout. Pays `reservedTokenAmount * award / awardable`, where `award` is what
    ///      the reserved worker was paid (capped at `awardable`) and `awardable` is the
    ///      locked USD basis (the accepted price for an auction) less the evaluator fee when the
    ///      task has an evaluator, since an evaluator verdict can award at most that much. The
    ///      unpaid part of the reservation and its epoch budget are released; a zero award, or a
    ///      vault that cannot pay, releases all of it. Expects `state.paid` to be set already.
    function _payReserved(bytes32 taskId, ITMPCore.TaskContext memory ctx, uint256 award) internal {
        uint256 awardable = _s().rewardStates[taskId].rewardUsd;
        if (ctx.evaluator != address(0)) awardable -= awardable * ctx.evaluatorFeeBps / 10000;
        _payReservedAward(taskId, awardable, award, block.timestamp);
    }

    /// @dev The payout half of `_payReserved`, shared with `recoverReserve`.
    function _payReservedAward(bytes32 taskId, uint256 awardable, uint256 award, uint256 asOf) internal {
        RewardState storage state = _s().rewardStates[taskId];
        uint256 reserved = state.reservedTokenAmount;
        if (reserved == 0) return; // no rate at reserve time or reservation failed

        if (award > awardable) award = awardable;
        uint256 tokenReward = awardable == 0 ? 0 : reserved * award / awardable;

        // Transfer tokens from the vault to this hook; on failure release the reserve and let
        // the USDC payout proceed rather than blocking settlement.
        bool paid = false;
        if (tokenReward > 0) {
            try _vaultFor(_s().reserveDependencies[taskId]).pay(taskId, address(this), tokenReward) {
                paid = true;
            } catch { }
        }

        if (!paid) {
            // Nothing was paid out, so release the reservation through the progress record:
            // a release that fails here stays pending and recoverReserve can finish it.
            // If an earlier release is still pending the reservation stays in RewardState
            // and unpaid, so recoverReserve still sees it as stale.
            state.paid = false;
            _releaseReserve(taskId);
            if (!state.reserved) state.paid = true;
            return;
        }

        uint256 usdPaid = state.usdBonusValue * award / awardable;
        if (tokenReward < reserved) {
            // Release the unpaid remainder. No earlier release can be pending here: a
            // reservation is only nonzero when none was pending at reserve time, and only
            // _releaseReserve opens one, which would have cleared this reservation.
            state.reservedTokenAmount = reserved - tokenReward;
            state.usdBonusValue -= usdPaid;
            state.paid = false;
            _releaseReserve(taskId);
            state.paid = true;
            state.reserved = true;
            state.reservedTokenAmount = tokenReward;
            state.usdBonusValue = usdPaid;
        }

        _creditWithSplit(state.requester, state.worker, tokenReward, asOf);
        emit RewardPaid(taskId, state.worker, state.rewardUsd, usdPaid, state.startPrice, tokenReward);
    }

    /// @dev Path B payout (Bounty and Benchmark, no reservation): pays each nonzero award its
    ///      bonus at the current rate and bonus %, capped by the epoch budget, the per-task cap
    ///      and the vault. Never reverts. Expects `state.paid` to be set already.
    function _payBounty(bytes32 taskId, address requester, ITMPCore.Award[] memory awards, uint256 asOf) internal {
        // If no rate or bonus is configured, skip the token bonus; USDC payout is not blocked.
        uint256 rate = _s().dreamsPerUsdc;
        uint256 bonus = _s().bonusBps;
        if (rate == 0 || bonus == 0) return;

        // Bounded work: the diamond calls this with a fixed gas stipend and reverts the whole
        // settlement if it runs out. An empty verdict has no bonus to pay. Zero awards are
        // skipped before any state write, at most MAX_BONUS_AWARDS nonzero awards are paid,
        // and the loop stops once gas falls below BONUS_AWARD_GAS_FLOOR, so the remaining
        // winners go without a bonus rather than blocking the USDC payout.
        uint256 len = awards.length;
        uint256 processed = 0;
        for (uint256 i; i < len; i++) {
            // Use per-winner pre-fee USDC amount as the task-value basis, then apply
            // the USD bonus % to get the actual USD value converted to tokens.
            uint256 workerUsd = awards[i].amount;
            if (workerUsd == 0) continue;
            if (processed == MAX_BONUS_AWARDS || gasleft() < BONUS_AWARD_GAS_FLOOR) break;
            processed++;
            address worker = awards[i].worker;
            _touchFirstSeen(worker);
            // Rev031: a winner and requester that would both be credited nothing are paid nothing,
            // so the payout spends no epoch budget and moves no vault tokens it cannot credit.
            if (_bothZeroAge(requester, worker, asOf)) continue;
            uint256 workerBonusUsd = workerUsd * bonus / 10000;
            // Includes what the task's other winners have already consumed of its per-task cap.
            uint256 budgetRemaining = _s().epochBudget.remaining(taskId, requester, worker);
            uint256 cappedUsd = workerBonusUsd < budgetRemaining ? workerBonusUsd : budgetRemaining;
            if (cappedUsd == 0) continue; // budget exhausted; skip for this worker

            uint256 tokenReward = cappedUsd * rate / 1e6;
            // A bonus that rounds to zero tokens pays nothing and must not consume budget.
            if (tokenReward == 0) continue;
            uint256 vaultAvail = _s().vault.available();
            if (tokenReward > vaultAvail) {
                // Vault can't cover the full USD-capped amount; scale down and
                // recompute the USD amount actually being consumed so budget
                // accounting stays consistent with what is actually paid out.
                // Intentional round-trip (divide then multiply then divide): the
                // _s().token amount is the true constraint here, and the tiny rounding
                // loss only ever under-consumes budget, never over-consumes it.
                tokenReward = vaultAvail;
                // slither-disable-next-line divide-before-multiply
                cappedUsd = tokenReward * 1e6 / rate;
                if (cappedUsd == 0 || tokenReward == 0) continue;
            }

            // TOCTOU guard: remaining() was read above but the budget may have been
            // exhausted by a concurrent call before checkAndConsume runs. Wrap in
            // try-catch so an unexpected revert silently skips the _s().token reward
            // instead of reverting checkComplete and blocking the USDC payout.
            //
            // Ordering note: EpochBudget state is committed here BEFORE the _s().token
            // transfer in _s().vault.payDirect below. This is intentionally NOT
            // checks-effects-interactions-safe against the paid _s().token itself — if
            // `_s().token` were ever an ERC777-style callback _s().token, a malicious worker
            // contract's receive-hook could reenter between this consume and the
            // credit below with budget already spent but tokens not yet accounted
            // for locally. This is safe today because: (1) `_s().token` is
            // assumed to be a plain, non-callback ERC20 for the lifetime of this
            // contract, so the transfer gives no worker a callback to reenter from, and
            // (2) `_s().vault`/`_s().epochBudget` are callable only by this hook, so no
            // other caller can touch them in between. Do not rely on the Diamond's
            // reentrancy guard: recoverReserve reaches this loop by a direct external
            // call, outside any Diamond settlement. If `_s().token` is ever changed to a
            // callback-capable token, this ordering must be revisited.
            uint64 consumeEpoch = 0;
            try _s().epochBudget.checkAndConsume(taskId, requester, worker, cappedUsd) returns (uint64 epoch) {
                consumeEpoch = epoch;
            } catch {
                continue;
            }

            bool tokenPaid = false;
            // _s().vault is a trusted internal contract that only this hook can call
            // slither-disable-next-line reentrancy-no-eth
            try _s().vault.payDirect(address(this), tokenReward) {
                tokenPaid = true;
            } catch { }
            if (tokenPaid) {
                _creditWithSplit(requester, worker, tokenReward, asOf);
                emit RewardPaid(taskId, worker, workerUsd, cappedUsd, rate, tokenReward);
            } else {
                _tryBudgetRelease(taskId, requester, worker, cappedUsd, consumeEpoch);
            }
        }
    }

    /// @dev Sum of the awards to `worker`.
    function _awardTo(ITMPCore.Award[] memory awards, address worker) internal pure returns (uint256 total) {
        uint256 n = awards.length;
        for (uint256 i; i < n; ++i) {
            if (awards[i].worker == worker) total += awards[i].amount;
        }
    }

    function _min3(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        uint256 ab = a < b ? a : b;
        return ab < c ? ab : c;
    }

    // ─────────────────────────────────────────────────────────────────────────
    // rev028 Task Hook V2 callbacks
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice beforeCreate (0), beforeClaim (3), beforeSelectWorker (5), beforeAcceptAuction (8),
    ///         beforeSubmitWork (9), beforeAccept (13), afterComplete (21), afterCancel (22),
    ///         afterExpire (23), afterForfeit (24). No result power.
    uint32 public constant CAPABILITIES = (uint32(1) << 0) | (uint32(1) << 3) | (uint32(1) << 5) | (uint32(1) << 8)
        | (uint32(1) << 9) | (uint32(1) << 13) | (uint32(1) << 21) | (uint32(1) << 22) | (uint32(1) << 23)
        | (uint32(1) << 24);

    function hookCapabilities() external pure returns (uint32) {
        return CAPABILITIES;
    }

    function minDiamondVersion() external pure returns (uint16) {
        return 28;
    }

    function beforeCreate(bytes32 taskId, TaskContextV2 calldata ctx, bytes calldata config, bytes calldata)
        external
        onlyDiamond
        returns (bytes4)
    {
        _v1CheckFund(taskId, _v1(taskId, ctx), config);
        return this.beforeCreate.selector;
    }

    function beforeClaim(bytes32 taskId, TaskContextV2 calldata ctx, address worker, bytes calldata)
        external
        onlyDiamond
        returns (bytes4)
    {
        _v1CheckClaim(taskId, _v1(taskId, ctx), worker);
        return this.beforeClaim.selector;
    }

    function beforeSelectWorker(bytes32 taskId, TaskContextV2 calldata ctx, address worker, bytes calldata)
        external
        onlyDiamond
        returns (bytes4)
    {
        _v1CheckSelectWorker(taskId, _v1(taskId, ctx), worker);
        return this.beforeSelectWorker.selector;
    }

    /// @dev V1 reached a clock-price auction award through checkSelectWorker; V2 has its own action.
    function beforeAcceptAuction(bytes32 taskId, TaskContextV2 calldata ctx, address worker, bytes calldata)
        external
        onlyDiamond
        returns (bytes4)
    {
        _v1CheckSelectWorker(taskId, _v1(taskId, ctx), worker);
        return this.beforeAcceptAuction.selector;
    }

    function beforeSubmitWork(bytes32 taskId, TaskContextV2 calldata ctx, address worker, bytes32 d, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        _v1CheckSubmit(taskId, _v1(taskId, ctx), worker, d);
        return this.beforeSubmitWork.selector;
    }

    /// @dev Rev030: pays nothing. The awards shown here are the core's, before a transforming hook
    ///      attached after this one has run, so the bonus is sized and paid in afterComplete from
    ///      what was settled. A task whose bonus is already paid is still refused, and the awards of
    ///      an unreserved task are kept for afterComplete in transient storage, since a requester
    ///      acceptance stores no verdict for the shares it pays.
    function beforeAccept(bytes32 taskId, TaskContextV2 calldata ctx, ITMPCore.Verdict calldata verdict, bytes calldata)
        external
        onlyDiamond
        returns (bytes4, SettlementDelta memory, ITMPCore.Award[] memory)
    {
        RewardState storage state = _s().rewardStates[taskId];
        if (state.paid) revert RewardAlreadyPaid(taskId);
        if (!state.reserved) {
            LibSettledAwards.keep(ACCEPTED_AWARDS_BASE, taskId, verdict.awards);
            if (ctx.mode == TMP_BOUNTY || ctx.mode == TMP_BENCHMARK) {
                uint256[] storage kept = _s().keptAwards[taskId];
                for (uint256 i; i < verdict.awards.length && kept.length < MAX_BONUS_AWARDS; ++i) {
                    uint256 amount = verdict.awards[i].amount;
                    if (amount != 0) kept.push(amount << 160 | uint160(verdict.awards[i].worker));
                }
            }
        }
        bytes4 sel = this.beforeAccept.selector;
        return (sel, SettlementDelta(sel, 0, 0), new ITMPCore.Award[](0));
    }

    /// @dev Rev030: the bonus is paid here, from the awards the diamond settled.
    function afterComplete(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        onlyDiamond
    {
        _v1OnComplete(taskId, _v1(taskId, ctx), _settledAwards(taskId));
    }

    function afterCancel(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        onlyDiamond
    {
        _v1OnCancel(taskId, _v1(taskId, ctx));
    }

    function afterExpire(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        onlyDiamond
    {
        _v1OnExpire(taskId, _v1(taskId, ctx));
    }

    function afterForfeit(bytes32 taskId, TaskContextV2 calldata ctx, SettlementAmounts calldata, uint64)
        external
        onlyDiamond
    {
        _v1OnForfeit(taskId, _v1(taskId, ctx), ctx.worker);
    }

    // Callbacks this hook does not declare: allow and ignore.

    function beforeAssignEvaluator(bytes32, TaskContextV2 calldata, address, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeAssignEvaluator.selector;
    }

    function beforeUpdate(bytes32, TaskContextV2 calldata, bytes calldata) external view onlyDiamond returns (bytes4) {
        return this.beforeUpdate.selector;
    }

    function beforeSubmitPitch(bytes32, TaskContextV2 calldata, address, bytes32, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeSubmitPitch.selector;
    }

    function beforeSubmitProof(bytes32, TaskContextV2 calldata, address, bytes32, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeSubmitProof.selector;
    }

    function beforeSubmitBid(bytes32, TaskContextV2 calldata, address, uint256, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeSubmitBid.selector;
    }

    function beforeRejectSubmission(bytes32, TaskContextV2 calldata, address, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeRejectSubmission.selector;
    }

    function beforeEvaluate(bytes32, TaskContextV2 calldata, ITMPCore.Verdict calldata, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeEvaluate.selector;
    }

    function beforeAppeal(bytes32, TaskContextV2 calldata, address, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeAppeal.selector;
    }

    function beforeCancel(bytes32, TaskContextV2 calldata, bytes calldata) external view onlyDiamond returns (bytes4) {
        return this.beforeCancel.selector;
    }

    function beforeRate(bytes32, TaskContextV2 calldata, address, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        return this.beforeRate.selector;
    }

    function afterAction(bytes32, TaskContextV2 calldata, uint8, bytes calldata, uint64) external view onlyDiamond { }

    error CallUnsupported();

    /// @dev Capability bit 30 is not declared, so the diamond never calls onCall.
    function hookCallRoles() external pure returns (uint32) {
        return 0;
    }

    function onCall(bytes32, TaskContextV2 calldata, address, uint32, bytes calldata)
        external
        view
        onlyDiamond
        returns (bytes4)
    {
        revert CallUnsupported();
    }

    /// @dev The V1 context the shared logic reads, from the diamond, with the V2 callback's status.
    function _v1(bytes32 taskId, TaskContextV2 calldata ctx) private view returns (ITMPCore.TaskContext memory c) {
        c = ITMPDiamond(_s().diamond).getTaskContext(taskId);
        c.currentState = ctx.currentState;
    }

    /// @dev afterComplete carries no verdict. The awards the diamond paid are, in order: its stored
    ///      verdict (an evaluator verdict or dispute ruling, or the awards a transforming hook made
    ///      a requester acceptance pay, each as paid); the awards beforeAccept kept in this
    ///      transaction (a requester acceptance no hook changed); or the single award a
    ///      single-payee settlement pays. See LibSettledAwards.
    function _settledAwards(bytes32 taskId) private returns (ITMPCore.Award[] memory) {
        return LibSettledAwards.settledAwards(_s().diamond, taskId, ACCEPTED_AWARDS_BASE);
    }

    /// @dev The transient slot base for the awards beforeAccept keeps (LibSettledAwards.keep).
    bytes32 private constant ACCEPTED_AWARDS_BASE = keccak256("taskmarket.tokenrewardhookv2.rev030.acceptedAwards");
}
