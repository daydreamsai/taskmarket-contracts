// SPDX-License-Identifier: CC0-1.0
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/utils/introspection/IERC165.sol";

/// @title ITMPCore — Task Market Protocol core interface
/// @notice Defines the canonical interface for on-chain task marketplaces
///         that support multi-mode task coordination with USDC escrow.
///
///         Implementations MUST:
///         - Implement all functions declared in this interface
///         - Return true from supportsInterface(type(ITMPCore).interfaceId)
///         - Emit the declared events on every corresponding state transition
///         - Ensure refundExpired() bypasses all hooks/extensions (fund safety)
///
/// requires: ERC-20, ERC-165, ERC-8004
///
/// note: ITMPCore does NOT mandate any particular authentication mechanism. An implementation
///       MUST authenticate the requester and worker for each task action, but the mechanism
///       is implementation-defined (direct msg.sender, ERC-2771, ERC-4337, ERC-8194 PGTR,
///       x402 settlement callback, etc.). The reference implementation uses ERC-8194 PGTR.
interface ITMPCore is IERC165 {
    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    // Access control
    error NotTrustedForwarder();
    error NotRequester();
    error NotWorker();
    error NotEvaluator();
    error NotDisputeResolver();

    // Task existence / state
    error TaskDoesNotExist();
    error TaskNotOpen();
    error TaskNotClaimed();
    error TaskNotAccepted();
    error TaskAlreadyAccepted();
    error TaskIsCancelled();
    error TaskIsExpired();
    error TaskNotYetExpired();
    error TaskAlreadyRefunded();
    error NotInAppealingState();
    error NotInDisputedState();
    error NotInReviewState();

    // Mode
    error NotAClaimTask();
    error NotAPitchTask();
    error NotAnAuctionTask();
    error NotABenchmarkTask();
    error NotAClockPriceAuction();
    error NotABidAuction();
    error InvalidMode();
    error InvalidAuctionSubtype();
    error MultiSubmissionOnlyForBountyBenchmark();

    // Worker / deliverable
    error InvalidWorker();
    error InvalidRequester();
    error WorkerMismatch();
    error WorkerAlreadyRated();
    error NotAwarded();
    error InsufficientGasForFeedback();
    /// @dev Raised by V1 hook dispatch only; nothing raises it since rev030. Declared for decoding old transactions.
    error InsufficientGasForHook();
    error WorkerRequired();
    error DeliverableRequired();
    error DeliverableMismatch();
    error DeliverableAlreadySet();
    error WorkerNotSelected();
    error WinnerNotSelected();
    error UseEvaluate();
    /// @notice Rev030: rejectSubmission on a task with an evaluator; the evaluator decides a contest.
    error EvaluatorDecides();
    /// @notice Rev030: refundExpired on a Disputed task before the resolver's resolution window ends.
    error DisputeWindowStillOpen();
    /// @notice Rev030: accepting a reservation would leave the task less delivery time than the
    ///         reservation promised, because a project task's expiry is held to the project's end.
    error ReservedDeliveryPeriodShortened();
    /// @notice Rev031: a delivery to a project task with an evaluator would leave the evaluator less
    ///         than its evaluation window, because the deadline is held to the project's end.
    error ReviewWindowShortened();

    // Evaluator / appeal
    error EvaluatorAlreadyAssigned();
    error InvalidEvaluator();
    error WrongStatusForEvaluation();
    error AppealWindowClosed();
    error AppealWindowStillOpen();
    error NoVerdictIssued();
    error EvaluationWindowNotExpired();
    /// @notice Rev025: evaluate on a Review task after its evaluation deadline (phaseDeadline).
    error EvaluationWindowClosed();
    error DisputeResolutionMustAwardWorkers();
    error AwardsRequired();
    error EvaluatorCannotBeRequester();
    error DisputeResolverCannotBeRequester();
    error AppealWindowTooShort();
    /// @notice Rev025: an evaluator's evaluationWindow is below the per-chain
    ///         minEvaluationWindowSecs.
    error EvaluationWindowTooShort(uint32 evaluationWindow, uint32 minWindow);
    /// @notice Rev030: an evaluator's evaluationWindow is above the termsBounds maxWindowSecs.
    error EvaluationWindowTooLong(uint32 evaluationWindow, uint32 maxWindow);
    error InvalidMinAppealWindow();
    error InvalidMinFeedbackGas();
    /// @notice Rev031: setReputationRegistry with a nonzero address that has no code.
    error ReputationRegistryHasNoCode();
    error InvalidHookGasStipend();
    error NoDisputeResolver();

