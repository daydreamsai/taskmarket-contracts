// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ITMPCore } from "../src/interfaces/ITMPCore.sol";
import { ITMPCampaign } from "../src/interfaces/ITMPCampaign.sol";
import { ITMPDiamond } from "../src/interfaces/ITMPDiamond.sol";
import { ITMPTerms } from "../src/interfaces/ITMPTerms.sol";
import { LibGuards } from "../src/libraries/LibGuards.sol";
import { TMP_BOUNTY } from "../src/interfaces/ITMPModes.sol";
import { MockPGTRForwarder } from "./mocks/MockPGTRForwarder.sol";
import { CampaignTestBase } from "./helpers/CampaignTestBase.sol";
import { DiamondTestHelper } from "./helpers/DiamondTestHelper.sol";
import { taskConfig } from "./helpers/TaskConfigHelper.sol";
import { noEvaluatorConfig } from "./helpers/EvaluatorConfigHelper.sol";

/// @dev The escrow books across any sequence of campaign actions: the diamond's balance always
///      equals totalLiabilities, which equals what the open tasks still hold plus the refunds
///      parked for a blocklisted requester (rev033), and a Bounty created beside the campaign keeps
///      its whole escrow.
contract CampaignSolvencyTest is CampaignTestBase {
    uint256 internal constant WORKERS = 10;
    uint256 internal constant BOUNTY_REWARD = 5e6;

    bytes32 internal id;
    bytes32 internal bounty;
    uint256 internal funded;

    function setUp() public override {
        super.setUp();
        bytes memory create = abi.encodeCall(
            ITMPTerms.createTask,
            (
                taskConfig(BOUNTY_REWARD, DURATION, TMP_BOUNTY),
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                noEvaluatorConfig(),
                _terms()
            )
        );
        bounty = abi.decode(_relay(requester, BOUNTY_REWARD, create), (bytes32));
        ITMPCampaign.CampaignParams memory p = _open();
        p.settlerAllowance = 4;
        id = _create(6, p);
        funded = 6 * GROSS;
    }

    function testFuzz_Solvency_AcrossAnySequence(uint256 seed) public {
        // Half the runs start with the requester blocklisted, so refunds park often.
        if (seed % 2 == 0) {
            vm.prank(owner);
            usdc.blacklist(requester);
        }
        for (uint256 step; step < 40; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            _act(r);
            _assertBooks();
        }
        // Whatever happened, the campaign can always be brought to an end, blocklisted requester
        // or not, and a parked refund can always be claimed once the requester can receive.
        vm.warp(vm.getBlockTimestamp() + DURATION + 30 days);
        if (_status(id) == ITMPCore.TaskStatus.Open) {
            if (camp.getCampaign(id).closingUntil != 0) camp.finishCampaign(id);
            else market.refundExpired(id, 0);
        }
        _assertBooks();
        assertEq(market.totalLiabilities(), BOUNTY_REWARD + camp.campaignRefundsParked(), "the bounty and parked");
        if (usdc.isBlacklisted(requester)) {
            vm.prank(owner);
            usdc.unBlacklist(requester);
        }
        if (camp.campaignRefundOwed(requester) != 0) camp.claimCampaignRefund(requester);
        _assertBooks();
        assertEq(market.totalLiabilities(), BOUNTY_REWARD, "only the bounty is owed");
        uint256 paidOut;
        for (uint256 i; i < WORKERS; ++i) {
            paidOut += usdc.balanceOf(_payoutOf(_worker(i)));
        }
        assertEq(paidOut % PRICE, 0);
        assertEq(usdc.balanceOf(feeRecipient), (paidOut / PRICE) * (GROSS - PRICE), "one fee per paid unit");
    }

    function _act(uint256 r) internal {
        uint256 op = r % 13;
        address caller = (r >> 8) % 2 == 0 ? settler : requester;
        if (op <= 2) {
            try forwarder.relay(
                address(market),
                _worker((r >> 16) % WORKERS),
                0,
                abi.encodeCall(
                    ITMPCampaign.enterCampaign, (id, keccak256(abi.encode(r)), _payoutOf(_worker((r >> 16) % WORKERS)))
                )
            ) { }
                catch { }
        } else if (op <= 4) {
            address[] memory batch = _randomBatch(r);
            vm.prank(caller);
            try camp.settleCampaign(id, batch) { } catch { }
        } else if (op == 5) {
            address[] memory batch = _randomBatch(r >> 3);
            vm.prank(caller);
            try camp.rejectCampaignEntries(id, batch) { } catch { }
        } else if (op == 6) {
            uint256 units = 1 + (r >> 24) % 3;
            try forwarder.relay(
                address(market), requester, units * GROSS, abi.encodeCall(ITMPCampaign.topUpCampaign, (id, units))
            ) {
                funded += units * GROSS;
            } catch { }
        } else if (op == 7) {
            vm.prank(requester);
            try camp.setCampaignPaused(id, (r >> 32) % 2 == 0) { } catch { }
        } else if (op == 8) {
            if ((r >> 40) % 3 == 0) {
                vm.prank(requester);
                try camp.closeCampaign(id) { } catch { }
            }
        } else if (op == 9) {
            vm.warp(vm.getBlockTimestamp() + (r >> 48) % 3 days);
            try camp.finishCampaign(id) { } catch { }
            try market.refundExpired(id, 0) { } catch { }
        } else if (op == 10) {
            // Rev033: the requester is blocklisted and unlisted at random, so any refund may park.
            vm.startPrank(owner);
            if (usdc.isBlacklisted(requester)) usdc.unBlacklist(requester);
            else usdc.blacklist(requester);
            vm.stopPrank();
        } else if (op == 11) {
            // Rev033: revoke, restore, cap, cut or lift the settler, weakening or not.
            uint256 kind = (r >> 72) % 4;
            address who = kind == 0 ? address(0) : settler;
            uint32 cap = kind == 3 ? 0 : uint32(1 + (r >> 80) % 4);
            vm.prank(requester);
            try camp.setCampaignSettler(id, who, cap) { } catch { }
        } else {
            try camp.claimCampaignRefund(requester) { } catch { }
        }
    }

    function _randomBatch(uint256 r) internal pure returns (address[] memory batch) {
        uint256 n = 1 + (r >> 56) % 4;
        batch = new address[](n);
        for (uint256 i; i < n; ++i) {
            batch[i] = _worker((r >> (64 + 8 * i)) % WORKERS);
        }
    }

    function _assertBooks() internal view {
        uint256 owedCampaign = _status(id) == ITMPCore.TaskStatus.Open ? market.getTask(id).reward : 0;
        uint256 parked = camp.campaignRefundsParked();
        assertEq(parked, camp.campaignRefundOwed(requester), "one requester, so its owed is the whole parked sum");
        assertEq(
            market.totalLiabilities(),
            owedCampaign + BOUNTY_REWARD + parked,
            "liabilities equal what the open tasks hold plus parked refunds"
        );
        assertEq(usdc.balanceOf(address(market)), market.totalLiabilities(), "balance equals liabilities");
        (uint256 booked,) = market.escrowRecord(bounty);
        assertEq(booked, BOUNTY_REWARD, "the bystander keeps its escrow");
        assertEq(market.getTask(id).reward % GROSS, 0, "whole units");
        ITMPCampaign.Campaign memory c = camp.getCampaign(id);
        uint256 paid = c.settledCount;
        // The requester starts with nothing (the forwarder pays its funding), so all it holds came back.
        uint256 refunded = usdc.balanceOf(requester) + parked;
        assertEq(paid * GROSS + owedCampaign + refunded, funded, "every unit funded is paid, held, refunded or parked");
    }
}

