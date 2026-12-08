// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script, console } from "forge-std/Script.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { UUPSUpgradeable } from "openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { ScriptBounds } from "./lib/ScriptBounds.sol";
import { PayoutGateHook } from "../src/hooks/payout-gate/PayoutGateHook.sol";
import { SponsoredTaskHookV2 } from "../src/hooks/sponsored-task/SponsoredTaskHookV2.sol";
import { RemoteSponsoredTaskHookV2 } from "../src/hooks/sponsored-task/RemoteSponsoredTaskHookV2.sol";
import { SponsoredTaskFactoryV2 } from "../src/hooks/sponsored-task/SponsoredTaskFactoryV2.sol";
import { SponsoredTaskCreationFee } from "../src/hooks/sponsored-task/SponsoredTaskCreationFee.sol";
import { ISponsoredTaskRegistry } from "../src/hooks/sponsored-task/interfaces/ISponsoredTaskRegistry.sol";
import { SponsoredTaskRegistry } from "../src/hooks/sponsored-task/SponsoredTaskRegistry.sol";
import { SponsoredTaskFeePolicy } from "../src/hooks/sponsored-task/SponsoredTaskFeePolicy.sol";
import { TaskTokenRewardHookV2 } from "../src/hooks/TaskTokenRewardHookV2.sol";
import { RewardVault } from "../src/hooks/RewardVault.sol";
import { EpochBudget } from "../src/hooks/EpochBudget.sol";
import { ITMPHooksV2 } from "../src/interfaces/ITMPHooksV2.sol";

/// @dev Every script here refuses a diamond that is not yet at rev028: a V2 hook must not be
///      deployed on a chain until the rev028 cut is live there.
library Rev028Precondition {
    function requireRev028(address diamond) internal view {
        (bool ok, bytes memory ret) = diamond.staticcall(abi.encodeWithSignature("diamondVersion()"));
        require(ok && ret.length == 32 && abi.decode(ret, (uint256)) >= 28, "Hooks V2: diamond is not at rev028");
    }
}

interface IAuthorizedRelayerV2 {
    function authorizedRelayer() external view returns (address);
}

/// @notice Deploys the shared payout gate hook (rev028). Opt-in per task; never a default hook.
/// @dev Required env vars: FORGE_DEV_PRIVATE_KEY, FORGE_DIAMOND_ADDRESS.
///      Rev031: refuses a diamond below rev030: the gate reads `taskCallerRoles`, whose project role
///      follows task control from rev030 on.
contract DeployPayoutGateHook is Script {
    function run() external returns (PayoutGateHook gate) {
        uint256 deployerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address diamond = vm.envAddress("FORGE_DIAMOND_ADDRESS");
        Rev030Precondition.requireRev030(diamond, "Payout gate: diamond is not at rev030");
        vm.startBroadcast(deployerKey);
        gate = new PayoutGateHook(diamond);
        vm.stopBroadcast();
        require(gate.diamond() == diamond, "Payout gate: diamond mismatch");
        console.log("=== Payout gate hook deployment ===");
        console.log("PayoutGateHook:", address(gate));
    }
}

/// @notice Deploys SponsoredTaskHookV2 behind an ERC-1967 proxy and a SponsoredTaskFactoryV2 whose
///         vaults are bound to it. The existing registry is reused: when the registry is owned by
///         the admin (a Safe or timelock), the script prints the setFactory call for it to execute.
/// @dev Required env vars:
///   FORGE_DEV_PRIVATE_KEY, FORGE_DIAMOND_ADDRESS, FORGE_USDC_TOKEN_ADDRESS,
///   FORGE_SPONSORED_TASK_REGISTRY      -- the deployed SponsoredTaskRegistry
///   FORGE_SPONSORED_TASK_FEE_POLICY    -- the deployed SponsoredTaskFeePolicy
///   FORGE_SPONSORED_TASK_ADMIN         -- a contract (Safe or timelock) that owns the proxy
///   FORGE_SPONSORED_TASK_CREATION_FEE_RECIPIENT
/// Optional: FORGE_SPONSORED_TASK_CREATION_FEE_USDC (default 1,000,000).
/// Rev030: refuses a diamond below rev030, whose stored verdicts the hook relies on.
/// Rev031: refuses a registry or fee policy with no code, a fee policy the admin does not own, and a
/// registry that is neither owned by the admin nor pending to it (as DeploySponsoredTask leaves it).
contract DeploySponsoredTaskHookV2 is Script {
    function run() external returns (SponsoredTaskHookV2 hook, SponsoredTaskFactoryV2 factory) {
        uint256 deployerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        address diamond = vm.envAddress("FORGE_DIAMOND_ADDRESS");
        Rev030Precondition.requireRev030(diamond, "Sponsored Task V2: diamond is not at rev030");
        IERC20 usdc = IERC20(vm.envAddress("FORGE_USDC_TOKEN_ADDRESS"));
        SponsoredTaskRegistry registry = SponsoredTaskRegistry(vm.envAddress("FORGE_SPONSORED_TASK_REGISTRY"));
        address feePolicy = vm.envAddress("FORGE_SPONSORED_TASK_FEE_POLICY");
        address admin = vm.envAddress("FORGE_SPONSORED_TASK_ADMIN");
        require(admin.code.length != 0, "Sponsored Task V2: admin must be a contract");
        require(admin != deployer, "Sponsored Task V2: admin must not be the deployer");
        require(address(registry).code.length != 0, "Sponsored Task V2: registry must be a contract");
        require(feePolicy.code.length != 0, "Sponsored Task V2: fee policy must be a contract");
        require(
            SponsoredTaskFeePolicy(feePolicy).owner() == admin, "Sponsored Task V2: fee policy owner is not the admin"
        );
        uint256 creationFee = vm.envOr("FORGE_SPONSORED_TASK_CREATION_FEE_USDC", uint256(1_000_000));

        vm.startBroadcast(deployerKey);
        address implementation =
            address(new SponsoredTaskHookV2(diamond, usdc, ISponsoredTaskRegistry(address(registry))));
        hook = SponsoredTaskHookV2(
            address(new ERC1967Proxy(implementation, abi.encodeCall(SponsoredTaskHookV2.initialize, (admin))))
        );
        factory = new SponsoredTaskFactoryV2(
            address(hook),
            feePolicy,
            registry,
            SponsoredTaskCreationFee.CreationFeeConfig({
                token: usdc,
                amount: creationFee,
                recipient: vm.envAddress("FORGE_SPONSORED_TASK_CREATION_FEE_RECIPIENT")
            })
        );
        bool registered = registry.owner() == deployer;
        if (registered) registry.setFactory(address(factory), true);
        vm.stopBroadcast();

        require(hook.owner() == admin, "Sponsored Task V2: hook owner is not the admin");
        require(hook.diamond() == diamond, "Sponsored Task V2: diamond mismatch");
        require(
            registry.owner() == admin || registry.pendingOwner() == admin,
            "Sponsored Task V2: registry is neither owned by nor pending to the admin"
        );
        console.log("=== Sponsored Task V2 deployment ===");
        console.log("SponsoredTaskHookV2 (proxy):", address(hook));
        console.log("Implementation:             ", implementation);
        console.log("SponsoredTaskFactoryV2:     ", address(factory));
        if (!registered) {
            console.log("Registry owner must execute on the registry:", address(registry));
            console.logBytes(abi.encodeCall(SponsoredTaskRegistry.setFactory, (address(factory), true)));
        }
    }
}