    // Auction
    error BidDeadlinePassed();
    error BidExceedsMaxPrice();
    error BidDeadlineNotPassed();
    error NoBidsSubmitted();
    error BidsExist();
    error PriceExceedsMaxPrice();
    /// @notice Rev031: submitBid or acceptAuction at a price of zero.
    error PriceZero();
    error BidLimitReached();

    // Deadline / timing
    error PitchDeadlinePassed();
    error ExpiryMustBeInFuture();
    error BidDeadlineMustBeInFuture();
    error PitchDeadlineMustBeInFuture();
    error SubmissionsExist();
    error SubmissionAlreadyRejected();
    error NoActiveSubmissions();
    error SubmissionNotFound();

    // Config / params
    error InvalidFeeRecipient();
    error InvalidUSDCToken();
    error InvalidRecipient();
    error InvalidHookAddress();
    error InvalidForwarderAddress();
    error FeeBpsTooHigh();
    error StakeBpsTooHigh();
    error RewardMustBeGreaterThanZero();
    error DurationMustBeGreaterThanZero();
    error DurationTooLong();
    error BidDeadlineAfterExpiry();
    error AppealWindowTooLong();
    error PitchDeadlineMustBeGreaterThanZero();
    error BidDeadlineMustBeGreaterThanZero();
    error EmptyPitchHash();
    error EmptyProofHash();
    /// @notice Rev028: a delivery names a nonzero deliverable hash.
    error EmptyDeliverable();
    error RatingMustBe0To100();
    error NoWinners();
    error LengthMismatch();
    error SharesMustSumTo10000();
    error AwardsExceedEscrow();
    error ZeroPayoutPerPair();

    // Transfers
    error WorkerPaymentFailed();
    error FeeTransferFailed();
    error StakeReturnFailed();
    error AuctionRefundFailed();
    error RefundFailed();
    error ForfeitTransferFailed();
    error StakePaymentMismatch();
    error ForwardedPaymentMismatch();
    error EvaluatorPaymentFailed();
    error RequesterRefundFailed();
    error USDCRefundFailed();
    error ExcessRefundFailed();
    error NoRewardChange();

    // Hooks. The six HookCheck*Rejected errors were raised by V1 hook dispatch; since rev030 nothing
    // raises them. They stay declared for decoding old transactions.
    error HookCheckFundRejected();
    error HookCheckClaimRejected();
    error HookCheckSelectWorkerRejected();
    error HookCheckSubmitRejected();
    error HookCheckCompleteRejected();
    error HookCheckEvaluateRejected();
    error DuplicateHookAddress();
    error TooManyHooks();

    // Awards
    error InvalidAwardRecipient();
    /// @notice Rev030: a nonzero Bounty or Benchmark award has rank 0. Ranks start at 1.
    error InvalidAwardRank();
    error DuplicateAwardWorker();

    // Diamond (Rev011)
    error DiamondVersionNotIncreasing();

    // Settlement terms (Rev025)
    error InvalidTerms();
    error InvalidTermsBounds();
    error TooManyTags();
    error InvalidTaskLimits();
    error InvalidMinEvaluationWindow();
    error DeliveryPending();
    error ReviewWindowOpen();
    error ReviewWindowClosed();
    error DecisionWindowLapsed();
    error DecisionWindowNotLapsed();
    error RevisionsExhausted();
    error RevisionOpen();
    error TooManyWinners();
    /// @notice Rev030: setMaxSubmissionWinners outside 1..MAX_SUBMISSION_WINNERS.
    error InvalidMaxSubmissionWinners();
    /// @notice A task's terms cannot change once a worker is committed or a submission is active.
    error TermsFrozen();
    error ReleaseNotAllowed();

    // Reserved worker (Rev027)
    /// @notice Only a task's reserved worker may claim or decline it.
    error NotReservedWorker();
    /// @notice The reserved worker claimed or declined after the accept-by time.
    error AcceptWindowClosed();
    /// @notice The task has no reserved worker.
    error NotReserved();
    /// @notice updateTask on a task whose reserved worker has not yet claimed, declined or lapsed.
    error ReservationPending();

    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------

    /// @notice Canonical task lifecycle states.
    ///         Review/Appealing/Disputed are activated by assigning an evaluator (ERC-8195).
    enum TaskStatus {
        Open,
        Claimed,
        WorkerSelected,
        PendingApproval,
        Accepted,
        Expired,
        Cancelled,
        Review,
        Appealing,
        Disputed
    }

    /// @notice Verdict classification issued by an evaluator.
    enum VerdictType {
        APPROVE,
        REJECT,
        PARTIAL
    }

    /// @notice Single-winner payout record within a Verdict.
    struct Award {
        address worker;
        uint256 amount;
        uint16 rank;
    }

