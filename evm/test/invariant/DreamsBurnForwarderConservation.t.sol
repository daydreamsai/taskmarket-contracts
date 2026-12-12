// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { DreamsBurnForwarder } from "../../src/dreams-burn/DreamsBurnForwarder.sol";
import { MockWarpRoute } from "../mocks/MockWarpRoute.sol";

/// @dev Drives random deposits, direct transfers, flushes and time jumps for the invariant suite.
contract ForwarderHandler is Test {
    MockWarpRoute public route;
    DreamsBurnForwarder public forwarder;
    uint256 public received;
    uint256 public bridged;

    constructor(MockWarpRoute route_, DreamsBurnForwarder forwarder_) {
        route = route_;
        forwarder = forwarder_;
    }

    function deposit(uint256 amount, uint128 intent) external {
        amount = bound(amount, 1, 1e24);
        intent = uint128(bound(intent, 1, type(uint128).max));
        route.mint(address(this), amount);
        route.approve(address(forwarder), amount);
        forwarder.deposit(amount, bytes16(intent));
        received += amount;
    }

    function donate(uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        route.mint(address(forwarder), amount);
        received += amount;
    }

    function flush(uint256 jump) external {
        vm.warp(block.timestamp + bound(jump, 0, 10 days));
        if (block.timestamp < forwarder.nextFlushAt() || forwarder.flushableAmount() == 0) return;
        uint256 amount = forwarder.flushableAmount();
        vm.deal(address(this), 1 ether);
        forwarder.flush{ value: 1 ether }();
        bridged += amount;
    }

    receive() external payable { }
}

contract DreamsBurnForwarderInvariantTest is Test {
    bytes32 constant BURN_RECIPIENT = bytes32(uint256(0xB0B));
    MockWarpRoute route;
    DreamsBurnForwarder forwarder;
    ForwarderHandler handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        route = new MockWarpRoute();
        forwarder = new DreamsBurnForwarder(address(route), 1399811149, BURN_RECIPIENT, 7 days, 1e12);
        handler = new ForwarderHandler(route, forwarder);
        targetContract(address(handler));
    }

    /// Every DREAMS unit that reached the forwarder is either still held or was dispatched to the
    /// burn recipient; nothing ever left another way.
    function invariant_tokensOnlyLeaveTowardTheBurnRecipient() public view {
        assertEq(route.balanceOf(address(forwarder)) + handler.bridged(), handler.received());
        uint256 dispatched;
        for (uint256 i; i < route.dispatchCount(); ++i) {
            (uint32 destination, bytes32 recipient, uint256 amount,) = route.dispatches(i);
            assertEq(destination, 1399811149);
            assertEq(recipient, BURN_RECIPIENT);
            assertEq(amount % 1e12, 0);
            dispatched += amount;
        }
        assertEq(dispatched, handler.bridged());
        assertEq(address(forwarder).balance, 0);
    }
}