/// @notice Deploys RemoteSponsoredTaskHookV2 behind an ERC-1967 proxy. Remote vaults are bound to
///         the settler, not to the hook, so existing remote vaults serve it unchanged.
/// @dev Required env vars: FORGE_DEV_PRIVATE_KEY, FORGE_DIAMOND_ADDRESS,
///      FORGE_SPONSORED_TASK_REMOTE_HOOK_ADMIN (a contract that owns the proxy).
contract DeployRemoteSponsoredTaskHookV2 is Script {
    function run() external returns (RemoteSponsoredTaskHookV2 hook) {
        uint256 deployerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        address diamond = vm.envAddress("FORGE_DIAMOND_ADDRESS");
        Rev030Precondition.requireRev030(diamond, "Remote hook V2: diamond is not at rev030");
        address admin = vm.envAddress("FORGE_SPONSORED_TASK_REMOTE_HOOK_ADMIN");
        require(admin.code.length != 0, "Remote hook V2: admin must be a contract");
        require(admin != deployer, "Remote hook V2: admin must not be the deployer");

        vm.startBroadcast(deployerKey);
        address implementation = address(new RemoteSponsoredTaskHookV2(diamond));
        hook = RemoteSponsoredTaskHookV2(
            address(new ERC1967Proxy(implementation, abi.encodeCall(RemoteSponsoredTaskHookV2.initialize, (admin))))
        );
        vm.stopBroadcast();

        require(hook.owner() == admin, "Remote hook V2: owner is not the admin");
        require(hook.diamond() == diamond, "Remote hook V2: diamond mismatch");
        console.log("=== Remote Sponsored Task V2 hook deployment ===");
        console.log("RemoteSponsoredTaskHookV2 (proxy):", address(hook));
        console.log("Implementation:                   ", implementation);
    }
}