    /// @notice Evaluation outcome stored on-chain.
    ///         issued = false until evaluate() is called.
    struct Verdict {
        bool issued;
        VerdictType verdictType;
        uint16 score;
        uint16 confidence;
        bytes32[] criteriaFlags;
        bytes32 evidenceHash;
        Award[] awards;
    }

    /// @notice Snapshot of task state passed to ITMPHook callbacks.
    struct TaskContext {
        bytes32 taskId;
        address requester;
        address evaluator;
        address paymentToken;
        uint256 reward;
        uint256 evaluatorStake;
        uint256 evaluatorFeeBps;
        uint256 submissionDeadline;
        uint256 evaluationWindow;
        uint256 appealWindow;
        address disputeResolver;
        TaskStatus currentState;
        bytes4 mode;
        bytes32[] tags;
    }

    /// @notice Evaluator configuration for a task. Stored separately from the core Task
    ///         struct so that the ABI encoder for getTask() stays within Yul stack limits.
    ///         All fields are zero for tasks that have no evaluator assigned.
    struct TaskEvaluatorConfig {
        address evaluator;
        uint256 evaluatorStake;
        uint16 evaluatorFeeBps;
        /// @dev Rev025: at least minEvaluationWindowSecs whenever an evaluator is set.
        uint32 evaluationWindow;
        uint32 appealWindow;
        address disputeResolver;
    }

    /// @notice Auction configuration for a task. Stored separately from the core Task
    ///         struct. All fields are zero for non-auction tasks.
    struct TaskAuctionConfig {
        uint256 bidDeadline;
        uint256 maxPrice;
        bytes4 auctionSubtype;
        address lowestBidder;
        uint256 lowestBidPrice;
    }

    /// @notice Write-once informational fields that are never read by internal contract
    ///         logic. Separated from the core Task struct to keep the getTask() ABI
    ///         encoder within Yul stack limits under the coverage compiler.
    struct TaskMetadata {
        uint256 createdAt;
        uint256 claimedAt;
        bytes32 contentHash;
        string contentURI;
    }

    /// @notice Pitch-mode scheduling config. Zero for non-pitch tasks.
    struct TaskPitchConfig {
        uint256 pitchDeadline;
    }

    /// @notice Core task descriptor returned by getTask().
    ///         Write-once metadata lives in taskMetadata(); mode-specific extension
    ///         data lives in taskEvaluatorConfigs(), taskAuctionConfigs(), and
    ///         taskPitchConfigs(). This keeps the ABI encoder within Yul stack limits.
    struct Task {
        bytes32 id;
        address requester;
        address worker;
        TaskStatus status;
        bytes4 mode;
        uint256 reward;
        uint256 expiryTime;
        uint256 stakeAmount;
        uint16 feeBps;
        bytes32 deliverable;
        uint8 rating;
        address hookContract;
        // Rev014: the requester's stake requirement selected at creation time, distinct from
        // stakeAmount above (the worker's actual chosen stake, set later by claimTask). Recorded
        // here (and in TaskCreated) so it is chain-recoverable the same way reward/mode/expiryTime
        // already are.
        bool stakeRequired;
        uint16 stakeBps;
    }

    /// @notice Worker performance statistics.
    /// @dev Each rating is 0-100. avgRating = ratedTasks > 0 ? (totalStars * 10) / ratedTasks : 0, on the
    ///      0-1000 scale getAverageRating returns and a Proven campaign's minAvgRating uses.
    struct WorkerStats {
        uint256 completedTasks;
        uint256 ratedTasks;
        uint256 totalStars;
    }

    /// @notice Single bid record for English / Reverse-English auction tasks.
    struct Bid {
        address worker;
        uint256 price;
    }

    /// @notice Hook configuration passed to createTask (Rev008).
    ///         Packs hookContracts and hookData into one calldata pointer to stay
    ///         within the 16-slot Yul stack limit.
    struct HookConfig {
        address[] contracts;
        bytes data;
    }

    /// @notice Content and classification metadata passed to createTask.
    ///         Packs contentHash, contentURI, and tags into one calldata pointer
    ///         to reduce stack depth under the legacy coverage codegen.
    struct TaskContent {
        bytes32 contentHash;
        string contentURI;
        bytes32[] tags;
    }

    /// @notice Requester's stake requirement, passed to createTask (Rev014).
    ///         Packed into one calldata pointer, like HookConfig/TaskContent, to stay within
    ///         the Yul stack limit under the --ir-minimum coverage profile -- two loose scalar
    ///         parameters reproduced a "stack too deep" failure there even though the default
    ///         via_ir profile compiled them fine.
    struct StakeConfig {
        bool required;
        uint16 bps;
    }

