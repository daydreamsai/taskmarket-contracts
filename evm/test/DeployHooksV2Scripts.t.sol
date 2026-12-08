// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { MockUSDC } from "../src/mocks/MockUSDC.sol";
import { MockERC20 } from "../src/mocks/MockERC20.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { ITMPHooksV2 } from "../src/interfaces/ITMPHooksV2.sol";
import { ITMPHookV2 } from "../src/interfaces/ITMPHookV2.sol";
import { PayoutGateHook } from "../src/hooks/payout-gate/PayoutGateHook.sol";
import { SponsoredTaskHookV2 } from "../src/hooks/sponsored-task/SponsoredTaskHookV2.sol";
import { RemoteSponsoredTaskHookV2 } from "../src/hooks/sponsored-task/RemoteSponsoredTaskHookV2.sol";
import { SponsoredTaskFactoryV2 } from "../src/hooks/sponsored-task/SponsoredTaskFactoryV2.sol";
import { SponsoredTaskFeePolicy } from "../src/hooks/sponsored-task/SponsoredTaskFeePolicy.sol";
import { SponsoredTaskRegistry } from "../src/hooks/sponsored-task/SponsoredTaskRegistry.sol";
import { TaskTokenRewardHookV2 } from "../src/hooks/TaskTokenRewardHookV2.sol";
import { EpochBudget } from "../src/hooks/EpochBudget.sol";
import { RewardVault } from "../src/hooks/RewardVault.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {
    DeployPayoutGateHook,
    DeploySponsoredTaskHookV2,
    DeployRemoteSponsoredTaskHookV2,
    DeployRewardHookV2,
    SetDefaultHooksV2,
    UpgradeRewardHookV2,
    UpgradeSponsoredTaskHookV2,
    UpgradeRemoteSponsoredTaskHookV2,
    RedeploySponsoredTaskFactoryV2,
    RedeployEpochBudget
} from "../script/DeployHooksV2.s.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";

/// @dev Code-bearing stand-in for the admin Safe or timelock.
contract HooksV2AdminStandIn { }

/// @dev The forwarder's relayer address is all the reward hook deploy reads from it.
contract RelayerStandIn {
    function authorizedRelayer() external pure returns (address) {
        return address(0xBEEF);
    }
}