/// @notice Deploys TaskTokenRewardHookV2 (the DREAMS reward hook for V2 tasks) behind its own proxy,
///         with its own RewardVault and EpochBudget, each pointed at it. It does not touch the
///         diamond's default hooks: SetDefaultHooksV2 does that as a separate step.
/// @dev Env vars: FORGE_DEV_PRIVATE_KEY, FORGE_PROTOCOL_TOKEN,
///      FORGE_DIAMOND_ADDRESS, FORGE_PGTR_FORWARDER, FORGE_DREAMS_PER_USDC, FORGE_BONUS_BPS,
///      FORGE_EPOCH_DURATION, FORGE_GLOBAL_EPOCH_CAP_USD, FORGE_WORKER_CAP_USD,
///      FORGE_REQUESTER_CAP_USD, FORGE_MAX_USD_PER_TASK; optional FORGE_WORKER_SPLIT_BPS.
///      Rev030: also FORGE_REWARD_HOOK_V2_ADMIN, a contract (Safe or timelock) that owns the hook, the
///      vault and the epoch budget once they are wired; the script refuses without it, so no
///      deployer key is left holding them.
///      Rev031: refuses a diamond below rev030, as UpgradeRewardHookV2 does: the hook pays its bonus in
///      afterComplete from the awards a rev030 diamond records.
contract DeployRewardHookV2 is Script {
    function run() external returns (TaskTokenRewardHookV2 hook) {
        uint256 deployerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        address diamond = vm.envAddress("FORGE_DIAMOND_ADDRESS");
        Rev030Precondition.requireRev030(diamond, "Reward hook V2: diamond is not at rev030");
        address token = vm.envAddress("FORGE_PROTOCOL_TOKEN");
        address admin = vm.envAddress("FORGE_REWARD_HOOK_V2_ADMIN");
        require(admin.code.length != 0, "Reward hook V2: admin must be a contract");
        require(admin != deployer, "Reward hook V2: admin must not be the deployer");

        vm.startBroadcast(deployerKey);
        RewardVault vault = new RewardVault(token, deployer);
        EpochBudget budget = new EpochBudget(
            vm.envUint("FORGE_EPOCH_DURATION"),
            vm.envUint("FORGE_GLOBAL_EPOCH_CAP_USD"),
            vm.envUint("FORGE_WORKER_CAP_USD"),
            vm.envUint("FORGE_REQUESTER_CAP_USD"),
            vm.envUint("FORGE_MAX_USD_PER_TASK"),
            deployer
        );
        hook = _proxy(address(vault), address(budget), diamond, token, admin);
        vault.setHook(address(hook));
        budget.setHook(address(hook));
        vault.transferOwnership(admin);
        budget.transferOwnership(admin);
        vm.stopBroadcast();

        require(hook.owner() == admin, "Reward hook V2: hook owner is not the admin");
        require(vault.owner() == admin, "Reward hook V2: vault owner is not the admin");
        require(budget.owner() == admin, "Reward hook V2: budget owner is not the admin");

        console.log("=== TaskTokenRewardHookV2 deployment ===");
        console.log("RewardVault:           ", address(vault));
        console.log("EpochBudget:           ", address(budget));
        console.log("TaskTokenRewardHookV2: ", address(hook));
        console.log("Not yet a default hook -- run set-default-hooks-v2 to add it");
    }

    function _proxy(address vault, address budget, address diamond, address token, address owner)
        internal
        returns (TaskTokenRewardHookV2)
    {
        bytes memory init = abi.encodeCall(
            TaskTokenRewardHookV2.initialize,
            (
                vault,
                budget,
                diamond,
                IERC20Metadata(token).decimals(),
                vm.envUint("FORGE_DREAMS_PER_USDC") * 1e18,
                ScriptBounds.bps(vm.envUint("FORGE_BONUS_BPS"), "FORGE_BONUS_BPS"),
                token,
                ScriptBounds.bps(vm.envOr("FORGE_WORKER_SPLIT_BPS", uint256(8000)), "FORGE_WORKER_SPLIT_BPS"),
                IAuthorizedRelayerV2(vm.envAddress("FORGE_PGTR_FORWARDER")).authorizedRelayer(),
                owner
            )
        );
        return TaskTokenRewardHookV2(address(new ERC1967Proxy(address(new TaskTokenRewardHookV2()), init)));
    }
}

/// @notice Tells whether a deployed contract runs the code of a model deployed from this build.
/// @dev Two deployments of one build differ only where the code embeds an address: an immutable set to
///      `address(this)` (UUPS `__self`) and each linked library. Every other byte must be equal, the
///      trailing CBOR metadata aside (it hashes the sources, so a rebuild of the same code from
///      another commit still matches). Where the model holds its own address, the candidate must
///      hold its own. Where the model's PUSH20 operand is another address with code (a linked
///      library), the candidate's operand there must be one fixed address per model library whose
///      code matches that library by the same rule. So the candidate runs exactly the model's code
///      and its libraries' code, whichever compiler built it and wherever its libraries were deployed.
library LinkedBuild {
    uint256 private constant MAX_LINKS = 8;

    function matches(address candidate, address model) internal view returns (bool) {
        return matchesAt(candidate, model, 1);
    }

    function matchesAt(address candidate, address model, uint256 depth) private view returns (bool) {
        bytes memory want = model.code;
        bytes memory got = candidate.code;
        uint256 n = bodyLength(want);
        if (n == 0 || bodyLength(got) != n) return false;
        address[] memory modelLinks = new address[](MAX_LINKS);
        address[] memory candidateLinks = new address[](MAX_LINKS);
        uint256 links;
        for (uint256 i; i + 20 <= n; ++i) {
            address word = wordAt(want, i);
            if (word == model) {
                if (wordAt(got, i) != candidate) return false;
            } else if (i != 0 && want[i - 1] == 0x73 && word.code.length != 0) {
                address linked = wordAt(got, i);
                uint256 k;
                while (k < links && modelLinks[k] != word) ++k;
                if (k == links) {
                    if (depth == 0 || links == MAX_LINKS || !matchesAt(linked, word, depth - 1)) return false;
                    modelLinks[k] = word;
                    candidateLinks[k] = linked;
                    ++links;
                } else if (candidateLinks[k] != linked) {
                    return false;
                }
            } else {
                continue;
            }
            putAt(got, i, word);
            i += 19;
        }
        return hashPrefix(got, n) == hashPrefix(want, n);
    }

    function bodyLength(bytes memory code) internal pure returns (uint256 n) {
        n = code.length;
        if (n >= 2) {
            uint256 metadata = (uint256(uint8(code[n - 2])) << 8) | uint8(code[n - 1]);
            if (metadata + 2 <= n) n -= metadata + 2;
        }
    }

    function wordAt(bytes memory code, uint256 i) private pure returns (address a) {
        assembly {
            a := shr(96, mload(add(add(code, 32), i)))
        }
    }

    function putAt(bytes memory code, uint256 i, address a) private pure {
        for (uint256 k; k < 20; ++k) {
            code[i + k] = bytes1(uint8(uint160(a) >> (8 * (19 - k))));
        }
    }

    function hashPrefix(bytes memory code, uint256 n) private pure returns (bytes32 hash) {
        assembly {
            hash := keccak256(add(code, 32), n)
        }
    }
}