    /// @notice The task's own shape, passed to createTask (Rev018): what is being paid, for how
    ///         long, under which mode, and the mode-specific deadlines.
    /// @dev Packed for the same reason as HookConfig/TaskContent/StakeConfig before it. These six
    ///      were the last loose scalars on createTask, and with the evaluator terms added they
    ///      pushed the function past what the --ir-minimum coverage codegen can allocate ("stack
    ///      too deep by 4 slots") even though the default via_ir profile compiled it. Grouping
    ///      them ends that pressure for good: createTask now takes five calldata pointers, and a
    ///      seventh task-shape field becomes a struct member rather than another signature change.
    /// @notice Rev025: who receives a forfeited worker stake.
    enum PenaltyTo {
        Requester,
        Protocol
    }

    /// @notice Rev025: whether a claimed worker may release the claim. Default resolves to Allowed.
    enum ReleaseAllowed {
        Default,
        Allowed,
        Disallowed
    }

    /// @notice Rev025: what a rejected delivery does to the rest of the escrow. Default resolves
    ///         per mode: Reopen on Claim and Pitch, Refund on Auction.
    enum RejectOutcome {
        Default,
        Reopen,
        Refund
    }

    /// @notice Rev025: a task's settlement terms, packed into one storage slot (32 of 32 bytes since
    ///         rev027).
    /// @dev A zero window term means the protocol default. releaseGraceBps, rejectFeeBps and
    ///      maxRevisions store the value plus one so that zero can mean "default" while "no
    ///      grace", "no fee" and "no revisions" stay expressible. version 0 means the task predates
    ///      rev025 and was terminal at the rev025 cut; createTask ignores the caller's version and
    ///      stores the current one (2 since rev027; tasks created before rev027 read 1).
    ///      acceptWindowSecs (rev027) is the reserved worker's accept window: 0 means the 72-hour
    ///      default on a task with a reserved worker, and must be 0 on any other task.
    struct TaskTerms {
        uint8 version;
        bool stakeRequired;
        uint16 stakeBps;
        PenaltyTo penaltyTo;
        uint32 reviewWindowSecs;
        uint32 decisionWindowSecs;
        uint32 reopenExtensionSecs;
        ReleaseAllowed releaseAllowed;
        uint16 releaseGraceBps;
        RejectOutcome rejectOutcome;
        uint16 rejectFeeBps;
        uint8 maxRevisions;
        uint32 resolutionWindowSecs;
        uint32 acceptWindowSecs;
    }

    /// @notice The rev025 TaskTerms encoding (terms version 1, without acceptWindowSecs), taken by
    ///         the createTask overload rev027 keeps routed so callers can move to the version 2
    ///         encoding after the cut rather than in lockstep with it.
    struct TaskTermsV1 {
        uint8 version;
        bool stakeRequired;
        uint16 stakeBps;
        PenaltyTo penaltyTo;
        uint32 reviewWindowSecs;
        uint32 decisionWindowSecs;
        uint32 reopenExtensionSecs;
        ReleaseAllowed releaseAllowed;
        uint16 releaseGraceBps;
        RejectOutcome rejectOutcome;
        uint16 rejectFeeBps;
        uint8 maxRevisions;
        uint32 resolutionWindowSecs;
    }

    /// @notice Rev025: per-task settlement clocks.
    /// @dev deliveredAt is zero when there is no undecided delivery. decisionStartAt was set
    ///      when a pre-rev025 task was normalized at the rev025 cut and, from rev030, when
    ///      evaluatorTimeout clears a Bounty or Benchmark evaluator; it is zero otherwise.
    struct TaskClock {
        uint64 deliveredAt;
        uint64 decisionStartAt;
        uint8 revisionsUsed;
        // Resubmission deadline of an open revision request; 0 when none is open. Once it passes
        // without a resubmission, the superseded delivery is back under review from this time.
        uint64 revisionDueAt;
    }

    /// @notice Rev025: owner-settable bounds on the terms a requester may choose. Every field
    ///         reads as its protocol default while zero; maxRejectFeeBps and maxRevisions store
    ///         the value plus one so a bound of zero is expressible.
    struct TermsBounds {
        uint32 minWindowSecs;
        uint32 maxWindowSecs;
        uint16 maxRejectFeeBps;
        uint8 maxRevisions;
    }

    /// @notice Rev025: owner-settable per-chain limits on what a task may carry. A zero field
    ///         reads as its default (10 tags, 8 hooks).
    struct TaskLimits {
        uint16 maxTags;
        uint8 maxHooks;
    }

