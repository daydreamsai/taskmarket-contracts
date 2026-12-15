// SPDX-License-Identifier: CC0-1.0
pragma solidity ^0.8.24;

/// @title ITMPBackupEvaluator -- rev035 backup evaluator
/// @notice A task with an evaluator may name one backup evaluator, with its own fee, while its terms
///         are open. When the evaluator times out, the backup takes the evaluator's seat once, with a
///         whole fresh evaluation window, and the timed-out evaluator's forfeited stake joins the
///         award budget the backup's verdict divides. Off until the owner turns it on.
interface ITMPBackupEvaluator {
    /// @notice A task's backup evaluator and the fee it is paid if it rules.
    struct BackupEvaluator {
        address backup;
        uint16 feeBps;
    }

    /// @notice Emitted when the requester sets or clears (`backup` zero) a task's backup evaluator.
    event BackupEvaluatorSet(bytes32 indexed taskId, address indexed backup, uint16 feeBps);

    /// @notice Emitted when the backup takes the seat of the evaluator that timed out.
    ///         `newDeadline` is the end of the backup's evaluation window.
    event BackupEvaluatorPromoted(
        bytes32 indexed taskId, address indexed timedOut, address indexed backup, uint256 newDeadline
    );

    /// @notice Emitted when a timeout finds a backup that cannot take the seat, and the task falls
    ///         back to the requester as it would with no backup. `reason` is 1 when the task's project
    ///         ends before the backup's window would, 2 when the backup works on the task or acts
    ///         for it. The backup is cleared and the forfeited stake goes back to the requester.
    event BackupEvaluatorPassedOver(bytes32 indexed taskId, address indexed backup, uint8 reason);

    /// @notice Emitted when the owner turns backup evaluators on or off.
    event BackupEvaluatorEnabledSet(bool enabled);

    /// @notice The owner's switch is off; only clearing a stored backup is allowed.
    error BackupEvaluatorDisabled();
    /// @notice The task has no evaluator for the backup to stand behind.
    error BackupEvaluatorNeedsEvaluator();
    /// @notice The backup is the task's evaluator.
    error BackupEvaluatorIsEvaluator();
    /// @notice The backup acts for the task: its requester, or a project task's operator or owner.
    error BackupEvaluatorIsActingParty();
    /// @notice The backup is the task's dispute resolver.
    error BackupEvaluatorIsDisputeResolver();
    /// @notice A fee was given with no backup to pay it to.
    error BackupEvaluatorFeeWithoutBackup();

    /// @notice Set or clear the task's backup evaluator. Relayed by the trusted forwarder with no
    ///         payment; the caller must be able to act as the task's requester. Allowed only while
    ///         the terms are open, the task has an evaluator and, for an auction, no bids exist.
    ///         A zero `backup` clears it, which is allowed with the switch off.
    /// @param taskId Task identifier
    /// @param backup Backup evaluator, any address other than the evaluator, the dispute resolver
    ///               and the task's acting parties; zero to clear
    /// @param feeBps The backup's fee in basis points of the fee base, at most 10000
    function setBackupEvaluator(bytes32 taskId, address backup, uint16 feeBps) external;

    /// @notice The task's backup (zero when none or once promoted), its fee, and the forfeited stake
    ///         a promotion added to the task's award budget, zero again once the promoted backup's
    ///         seat ends in a timeout.
    function getBackupEvaluator(bytes32 taskId) external view returns (address backup, uint16 feeBps, uint256 forfeit);

    /// @notice Whether backup evaluators are on.
    function backupEvaluatorEnabled() external view returns (bool);

    /// @notice Owner only: turn backup evaluators on or off. While off, setBackupEvaluator reverts
    ///         and a timeout ignores any stored backup.
    function setBackupEvaluatorEnabled(bool enabled) external;

    /// @notice The diamond's own call from evaluatorTimeout, under its lock: checks the evaluation
    ///         window has passed, forfeits the evaluator's stake, then promotes the backup or returns
    ///         the task to the requester, releases the escrow and runs the forfeit hooks.
    ///         Reverts NotDiamond for any other caller.
    function settleEvaluatorTimeout(bytes32 taskId) external;
}
