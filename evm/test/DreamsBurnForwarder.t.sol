// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { DreamsBurnForwarder } from "../src/dreams-burn/DreamsBurnForwarder.sol";
import { MockWarpRoute } from "./mocks/MockWarpRoute.sol";

contract RejectsEther {
    function flush(DreamsBurnForwarder forwarder) external payable {
        forwarder.flush{ value: msg.value }();
    }
}

contract DreamsBurnForwarderTest is Test {
    uint32 constant SOLANA = 1399811149;
    bytes32 constant BURN_RECIPIENT = bytes32(uint256(0xB0B));
    uint256 constant INTERVAL = 7 days;
    uint256 constant UNIT = 1e12;
    bytes16 constant INTENT = bytes16(uint128(0x1234));

    MockWarpRoute route;
    DreamsBurnForwarder forwarder;
    address agent = makeAddr("agent");
    address keeper = makeAddr("keeper");

    event Deposit(address indexed sender, uint256 amount, bytes16 indexed intentId);
    event Flush(address indexed caller, uint256 amount, bytes32 indexed messageId);

    function setUp() public {
        vm.warp(1_800_000_000);
        route = new MockWarpRoute();
        forwarder = new DreamsBurnForwarder(address(route), SOLANA, BURN_RECIPIENT, INTERVAL, UNIT);
        route.mint(agent, 1_000e18);
        vm.prank(agent);
        route.approve(address(forwarder), type(uint256).max);
        vm.deal(keeper, 1 ether);
    }

    function _deposit(uint256 amount, bytes16 intent) internal {
        vm.prank(agent);
        forwarder.deposit(amount, intent);
    }

    function test_constructor_refusesBadParameters() public {
        vm.expectRevert(DreamsBurnForwarder.InvalidAddress.selector);
        new DreamsBurnForwarder(address(0), SOLANA, BURN_RECIPIENT, INTERVAL, UNIT);
        vm.expectRevert(DreamsBurnForwarder.InvalidAddress.selector);
        new DreamsBurnForwarder(makeAddr("eoa"), SOLANA, BURN_RECIPIENT, INTERVAL, UNIT);
        vm.expectRevert(DreamsBurnForwarder.InvalidAddress.selector);
        new DreamsBurnForwarder(address(route), SOLANA, bytes32(0), INTERVAL, UNIT);
        vm.expectRevert(DreamsBurnForwarder.InvalidParameter.selector);
        new DreamsBurnForwarder(address(route), 0, BURN_RECIPIENT, INTERVAL, UNIT);
        vm.expectRevert(DreamsBurnForwarder.InvalidParameter.selector);
        new DreamsBurnForwarder(address(route), SOLANA, BURN_RECIPIENT, 0, UNIT);
        vm.expectRevert(DreamsBurnForwarder.InvalidParameter.selector);
        new DreamsBurnForwarder(address(route), SOLANA, BURN_RECIPIENT, INTERVAL, 0);
    }

    function test_deposit_pullsTokensAndEmitsIntent() public {
        vm.expectEmit(true, true, false, true, address(forwarder));
        emit Deposit(agent, 25e18, INTENT);
        _deposit(25e18, INTENT);
        assertEq(route.balanceOf(address(forwarder)), 25e18);
        assertEq(route.balanceOf(agent), 975e18);
    }

    function test_deposit_refusesZeroAmountZeroIntentAndMissingApproval() public {
        vm.expectRevert(DreamsBurnForwarder.ZeroAmount.selector);
        _deposit(0, INTENT);
        vm.expectRevert(DreamsBurnForwarder.ZeroIntent.selector);
        _deposit(1e18, bytes16(0));
        address stranger = makeAddr("stranger");
        route.mint(stranger, 1e18);
        vm.prank(stranger);
        vm.expectRevert();
        forwarder.deposit(1e18, INTENT);
    }

    /// The event must name what arrived: a token that delivers less than it was asked would
    /// otherwise be credited for more than will ever be burned.
    function test_deposit_refusesShortDelivery() public {
        route.setTransferFeeBps(100);
        vm.expectRevert(abi.encodeWithSelector(DreamsBurnForwarder.DepositMismatch.selector, 10e18, 9.9e18));
        _deposit(10e18, INTENT);
    }

    function test_flush_isPermissionlessAndBridgesWholeUnitsToTheBurnRecipient() public {
        _deposit(10e18, INTENT);
        _deposit(5e18 + 123, bytes16(uint128(2))); // 123 wei of dust stays behind
        uint256 fee = forwarder.quoteFlush();
        assertEq(fee, route.nativeFee());
        assertEq(forwarder.flushableAmount(), 15e18);

        uint256 keeperBefore = keeper.balance;
        bytes32 expectedId = keccak256(abi.encode(uint256(1), SOLANA, BURN_RECIPIENT, uint256(15e18)));
        vm.expectEmit(true, false, true, true, address(forwarder));
        emit Flush(keeper, 15e18, expectedId);
        vm.prank(keeper);
        bytes32 messageId = forwarder.flush{ value: fee + 0.5 ether }();

        assertEq(messageId, expectedId);
        (uint32 destination, bytes32 recipient, uint256 amount, uint256 value) = route.dispatches(0);
        assertEq(destination, SOLANA);
        assertEq(recipient, BURN_RECIPIENT);
        assertEq(amount, 15e18);
        assertEq(value, fee, "forwards exactly the quote");
        assertEq(keeper.balance, keeperBefore - fee, "excess refunded");
        assertEq(route.balanceOf(address(forwarder)), 123);
        assertEq(address(forwarder).balance, 0);
        assertEq(forwarder.lastFlushAt(), block.timestamp);
    }

    function test_flush_onlyOncePerInterval() public {
        _deposit(10e18, INTENT);
        vm.prank(keeper);
        forwarder.flush{ value: 0.01 ether }();

        _deposit(1e18, bytes16(uint128(2)));
        uint256 next = block.timestamp + INTERVAL;
        assertEq(forwarder.nextFlushAt(), next);
        vm.warp(next - 1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(DreamsBurnForwarder.FlushTooSoon.selector, next));
        forwarder.flush{ value: 0.01 ether }();

        vm.warp(next);
        vm.prank(keeper);
        forwarder.flush{ value: 0.01 ether }();
        assertEq(route.dispatchCount(), 2);
    }

    function test_flush_refusesDustOnlyAndShortGas() public {
        _deposit(UNIT - 1, INTENT);
        vm.prank(keeper);
        vm.expectRevert(DreamsBurnForwarder.NothingToFlush.selector);
        forwarder.flush{ value: 0.01 ether }();

        _deposit(1e18, bytes16(uint128(2)));
        uint256 fee = forwarder.quoteFlush();
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(DreamsBurnForwarder.InsufficientGasPayment.selector, fee, fee - 1));
        forwarder.flush{ value: fee - 1 }();
    }

    /// The route quoting the DREAMS it takes, at exactly the amount, is not a fee.
    function test_flush_acceptsTheRouteQuotingTheBridgedAmount() public {
        route.setQuoteSelf(true);
        _deposit(1e18, INTENT);
        vm.prank(keeper);
        forwarder.flush{ value: 0.01 ether }();
        assertEq(route.dispatchCount(), 1);
    }

    function test_flush_refusesTokenDenominatedFees() public {
        _deposit(1e18, INTENT);
        route.setTokenFee(1);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(DreamsBurnForwarder.UnsupportedFee.selector, address(route)));
        forwarder.flush{ value: 0.01 ether }();

        route.setTokenFee(0);
        address usdc = makeAddr("usdc");
        route.setOtherFeeToken(usdc);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(DreamsBurnForwarder.UnsupportedFee.selector, usdc));
        forwarder.flush{ value: 0.01 ether }();
    }

    function test_flush_revertsWhenTheRefundCannotBeDelivered() public {
        _deposit(1e18, INTENT);
        RejectsEther caller = new RejectsEther();
        vm.deal(address(caller), 1 ether);
        vm.prank(address(caller));
        vm.expectRevert(DreamsBurnForwarder.RefundFailed.selector);
        caller.flush{ value: 0.01 ether }(forwarder);
    }

    /// No admin surface and no way in for ETH: the forwarder rejects plain ETH and answers no
    /// owner, withdraw, sweep, rescue, pause or upgrade call.
    function test_hasNoAdminOrWithdrawPath() public {
        _deposit(1e18, INTENT);
        vm.prank(keeper);
        (bool sent,) = address(forwarder).call{ value: 1 }("");
        assertFalse(sent, "plain ETH refused");

        bytes[] memory calls = new bytes[](8);
        calls[0] = abi.encodeWithSignature("owner()");
        calls[1] = abi.encodeWithSignature("transferOwnership(address)", agent);
        calls[2] = abi.encodeWithSignature("withdraw(address,uint256)", agent, 1e18);
        calls[3] = abi.encodeWithSignature("withdraw(uint256)", 1e18);
        calls[4] = abi.encodeWithSignature("sweep(address)", agent);
        calls[5] = abi.encodeWithSignature("rescueTokens(address,address,uint256)", address(route), agent, 1e18);
        calls[6] = abi.encodeWithSignature("pause()");
        calls[7] = abi.encodeWithSignature("upgradeToAndCall(address,bytes)", agent, "");
        for (uint256 i; i < calls.length; ++i) {
            (bool ok,) = address(forwarder).call(calls[i]);
            assertFalse(ok);
        }
        assertEq(route.balanceOf(address(forwarder)), 1e18);
    }
}