    struct TaskConfig {
        uint256 reward;
        uint256 duration;
        bytes4 mode;
        uint256 pitchDeadline;
        uint256 bidDeadline;
        bytes4 auctionSubtype;
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    /// @notice Emitted when a trusted forwarder is added or removed.
    ///         Implementations using the forwarder pattern MUST emit this on every
    ///         setTrustedForwarder / removeTrustedForwarder call.
    event ForwarderUpdated(address indexed forwarder, bool trusted);

    /// @notice Emitted when a V1 hook contract was registered for a task (rev027 and earlier; no longer
    ///         emitted since rev028, where HookAttached replaced it).
    event HookRegistered(bytes32 indexed taskId, address hookContract);

    /// @notice Emitted when the V1 protocol default hook list was replaced (no longer emitted: rev030
    ///         removed setDefaultHooks).
    event DefaultHooksSet(address[] hooks);

    /// @notice Rev017: the protocol-level minimum appeal window changed. Emitted so a protocol
    ///         parameter can never move silently -- an admin-settable minimum is also an
    ///         admin-defeatable one, and this is the record of anyone exercising that.
    event MinAppealWindowUpdated(uint32 minAppealWindowSecs);

    /// @notice Rev024: the per-chain gas floor checked before a swallowed giveFeedback call
    ///         changed.
    event MinFeedbackGasUpdated(uint256 minFeedbackGas);

    /// @notice Rev026: the per-chain gas stipend forwarded to each hook call changed.
    event HookGasStipendUpdated(uint256 hookGasStipend);

    /// @notice Rev030: the per-chain cap on the winners one settlement may pay changed.
    event MaxSubmissionWinnersUpdated(uint16 maxSubmissionWinners);

    /// @notice Rev025: a task's settlement terms were recorded, at creation or on normalization
    ///         of a pre-rev025 task.
    event TaskTermsSet(bytes32 indexed taskId, TaskTerms terms);

    /// @notice Rev027: a Claim task was created with a reserved worker, who alone may claim it, up to
    ///         and including acceptBy. Emitted after TaskCreated.
    event TaskReserved(bytes32 indexed taskId, address indexed worker, uint256 acceptBy);

    /// @notice Rev027: the reserved worker declined; the task is Cancelled and refunded. Emitted
    ///         after TaskCancelled.
    event ReservationDeclined(bytes32 indexed taskId, address indexed worker);

    /// @notice Rev027: the accept-by time passed with the task unclaimed and refundExpired ended it.
    ///         Emitted after TaskExpired.
    event ReservationLapsed(bytes32 indexed taskId, address indexed worker);

    /// @notice Rev025: the requester rejected a delivery inside its review window.
    event DeliveryRejected(bytes32 indexed taskId, address indexed worker, uint256 rejectFee, uint256 stakeForfeited);

    /// @notice Rev025: a delivery's review window lapsed undecided and the worker was paid.
    event ReviewLapsed(bytes32 indexed taskId, address indexed worker);

    /// @notice Rev025: the claimed worker released the claim before delivery and expiry.
    event ClaimReleased(bytes32 indexed taskId, address indexed worker, uint256 penalty, uint256 returned);

    /// @notice Rev025: the requester asked for a revision of a delivery.
    event RevisionRequested(bytes32 indexed taskId, address indexed worker, uint8 revisionsUsed);

    /// @notice Rev025: a reopen or a revision request moved the task's expiryTime later.
    event TaskExpiryExtended(bytes32 indexed taskId, uint256 newExpiry);

    /// @notice Rev025: the owner changed the bounds on requester-chosen terms. Values are the
    ///         effective bounds, not the stored encodings.
    event TaskLimitsUpdated(uint16 maxTags, uint8 maxHooks);
    event TermsBoundsUpdated(uint32 minWindowSecs, uint32 maxWindowSecs, uint16 maxRejectFeeBps, uint8 maxRevisions);

    /// @notice Rev025: the owner changed the per-chain minimum evaluation window.
    event MinEvaluationWindowUpdated(uint32 minEvaluationWindowSecs);

    /// @notice Emitted when a V1 after-hook call failed. Failures were swallowed so a buggy
    ///         hook could not block fund recovery. Since rev030 nothing emits it; V2 hooks report
    ///         failures with HookCallFailedV2.
    event HookCallFailed(address indexed hook);

    /// @notice Emitted when a task is created and reward is escrowed.
    event TaskCreated(
        bytes32 indexed taskId,
        address indexed requester,
        uint256 reward,
        bytes4 indexed mode,
        uint256 expiryTime,
        bool stakeRequired,
        uint16 stakeBps
    );