/// @notice Deploys a new TaskTokenRewardHookV2 implementation and upgrades the existing proxy in place
///         via UUPS. The proxy address, its vault and budget wiring, its attachment on every task
///         (the proxy's codehash does not change) and every in-flight RewardState stay as they are.
///         Only for a fix that appends to the hook's storage at most.
/// @dev Rev030 moves the bonus payout to afterComplete and relies on the diamond recording the awards
///      a transforming hook makes a requester acceptance pay, so it refuses a diamond below rev030:
///      cut the diamond first. When the key does not own the hook (a Safe does), it deploys the
///      implementation only and prints the `upgradeToAndCall` call for the owner to execute.
///      Required env vars: FORGE_DEV_PRIVATE_KEY, FORGE_REWARD_HOOK_V2_ADDRESS (the existing proxy).
///      Rev032: before it deploys, it prints the wiring hash: the hash of the hook's owner, vault,
///      budget, diamond, token, relayer, rate, bonus and split. FORGE_REWARD_HOOK_V2_WIRING passes it
///      back on a rerun; when set, the live wiring must match it. When the proxy already runs this
///      build (see LinkedBuild: the implementation's code is the code this script compiles), the
///      script deploys nothing and only verifies, and then the variable is required. A running
///      implementation of any other build is upgraded, an earlier rev031 build included. Optional
///      FORGE_REWARD_HOOK_V2_IMPLEMENTATION reuses an implementation an earlier run deployed, so a
///      rerun while the owner's call is pending deploys nothing. After an upgrade it applies, it reads
///      back the implementation slot and the wiring. The implementation links
///      `LibWithdrawAuthorization`, which forge deploys in its own transaction on every run with
///      --broadcast, a verify included: verify without --broadcast.
contract UpgradeRewardHookV2 is Script {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    struct Wiring {
        address owner;
        address vault;
        address budget;
        address diamond;
        address token;
        address relayer;
        uint256 dreamsPerUsdc;
        uint16 bonusBps;
        uint16 workerSplitBps;
    }

    function run() external returns (address) {
        return upgrade(
            TaskTokenRewardHookV2(vm.envAddress("FORGE_REWARD_HOOK_V2_ADDRESS")),
            vm.envOr("FORGE_REWARD_HOOK_V2_IMPLEMENTATION", address(0)),
            vm.envOr("FORGE_REWARD_HOOK_V2_WIRING", bytes32(0))
        );
    }

    /// @param pending An implementation an earlier run deployed, or zero to deploy one.
    /// @param expectedWiring The wiring hash a run before the upgrade printed, or zero.
    function upgrade(TaskTokenRewardHookV2 hook, address pending, bytes32 expectedWiring)
        public
        returns (address newImplementation)
    {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address diamond = hook.diamond();
        (bool ok, bytes memory ret) = diamond.staticcall(abi.encodeWithSignature("diamondVersion()"));
        require(ok && ret.length == 32 && abi.decode(ret, (uint256)) >= 30, "Reward hook V2: diamond is not at rev030");
        bool senderOwnsHook = hook.owner() == vm.addr(ownerKey);
        bytes32 wiring = wiringHash(hook);
        address running = implementationOf(address(hook));
        address model = address(new TaskTokenRewardHookV2());

        if (pending != address(0)) {
            require(pending.code.length != 0, "Reward hook V2: implementation has no code");
            require(isThisBuild(pending, model), "Reward hook V2: implementation is not this build");
        }
        if (running == pending || (pending == address(0) && isThisBuild(running, model))) {
            require(expectedWiring != bytes32(0), "Reward hook V2: set FORGE_REWARD_HOOK_V2_WIRING to verify");
            _requireUpgraded(hook, running, expectedWiring);
            console.log("=== TaskTokenRewardHookV2 already runs", running, "; verified, nothing to do ===");
            return running;
        }
        require(
            expectedWiring == bytes32(0) || wiring == expectedWiring,
            "Reward hook V2: wiring differs from FORGE_REWARD_HOOK_V2_WIRING"
        );
        console.log("Wiring hash; pass it as FORGE_REWARD_HOOK_V2_WIRING to verify:");
        console.logBytes32(wiring);

        newImplementation = pending;
        vm.startBroadcast(ownerKey);
        if (newImplementation == address(0)) newImplementation = address(new TaskTokenRewardHookV2());
        if (senderOwnsHook) hook.upgradeToAndCall(newImplementation, "");
        vm.stopBroadcast();

        if (senderOwnsHook) {
            _requireUpgraded(hook, newImplementation, wiring);
            console.log("=== TaskTokenRewardHookV2 in-place upgrade complete ===");
            console.log("Proxy (unchanged):", address(hook));
            console.log("New implementation:", newImplementation);
            return newImplementation;
        }
        console.log("=== TaskTokenRewardHookV2 implementation deployed; upgrade NOT applied ===");
        console.log("Rerun with FORGE_REWARD_HOOK_V2_IMPLEMENTATION and FORGE_REWARD_HOOK_V2_WIRING to verify");
        console.log("once the owner executes it.");
        console.log("The hook is owned by", hook.owner(), "(not this key). Propose from that owner:");
        console.log("  to:   ", address(hook));
        console.log("  value: 0");
        console.log("  data:");
        console.logBytes(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (newImplementation, "")));
    }

    function implementationOf(address proxy) public view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
    }

    /// @param model An implementation this script deployed in its simulation, never broadcast.
    function isThisBuild(address implementation, address model) public view returns (bool) {
        return LinkedBuild.matches(implementation, model);
    }

    function wiringHash(TaskTokenRewardHookV2 hook) public view returns (bytes32) {
        return keccak256(abi.encode(_wiring(hook)));
    }

    function _wiring(TaskTokenRewardHookV2 hook) private view returns (Wiring memory w) {
        w.owner = hook.owner();
        w.vault = address(hook.vault());
        w.budget = address(hook.epochBudget());
        w.diamond = hook.diamond();
        w.token = hook.token();
        w.relayer = hook.authorizedRelayer();
        w.dreamsPerUsdc = hook.dreamsPerUsdc();
        w.bonusBps = hook.bonusBps();
        w.workerSplitBps = hook.workerSplitBps();
    }

    function _requireUpgraded(TaskTokenRewardHookV2 hook, address implementation, bytes32 expectedWiring) private view {
        require(implementationOf(address(hook)) == implementation, "Reward hook V2: implementation slot mismatch");
        require(wiringHash(hook) == expectedWiring, "Reward hook V2: wiring or settings changed across the upgrade");
    }
}

