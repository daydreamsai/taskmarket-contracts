// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IHypTokenRouter } from "../../src/dreams-burn/DreamsBurnForwarder.sol";

/// @dev A Hyperlane synthetic warp route in miniature: an ERC-20 that is its own router.
///      `transferRemote` burns from the caller, takes the quoted native fee and records the
///      dispatch. Quotes and a transfer fee are settable to exercise the forwarder's refusals.
contract MockWarpRoute is ERC20 {
    struct Dispatch {
        uint32 destination;
        bytes32 recipient;
        uint256 amount;
        uint256 value;
    }

    uint256 public nativeFee = 0.0001 ether;
    uint256 public tokenFee;
    address public otherFeeToken;
    bool public quoteSelf;
    uint256 public transferFeeBps;
    Dispatch[] public dispatches;

    constructor() ERC20("DREAMS", "DREAMS") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setNativeFee(uint256 fee) external {
        nativeFee = fee;
    }

    function setTokenFee(uint256 fee) external {
        tokenFee = fee;
    }

    function setOtherFeeToken(address token) external {
        otherFeeToken = token;
    }

    function setQuoteSelf(bool value) external {
        quoteSelf = value;
    }

    function setTransferFeeBps(uint256 bps) external {
        transferFeeBps = bps;
    }

    function dispatchCount() external view returns (uint256) {
        return dispatches.length;
    }

    function quoteTransferRemote(uint32, bytes32, uint256 amount)
        external
        view
        returns (IHypTokenRouter.Quote[] memory quotes)
    {
        quotes = new IHypTokenRouter.Quote[](3);
        quotes[0] = IHypTokenRouter.Quote(address(0), nativeFee);
        quotes[1] = IHypTokenRouter.Quote(address(this), quoteSelf || tokenFee != 0 ? amount + tokenFee : 0);
        quotes[2] = IHypTokenRouter.Quote(otherFeeToken, otherFeeToken == address(0) ? 0 : 1);
    }

    function transferRemote(uint32 destination, bytes32 recipient, uint256 amount)
        external
        payable
        returns (bytes32 messageId)
    {
        require(msg.value >= nativeFee, "gas");
        _burn(msg.sender, amount + tokenFee);
        dispatches.push(Dispatch(destination, recipient, amount, msg.value));
        messageId = keccak256(abi.encode(dispatches.length, destination, recipient, amount));
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && transferFeeBps != 0) {
            uint256 fee = value * transferFeeBps / 10_000;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}