    /// @notice Emitted when a task is completed and worker is paid.
    event TaskCompleted(
        bytes32 indexed taskId,
        address indexed requester,
        address indexed worker,
        uint256 workerPayment,
        uint256 platformFee
    );

    /// @notice Emitted when a worker submits work (deliverable hash anchored on-chain).
    event TaskSubmitted(bytes32 indexed taskId, address indexed worker, bytes32 deliverable);

    /// @notice Emitted when a requester rejects a worker's submission on a bounty or benchmark task.
    event SubmissionRejected(bytes32 indexed taskId, address indexed worker);

    /// @notice Emitted when a task expires and the reward is refunded.
    event TaskExpired(bytes32 indexed taskId, address indexed requester, uint256 refundAmount);

    /// @notice Emitted when a requester cancels an open task and receives a refund.
    event TaskCancelled(bytes32 indexed taskId, address indexed requester, uint256 refundAmount);

    /// @notice Emitted when a requester rates a completed task.
    event TaskRated(
        bytes32 indexed taskId,
        address indexed worker,
        uint8 rating,
        uint256 raterAgentId // ERC-8004 agent ID of the requester (0 if unregistered)
    );

    /// @notice Emitted when a Claim-mode task is claimed by a worker.
    event TaskClaimed(bytes32 indexed taskId, address indexed worker, uint256 stakeAmount);

    /// @notice Emitted when a Pitch/Benchmark-mode worker is selected.
    event TaskWorkerSelected(bytes32 indexed taskId, address indexed worker);

    /// @notice Emitted when a Claim-mode worker's stake is forfeited.
    event StakeForfeited(bytes32 indexed taskId, address indexed worker, uint256 stakeAmount);

    /// @notice Emitted when a Claim-mode worker's stake is returned on expiry.
    event StakeReturned(bytes32 indexed taskId, address indexed worker, uint256 stakeAmount);

    /// @notice Emitted when a forfeited task is reopened for new claims / pitches.
    event TaskReopened(bytes32 indexed taskId);

    /// @notice Emitted when a requester updates the reward or expiry of an open task.
    event TaskUpdated(bytes32 indexed taskId, uint256 newReward, uint256 newExpiryTime);

    /// @notice Emitted when a worker submits a bid for an English/Reverse-English auction.
    event BidSubmitted(bytes32 indexed taskId, address indexed worker, uint256 price);

    /// @notice Emitted when a worker accepts a Dutch/Reverse-Dutch clock-price auction.
    ///         Coexists with BidSubmitted + TaskWorkerSelected for backward indexer compatibility.
    event AuctionAccepted(bytes32 indexed taskId, address indexed worker, uint256 acceptedPrice);

    /// @notice Emitted when a worker anchors a pitch hash for a Pitch-mode task.
    event PitchSubmitted(bytes32 indexed taskId, address indexed worker, bytes32 pitchHash);

    /// @notice Emitted when a worker anchors a proof hash for a Benchmark-mode task.
    ///         proofType is keccak256(typeString); metricValue is a task-specific score.
    event ProofSubmitted(
        bytes32 indexed taskId, address indexed worker, bytes32 proofHash, bytes32 proofType, uint256 metricValue
    );

    /// @notice Emitted when the accepting worker address equals the task requester address.
    ///         No slashing — immutable signal for off-chain reputation indexers.
    event SelfAward(bytes32 indexed taskId, address indexed requester, address indexed worker);

    /// @notice Emitted at every bounty/benchmark terminal state to record requester behaviour.
    ///         event_: keccak256 of one of:
    ///           "completed"                   — task paid out
    ///           "cancelled_after_submissions" — requester cancelled after all submissions were rejected
    ///           "expired_no_action"           — task expired with no submissions ever
    ///           "expired_after_rejections"    — task expired after all submissions were rejected
    ///           "decision_deadline_lapsed"    — accepted after the decision deadline (emitted with "completed")
    ///           "requester_timeout"           — requesterTimeout refunded the task after the decision deadline
    ///                                           lapsed with live submissions (submissionCount is the live count)
    ///         submissionCount is 0 for cancelled/expired-after-rejection (rejectSubmission decrements
    ///         taskActiveSubmissionCount; the event_ field is the authoritative discriminator).
    event RequesterReputation(
        bytes32 indexed taskId,
        address indexed requester,
        bytes32 event_,
        uint256 reward,
        uint32 submissionCount,
        bool selfAward
    );

    // -------------------------------------------------------------------------
    // Required functions
    // -------------------------------------------------------------------------