/// @notice Deploys a new EpochBudget with the live one's duration, caps, owner and hook, and switches a
///         TaskTokenRewardHookV2 to it. EpochBudget is not upgradeable, so a fix to it (rev031:
///         setEpochDuration rolls a lapsed epoch first) needs a new contract. The old budget keeps its
///         hook: a reservation pinned to it is still released there. When the key does not own the
///         hook (a Safe does), it prints the `setEpochBudget` call for the owner.
/// @dev Usage cannot be carried over: the budget has no setter for usage, the epoch or its start. The
///      new budget starts empty at its deployment, so what the current epoch consumed on the old one
///      would not count against the new caps. A switch this script makes is therefore refused while
///      the old budget's current epoch has global usage, which holds only just after an epoch
///      boundary, unless FORGE_EPOCH_BUDGET_ALLOW_CARRYOVER is true. The per-task totals stay on the
///      old budget either way.
///
///      That refusal reads simulated state before the broadcast, and a claim mined before the
///      switch still consumes the old budget, so the switch is verified only by a separate run
///      against the chain once it is mined, on both ownership paths (this key or a Safe). The
///      verify run reads the old budget's globalUsed(), which is exact once the hook has switched,
///      and fails while it is above zero and the new budget's global cap has not been lowered by
///      that amount; it prints the amount and the cap to set. The two budgets' epochs do not align
///      (each starts at its own deployment), so the lowered cap stays until the new budget's epoch
///      containing the old epoch's end has rolled over. Per-worker and per-requester usage also
///      carries across the switch.
///
///      Safe to rerun from the same commit and build. The switch counts as made when the hook uses
///      FORGE_EPOCH_BUDGET_V2_NEW, a budget other than FORGE_EPOCH_BUDGET_V2_OLD, or a budget whose
///      code, metadata stripped, is this build's. Then the script only verifies: it needs
///      FORGE_EPOCH_BUDGET_V2_OLD (the budget the hook used before) and checks the live budget's hook,
///      owner, duration and caps against it. Optional FORGE_EPOCH_BUDGET_V2_NEW reuses a budget an
///      earlier run deployed (one waiting for the owner's `setEpochBudget`) instead of deploying
///      another; it must match the live budget.
///      Required env vars: FORGE_DEV_PRIVATE_KEY, FORGE_REWARD_HOOK_V2_ADDRESS (the hook proxy).
contract RedeployEpochBudget is Script {
    function run() external returns (EpochBudget) {
        return redeploy(
            TaskTokenRewardHookV2(vm.envAddress("FORGE_REWARD_HOOK_V2_ADDRESS")),
            EpochBudget(vm.envOr("FORGE_EPOCH_BUDGET_V2_NEW", address(0))),
            EpochBudget(vm.envOr("FORGE_EPOCH_BUDGET_V2_OLD", address(0))),
            vm.envOr("FORGE_EPOCH_BUDGET_ALLOW_CARRYOVER", false)
        );
    }

    /// @param pending A budget an earlier run deployed, or zero to deploy one.
    /// @param old The budget the hook used before the switch, or zero; required to verify a switch.
    function redeploy(TaskTokenRewardHookV2 hook, EpochBudget pending, EpochBudget old, bool allowCarryover)
        public
        returns (EpochBudget budget)
    {
        uint256 deployerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address deployer = vm.addr(deployerKey);
        EpochBudget previous = hook.epochBudget();
        require(address(previous).code.length != 0, "Epoch budget: hook has no live budget");
        require(previous.hook() == address(hook), "Epoch budget: live budget does not serve this hook");
        bool switched = (address(pending) != address(0) && address(previous) == address(pending))
            || (address(old) != address(0) && address(previous) != address(old)) || isCurrentBuild(address(previous));
        if (switched) {
            require(
                address(pending) == address(0) || address(pending) == address(previous),
                "Epoch budget: the hook uses neither FORGE_EPOCH_BUDGET_V2_OLD nor FORGE_EPOCH_BUDGET_V2_NEW"
            );
            require(address(old) != address(0), "Epoch budget: set FORGE_EPOCH_BUDGET_V2_OLD to verify the switch");
            require(address(old) != address(previous), "Epoch budget: FORGE_EPOCH_BUDGET_V2_OLD is the live budget");
            requireSwitched(previous, old, address(hook));
            console.log("=== The hook already uses the new EpochBudget; verified, nothing to do ===");
            console.log("EpochBudget:", address(previous));
            return previous;
        }
        address owner = previous.owner();
        bool senderOwnsHook = hook.owner() == deployer;
        uint256 carried = previous.globalUsed();
        if (senderOwnsHook) {
            require(
                carried == 0 || allowCarryover,
                "Epoch budget: the current epoch has usage; switch just after an epoch boundary"
            );
        }

        budget = pending;
        if (address(budget) != address(0)) {
            require(isCurrentBuild(address(budget)), "Epoch budget: FORGE_EPOCH_BUDGET_V2_NEW is not this build");
        }

        vm.startBroadcast(deployerKey);
        if (address(budget) == address(0)) {
            budget = new EpochBudget(
                previous.epochDuration(),
                previous.globalCapUsd(),
                previous.workerCapUsd(),
                previous.requesterCapUsd(),
                previous.maxUsdPerTask(),
                deployer
            );
            budget.setHook(address(hook));
            if (owner != deployer) budget.transferOwnership(owner);
        }
        if (senderOwnsHook) hook.setEpochBudget(address(budget));
        vm.stopBroadcast();

        requireCopies(budget, previous, address(hook));
        console.log("=== EpochBudget redeployed ===");
        console.log("Previous EpochBudget:", address(previous));
        console.log("EpochBudget:         ", address(budget));
        console.log("Owner:               ", owner);
        console.log("Current epoch usage left behind on the previous budget:", carried);
        console.log("The switch is NOT verified until a rerun against the chain passes, once it is mined:");
        console.log("  FORGE_EPOCH_BUDGET_V2_OLD:", address(previous));
        console.log("  FORGE_EPOCH_BUDGET_V2_NEW:", address(budget));
        if (senderOwnsHook) {
            require(address(hook.epochBudget()) == address(budget), "Epoch budget: the hook was not switched");
            return budget;
        }
        console.log("Execute just after an epoch boundary, when the previous budget's globalUsed() reads 0.");
        console.log("The hook is owned by", hook.owner(), "(not this key). Propose from that owner:");
        console.log("  to:   ", address(hook));
        console.log("  value: 0");
        console.log("  data:");
        console.logBytes(abi.encodeCall(TaskTokenRewardHookV2.setEpochBudget, (address(budget))));
    }

    /// @dev EpochBudget has no immutables, so every deployment of one build has the same code. The
    ///      CBOR metadata (its length is the last two bytes) is stripped, so a rebuild of the same
    ///      source by the same compiler from another commit still matches.
    function isCurrentBuild(address budget) public view returns (bool) {
        return withoutMetadataHash(budget.code) == withoutMetadataHash(type(EpochBudget).runtimeCode);
    }

    function withoutMetadataHash(bytes memory code) public pure returns (bytes32 hash) {
        uint256 n = code.length;
        if (n >= 2) {
            uint256 metadata = (uint256(uint8(code[n - 2])) << 8) | uint8(code[n - 1]);
            if (metadata + 2 <= n) n -= metadata + 2;
        }
        assembly {
            hash := keccak256(add(code, 32), n)
        }
    }

    /// @dev The verify run: `live` copies `old` except that its global cap may be lower, and must be
    ///      lower by what the old budget's current epoch used, since that usage is not counted on the
    ///      new budget. Read after the switch, the old budget's usage is final for its epoch.
    function requireSwitched(EpochBudget live, EpochBudget old, address hook) public view {
        require(live.hook() == hook, "Epoch budget: hook mismatch");
        require(old.hook() == hook, "Epoch budget: the previous budget no longer serves the hook");
        require(live.owner() == old.owner(), "Epoch budget: owner is not the live budget's owner");
        require(live.epochDuration() == old.epochDuration(), "Epoch budget: duration mismatch");
        require(live.workerCapUsd() == old.workerCapUsd(), "Epoch budget: worker cap mismatch");
        require(live.requesterCapUsd() == old.requesterCapUsd(), "Epoch budget: requester cap mismatch");
        require(live.maxUsdPerTask() == old.maxUsdPerTask(), "Epoch budget: per-task cap mismatch");
        uint256 carried = old.globalUsed();
        uint256 cap = old.globalCapUsd();
        uint256 allowed = carried >= cap ? 0 : cap - carried;
        require(live.globalCapUsd() <= cap, "Epoch budget: global cap above the previous budget's");
        if (carried != 0) {
            console.log("Usage carried across the switch (the previous budget's globalUsed()):", carried);
            console.log(
                "Until the previous budget's globalUsed() reads 0, the new budget's global cap must be at most:"
            );
            console.log(allowed);
            console.log("The epochs do not align: keep that cap until the new budget's epoch containing the previous");
            console.log(
                "epoch's end has rolled over. Per-worker and per-requester usage also carries across the switch."
            );
        }
        require(
            live.globalCapUsd() <= allowed,
            "Epoch budget: usage carried across the switch; lower the new global cap by it"
        );
        if (live.globalCapUsd() < cap && carried == 0) {
            console.log("The previous budget's epoch has ended. Once the new budget's epoch containing its end has");
            console.log("rolled over, the new budget's global cap can return to:", cap);
        }
    }

    function requireCopies(EpochBudget budget, EpochBudget previous, address hook) public view {
        require(budget.hook() == hook, "Epoch budget: hook mismatch");
        require(previous.hook() == hook, "Epoch budget: the previous budget no longer serves the hook");
        require(budget.owner() == previous.owner(), "Epoch budget: owner is not the live budget's owner");
        require(budget.epochDuration() == previous.epochDuration(), "Epoch budget: duration mismatch");
        require(budget.globalCapUsd() == previous.globalCapUsd(), "Epoch budget: global cap mismatch");
        require(budget.workerCapUsd() == previous.workerCapUsd(), "Epoch budget: worker cap mismatch");
        require(budget.requesterCapUsd() == previous.requesterCapUsd(), "Epoch budget: requester cap mismatch");
        require(budget.maxUsdPerTask() == previous.maxUsdPerTask(), "Epoch budget: per-task cap mismatch");
    }
}