/// @dev A token that calls back into a hostile payout address on transfer, standing in for any
///      transfer hook. USDC has none, so this proves the lock rather than a live path.
contract CallbackToken is ERC20 {
    mapping(address => bool) public hostile;

    constructor() ERC20("Callback", "CB") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setHostile(address who) external {
        hostile[who] = true;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        bool ok = super.transfer(to, value);
        if (hostile[to]) HostilePayout(to).onReceive();
        return ok;
    }
}

contract HostilePayout {
    ITMPCampaign internal immutable camp;
    bytes32 public taskId;
    address[] internal batch;
    bool public swallow;
    bytes public reason;
    uint256 public attempts;

    constructor(address diamond) {
        camp = ITMPCampaign(diamond);
    }

    function arm(bytes32 taskId_, address[] calldata batch_, bool swallow_) external {
        taskId = taskId_;
        batch = batch_;
        swallow = swallow_;
    }

    function onReceive() external {
        ++attempts;
        try camp.settleCampaign(taskId, batch) { }
        catch (bytes memory r) {
            reason = r;
            if (!swallow) revert("bubbled");
        }
    }
}

contract CampaignReentrancyTest is DiamondTestHelper {
    ITMPDiamond internal market;
    ITMPCampaign internal camp;
    CallbackToken internal token;
    MockPGTRForwarder internal forwarder;
    address internal owner = address(0xA0);
    address internal requester = address(0xB0);
    address internal alice = address(0xA11CE);
    uint256 internal constant GROSS = 107_500;

    function setUp() public {
        vm.startPrank(owner);
        token = new CallbackToken();
        market = deployDiamond(owner, address(token), address(0xFEE), 750);
        forwarder = new MockPGTRForwarder(address(token));
        market.addForwarder(address(forwarder));
        vm.stopPrank();
        camp = ITMPCampaign(address(market));
        token.mint(address(forwarder), 1_000e6);
    }

    function _campaign(HostilePayout payout) internal returns (bytes32 id) {
        ITMPCampaign.CampaignParams memory p;
        p.unitPrice = 100_000;
        ITMPCore.TaskTerms memory t;
        bytes memory data = abi.encodeCall(
            ITMPCampaign.createCampaign,
            (
                taskConfig(3 * GROSS, 10 days, bytes4(keccak256("TMP.mode.campaign"))),
                ITMPCore.HookConfig({ contracts: new address[](0), data: hex"" }),
                ITMPCore.TaskContent({ contentHash: bytes32(0), contentURI: "", tags: new bytes32[](0) }),
                t,
                p
            )
        );
        id = abi.decode(forwarder.relay(address(market), requester, 3 * GROSS, data), (bytes32));
        forwarder.relay(
            address(market),
            alice,
            0,
            abi.encodeCall(ITMPCampaign.enterCampaign, (id, keccak256("entry"), address(payout)))
        );
        token.setHostile(address(payout));
    }

    function test_Reentry_FromThePayoutIsLockedOut() public {
        HostilePayout payout = new HostilePayout(address(market));
        bytes32 id = _campaign(payout);
        address[] memory batch = new address[](1);
        batch[0] = alice;
        payout.arm(id, batch, true);

        vm.prank(requester);
        camp.settleCampaign(id, batch);
        assertEq(payout.attempts(), 1);
        assertEq(bytes4(payout.reason()), LibGuards.ReentrancyGuardReentrantCall.selector);
        assertEq(token.balanceOf(address(payout)), 100_000, "paid once");
        assertEq(market.getTask(id).reward, 2 * GROSS);
        assertEq(token.balanceOf(address(market)), market.totalLiabilities());
    }

    function test_Reentry_ThatRevertsTheTransferSkipsTheEntry() public {
        HostilePayout payout = new HostilePayout(address(market));
        bytes32 id = _campaign(payout);
        address[] memory batch = new address[](1);
        batch[0] = alice;
        payout.arm(id, batch, false);

        vm.expectEmit(true, true, false, true, address(market));
        emit ITMPCampaign.CampaignEntrySkipped(id, alice, ITMPCampaign.SkipReason.TransferFailed);
        vm.prank(requester);
        camp.settleCampaign(id, batch);
        assertEq(token.balanceOf(address(payout)), 0);
        assertEq(market.getTask(id).reward, 3 * GROSS, "nothing taken from the budget");
        assertEq(uint8(camp.getCampaignEntry(id, alice).state), uint8(ITMPCampaign.EntryState.Entered));
        assertEq(token.balanceOf(address(market)), market.totalLiabilities());
    }
}