    /// @notice Create a new task and escrow the reward.
    ///         The contract MUST generate the task ID as:
    ///         keccak256(abi.encode(block.chainid, address(this), requester, requesterNonce[requester]++))
    ///         The requester is read from the PGTR forwarder via _effectiveSender() / pgtrSender().
    ///         The USDC reward MUST be transferred to this contract by the forwarder before this call.
    /// @param config          Reward, duration, mode, and the mode-specific pitch/bid deadlines
    ///                        and auction subtype (Rev018).
    /// @param hookConfig      Hook contracts and per-task hookData (Rev008).
    /// @param content         Content hash, URI, and tags (packed to reduce stack depth).
    /// @param evaluatorConfig Evaluator terms applied in the same transaction (Rev018); the zero
    ///                        struct means the task has no evaluator. An implementation MUST
    ///                        apply these atomically with creation rather than expecting a
    ///                        following call, because the task is claimable as soon as this
    ///                        transaction mines and a separate assignment can lose that race.
    /// @param terms           Settlement terms (rev025), the stake requirement included.
    /// @return taskId         Contract-generated canonical task identifier
    function createTask(
        ITMPCore.TaskConfig calldata config,
        ITMPCore.HookConfig calldata hookConfig,
        ITMPCore.TaskContent calldata content,
        ITMPCore.TaskEvaluatorConfig calldata evaluatorConfig,
        ITMPCore.TaskTerms calldata terms
    ) external returns (bytes32 taskId);

    /// @notice Accept a worker's submission and release escrowed payment.
    ///         The requester is authenticated by the implementation's chosen mechanism.
    ///         Payment is atomic with status update (nonReentrant required).
    ///         For Bounty / Benchmark modes the deliverable must have been committed on-chain
    ///         by a prior submitWork call — the contract verifies the hash exists in
    ///         taskSubmissionHashes[taskId][worker]. Reverts SubmissionNotFound if not found.
    ///         For Claim / Pitch / Auction the deliverable was already written by submitWork;
    ///         the param is cross-checked against task.deliverable.
    /// @param taskId           Task identifier
    /// @param worker           Worker address to receive payment
    /// @param deliverable      Accepted deliverable hash; must have been committed by submitWork
    /// @param requesterAgentId ERC-8004 agentId of requester (0 if unknown); used for giveFeedback
    function acceptSubmission(bytes32 taskId, address worker, bytes32 deliverable, uint256 requesterAgentId) external;

    /// @notice Accept N submissions at once with explicit share basis points.
    ///         Valid for Bounty and Benchmark modes. Shares MUST sum to 10000; fee taken per pair.
    ///         workers[0] becomes task.worker; each worker's deliverable is resolved from the
    ///         latest entry in taskSubmissionHashes[taskId][worker]. Reverts SubmissionNotFound
    ///         if any winner has no prior submitWork call.
    ///         One TaskCompleted event MUST be emitted per (worker, share) pair.
    ///         Duplicate worker addresses are rejected (DuplicateAwardWorker); each winner appears once.
    ///         MUST revert for modes with a single locked worker.
    /// @param taskId           Task identifier
    /// @param workers          Recipient addresses (length >= 1)
    /// @param shares           Basis-point shares; MUST sum to 10000
    /// @param deliverables     Per-winner hash overrides; empty = auto-resolve each worker's latest
    /// @param requesterAgentId ERC-8004 agentId of requester (0 if unknown); used for giveFeedback
    function acceptSubmissions(
        bytes32 taskId,
        address[] calldata workers,
        uint16[] calldata shares,
        bytes32[] calldata deliverables,
        uint256 requesterAgentId
    ) external;

    /// @notice Reject a worker's submission on a Bounty or Benchmark task.
    ///         Once all active submissions are rejected, cancelTask becomes available.
    ///         Rev030: reverts EvaluatorDecides while the task has an evaluator; its timeout
    ///         clears the evaluator, after which the requester may reject again.
    /// @param taskId Task identifier
    /// @param worker Worker whose submission is being rejected
    function rejectSubmission(bytes32 taskId, address worker) external;

    /// @notice Record that a worker has submitted deliverable work.
    ///         The worker is authenticated by the implementation's chosen mechanism.
    ///         Anchors a content hash on-chain for tamper-evident audit trail.
    ///         State change is mode-dependent:
    ///           Bounty/Benchmark → emit-only (no deliverable write; multiple submissions allowed)
    ///           Claim/Pitch/Auction → write task.deliverable; no status change (worker already locked)
    /// @param taskId     Task identifier
    /// @param deliverable Content hash of the work artifact (keccak256, IPFS CID, or ZK commitment)
    function submitWork(bytes32 taskId, bytes32 deliverable) external;