/// @dev The sponsored hook upgrades below rely on the diamond recording the awards a transforming hook
///      makes a requester acceptance pay (rev030), so each refuses a diamond below rev030.
library Rev030Precondition {
    function requireRev030(address diamond, string memory message) internal view {
        require(diamond.code.length != 0, "Hooks V2: diamond must be a contract");
        (bool ok, bytes memory ret) = diamond.staticcall(abi.encodeWithSignature("diamondVersion()"));
        require(ok && ret.length == 32 && abi.decode(ret, (uint256)) >= 30, message);
    }

    /// @dev Prints the applied upgrade, or the `upgradeToAndCall` call for the hook owner to propose.
    function reportOrPropose(string memory name, address proxy, address owner, address implementation, bool applied)
        internal
        pure
    {
        if (applied) {
            console.log(string.concat("=== ", name, " in-place upgrade complete ==="));
            console.log("Proxy (unchanged):", proxy);
            console.log("New implementation:", implementation);
            return;
        }
        console.log(string.concat("=== ", name, " implementation deployed; upgrade NOT applied ==="));
        console.log("The hook is owned by", owner, "(not this key). Propose from that owner:");
        console.log("  to:   ", proxy);
        console.log("  value: 0");
        console.log("  data:");
        console.logBytes(abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (implementation, "")));
    }
}

