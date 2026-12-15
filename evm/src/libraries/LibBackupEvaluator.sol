// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { ITMPBackupEvaluator } from "../interfaces/ITMPBackupEvaluator.sol";

/// @title LibBackupEvaluator -- rev035 backup evaluator promotion
library LibBackupEvaluator {
    /// @notice BackupEvaluatorPassedOver reasons.
    uint8 internal constant PASSED_OVER_DEADLINE = 1;
    uint8 internal constant PASSED_OVER_CONFLICT = 2;

    /// @notice Checks and settles an evaluator timeout: forfeits the stake, then promotes the
    ///         backup or returns the task to the requester.
    /// @dev A call to the diamond itself, served by BackupEvaluatorFacet: EvaluatorFacet is at the
    ///      code size limit, so it carries this call instead of the checks and the settlement.
    function settleTimeout(bytes32 taskId) internal {
        ITMPBackupEvaluator(address(this)).settleEvaluatorTimeout(taskId);
    }
}
