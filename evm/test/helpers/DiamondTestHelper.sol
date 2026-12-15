// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import { Diamond } from "../../src/Diamond.sol";
import { IDiamondCut } from "../../src/interfaces/IDiamondCut.sol";
import { IDiamondLoupe } from "../../src/interfaces/IDiamondLoupe.sol";
import { DiamondCutFacet } from "../../src/facets/DiamondCutFacet.sol";
import { DiamondLoupeFacet } from "../../src/facets/DiamondLoupeFacet.sol";
import { AdminFacet } from "../../src/facets/AdminFacet.sol";
import { CoreFacet } from "../../src/facets/CoreFacet.sol";
import { AuctionFacet } from "../../src/facets/AuctionFacet.sol";
import { AcceptanceFacet } from "../../src/facets/AcceptanceFacet.sol";
import { EvaluatorFacet } from "../../src/facets/EvaluatorFacet.sol";
import { RatingFacet } from "../../src/facets/RatingFacet.sol";
import { RegistryFacet } from "../../src/facets/RegistryFacet.sol";
import { SettlementFacet } from "../../src/facets/SettlementFacet.sol";
import { FeedbackFacet } from "../../src/facets/FeedbackFacet.sol";
import { WorkerFacet } from "../../src/facets/WorkerFacet.sol";
import { ProjectFacet } from "../../src/facets/ProjectFacet.sol";
import { HookDispatchFacet } from "../../src/facets/HookDispatchFacet.sol";
import { HooksV2Facet } from "../../src/facets/HooksV2Facet.sol";
import { CampaignFacet } from "../../src/facets/CampaignFacet.sol";
import { BackupEvaluatorFacet } from "../../src/facets/BackupEvaluatorFacet.sol";
import { FundingPool } from "../../src/FundingPool.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { ITMPProject } from "../../src/interfaces/ITMPProject.sol";
import { ITMPDiamond } from "../../src/interfaces/ITMPDiamond.sol";
import { ITMPTerms } from "../../src/interfaces/ITMPTerms.sol";
import { FacetSelectors } from "../../script/lib/FacetSelectors.sol";