/// @dev Runs each rev028 hook deploy script against a local diamond; none touches a shared network.
contract DeployHooksV2ScriptsTest is DiamondTestHelper {
    uint256 private constant DEPLOYER_KEY = 0xA11CE;
    address private deployer;
    ITMPDiamond private market;
    MockUSDC private usdc;
    HooksV2AdminStandIn private admin;

    function setUp() public {
        deployer = vm.addr(DEPLOYER_KEY);
        usdc = new MockUSDC();
        market = deployDiamond(deployer, address(usdc), address(0xFEE), 500);
        admin = new HooksV2AdminStandIn();
        vm.setEnv("FORGE_DEV_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("FORGE_DIAMOND_ADDRESS", vm.toString(address(market)));
        vm.setEnv("FORGE_REWARD_HOOK_V2_IMPLEMENTATION", vm.toString(address(0)));
        vm.setEnv("FORGE_REWARD_HOOK_V2_WIRING", vm.toString(bytes32(0)));
        vm.setEnv("FORGE_EPOCH_BUDGET_V2_NEW", vm.toString(address(0)));
        vm.setEnv("FORGE_EPOCH_BUDGET_V2_OLD", vm.toString(address(0)));
        vm.setEnv("FORGE_EPOCH_BUDGET_ALLOW_CARRYOVER", "false");
    }

    function test_DeployPayoutGateHook() public {
        PayoutGateHook gate = new DeployPayoutGateHook().run();
        assertEq(gate.diamond(), address(market));
        assertEq(gate.hookCapabilities(), gate.CAPABILITIES());
    }

    function test_RefusesDiamondBelowRev028() public {
        placeAtVersion(address(market), 27);
        SetDefaultHooksV2 script = new SetDefaultHooksV2();
        vm.expectRevert("Hooks V2: diamond is not at rev028");
        script.run();
    }

    /// @dev Cyclops 7628: the payout gate and the reward hook rely on rev030 diamond behaviour, so their
    ///      deploys refuse a rev028 or rev029 diamond, not only one below rev028.
    function test_PayoutGateAndRewardHookDeploysRefuseDiamondBelowRev030() public {
        placeAtVersion(address(market), 29);
        DeployPayoutGateHook gate = new DeployPayoutGateHook();
        vm.expectRevert("Payout gate: diamond is not at rev030");
        gate.run();
        DeployRewardHookV2 reward = new DeployRewardHookV2();
        vm.expectRevert("Reward hook V2: diamond is not at rev030");
        reward.run();
    }

    function test_DeploySponsoredHooksV2RefuseDiamondBelowRev030() public {
        placeAtVersion(address(market), 29);
        vm.setEnv("FORGE_SPONSORED_TASK_REMOTE_HOOK_ADMIN", vm.toString(address(admin)));
        DeployRemoteSponsoredTaskHookV2 remote = new DeployRemoteSponsoredTaskHookV2();
        vm.expectRevert("Remote hook V2: diamond is not at rev030");
        remote.run();
        DeploySponsoredTaskHookV2 local = new DeploySponsoredTaskHookV2();
        vm.expectRevert("Sponsored Task V2: diamond is not at rev030");
        local.run();

        vm.setEnv("FORGE_DIAMOND_ADDRESS", vm.toString(address(0xDEAD)));
        vm.expectRevert("Hooks V2: diamond must be a contract");
        remote.run();
        vm.setEnv("FORGE_DIAMOND_ADDRESS", vm.toString(address(market)));
    }

    /// @dev The registry and fee policy as DeploySponsoredTask leaves them: the fee policy owned by the
    ///      admin, the registry still owned by the deployer and pending to the admin.
    function _sharedSponsoredPieces()
        private
        returns (SponsoredTaskRegistry registry, SponsoredTaskFeePolicy feePolicy)
    {
        registry = new SponsoredTaskRegistry(deployer);
        vm.prank(deployer);
        registry.transferOwnership(address(admin));
        feePolicy = new SponsoredTaskFeePolicy(address(admin), 0, address(0xFEE));
        vm.setEnv("FORGE_USDC_TOKEN_ADDRESS", vm.toString(address(usdc)));
        vm.setEnv("FORGE_SPONSORED_TASK_REGISTRY", vm.toString(address(registry)));
        vm.setEnv("FORGE_SPONSORED_TASK_FEE_POLICY", vm.toString(address(feePolicy)));
        vm.setEnv("FORGE_SPONSORED_TASK_ADMIN", vm.toString(address(admin)));
        vm.setEnv("FORGE_SPONSORED_TASK_CREATION_FEE_RECIPIENT", vm.toString(address(0xFEE)));
    }

    /// @dev Cyclops 7662: the sponsored hook deploy checks the shared pieces it builds on, as
    ///      DeploySponsoredTask does when it creates them.
    function test_DeploySponsoredTaskHookV2RefusesUncheckedSharedPieces() public {
        (SponsoredTaskRegistry registry, SponsoredTaskFeePolicy feePolicy) = _sharedSponsoredPieces();
        DeploySponsoredTaskHookV2 script = new DeploySponsoredTaskHookV2();

        vm.setEnv("FORGE_SPONSORED_TASK_REGISTRY", vm.toString(address(0xDEAD)));
        vm.expectRevert("Sponsored Task V2: registry must be a contract");
        script.run();
        vm.setEnv("FORGE_SPONSORED_TASK_REGISTRY", vm.toString(address(registry)));

        vm.setEnv("FORGE_SPONSORED_TASK_FEE_POLICY", vm.toString(address(0xDEAD)));
        vm.expectRevert("Sponsored Task V2: fee policy must be a contract");
        script.run();

        SponsoredTaskFeePolicy otherPolicy = new SponsoredTaskFeePolicy(deployer, 0, address(0xFEE));
        vm.setEnv("FORGE_SPONSORED_TASK_FEE_POLICY", vm.toString(address(otherPolicy)));
        vm.expectRevert("Sponsored Task V2: fee policy owner is not the admin");
        script.run();
        vm.setEnv("FORGE_SPONSORED_TASK_FEE_POLICY", vm.toString(address(feePolicy)));

        SponsoredTaskRegistry deployerRegistry = new SponsoredTaskRegistry(deployer);
        vm.setEnv("FORGE_SPONSORED_TASK_REGISTRY", vm.toString(address(deployerRegistry)));
        vm.expectRevert("Sponsored Task V2: registry is neither owned by nor pending to the admin");
        script.run();

        // Once the admin has accepted the registry, the script leaves the setFactory call to it.
        vm.setEnv("FORGE_SPONSORED_TASK_REGISTRY", vm.toString(address(registry)));
        vm.prank(address(admin));
        registry.acceptOwnership();
        (, SponsoredTaskFactoryV2 factory) = script.run();
        assertFalse(registry.authorizedFactories(address(factory)), "left to the registry owner");
    }

    function test_DeploySponsoredTaskHookV2AndFactory() public {
        (SponsoredTaskRegistry registry,) = _sharedSponsoredPieces();
        (SponsoredTaskHookV2 hook, SponsoredTaskFactoryV2 factory) = new DeploySponsoredTaskHookV2().run();
        assertEq(hook.owner(), address(admin));
        assertEq(hook.diamond(), address(market));
        assertEq(factory.controller(), address(hook), "vaults from this factory are bound to the V2 hook");
        assertTrue(registry.authorizedFactories(address(factory)), "registered when the deployer owns the registry");

        // Rev030: the admin owns the proxy, so the upgrade deploys the implementation only, with the
        // live proxy's immutables, and leaves the proxy (and the codehash attachments pin) as it is.
        vm.setEnv("FORGE_SPONSORED_TASK_HOOK_V2_ADDRESS", vm.toString(address(hook)));
        placeAtVersion(address(market), 29);
        UpgradeSponsoredTaskHookV2 upgrade = new UpgradeSponsoredTaskHookV2();
        vm.expectRevert("Sponsored Task V2: diamond is not at rev030");
        upgrade.run();
        placeAtVersion(address(market), 30);
        bytes32 codehash = address(hook).codehash;
        address before = _implementation(address(hook));
        SponsoredTaskHookV2 implementation = SponsoredTaskHookV2(upgrade.run());
        assertEq(_implementation(address(hook)), before, "not applied without the owner");
        assertEq(implementation.diamond(), address(market), "diamond");
        assertEq(address(implementation.usdc()), address(hook.usdc()), "usdc");
        assertEq(address(implementation.registry()), address(registry), "registry");
        vm.prank(address(admin));
        hook.upgradeToAndCall(address(implementation), "");
        assertEq(_implementation(address(hook)), address(implementation), "the owner applies it");
        assertEq(address(hook).codehash, codehash, "the proxy codehash every attachment pinned is unchanged");
        assertEq(hook.owner(), address(admin), "state kept");
    }

    /// @dev Rev031: a new factory copies the live one's controller, fee policy, registry and creation
    ///      fee, clones vaults from a new implementation, and leaves the old factory authorized.
    function test_RedeploySponsoredTaskFactoryCopiesTheLiveOne() public {
        (SponsoredTaskRegistry registry,) = _sharedSponsoredPieces();
        (SponsoredTaskHookV2 hook, SponsoredTaskFactoryV2 previous) = new DeploySponsoredTaskHookV2().run();

        vm.setEnv("FORGE_SPONSORED_TASK_PREVIOUS_FACTORY", vm.toString(address(previous)));
        SponsoredTaskFactoryV2 factory = new RedeploySponsoredTaskFactoryV2().run();
        assertEq(factory.controller(), address(hook), "same controller");
        assertEq(factory.feePolicy(), previous.feePolicy(), "same fee policy");
        assertEq(address(factory.registry()), address(registry), "same registry");
        assertEq(address(factory.feeToken()), address(previous.feeToken()), "same fee token");
        assertEq(factory.creationFee(), previous.creationFee(), "same creation fee");
        assertEq(factory.creationFeeRecipient(), previous.creationFeeRecipient(), "same fee recipient");
        assertTrue(factory.implementation() != previous.implementation(), "a new vault implementation");
        assertTrue(registry.authorizedFactories(address(factory)), "new factory registered");
        assertTrue(registry.authorizedFactories(address(previous)), "old factory still authorized");
    }

    function _implementation(address proxy) private view returns (address) {
        bytes32 implSlot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        return address(uint160(uint256(vm.load(proxy, implSlot))));
    }

    function test_DeployRemoteSponsoredTaskHookV2() public {
        vm.setEnv("FORGE_SPONSORED_TASK_REMOTE_HOOK_ADMIN", vm.toString(address(admin)));
        RemoteSponsoredTaskHookV2 hook = new DeployRemoteSponsoredTaskHookV2().run();
        assertEq(hook.owner(), address(admin));
        assertEq(hook.diamond(), address(market));

        vm.setEnv("FORGE_SPONSORED_TASK_REMOTE_HOOK_V2_ADDRESS", vm.toString(address(hook)));
        placeAtVersion(address(market), 29);
        UpgradeRemoteSponsoredTaskHookV2 upgrade = new UpgradeRemoteSponsoredTaskHookV2();
        vm.expectRevert("Remote hook V2: diamond is not at rev030");
        upgrade.run();
        placeAtVersion(address(market), 30);
        bytes32 codehash = address(hook).codehash;
        address implementation = upgrade.run();
        assertEq(RemoteSponsoredTaskHookV2(implementation).diamond(), address(market), "diamond");
        vm.prank(address(admin));
        hook.upgradeToAndCall(implementation, "");
        assertEq(_implementation(address(hook)), implementation, "the owner applies it");
        assertEq(address(hook).codehash, codehash, "proxy codehash unchanged");
    }

    function test_DeployRewardHookV2ThenSetDefaults() public {
        MockERC20 dreams = new MockERC20("Dreams", "DREAMS", 18, address(this));
        vm.setEnv("FORGE_PROTOCOL_TOKEN", vm.toString(address(dreams)));
        vm.setEnv("FORGE_PGTR_FORWARDER", vm.toString(address(new RelayerStandIn())));
        vm.setEnv("FORGE_DREAMS_PER_USDC", "347");
        vm.setEnv("FORGE_BONUS_BPS", "750");
        vm.setEnv("FORGE_EPOCH_DURATION", "604800");
        vm.setEnv("FORGE_GLOBAL_EPOCH_CAP_USD", "1000000000");
        vm.setEnv("FORGE_WORKER_CAP_USD", "100000000");
        vm.setEnv("FORGE_REQUESTER_CAP_USD", "100000000");
        vm.setEnv("FORGE_MAX_USD_PER_TASK", "10000000");

        // Rev030: without an admin contract the script refuses, so no deployer key keeps ownership.
        DeployRewardHookV2 deployScript = new DeployRewardHookV2();
        vm.setEnv("FORGE_REWARD_HOOK_V2_ADMIN", vm.toString(deployer));
        vm.expectRevert("Reward hook V2: admin must be a contract");
        deployScript.run();
        vm.setEnv("FORGE_REWARD_HOOK_V2_ADMIN", vm.toString(address(admin)));

        TaskTokenRewardHookV2 hook = deployScript.run();
        assertTrue(hook.supportsInterface(type(ITMPHookV2).interfaceId));
        assertEq(hook.owner(), address(admin), "hook owner");
        assertEq(Ownable(address(hook.vault())).owner(), address(admin), "vault owner");
        assertEq(Ownable(address(hook.epochBudget())).owner(), address(admin), "budget owner");

        vm.setEnv("FORGE_DEFAULT_HOOKS_V2", vm.toString(address(hook)));
        new SetDefaultHooksV2().run();
        ITMPHookV2.Attachment[] memory defaults = ITMPHooksV2(address(market)).getDefaultHooksV2();
        assertEq(defaults.length, 1);
        assertEq(defaults[0].hook, address(hook));

        // Rev030: an in-place upgrade keeps the proxy, its state and its attachment.
        vm.setEnv("FORGE_REWARD_HOOK_V2_ADDRESS", vm.toString(address(hook)));
        placeAtVersion(address(market), 29);
        UpgradeRewardHookV2 upgrade = new UpgradeRewardHookV2();
        vm.expectRevert("Reward hook V2: diamond is not at rev030");
        upgrade.run();
        placeAtVersion(address(market), 30);
        _markHookAsOlderBuild(hook);
        bytes32 codehash = address(hook).codehash;
        address implementation = upgrade.run();
        // The admin owns the hook, so the script deploys the implementation only; the admin applies it.
        vm.prank(address(admin));
        hook.upgradeToAndCall(implementation, "");
        bytes32 implSlot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        assertEq(address(uint160(uint256(vm.load(address(hook), implSlot)))), implementation, "implementation");
        assertEq(address(hook).codehash, codehash, "the proxy codehash every attachment pinned is unchanged");
        assertEq(hook.bonusBps(), 750, "state kept");

        // Rev031: a new epoch budget copies the live one and is left for the hook's owner to switch to.
        EpochBudget previous = hook.epochBudget();
        _markAsOlderBuild(previous);
        EpochBudget budget = new RedeployEpochBudget().run();
        assertTrue(address(budget) != address(previous), "a new budget");
        assertEq(budget.epochDuration(), previous.epochDuration(), "duration");
        assertEq(budget.globalCapUsd(), previous.globalCapUsd(), "global cap");
        assertEq(budget.workerCapUsd(), previous.workerCapUsd(), "worker cap");
        assertEq(budget.requesterCapUsd(), previous.requesterCapUsd(), "requester cap");
        assertEq(budget.maxUsdPerTask(), previous.maxUsdPerTask(), "per-task cap");
        assertEq(budget.owner(), address(admin), "owned by the live budget's owner");
        assertEq(budget.hook(), address(hook), "serves the hook");
        assertEq(previous.hook(), address(hook), "the old budget still releases its reservations");
        assertEq(address(hook.epochBudget()), address(previous), "not switched without the hook owner");
        vm.prank(address(admin));
        hook.setEpochBudget(address(budget));
        assertEq(address(hook.epochBudget()), address(budget), "the owner switches the hook");
    }

    /// @dev As DeployRewardHookV2 leaves it, built by hand: per-test env would race the parallel tests.
    function _deployRewardHook() private returns (TaskTokenRewardHookV2 hook) {
        MockERC20 dreams = new MockERC20("Dreams", "DREAMS", 18, address(this));
        RewardVault vault = new RewardVault(address(dreams), address(this));
        EpochBudget budget = new EpochBudget(604800, 1000e6, 100e6, 100e6, 10e6, address(this));
        bytes memory init = abi.encodeCall(
            TaskTokenRewardHookV2.initialize,
            (
                address(vault),
                address(budget),
                address(market),
                18,
                347e18,
                750,
                address(dreams),
                8000,
                address(0xBEEF),
                address(admin)
            )
        );
        hook = TaskTokenRewardHookV2(address(new ERC1967Proxy(address(new TaskTokenRewardHookV2()), init)));
        vault.setHook(address(hook));
        budget.setHook(address(hook));
        vault.transferOwnership(address(admin));
        budget.transferOwnership(address(admin));
        address[] memory defaults = new address[](1);
        defaults[0] = address(hook);
        vm.prank(deployer);
        ITMPHooksV2(address(market)).setDefaultHooksV2(defaults);
    }

    /// @dev The key holds the hook, as on Base Sepolia.
    function _giveHookToDeployer(TaskTokenRewardHookV2 hook) private {
        vm.prank(address(admin));
        hook.transferOwnership(deployer);
        vm.prank(deployer);
        hook.acceptOwnership();
    }

    /// @dev Stands in for the live budget's older build: same storage, different code ahead of the
    ///      metadata, so stripping the metadata still tells the builds apart.
    function _markAsOlderBuild(EpochBudget budget) private {
        vm.etch(address(budget), _withBeforeMetadata(address(budget).code, hex"00"));
    }

    function _withBeforeMetadata(bytes memory code, bytes memory extra) private pure returns (bytes memory) {
        uint256 metadata = (uint256(uint8(code[code.length - 2])) << 8) | uint8(code[code.length - 1]);
        uint256 body = code.length - metadata - 2;
        bytes memory head = new bytes(body);
        bytes memory tail = new bytes(metadata + 2);
        for (uint256 i; i < body; ++i) {
            head[i] = code[i];
        }
        for (uint256 i; i < metadata + 2; ++i) {
            tail[i] = code[body + i];
        }
        return bytes.concat(head, extra, tail);
    }

    /// @dev Stands in for the live hook's older build: it still answers every getter, the zero-age
    ///      share getter included, but its code ahead of the metadata differs from this build's.
    function _markHookAsOlderBuild(TaskTokenRewardHookV2 hook) private {
        bytes32 implSlot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        _markImplementationAsOlderBuild(address(uint160(uint256(vm.load(address(hook), implSlot)))));
    }

    function _markImplementationAsOlderBuild(address implementation) private {
        vm.etch(implementation, _withBeforeMetadata(implementation.code, hex"00"));
    }

    /// @dev The live proxy already runs an earlier build that has the zero-age share getter, so the
    ///      getter alone cannot tell it from this build: the script still deploys and upgrades.
    function test_UpgradeRewardHookV2UpgradesAnEarlierBuildWithTheZeroAgeGetter() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        _giveHookToDeployer(hook);
        _markHookAsOlderBuild(hook);
        UpgradeRewardHookV2 upgrade = new UpgradeRewardHookV2();
        address before = upgrade.implementationOf(address(hook));
        assertEq(
            TaskTokenRewardHookV2(before).DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS(),
            hook.DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS()
        );
        bytes32 wiring = upgrade.wiringHash(hook);

        uint256 nonce = vm.getNonce(deployer);
        address implementation = upgrade.upgrade(hook, address(0), wiring);
        assertTrue(implementation != before, "a new implementation");
        assertEq(upgrade.implementationOf(address(hook)), implementation, "applied");
        assertEq(vm.getNonce(deployer), nonce + 2, "deployed and upgraded");
        assertEq(upgrade.upgrade(hook, address(0), wiring), implementation, "then verifies");
        assertEq(vm.getNonce(deployer), nonce + 2, "and sends nothing more");
    }

    /// @dev A proxy that already runs this build only verifies, though its implementation was deployed
    ///      by another sender, and the build check needs the reference build's linked library.
    function test_UpgradeRewardHookV2VerifiesAProxyRunningThisBuild() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        UpgradeRewardHookV2 upgrade = new UpgradeRewardHookV2();
        address running = upgrade.implementationOf(address(hook));
        bytes32 wiring = upgrade.wiringHash(hook);
        uint256 nonce = vm.getNonce(deployer);
        assertEq(upgrade.upgrade(hook, address(0), wiring), running, "the running one");
        assertEq(upgrade.upgrade(hook, running, wiring), running, "named as the implementation");
        assertEq(vm.getNonce(deployer), nonce, "nothing sent");

        address model = address(new TaskTokenRewardHookV2());
        assertTrue(upgrade.isThisBuild(running, model), "this build");
        assertFalse(upgrade.isThisBuild(address(hook.epochBudget()), model), "another contract");
        _markImplementationAsOlderBuild(running);
        assertFalse(upgrade.isThisBuild(running, model), "an earlier build");
    }

    /// @dev Rev032: with the key owning the hook, the upgrade applies and reads back the slot and the
    ///      wiring; a rerun deploys nothing, with or without the implementation, and needs the wiring.
    function test_UpgradeRewardHookV2AppliesAndRerunsAsVerify() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        _giveHookToDeployer(hook);
        _markHookAsOlderBuild(hook);
        address vault = address(hook.vault());
        address budget = address(hook.epochBudget());
        bytes32 codehash = address(hook).codehash;
        UpgradeRewardHookV2 upgrade = new UpgradeRewardHookV2();
        bytes32 wiring = upgrade.wiringHash(hook);

        vm.expectRevert("Reward hook V2: wiring differs from FORGE_REWARD_HOOK_V2_WIRING");
        upgrade.upgrade(hook, address(0), keccak256("other"));

        address implementation = upgrade.upgrade(hook, address(0), bytes32(0));
        assertEq(upgrade.implementationOf(address(hook)), implementation, "applied");
        assertEq(address(hook).codehash, codehash, "proxy codehash unchanged");
        assertEq(address(hook.vault()), vault, "vault kept");
        assertEq(address(hook.epochBudget()), budget, "budget kept");
        assertEq(hook.zeroAgeReserveShareBps(), hook.DEFAULT_ZERO_AGE_RESERVE_SHARE_BPS(), "default share");
        ITMPHookV2.Attachment[] memory defaults = ITMPHooksV2(address(market)).getDefaultHooksV2();
        assertEq(defaults[0].hook, address(hook), "still the default hook");

        uint256 nonce = vm.getNonce(deployer);
        vm.expectRevert("Reward hook V2: set FORGE_REWARD_HOOK_V2_WIRING to verify");
        upgrade.upgrade(hook, address(0), bytes32(0));
        assertEq(upgrade.upgrade(hook, implementation, wiring), implementation, "rerun returns the running one");
        assertEq(upgrade.upgrade(hook, address(0), wiring), implementation, "rerun without the implementation");
        assertEq(vm.getNonce(deployer), nonce, "reruns send nothing");
    }

    /// @dev An implementation an earlier run deployed links its library at another address: it is this
    ///      build when that library's code is the model's library code, and not otherwise.
    function test_UpgradeRewardHookV2BuildCheckFollowsTheLinkedLibrary() public {
        UpgradeRewardHookV2 upgrade = new UpgradeRewardHookV2();
        address model = address(new TaskTokenRewardHookV2());
        address candidate = address(new TaskTokenRewardHookV2());
        bytes memory code = candidate.code;
        uint256 at = _linkedLibraryOffset(code, candidate);
        address linked = address(uint160(bytes20(_slice(code, at))));
        address relinked = address(0x11B);
        vm.etch(relinked, linked.code);
        bytes memory moved = code;
        for (uint256 k; k < 20; ++k) {
            moved[at + k] = bytes20(relinked)[k];
        }
        vm.etch(candidate, moved);
        assertTrue(upgrade.isThisBuild(candidate, model), "same library code elsewhere");
        vm.etch(relinked, _withBeforeMetadata(linked.code, hex"00"));
        assertFalse(upgrade.isThisBuild(candidate, model), "other library code");
    }

    function _linkedLibraryOffset(bytes memory code, address self) private view returns (uint256) {
        for (uint256 i = 1; i + 20 <= code.length; ++i) {
            address word = address(uint160(bytes20(_slice(code, i))));
            if (code[i - 1] == 0x73 && word != self && word.code.length != 0) return i;
        }
        revert("no linked library");
    }

    function _slice(bytes memory code, uint256 i) private pure returns (bytes32 word) {
        assembly {
            word := mload(add(add(code, 32), i))
        }
    }

    /// @dev Rev032: under a Safe, a rerun with the pending implementation deploys nothing until the
    ///      owner applies it, then verifies the wiring recorded before the upgrade; an address that is
    ///      not this build is refused, an earlier build with the zero-age share getter included.
    function test_UpgradeRewardHookV2ResumesASafeProposal() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        _markHookAsOlderBuild(hook);
        UpgradeRewardHookV2 upgrade = new UpgradeRewardHookV2();
        address before = upgrade.implementationOf(address(hook));
        bytes32 wiring = upgrade.wiringHash(hook);

        address implementation = upgrade.upgrade(hook, address(0), bytes32(0));
        assertEq(upgrade.implementationOf(address(hook)), before, "left for the owner");

        uint256 nonce = vm.getNonce(deployer);
        assertEq(upgrade.upgrade(hook, implementation, wiring), implementation, "the pending one is reused");
        assertEq(vm.getNonce(deployer), nonce, "no second implementation");

        vm.prank(address(admin));
        hook.upgradeToAndCall(implementation, "");
        assertEq(upgrade.upgrade(hook, implementation, wiring), implementation, "verified once applied");
        assertEq(vm.getNonce(deployer), nonce, "still nothing sent");

        // The Safe's call also moved the vault: the verify compares with the wiring from before.
        RewardVault otherVault = new RewardVault(hook.token(), address(admin));
        vm.prank(address(admin));
        hook.setVault(address(otherVault));
        vm.expectRevert("Reward hook V2: wiring or settings changed across the upgrade");
        upgrade.upgrade(hook, implementation, wiring);

        address budget = address(hook.epochBudget());
        vm.expectRevert("Reward hook V2: implementation is not this build");
        upgrade.upgrade(hook, budget, wiring);
        vm.expectRevert("Reward hook V2: implementation is not this build");
        upgrade.upgrade(hook, before, wiring);
        vm.expectRevert("Reward hook V2: implementation has no code");
        upgrade.upgrade(hook, address(0xDEAD), wiring);

        address older = address(new TaskTokenRewardHookV2());
        _markImplementationAsOlderBuild(older);
        vm.expectRevert("Reward hook V2: implementation is not this build");
        upgrade.upgrade(hook, older, wiring);
    }

    /// @dev Rev032: with the key owning the hook, the switch waits for an epoch boundary, then points
    ///      the hook at a copy of the live budget and leaves the old one serving it; a rerun only
    ///      verifies, against the old budget.
    function test_RedeployEpochBudgetSwitchesAtAnEpochBoundary() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        _giveHookToDeployer(hook);
        EpochBudget previous = hook.epochBudget();
        _markAsOlderBuild(previous);
        vm.prank(address(hook));
        previous.checkAndConsume(keccak256("task"), address(0xA), address(0xB), 5e6);
        RedeployEpochBudget redeploy = new RedeployEpochBudget();
        EpochBudget none = EpochBudget(address(0));

        vm.expectRevert("Epoch budget: the current epoch has usage; switch just after an epoch boundary");
        redeploy.redeploy(hook, none, previous, false);
        assertEq(address(hook.epochBudget()), address(previous), "not switched mid-epoch");

        vm.warp(previous.epochStart() + previous.epochDuration());
        EpochBudget budget = redeploy.redeploy(hook, none, previous, false);
        assertEq(address(hook.epochBudget()), address(budget), "the hook uses the new budget");
        assertEq(previous.hook(), address(hook), "the old budget still releases its reservations");
        assertEq(budget.owner(), address(admin), "owned by the live budget's owner");
        assertEq(budget.epochStart(), block.timestamp, "its first epoch starts at the switch");
        assertEq(budget.globalUsed(), 0, "nothing was carried, and nothing was lost");

        uint256 nonce = vm.getNonce(deployer);
        assertEq(address(redeploy.redeploy(hook, none, previous, false)), address(budget), "rerun verifies");
        assertEq(address(redeploy.redeploy(hook, budget, previous, false)), address(budget), "with NEW too");
        assertEq(vm.getNonce(deployer), nonce, "rerun sends nothing");
        vm.expectRevert("Epoch budget: set FORGE_EPOCH_BUDGET_V2_OLD to verify the switch");
        redeploy.redeploy(hook, none, none, false);

        vm.prank(address(admin));
        budget.setWorkerCapUsd(1);
        vm.expectRevert("Epoch budget: worker cap mismatch");
        redeploy.redeploy(hook, none, previous, false);
    }

    /// @dev Rev032: a budget from another commit, whose code differs only in its metadata, is still this
    ///      build; once the hook moved off OLD, a rerun from a different build verifies, never deploys.
    function test_RedeployEpochBudgetDetectsTheBuildWithoutMetadata() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        _giveHookToDeployer(hook);
        EpochBudget previous = hook.epochBudget();
        RedeployEpochBudget redeploy = new RedeployEpochBudget();
        bytes memory code = address(previous).code;
        bytes memory otherCommit = bytes.concat(code);
        otherCommit[otherCommit.length - 10] = bytes1(uint8(otherCommit[otherCommit.length - 10]) ^ 0xff);
        vm.etch(address(0xB0D6E7), otherCommit);
        assertTrue(redeploy.isCurrentBuild(address(0xB0D6E7)), "metadata does not count");

        _markAsOlderBuild(previous);
        EpochBudget budget = redeploy.redeploy(hook, EpochBudget(address(0)), previous, false);
        _markAsOlderBuild(budget);
        assertFalse(redeploy.isCurrentBuild(address(budget)), "as a different compiler would see it");
        uint256 nonce = vm.getNonce(deployer);
        assertEq(address(redeploy.redeploy(hook, EpochBudget(address(0)), previous, false)), address(budget));
        assertEq(vm.getNonce(deployer), nonce, "no third budget");
    }

    /// @dev Rev032: the carryover override switches mid-epoch, leaving that epoch's usage behind.
    function test_RedeployEpochBudgetCarryoverOverride() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        _giveHookToDeployer(hook);
        EpochBudget previous = hook.epochBudget();
        _markAsOlderBuild(previous);
        vm.prank(address(hook));
        previous.checkAndConsume(keccak256("task"), address(0xA), address(0xB), 5e6);
        EpochBudget budget =
            new RedeployEpochBudget().redeploy(hook, EpochBudget(address(0)), EpochBudget(address(0)), true);
        assertEq(address(hook.epochBudget()), address(budget));
        assertEq(budget.globalUsed(), 0, "the old epoch's usage does not count on the new budget");
        assertEq(previous.globalUsed(), 5e6, "it stays on the old one");
    }

    /// @dev Rev032: under a Safe, a rerun with the pending budget deploys nothing; one whose caps differ
    ///      from the live budget is refused; after the owner switches, a rerun naming another budget is.
    function test_RedeployEpochBudgetResumesASafeProposal() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        EpochBudget previous = hook.epochBudget();
        _markAsOlderBuild(previous);
        RedeployEpochBudget redeploy = new RedeployEpochBudget();

        EpochBudget budget = redeploy.redeploy(hook, EpochBudget(address(0)), previous, false);
        assertEq(address(hook.epochBudget()), address(previous), "left for the owner");
        uint256 nonce = vm.getNonce(deployer);
        assertEq(address(redeploy.redeploy(hook, budget, previous, false)), address(budget), "pending reused");
        assertEq(vm.getNonce(deployer), nonce, "no second budget");

        EpochBudget wrong = new EpochBudget(604800, 1, 1, 1, 1, address(admin));
        vm.prank(address(admin));
        wrong.setHook(address(hook));
        vm.expectRevert("Epoch budget: global cap mismatch");
        redeploy.redeploy(hook, wrong, previous, false);

        vm.prank(address(admin));
        hook.setEpochBudget(address(budget));
        assertEq(address(redeploy.redeploy(hook, budget, previous, false)), address(budget), "verified once switched");
        assertEq(vm.getNonce(deployer), nonce, "still nothing sent");
        vm.expectRevert("Epoch budget: the hook uses neither FORGE_EPOCH_BUDGET_V2_OLD nor FORGE_EPOCH_BUDGET_V2_NEW");
        redeploy.redeploy(hook, wrong, previous, false);
    }

    /// @dev After rev032: usage the old budget took after the pre-broadcast check (a claim mined
    ///      before the switch) fails the verify run on this key's path until the new budget's global
    ///      cap is lowered by it.
    function test_RedeployEpochBudgetVerifyFailsOnCarriedUsageOwnKey() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        _giveHookToDeployer(hook);
        EpochBudget previous = hook.epochBudget();
        _markAsOlderBuild(previous);
        RedeployEpochBudget redeploy = new RedeployEpochBudget();
        EpochBudget none = EpochBudget(address(0));
        EpochBudget budget = redeploy.redeploy(hook, none, previous, false);
        vm.prank(address(hook));
        previous.checkAndConsume(keccak256("task"), address(0xA), address(0xB), 5e6);
        _requireCarriedUsageHandled(redeploy, hook, budget, previous);
    }

    /// @dev The same on the Safe path, after the owner executes the switch.
    function test_RedeployEpochBudgetVerifyFailsOnCarriedUsageSafe() public {
        TaskTokenRewardHookV2 hook = _deployRewardHook();
        EpochBudget previous = hook.epochBudget();
        _markAsOlderBuild(previous);
        RedeployEpochBudget redeploy = new RedeployEpochBudget();
        EpochBudget budget = redeploy.redeploy(hook, EpochBudget(address(0)), previous, false);
        vm.prank(address(hook));
        previous.checkAndConsume(keccak256("task"), address(0xA), address(0xB), 5e6);
        vm.prank(address(admin));
        hook.setEpochBudget(address(budget));
        _requireCarriedUsageHandled(redeploy, hook, budget, previous);
    }

    function _requireCarriedUsageHandled(
        RedeployEpochBudget redeploy,
        TaskTokenRewardHookV2 hook,
        EpochBudget budget,
        EpochBudget previous
    ) private {
        vm.expectRevert("Epoch budget: usage carried across the switch; lower the new global cap by it");
        redeploy.redeploy(hook, budget, previous, false);
        uint256 cap = previous.globalCapUsd();
        vm.prank(address(admin));
        budget.setGlobalCapUsd(cap - 5e6 + 1);
        vm.expectRevert("Epoch budget: usage carried across the switch; lower the new global cap by it");
        redeploy.redeploy(hook, budget, previous, false);
        vm.prank(address(admin));
        budget.setGlobalCapUsd(cap - 5e6);
        assertEq(address(redeploy.redeploy(hook, budget, previous, false)), address(budget), "verified once lowered");
        vm.warp(previous.epochStart() + previous.epochDuration());
        assertEq(previous.globalUsed(), 0, "the old epoch ended");
        vm.prank(address(admin));
        budget.setGlobalCapUsd(cap);
        assertEq(address(redeploy.redeploy(hook, budget, previous, false)), address(budget), "cap restored");
        vm.prank(address(admin));
        budget.setGlobalCapUsd(cap + 1);
        vm.expectRevert("Epoch budget: global cap above the previous budget's");
        redeploy.redeploy(hook, budget, previous, false);
    }
}
