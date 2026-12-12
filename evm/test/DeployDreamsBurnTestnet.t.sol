// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { DreamsBurnForwarder } from "../src/dreams-burn/DreamsBurnForwarder.sol";
import { MockHypWarpRoute } from "../src/mocks/MockHypWarpRoute.sol";
import { DeployDreamsBurnTestnet } from "../script/DeployDreamsBurnTestnet.s.sol";

/// @dev Runs the testnet simulation deploy on the local chain id; it touches no shared network.
contract DeployDreamsBurnTestnetTest is Test {
    uint256 private constant DEPLOYER_KEY = 0xA11CE;
    bytes32 private constant RECIPIENT = bytes32(uint256(0xB0B));
    address private agent = makeAddr("agent");
    address private keeper = makeAddr("keeper");

    event SentTransferRemote(uint32 indexed destination, bytes32 indexed recipient, uint256 amount);

    function setUp() public {
        vm.setEnv("FORGE_DEV_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("DREAMS_BURN_RECIPIENT", vm.toString(RECIPIENT));
        vm.setEnv("DREAMS_BURN_TEST_WALLETS", vm.toString(agent));
        vm.setEnv("DREAMS_BURN_TEST_MINT", "50");
    }

    function test_deploysForwarderAgainstMockAndRunsTheLifecycle() public {
        (MockHypWarpRoute route, DreamsBurnForwarder forwarder) = new DeployDreamsBurnTestnet().run();
        assertEq(address(forwarder.router()), address(route));
        assertEq(forwarder.burnRecipient(), RECIPIENT);
        assertEq(forwarder.flushUnit(), 1e12);
        assertEq(route.decimals(), 18);
        assertEq(route.balanceOf(agent), 50e18);

        // approve + deposit, as the Privy dreamsBurn consent allows.
        vm.startPrank(agent);
        route.approve(address(forwarder), 12.5e18 + 7);
        forwarder.deposit(12.5e18 + 7, bytes16(uint128(0x1234)));
        vm.stopPrank();

        // A permissionless flush bridges whole 6-decimal units and leaves the dust.
        uint256 fee = forwarder.quoteFlush();
        assertEq(fee, route.nativeFee());
        vm.deal(keeper, 1 ether);
        vm.expectEmit(true, true, false, true, address(route));
        emit SentTransferRemote(forwarder.destinationDomain(), RECIPIENT, 12.5e18);
        vm.prank(keeper);
        forwarder.flush{ value: fee + 1 }();
        assertEq(route.balanceOf(address(forwarder)), 7);
        assertEq(route.totalSupply(), 50e18 - 12.5e18);
        assertEq(keeper.balance, 1 ether - fee);
    }

    function test_refusesBaseMainnet() public {
        vm.chainId(8453);
        DeployDreamsBurnTestnet script = new DeployDreamsBurnTestnet();
        vm.expectRevert("DREAMS burn testnet: Base Sepolia or Anvil only");
        script.run();
        vm.expectRevert(abi.encodeWithSelector(MockHypWarpRoute.TestnetOnly.selector, 8453));
        new MockHypWarpRoute(address(this), 0);
    }

    function test_mockFaucetIsOwnerOnly() public {
        MockHypWarpRoute route = new MockHypWarpRoute(address(this), 0);
        vm.prank(agent);
        vm.expectRevert();
        route.mint(agent, 1);
    }
}
