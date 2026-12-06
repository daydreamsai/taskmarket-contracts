// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ITMPCore } from "../../src/interfaces/ITMPCore.sol";
import { ITMPCampaign } from "../../src/interfaces/ITMPCampaign.sol";
import { ITMPDiamond } from "../../src/interfaces/ITMPDiamond.sol";
import { TMP_CAMPAIGN } from "../../src/interfaces/ITMPModes.sol";
import { MockUSDC } from "../../src/mocks/MockUSDC.sol";
import { MockPGTRForwarder } from "../mocks/MockPGTRForwarder.sol";
import { DiamondTestHelper } from "./DiamondTestHelper.sol";
import { taskConfig } from "./TaskConfigHelper.sol";

/// @dev Shared setup for the rev032 campaign tests: a diamond at 750 bps, a paying forwarder, and
///      helpers to create, enter, settle and read campaigns.
abstract contract CampaignTestBase is DiamondTestHelper {
    ITMPDiamond internal market;
    ITMPCampaign internal camp;
    MockUSDC internal usdc;
    MockPGTRForwarder internal forwarder;

    address internal owner = address(0xA0);
    address internal feeRecipient = address(0xFEE);
    address internal requester = address(0xB0);
    address internal settler = address(0x5E77);

    uint16 internal constant FEE_BPS = 750;
    uint256 internal constant PRICE = 100_000;
    uint256 internal constant GROSS = 107_500;
    uint256 internal constant DURATION = 10 days;
    uint32 internal constant DECISION = 2 days;

    bytes32 internal constant APPSTORAGE_SLOT = keccak256("taskmarket.appstorage.v1");
    uint256 internal constant WORKER_STATS_FIELD = 3;

    function setUp() public virtual {
        vm.startPrank(owner);
        usdc = new MockUSDC();
        market = deployDiamond(owner, address(usdc), feeRecipient, FEE_BPS);
        forwarder = new MockPGTRForwarder(address(usdc));
        market.addForwarder(address(forwarder));
        vm.stopPrank();
        camp = ITMPCampaign(address(market));
        usdc.mint(address(forwarder), 1_000_000_000e6);
    }

    function _relay(address sender, uint256 payment, bytes memory data) internal returns (bytes memory) {
        return forwarder.relay(address(market), sender, payment, data);
    }

    function _terms() internal pure returns (ITMPCore.TaskTerms memory t) {
        t.decisionWindowSecs = DECISION;
    }

    function _params(ITMPCampaign.CampaignType kind, address settler_, uint256 price)
        internal
        pure
        returns (ITMPCampaign.CampaignParams memory p)
    {
        p.campaignType = kind;
        p.settler = settler_;
        p.unitPrice = price;
    }

    function _open() internal view returns (ITMPCampaign.CampaignParams memory) {
        return _params(ITMPCampaign.CampaignType.Open, settler, PRICE);
    }

    function _proven(uint32 minCompleted, uint16 minAvg) internal pure returns (ITMPCampaign.CampaignParams memory p) {
        p = _params(ITMPCampaign.CampaignType.Proven, address(0), PRICE);
        p.minCompletedTasks = minCompleted;
        p.minAvgRating = minAvg;
    }

    function _createData(uint256 reward, ITMPCampaign.CampaignParams memory p, address[] memory hooks)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(
            ITMPCampaign.createCampaign,
            (
                taskConfig(reward, DURATION, TMP_CAMPAIGN),
                ITMPCore.HookConfig({ contracts: hooks, data: hex"" }),
                ITMPCore.TaskContent({ contentHash: keccak256("brief"), contentURI: "", tags: new bytes32[](0) }),
                _terms(),
                p
            )
        );
    }

    function _create(uint256 units, ITMPCampaign.CampaignParams memory p) internal returns (bytes32) {
        uint256 gross = p.unitPrice + (p.unitPrice * FEE_BPS + 9999) / 10000;
        uint256 reward = units * gross;
        return abi.decode(_relay(requester, reward, _createData(reward, p, new address[](0))), (bytes32));
    }

    function _enter(bytes32 taskId, address worker) internal {
        _enterTo(taskId, worker, _payoutOf(worker));
    }

    function _enterTo(bytes32 taskId, address worker, address payout) internal {
        _relay(worker, 0, abi.encodeCall(ITMPCampaign.enterCampaign, (taskId, keccak256(abi.encode(worker)), payout)));
    }

    function _payoutOf(address worker) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("payout", worker)))));
    }

    function _worker(uint256 i) internal pure returns (address) {
        return address(uint160(0x10000 + i));
    }

    function _settle(address caller, bytes32 taskId, address[] memory workers) internal {
        vm.prank(caller);
        camp.settleCampaign(taskId, workers);
    }

    function _reject(address caller, bytes32 taskId, address[] memory workers) internal {
        vm.prank(caller);
        camp.rejectCampaignEntries(taskId, workers);
    }

    function _list(address a) internal pure returns (address[] memory l) {
        l = new address[](1);
        l[0] = a;
    }

    function _list(address a, address b) internal pure returns (address[] memory l) {
        l = new address[](2);
        l[0] = a;
        l[1] = b;
    }

    function _list(address a, address b, address c) internal pure returns (address[] memory l) {
        l = new address[](3);
        l[0] = a;
        l[1] = b;
        l[2] = c;
    }

    function _workers(uint256 from, uint256 n) internal pure returns (address[] memory l) {
        l = new address[](n);
        for (uint256 i; i < n; ++i) {
            l[i] = _worker(from + i);
        }
    }

    /// @dev Writes a worker's WorkerStats straight into AppStorage (field 3, a mapping of structs).
    function _setStats(address worker, uint256 completed, uint256 rated, uint256 stars) internal {
        bytes32 base = keccak256(abi.encode(worker, uint256(APPSTORAGE_SLOT) + WORKER_STATS_FIELD));
        vm.store(address(market), base, bytes32(completed));
        vm.store(address(market), bytes32(uint256(base) + 1), bytes32(rated));
        vm.store(address(market), bytes32(uint256(base) + 2), bytes32(stars));
        ITMPCore.WorkerStats memory ws = market.getWorkerStats(worker);
        assertEq(ws.completedTasks, completed, "_setStats: workerStats field moved");
        assertEq(ws.totalStars, stars, "_setStats: workerStats field moved");
    }

    function _status(bytes32 taskId) internal view returns (ITMPCore.TaskStatus) {
        return market.getTask(taskId).status;
    }

    function _assertSolvent(bytes32 taskId) internal view {
        (uint256 booked,) = market.escrowRecord(taskId);
        ITMPCore.Task memory t = market.getTask(taskId);
        bool terminal = t.status == ITMPCore.TaskStatus.Accepted || t.status == ITMPCore.TaskStatus.Expired
            || t.status == ITMPCore.TaskStatus.Cancelled;
        assertEq(booked, terminal ? 0 : t.reward, "booked equals the reward while open, zero once ended");
        assertGe(usdc.balanceOf(address(market)), market.totalLiabilities(), "diamond solvent");
    }
}
