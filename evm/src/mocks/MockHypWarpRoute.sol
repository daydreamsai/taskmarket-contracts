// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { IHypTokenRouter } from "../dreams-burn/DreamsBurnForwarder.sol";

/// @title MockHypWarpRoute: a testnet stand-in for the DREAMS Hyperlane synthetic on Base
/// @notice Testnet simulation only (docs/runbooks/dreams-burn-testnet-smoke.md). There is no
///         DREAMS Hyperlane route on Base Sepolia, so this mock is both the 18-decimal DREAMS token
///         and its router, as the real synthetic is. `transferRemote` burns from the caller, takes
///         the quoted native fee and emits `SentTransferRemote` like Hyperlane; nothing is relayed,
///         so an operator replays each dispatch on Solana devnet by hand.
/// @dev The constructor refuses every chain but Base Sepolia (84532) and local Anvil (31337), so
///      the mock can never stand in for DREAMS on Base mainnet.
contract MockHypWarpRoute is ERC20, Ownable {
    uint256 public constant BASE_SEPOLIA = 84532;
    uint256 public constant ANVIL = 31337;

    /// @notice Native fee quoted per transfer; settable so the forwarder's fee path is exercised.
    uint256 public nativeFee;
    /// @notice Transfers dispatched so far; each message ID is derived from it.
    uint256 public nonce;

    /// @dev Hyperlane's TokenRouter event, so watchers read the mock like the real route.
    event SentTransferRemote(uint32 indexed destination, bytes32 indexed recipient, uint256 amount);

    error TestnetOnly(uint256 chainId);
    error InsufficientFee(uint256 required, uint256 provided);

    constructor(address owner_, uint256 nativeFee_) ERC20("Mock DREAMS", "mDREAMS") Ownable(owner_) {
        if (block.chainid != BASE_SEPOLIA && block.chainid != ANVIL) revert TestnetOnly(block.chainid);
        nativeFee = nativeFee_;
    }

    /// @notice Test-wallet faucet for the owner.
    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    function setNativeFee(uint256 fee) external onlyOwner {
        nativeFee = fee;
    }

    function quoteTransferRemote(uint32, bytes32, uint256 amount)
        external
        view
        returns (IHypTokenRouter.Quote[] memory quotes)
    {
        quotes = new IHypTokenRouter.Quote[](2);
        quotes[0] = IHypTokenRouter.Quote(address(0), nativeFee);
        // The real synthetic quotes the amount it takes in its own token; exactly `amount`.
        quotes[1] = IHypTokenRouter.Quote(address(this), amount);
    }

    function transferRemote(uint32 destination, bytes32 recipient, uint256 amount)
        external
        payable
        returns (bytes32 messageId)
    {
        if (msg.value < nativeFee) revert InsufficientFee(nativeFee, msg.value);
        _burn(msg.sender, amount);
        messageId = keccak256(abi.encode(block.chainid, address(this), ++nonce, destination, recipient, amount));
        emit SentTransferRemote(destination, recipient, amount);
    }
}
