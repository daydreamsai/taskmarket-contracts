// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ITMPCampaign } from "../src/interfaces/ITMPCampaign.sol";
import { LibCampaign } from "../src/libraries/LibCampaign.sol";
import { CampaignBatchCap } from "../script/lib/CampaignBatchCap.sol";
import { CampaignTestBase } from "./helpers/CampaignTestBase.sol";

/// @dev The rev032 batch bound. setUp enters MAX_CAMPAIGN_BATCH workers in a Proven campaign, each
///      with a payout address that holds no USDC, so every payout writes a new balance slot. The
///      tests then settle a batch as the first call of a fresh transaction (every slot cold), with
///      one entry in twenty never entered, one rejected and one below the Proven minimum at settle.
///      Tempo charges about 250k gas for a new storage slot against 20k on Base, so its figure is
///      the measured gas plus 230k for each payout.
contract CampaignGasTest is CampaignTestBase {
    uint256 internal constant BASE_RELAY_CEILING = 16_000_000;
    uint256 internal constant TEMPO_RELAY_CEILING = 28_000_000;
    uint256 internal constant TEMPO_NEW_SLOT_EXTRA = 230_000;
    // Transaction overhead the in-test measurement leaves out: the 21k base, the batch calldata
    // (at most 32 nonzero bytes per address) and the forwarder's signature check and call.
    uint256 internal constant TX_OVERHEAD_PER_WORKER = 32 * 16;
    uint256 internal constant TX_OVERHEAD = 21_000 + 150_000;

    bytes32 internal mixed;
    bytes32 internal clean;
    address[] internal mixedBatch;
    address[] internal cleanBatch;

    function setUp() public override {
        super.setUp();
        uint256 n = LibCampaign.MAX_CAMPAIGN_BATCH;
        mixed = _create(n, _proven(1, 600));
        clean = _create(n, _proven(1, 600));
        address[] memory rejected = new address[](n / 20 + 1);
        uint256 r;
        for (uint256 i; i < n; ++i) {
            address w = _worker(i);
            mixedBatch.push(w);
            if (i % 20 == 0) continue; // never entered
            _setStats(w, 3, 2, 140);
            _enter(mixed, w);
            if (i % 20 == 1) rejected[r++] = w;
            if (i % 20 == 2) _setStats(w, 3, 2, 110); // mean 55: below 600 at settle
        }
        assembly {
            mstore(rejected, r)
        }
        _reject(requester, mixed, rejected);
        for (uint256 i; i < n; ++i) {
            address w = _worker(10_000 + i);
            cleanBatch.push(w);
            _setStats(w, 3, 2, 140);
            _enter(clean, w);
        }
    }

    function _slice(address[] storage all, uint256 from, uint256 n) internal view returns (address[] memory list) {
        list = new address[](n);
        for (uint256 i; i < n; ++i) {
            list[i] = all[from + i];
        }
    }

    function _measure(bytes32 taskId, address[] memory list) internal returns (uint256 used, uint256 paid) {
        uint256 settledBefore = camp.getCampaign(taskId).settledCount;
        vm.prank(requester);
        uint256 g = gasleft();
        camp.settleCampaign(taskId, list);
        used = g - gasleft();
        paid = camp.getCampaign(taskId).settledCount - settledBefore;
    }

    function _report(string memory label, uint256 n, uint256 used, uint256 paid)
        internal
        returns (uint256 baseTx, uint256 tempoTx)
    {
        baseTx = used + TX_OVERHEAD + n * TX_OVERHEAD_PER_WORKER;
        tempoTx = baseTx + paid * TEMPO_NEW_SLOT_EXTRA;
        emit log_named_uint(string.concat(label, ": batch size"), n);
        emit log_named_uint(string.concat(label, ": entries paid"), paid);
        emit log_named_uint(string.concat(label, ": settle gas (measured)"), used);
        emit log_named_uint(string.concat(label, ": Base transaction gas (estimate)"), baseTx);
        emit log_named_uint(string.concat(label, ": Tempo transaction gas (estimate)"), tempoTx);
    }

    /// @dev The ceiling batch, every entry paid, fits Base's relay ceiling.
    function test_Gas_MaxBatchAllPaidFitsBase() public {
        uint256 n = LibCampaign.MAX_CAMPAIGN_BATCH;
        (uint256 used, uint256 paid) = _measure(clean, _slice(cleanBatch, 0, n));
        assertEq(paid, n);
        (uint256 baseTx,) = _report("max, all paid", n, used, paid);
        assertLe(baseTx, BASE_RELAY_CEILING, "MAX_CAMPAIGN_BATCH fits the Base relay ceiling");
    }

    /// @dev The ceiling batch with one entry in twenty never entered, rejected or below the Proven
    ///      minimum. Each skip is checked against the payouts.
    function test_Gas_MaxBatchMixedSkips() public {
        uint256 n = LibCampaign.MAX_CAMPAIGN_BATCH;
        address[] memory list = _slice(mixedBatch, 0, n);
        (uint256 used, uint256 paid) = _measure(mixed, list);
        for (uint256 i; i < n; ++i) {
            assertEq(usdc.balanceOf(_payoutOf(list[i])) != 0, i % 20 > 2, "paid exactly the payable entries");
        }
        (uint256 baseTx,) = _report("max, mixed skips", n, used, paid);
        assertLe(baseTx, BASE_RELAY_CEILING);
    }

    /// @dev The Tempo cap, every entry paid at Tempo's new-slot price, fits Tempo's relay ceiling.
    function test_Gas_TempoCapAllPaidFitsTempo() public {
        uint256 n = CampaignBatchCap.TEMPO_MAX_CAMPAIGN_BATCH;
        (uint256 used, uint256 paid) = _measure(clean, _slice(cleanBatch, 0, n));
        assertEq(paid, n);
        (, uint256 tempoTx) = _report("tempo cap, all paid", n, used, paid);
        assertLe(tempoTx, TEMPO_RELAY_CEILING, "the Tempo cap fits the Tempo relay ceiling");
    }

    /// @dev The marginal cost of one more paid entry, from two cold batches of the same campaign.
    function test_Gas_PerPaidEntry() public {
        (uint256 small,) = _measure(clean, _slice(cleanBatch, 0, 40));
        (uint256 large,) = _measure(clean, _slice(cleanBatch, 40, 160));
        emit log_named_uint("40-entry batch gas", small);
        emit log_named_uint("160-entry batch gas", large);
        emit log_named_uint("marginal gas per paid entry", (large - small) / 120);
        assertGt(large, small);
    }
}
