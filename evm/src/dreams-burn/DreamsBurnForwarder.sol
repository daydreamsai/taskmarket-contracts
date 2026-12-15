// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice The two Hyperlane warp route calls the forwarder makes. The DREAMS synthetic on Base is
///         its own router: `transferRemote` burns the amount from the caller and dispatches the
///         message, so no approval is needed.
interface IHypTokenRouter {
    struct Quote {
        address token;
        uint256 amount;
    }

    function quoteTransferRemote(uint32 destination, bytes32 recipient, uint256 amount)
        external
        view
        returns (Quote[] memory quotes);

    function transferRemote(uint32 destination, bytes32 recipient, uint256 amount)
        external
        payable
        returns (bytes32 messageId);
}

/**
 * @title DreamsBurnForwarder
 * @notice One-way DREAMS sink on Base. Anyone deposits DREAMS against a burn intent; once per
 *         flush interval, anyone bridges the whole balance over the DREAMS Hyperlane warp route to
 *         the Solana burn program, which can only burn it.
 *
 *         There is no owner, no admin role, no pause, no upgrade and no withdraw path: every
 *         parameter is immutable and DREAMS that reaches this contract can only leave through
 *         `flush`, to the one recipient fixed at deployment. Tokens sent here without `deposit`
 *         are bridged and burned too, with no intent and so no credit.
 *
 *         The Solana side of the route stores amounts with 6 decimals and drops anything below
 *         that on arrival. `flush` therefore bridges only whole multiples of `flushUnit` and leaves
 *         the remainder for the next flush, so every unit bridged is burned and Base deposits
 *         reconcile exactly with Solana burns.
 */
contract DreamsBurnForwarder is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice The DREAMS warp route on Base (the synthetic token and its router).
    IHypTokenRouter public immutable router;
    /// @notice Hyperlane domain of the Solana side of the route.
    uint32 public immutable destinationDomain;
    /// @notice The Solana burn program's vault authority (a PDA). The route releases DREAMS to its
    ///         associated token account, which only the burn program can burn from.
    bytes32 public immutable burnRecipient;
    /// @notice Seconds between flushes; the first flush may happen at once.
    uint256 public immutable flushInterval;
    /// @notice Smallest bridged amount the destination keeps whole (1e12 for 18 to 6 decimals).
    uint256 public immutable flushUnit;

    /// @notice When the last flush ran; zero before the first.
    uint256 public lastFlushAt;

    /// @notice A deposit against a burn intent. Taskmarket credits the intent from this event,
    ///         read at Base finality, and from nothing else.
    event Deposit(address indexed sender, uint256 amount, bytes16 indexed intentId);
    /// @notice A flush bridged `amount` toward the burn program in Hyperlane message `messageId`.
    event Flush(address indexed caller, uint256 amount, bytes32 indexed messageId);

    error InvalidAddress();
    error InvalidParameter();
    error ZeroAmount();
    error ZeroIntent();
    error DepositMismatch(uint256 expected, uint256 received);
    error FlushTooSoon(uint256 nextFlushAt);
    error NothingToFlush();
    error UnsupportedFee(address token);
    error InsufficientGasPayment(uint256 required, uint256 provided);
    error RefundFailed();

    constructor(
        address router_,
        uint32 destinationDomain_,
        bytes32 burnRecipient_,
        uint256 flushInterval_,
        uint256 flushUnit_
    ) {
        if (router_ == address(0) || router_.code.length == 0) revert InvalidAddress();
        if (burnRecipient_ == bytes32(0)) revert InvalidAddress();
        if (destinationDomain_ == 0 || flushInterval_ == 0 || flushUnit_ == 0) revert InvalidParameter();
        router = IHypTokenRouter(router_);
        destinationDomain = destinationDomain_;
        burnRecipient = burnRecipient_;
        flushInterval = flushInterval_;
        flushUnit = flushUnit_;
    }

    /// @notice Pulls `amount` DREAMS from the caller (after an `approve`) against `intentId`.
    ///         Deposited DREAMS cannot be returned: it can only be bridged and burned.
    function deposit(uint256 amount, bytes16 intentId) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (intentId == bytes16(0)) revert ZeroIntent();
        IERC20 token = IERC20(address(router));
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - before;
        if (received != amount) revert DepositMismatch(amount, received);
        emit Deposit(msg.sender, amount, intentId);
    }

    /// @notice Earliest time the next flush may run.
    function nextFlushAt() public view returns (uint256) {
        // Zero is the never-flushed sentinel for this timestamp, not a time comparison.
        // slither-disable-next-line incorrect-equality
        return lastFlushAt == 0 ? 0 : lastFlushAt + flushInterval;
    }

    /// @notice The amount the next flush would bridge: the balance rounded down to `flushUnit`.
    function flushableAmount() public view returns (uint256) {
        uint256 balance = IERC20(address(router)).balanceOf(address(this));
        return balance - (balance % flushUnit);
    }

    /// @notice Native gas the next flush needs, from the route's own quote.
    function quoteFlush() public view returns (uint256 fee) {
        return _nativeFee(flushableAmount());
    }

    /// @notice Bridges the flushable balance to the burn program. Permissionless; the caller pays
    ///         the Hyperlane gas quote in ETH and gets any excess back.
    function flush() external payable nonReentrant returns (bytes32 messageId) {
        uint256 next = nextFlushAt();
        if (block.timestamp < next) revert FlushTooSoon(next);
        uint256 amount = flushableAmount();
        // Refuses an empty flush; a donation can only make it non-zero.
        // slither-disable-next-line incorrect-equality
        if (amount == 0) revert NothingToFlush();
        uint256 fee = _nativeFee(amount);
        if (msg.value < fee) revert InsufficientGasPayment(fee, msg.value);

        lastFlushAt = block.timestamp;
        messageId = router.transferRemote{ value: fee }(destinationDomain, burnRecipient, amount);
        emit Flush(msg.sender, amount, messageId);

        uint256 refund = msg.value - fee;
        if (refund != 0) {
            (bool ok,) = msg.sender.call{ value: refund }("");
            if (!ok) revert RefundFailed();
        }
    }

    /// @dev Sums the route's native fees. The route may also quote the DREAMS it takes, which is
    ///      fine at exactly `amount`; anything above it is a token fee that would make
    ///      `transferRemote` take more DREAMS than the flush names, so it is refused, as is a fee in
    ///      any other token.
    function _nativeFee(uint256 amount) private view returns (uint256 fee) {
        IHypTokenRouter.Quote[] memory quotes = router.quoteTransferRemote(destinationDomain, burnRecipient, amount);
        for (uint256 i; i < quotes.length; ++i) {
            address token = quotes[i].token;
            if (token == address(0)) {
                fee += quotes[i].amount;
            } else if (token == address(router) ? quotes[i].amount > amount : quotes[i].amount != 0) {
                revert UnsupportedFee(token);
            }
        }
    }
}