/// @notice Deploys a new SponsoredTaskHookV2 implementation and upgrades the existing proxy in place
///         via UUPS. The proxy address, its attachment on every task (the proxy's codehash does not
///         change), the vaults bound to it and every in-flight TaskAllocation stay as they are.
/// @dev Rev030: the sponsorship follows the awards the diamond settled, recommitted in
///      afterComplete, reconcile and finalizeSettlement from the stored verdict. The implementation's
///      `diamond`, `usdc` and `registry` are immutables, re-read from the live proxy so an in-place
///      upgrade cannot swap a dependency. When the key does not own the hook (a Safe does), it
///      deploys the implementation only and prints the `upgradeToAndCall` call for the owner.
///      Required env vars: FORGE_DEV_PRIVATE_KEY, FORGE_SPONSORED_TASK_HOOK_V2_ADDRESS (the proxy).
contract UpgradeSponsoredTaskHookV2 is Script {
    function run() external returns (address newImplementation) {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        SponsoredTaskHookV2 hook = SponsoredTaskHookV2(vm.envAddress("FORGE_SPONSORED_TASK_HOOK_V2_ADDRESS"));
        address diamond = hook.diamond();
        Rev030Precondition.requireRev030(diamond, "Sponsored Task V2: diamond is not at rev030");
        IERC20 usdc = hook.usdc();
        ISponsoredTaskRegistry registry = hook.registry();
        bool senderOwnsHook = hook.owner() == vm.addr(ownerKey);

        vm.startBroadcast(ownerKey);
        newImplementation = address(new SponsoredTaskHookV2(diamond, usdc, registry));
        if (senderOwnsHook) hook.upgradeToAndCall(newImplementation, "");
        vm.stopBroadcast();

        Rev030Precondition.reportOrPropose(
            "SponsoredTaskHookV2", address(hook), hook.owner(), newImplementation, senderOwnsHook
        );
    }
}

/// @notice Deploys a new RemoteSponsoredTaskHookV2 implementation and upgrades the existing proxy in
///         place via UUPS, as UpgradeSponsoredTaskHookV2 does for the Base-local hook. The settler
///         and the remote vaults are unaffected: only the roots this hook emits change, for a task
///         whose transforming hook replaced the awards.
/// @dev Required env vars: FORGE_DEV_PRIVATE_KEY, FORGE_SPONSORED_TASK_REMOTE_HOOK_V2_ADDRESS (the
///      proxy).
contract UpgradeRemoteSponsoredTaskHookV2 is Script {
    function run() external returns (address newImplementation) {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        RemoteSponsoredTaskHookV2 hook =
            RemoteSponsoredTaskHookV2(vm.envAddress("FORGE_SPONSORED_TASK_REMOTE_HOOK_V2_ADDRESS"));
        address diamond = hook.diamond();
        Rev030Precondition.requireRev030(diamond, "Remote hook V2: diamond is not at rev030");
        bool senderOwnsHook = hook.owner() == vm.addr(ownerKey);

        vm.startBroadcast(ownerKey);
        newImplementation = address(new RemoteSponsoredTaskHookV2(diamond));
        if (senderOwnsHook) hook.upgradeToAndCall(newImplementation, "");
        vm.stopBroadcast();

        Rev030Precondition.reportOrPropose(
            "RemoteSponsoredTaskHookV2", address(hook), hook.owner(), newImplementation, senderOwnsHook
        );
    }
}

