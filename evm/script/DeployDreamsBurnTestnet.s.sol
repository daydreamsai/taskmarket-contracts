// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { DreamsBurnForwarder } from "../src/dreams-burn/DreamsBurnForwarder.sol";
import { MockHypWarpRoute } from "../src/mocks/MockHypWarpRoute.sol";

/// @title DeployDreamsBurnTestnet: the DREAMS burn forwarder against a mock warp route
/// @notice Testnet simulation only (docs/runbooks/dreams-burn-testnet-smoke.md). Deploys a
///         MockHypWarpRoute as mock DREAMS, the real DreamsBurnForwarder pointed at it, and mints
///         mock DREAMS to each test wallet. Refuses every chain but Base Sepolia and local Anvil;
///         the mainnet forwarder is deployed against the real route in its own reviewed change.
/// @dev Required env vars:
///      FORGE_DEV_PRIVATE_KEY        deployer; owns the mock token's faucet
///      DREAMS_BURN_RECIPIENT        bytes32: the devnet burn program's burn authority PDA
///      Optional:
///      DREAMS_BURN_TEST_WALLETS     comma-separated addresses to fund (default none)
///      DREAMS_BURN_TEST_MINT        whole mock DREAMS per wallet (default 10000)
///      DREAMS_BURN_FLUSH_INTERVAL   seconds between flushes (default 300; mainnet is 7 days)
///      DREAMS_BURN_DESTINATION      Hyperlane domain of the Solana side (default 1399811150)
///      DREAMS_BURN_NATIVE_FEE       wei the mock quotes per flush (default 0.00001 ether)
contract DeployDreamsBurnTestnet is Script {
    uint256 constant FLUSH_UNIT = 1e12; // 18 to 6 decimals, as on mainnet

    function run() external returns (MockHypWarpRoute route, DreamsBurnForwarder forwarder) {
        require(block.chainid == 84532 || block.chainid == 31337, "DREAMS burn testnet: Base Sepolia or Anvil only");
        uint256 deployerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        bytes32 recipient = vm.envBytes32("DREAMS_BURN_RECIPIENT");
        uint256 interval = vm.envOr("DREAMS_BURN_FLUSH_INTERVAL", uint256(300));
        uint32 destination = uint32(vm.envOr("DREAMS_BURN_DESTINATION", uint256(1399811150)));
        uint256 fee = vm.envOr("DREAMS_BURN_NATIVE_FEE", uint256(0.00001 ether));
        uint256 perWallet = vm.envOr("DREAMS_BURN_TEST_MINT", uint256(10_000)) * 1e18;
        address[] memory wallets = vm.envOr("DREAMS_BURN_TEST_WALLETS", ",", new address[](0));

        vm.startBroadcast(deployerKey);
        route = new MockHypWarpRoute(vm.addr(deployerKey), fee);
        forwarder = new DreamsBurnForwarder(address(route), destination, recipient, interval, FLUSH_UNIT);
        for (uint256 i; i < wallets.length; ++i) {
            route.mint(wallets[i], perWallet);
        }
        vm.stopBroadcast();

        console.log("DREAMS_BURN_TESTNET_TOKEN=%s", address(route));
        console.log("DREAMS_BURN_TESTNET_FORWARDER=%s", address(forwarder));
        console.log("DREAMS_BURN_BASE_START_BLOCK=%s", block.number);
    }
}