    /// @notice Anchor a pitch hash on a Pitch-mode task before pitchDeadline.
    ///         pitchHash MUST be keccak256(abi.encode(taskId, worker, pitchText)).
    /// @param taskId    Task identifier
    /// @param pitchHash Domain-separated commitment over (taskId, worker, pitchText)
    function submitPitch(bytes32 taskId, bytes32 pitchHash) external;

    /// @notice Anchor a proof hash on a Benchmark-mode task.
    ///         proofHash MUST be keccak256(abi.encode(taskId, worker, proofData)).
    /// @param taskId      Task identifier
    /// @param proofHash   Domain-separated commitment over (taskId, worker, proofData)
    /// @param proofType   bytes32(keccak256(proofTypeString)) identifying the proof scheme
    /// @param metricValue Claimed numeric result of the benchmark
    function submitProof(bytes32 taskId, bytes32 proofHash, bytes32 proofType, uint256 metricValue) external;

    /// @notice Rate a completed task and record feedback via ERC-8004.
    ///         For Bounty / Benchmark a requester MAY rate each winner separately;
    ///         each (taskId, worker) pair can only be rated once.
    ///         For Claim / Pitch / Auction the worker MUST equal task.worker.
    /// @param taskId        Task identifier
    /// @param worker        Worker being rated
    /// @param rating        Score 0-100
    /// @param workerAgentId ERC-8004 agentId of worker (0 if unknown)
    /// @param raterAgentId  ERC-8004 agentId of the requester giving the rating (0 if unknown)
    /// @param feedbackURI   URI of off-chain feedback document
    /// @param feedbackHash  keccak256 of the feedback document
    function rateTask(
        bytes32 taskId,
        address worker,
        uint8 rating,
        uint256 workerAgentId,
        uint256 raterAgentId,
        string calldata feedbackURI,
        bytes32 feedbackHash
    ) external;

    /// @notice Refund escrowed reward to requester after expiry.
    ///         MUST bypass all hooks and extension contracts.
    ///         This is a normative security requirement — funds MUST always
    ///         be recoverable after expiry regardless of extension state.
    ///         For Bounty/Benchmark, emits RequesterReputation with event_ =
    ///         keccak256("expired_no_action") or keccak256("expired_after_rejections").
    /// @param taskId           Task identifier
    /// @param requesterAgentId ERC-8004 agentId of requester (0 if unknown); used for giveFeedback
    function refundExpired(bytes32 taskId, uint256 requesterAgentId) external;

    /// @notice Forfeit a claimed worker's stake and reopen the task for new claims.
    ///         Only callable by the requester. Task MUST be in Claimed status and
    ///         past expiry. The forfeited stake goes to the task's `penaltyTo` destination:
    ///         the requester (the project's pool for a project task) by default, or the
    ///         protocol; task returns to Open status.
    /// @param taskId Task identifier
    function forfeitAndReopen(bytes32 taskId) external;

    /// @notice Rev027: permissionless exit for a Bounty or Benchmark without an evaluator whose
    ///         decision window lapsed with live submissions. Refunds the escrow to the requester
    ///         and emits RequesterReputation with event_ keccak256("requester_timeout"). Winners
    ///         cannot be chosen permissionlessly, so the refund is the only neutral outcome.
    ///         Reverts DecisionWindowNotLapsed while the requester can still decide, or while the
    ///         task has an evaluator (rev030: evaluatorTimeout clears it and starts the window).
    /// @param taskId Task identifier
    function requesterTimeout(bytes32 taskId) external;

    /// @notice Get task details.
    /// @param taskId Task identifier
    /// @return Task info struct
    function getTask(bytes32 taskId) external view returns (Task memory);

    /// @notice Returns cumulative statistics for a worker address.
    /// @param worker Worker address
    function getWorkerStats(address worker) external view returns (WorkerStats memory);

    /// @notice Returns the current nonce used in task ID generation for a requester.
    ///         Callers MAY pre-compute the next task ID as:
    ///         keccak256(abi.encode(block.chainid, address(this), requester, requesterNonce(requester)))
    /// @param requester Requester address
    function requesterNonce(address requester) external view returns (uint256);

    /// @notice Bühlmann credibility of a worker's reputation (0–1000).
    ///         credibility = floor(ratedTasks / (ratedTasks + 10) * 1000)
    ///         Returns 0 for workers with no rated tasks.
    function getCredibility(address worker) external view returns (uint256);

    /// @notice Average rating for a worker scaled to 0–1000.
    ///         averageRating = totalStars * 10 / ratedTasks
    ///         Returns 0 for workers with no rated tasks.
    function getAverageRating(address worker) external view returns (uint256);
}