/// @notice Rev031: deploys a SponsoredTaskFactoryV2 with the same controller, fee policy, registry and
///         creation fee as a live one, so new vaults are cloned from the current SponsoredTasksVaultV2
///         implementation (`sweepExited`, the exit's received amount). Vaults are clones of a fixed
///         implementation: existing vaults keep their code and keep working through the old factory's
///         registry entry, which stays authorized. Works for a hook-mode factory (controller: the
///         SponsoredTaskHookV2 proxy) and a settler-mode one (controller: the SponsoredTaskSettler).
///         When the key does not own the registry, it prints the setFactory call for the owner.
///         It refuses a settler-mode factory whose settler signs an older `Reserve` (one without a
///         deadline): that pair is replaced by `RedeploySponsoredTaskSettler` in
///         DeploySponsoredTaskSettler.s.sol, which deploys the new settler with its factory.
/// @dev Required env vars: FORGE_DEV_PRIVATE_KEY, FORGE_SPONSORED_TASK_PREVIOUS_FACTORY (the live
///      factory to copy).
contract RedeploySponsoredTaskFactoryV2 is Script {
    /// @dev `SponsoredTaskSettler.RESERVE_TYPEHASH` from rev031 on (the deadline-bearing `Reserve`).
    bytes32 private constant BOUNDED_RESERVE_TYPEHASH = keccak256(
        "Reserve(address vault,bytes32 vaultId,bytes32 allocationId,uint256 taskChainId,bytes32 taskId,uint64 commitmentNonce,address manager,uint256 grossAmount,uint64 epoch,uint16 feeBps,address feeRecipient,bytes32 termsHash,uint64 deadline)"
    );

    function run() external returns (SponsoredTaskFactoryV2 factory) {
        return redeploy(SponsoredTaskFactoryV2(vm.envAddress("FORGE_SPONSORED_TASK_PREVIOUS_FACTORY")));
    }

    function redeploy(SponsoredTaskFactoryV2 previous) public returns (SponsoredTaskFactoryV2 factory) {
        uint256 deployerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        require(address(previous).code.length != 0, "Sponsored Task factory: previous factory must be a contract");
        (bool isSettler, bytes memory typehash) =
            previous.controller().staticcall(abi.encodeWithSignature("RESERVE_TYPEHASH()"));
        require(
            !isSettler || typehash.length != 32 || bytes32(typehash) == BOUNDED_RESERVE_TYPEHASH,
            "Sponsored Task factory: settler signs an older Reserve; use RedeploySponsoredTaskSettler"
        );
        ISponsoredTaskRegistry registry = previous.registry();
        bool registered = SponsoredTaskRegistry(address(registry)).owner() == vm.addr(deployerKey);

        vm.startBroadcast(deployerKey);
        factory = new SponsoredTaskFactoryV2(
            previous.controller(),
            previous.feePolicy(),
            registry,
            SponsoredTaskCreationFee.CreationFeeConfig({
                token: previous.feeToken(), amount: previous.creationFee(), recipient: previous.creationFeeRecipient()
            })
        );
        if (registered) SponsoredTaskRegistry(address(registry)).setFactory(address(factory), true);
        vm.stopBroadcast();

        console.log("=== Sponsored Task factory redeployed (rev031) ===");
        console.log("Previous factory:      ", address(previous));
        console.log("SponsoredTaskFactoryV2:", address(factory));
        console.log("Vault implementation:  ", factory.implementation());
        if (!registered) {
            console.log("Registry owner must execute on the registry:", address(registry));
            console.logBytes(abi.encodeCall(SponsoredTaskRegistry.setFactory, (address(factory), true)));
        }
    }
}

/// @notice Replaces the diamond's protocol default V2 hooks (at most two), attached first to every new
///         task. FORGE_DEFAULT_HOOKS_V2 is a comma-separated address list; empty clears the defaults.
/// @dev Required env vars: FORGE_DEV_PRIVATE_KEY (the diamond owner), FORGE_DIAMOND_ADDRESS,
///      FORGE_DEFAULT_HOOKS_V2.
contract SetDefaultHooksV2 is Script {
    function run() external {
        uint256 ownerKey = vm.envUint("FORGE_DEV_PRIVATE_KEY");
        address diamond = vm.envAddress("FORGE_DIAMOND_ADDRESS");
        Rev028Precondition.requireRev028(diamond);
        address[] memory hooks = vm.envOr("FORGE_DEFAULT_HOOKS_V2", ",", new address[](0));
        vm.startBroadcast(ownerKey);
        ITMPHooksV2(diamond).setDefaultHooksV2(hooks);
        vm.stopBroadcast();
        console.log("=== Default V2 hooks set ===");
        for (uint256 i; i < hooks.length; ++i) {
            console.log("default hook:", hooks[i]);
        }
    }
}