/// @dev Shared Diamond deploy helper for test setUp functions.
///      Call deployDiamond(owner, usdc, feeRecipient, feeBps) and get back
///      an ITMPDiamond-typed proxy that routes all calls to the correct facet.
abstract contract DiamondTestHelper is Test {
    function deployDiamond(address _owner, address _usdc, address _feeRecipient, uint16 _feeBps)
        internal
        returns (ITMPDiamond)
    {
        IDiamondCut.FacetCut[] memory cuts = _facetCuts();
        address adminFacet = cuts[2].facetAddress;

        bytes memory initData = abi.encodeCall(AdminFacet.initialize, (_usdc, _feeRecipient, _feeBps));
        Diamond diamond = new Diamond(_owner, cuts, adminFacet, initData);
        return ITMPDiamond(address(diamond));
    }

    /// @dev Deploys the real funding pool behind a proxy and sets it on `diamond` as `_owner`. Not part of
    ///      deployDiamond: the rev027 upgrade script calls initFundingPool after its cut, and a
    ///      second call would revert. Tests that open projects call this after deploying.
    function initMockPool(address diamond, address _owner) internal returns (FundingPool pool) {
        address token = ITMPDiamond(diamond).usdcToken();
        pool = FundingPool(
            address(
                new ERC1967Proxy(address(new FundingPool()), abi.encodeCall(FundingPool.initialize, (diamond, token)))
            )
        );
        vm.prank(_owner);
        ITMPProject(diamond).initFundingPool(address(pool));
    }

    /// @dev Deploys every facet and returns the full Add cut. Separate from deployDiamond so the
    ///      ten facet cuts do not share one stack frame with the deploy.
    function _facetCuts() internal returns (IDiamondCut.FacetCut[] memory cuts) {
        cuts = new IDiamondCut.FacetCut[](17);
        cuts[0] = IDiamondCut.FacetCut(
            address(new DiamondCutFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.cutFacetSelectors()
        );
        cuts[1] = IDiamondCut.FacetCut(
            address(new DiamondLoupeFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.loupeFacetSelectors()
        );
        cuts[2] = IDiamondCut.FacetCut(
            address(new AdminFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.adminFacetSelectors()
        );
        cuts[3] = IDiamondCut.FacetCut(
            address(new CoreFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.coreFacetSelectors()
        );
        cuts[4] = IDiamondCut.FacetCut(
            address(new AuctionFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.auctionFacetSelectors()
        );
        cuts[5] = IDiamondCut.FacetCut(
            address(new AcceptanceFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.acceptFacetSelectorsRev028()
        );
        cuts[6] = IDiamondCut.FacetCut(
            address(new EvaluatorFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.evalFacetSelectors()
        );
        cuts[7] = IDiamondCut.FacetCut(
            address(new RatingFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.ratingFacetSelectors()
        );
        cuts[8] = IDiamondCut.FacetCut(
            address(new RegistryFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.registryFacetSelectors()
        );
        cuts[9] = IDiamondCut.FacetCut(
            address(new SettlementFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.settlementFacetSelectors()
        );
        cuts[10] = IDiamondCut.FacetCut(
            address(new FeedbackFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.feedbackFacetSelectors()
        );
        cuts[11] = IDiamondCut.FacetCut(
            address(new WorkerFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.workerFacetSelectors()
        );
        cuts[12] = IDiamondCut.FacetCut(
            address(new ProjectFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.projectFacetSelectors()
        );
        cuts[13] = IDiamondCut.FacetCut(
            address(new HookDispatchFacet()),
            IDiamondCut.FacetCutAction.Add,
            FacetSelectors.hookDispatchFacetSelectors()
        );
        cuts[14] = IDiamondCut.FacetCut(
            address(new HooksV2Facet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.hooksV2FacetSelectors()
        );
        cuts[15] = IDiamondCut.FacetCut(
            address(new CampaignFacet()), IDiamondCut.FacetCutAction.Add, FacetSelectors.campaignFacetSelectors()
        );
        cuts[16] = IDiamondCut.FacetCut(
            address(new BackupEvaluatorFacet()),
            IDiamondCut.FacetCutAction.Add,
            FacetSelectors.backupEvaluatorFacetSelectors()
        );
    }

    /// @dev A fresh deploy placed at an earlier revision, for the RevNNNUpgrade step tests.
    ///      Routing and bytecode are the current build's; only the counter is moved. See
    ///      placeAtVersion for why this cannot go through setDiamondVersion.
    function deployDiamondAtVersion(
        address _owner,
        address _usdc,
        address _feeRecipient,
        uint16 _feeBps,
        uint256 _version
    ) internal returns (address diamond) {
        diamond = address(deployDiamond(_owner, _usdc, _feeRecipient, _feeBps));
        if (_version < 26) _routeRemovedRev026(diamond, _owner);
        if (_version < 30) _routeRemovedRev030(diamond, _owner, _version >= 28);
        placeAtVersion(diamond, _version);
    }

    /// @dev Route the selectors rev026 Removes, so an earlier step's Replace and rev026's Remove
    ///      find them. The current facets no longer implement them: a call reverts, as on a
    ///      diamond with no route.
    function _routeRemovedRev026(address diamond, address _owner) internal {
        IDiamondCut.FacetCut[] memory cuts = new IDiamondCut.FacetCut[](2);
        bytes4[] memory core = new bytes4[](1);
        core[0] = FacetSelectors.REV018_CREATE_TASK;
        bytes4[] memory settlement = new bytes4[](1);
        settlement[0] = FacetSelectors.NORMALIZE_TERMS;
        cuts[0] = IDiamondCut.FacetCut(
            IDiamondLoupe(diamond).facetAddress(ITMPTerms.createTask.selector), IDiamondCut.FacetCutAction.Add, core
        );
        cuts[1] = IDiamondCut.FacetCut(
            IDiamondLoupe(diamond).facetAddress(FacetSelectors.settlementFacetSelectorsFromCore()[0]),
            IDiamondCut.FacetCutAction.Add,
            settlement
        );
        vm.prank(_owner);
        IDiamondCut(diamond).diamondCut(cuts, address(0), "");
    }

    /// @dev Route the selectors rev030 Removes, so an earlier step's Replace and rev030's Remove find them
    ///      on a fresh deploy placed at an earlier revision. The current facets no longer implement
    ///      them: a call reverts, as on a diamond with no route. The V1 checkComplete dispatch only
    ///      exists from rev028, so a diamond rewound below it leaves rev028 to Add it.
    function _routeRemovedRev030(address diamond, address _owner, bool withDispatch) internal {
        IDiamondCut.FacetCut[] memory cuts = new IDiamondCut.FacetCut[](withDispatch ? 2 : 1);
        cuts[0] = IDiamondCut.FacetCut(
            IDiamondLoupe(diamond).facetAddress(AdminFacet.diamondVersion.selector),
            IDiamondCut.FacetCutAction.Add,
            FacetSelectors.adminSelectorsRemovedRev030()
        );
        if (withDispatch) {
            bytes4[] memory dispatch = new bytes4[](1);
            dispatch[0] = FacetSelectors.HOOK_CHECK_COMPLETE_V1;
            cuts[1] = IDiamondCut.FacetCut(
                IDiamondLoupe(diamond).facetAddress(HookDispatchFacet.hookAttach.selector),
                IDiamondCut.FacetCutAction.Add,
                dispatch
            );
        }
        vm.prank(_owner);
        IDiamondCut(diamond).diamondCut(cuts, address(0), "");
    }

    /// @dev Storage slots of AppStorage.taskHooks (V1 hook lists, retired in rev030) and
    ///      AppStorage.taskHookVersion, from the struct's layout (`forge inspect AppStorageLayout
    ///      storageLayout`). A wrong slot shows as the read-back assertions in makeLegacyV1Task failing.
    uint256 internal constant TASK_HOOKS_SLOT = uint256(keccak256("taskmarket.appstorage.v1")) + 28;
    uint256 internal constant TASK_HOOK_VERSION_SLOT = uint256(keccak256("taskmarket.appstorage.v1")) + 56;

    /// @dev Turns an existing task into what a task created before the rev028 cut looks like on a
    ///      rev030 diamond: dispatch version 0 and a V1 hook list left in storage. Rev030 dispatches
    ///      nothing for it, so the list is dormant data; writing it directly is the only way to
    ///      get it there, as no code path can create a V1 task any more.
    function makeLegacyV1Task(address diamond, bytes32 taskId, address[] memory hooks) internal {
        vm.store(diamond, keccak256(abi.encode(taskId, TASK_HOOK_VERSION_SLOT)), bytes32(0));
        bytes32 list = keccak256(abi.encode(taskId, TASK_HOOKS_SLOT));
        vm.store(diamond, list, bytes32(hooks.length));
        bytes32 first = keccak256(abi.encode(list));
        for (uint256 i; i < hooks.length; ++i) {
            vm.store(diamond, bytes32(uint256(first) + i), bytes32(uint256(uint160(hooks[i]))));
        }
        assertEq(uint256(vm.load(diamond, list)), hooks.length, "makeLegacyV1Task: TASK_HOOKS_SLOT is stale");
        assertEq(
            uint256(vm.load(diamond, keccak256(abi.encode(taskId, TASK_HOOK_VERSION_SLOT)))),
            0,
            "makeLegacyV1Task: TASK_HOOK_VERSION_SLOT is stale"
        );
    }

    /// @dev Storage slot of AppStorage.diamondVersion: the struct's base slot plus the field's
    ///      index in the packed layout. Every field before it occupies a full slot of its own
    ///      except defaultFeeBps/feeRecipient, which pack together (2 + 20 bytes), putting
    ///      diamondVersion at offset 29 rather than 30. AppStorage is append-only per the
    ///      repository's storage-layout rule, so appending a field cannot move this -- but
    ///      inserting one would, which is what placeAtVersion's read-back assertion catches.
    uint256 internal constant DIAMOND_VERSION_SLOT = uint256(keccak256("taskmarket.appstorage.v1")) + 29;

    /// @dev Places a diamond's diamondVersion at an arbitrary revision, including a lower one.
    ///
    ///      A fresh deploy seeds LibRevision.CURRENT_REVISION, so every RevNNNUpgrade step test
    ///      has to rewind before it can exercise a step whose precondition is an earlier
    ///      revision. `setDiamondVersion` deliberately refuses to decrease
    ///      (DiamondVersionNotIncreasing) and that guard is not relaxed for tests, so the counter
    ///      is written directly instead.
    ///
    ///      Only the counter moves. The diamond's selector routing and facet bytecode are
    ///      untouched and remain those of the current build -- these fixtures reconstruct
    ///      historical *routing* where a step's cut depends on it, never historical bytecode,
    ///      which this repo no longer contains.
    /// @dev Routes ProjectFacet's grantOperator as rev027 to rev030 did (`toRev030`): the terms-only
    ///      selector in place of the one that takes limits, which rev031 Adds; or back again.
    function routeGrantOperator(address diamond, address _owner, bool toRev030) internal {
        bytes4[] memory current = FacetSelectors.projectSelectorsAddedRev031();
        bytes4[] memory old = FacetSelectors.selectorsRemovedRev031();
        bytes4[] memory from = toRev030 ? current : old;
        address project = IDiamondLoupe(diamond).facetAddress(from[0]);
        IDiamondCut.FacetCut[] memory cuts = new IDiamondCut.FacetCut[](2);
        cuts[0] = IDiamondCut.FacetCut(address(0), IDiamondCut.FacetCutAction.Remove, from);
        cuts[1] = IDiamondCut.FacetCut(project, IDiamondCut.FacetCutAction.Add, toRev030 ? old : current);
        vm.prank(_owner);
        IDiamondCut(diamond).diamondCut(cuts, address(0), "");
    }

    function placeAtVersion(address diamond, uint256 version) internal {
        vm.store(diamond, bytes32(DIAMOND_VERSION_SLOT), bytes32(version));
        assertEq(
            AdminFacet(diamond).diamondVersion(),
            version,
            "placeAtVersion: DIAMOND_VERSION_SLOT no longer points at AppStorage.diamondVersion"
        );
    }
}
