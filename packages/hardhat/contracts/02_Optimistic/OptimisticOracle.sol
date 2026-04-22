// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

contract OptimisticOracle {
    ////////////////
    /// Enums //////
    ////////////////

    enum State {
        Invalid,
        Asserted,
        Proposed,
        Disputed,
        Settled,
        Expired
    }

    /////////////////
    /// Errors //////
    /////////////////

    error AssertionNotFound();
    error AssertionProposed();
    error InvalidValue();
    error InvalidTime();
    error ProposalDisputed();
    error NotProposedAssertion();
    error AlreadyClaimed();
    error AlreadySettled();
    error AwaitingDecider();
    error NotDisputedAssertion();
    error OnlyDecider();
    error OnlyOwner();
    error TransferFailed();

    //////////////////////
    /// State Variables //
    //////////////////////

    struct EventAssertion {
        address asserter;
        address proposer;
        address disputer;
        bool proposedOutcome;
        bool resolvedOutcome;
        uint256 reward;
        uint256 bond;
        uint256 startTime;
        uint256 endTime;
        bool claimed;
        address winner;
        string description;
    }

    uint256 public constant MINIMUM_ASSERTION_WINDOW = 3 minutes;
    uint256 public constant DISPUTE_WINDOW = 3 minutes;
    address public decider;
    address public owner;
    uint256 public nextAssertionId = 1;
    mapping(uint256 => EventAssertion) public assertions;

    ////////////////
    /// Events /////
    ////////////////

    event EventAsserted(uint256 assertionId, address asserter, string description, uint256 reward);
    event OutcomeProposed(uint256 assertionId, address proposer, bool outcome);
    event OutcomeDisputed(uint256 assertionId, address disputer);
    event AssertionSettled(uint256 assertionId, bool outcome, address winner);
    event DeciderUpdated(address oldDecider, address newDecider);
    event RewardClaimed(uint256 assertionId, address winner, uint256 amount);
    event RefundClaimed(uint256 assertionId, address asserter, uint256 amount);

    ///////////////////
    /// Modifiers /////
    ///////////////////

    /**
     * @notice Modifier to restrict function access to the designated decider
     * @dev Ensures only the decider can settle disputed assertions
     */
    modifier onlyDecider() {
        if (msg.sender != decider) revert OnlyDecider();
        _;
    }

    /**
     * @notice Modifier to restrict function access to the contract owner
     * @dev Ensures only the owner can update critical contract parameters
     */
    modifier onlyOwner() {
        if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    ///////////////////
    /// Constructor ///
    ///////////////////

    constructor(address _decider) {
        decider = _decider;
        owner = msg.sender;
    }

    ///////////////////
    /// Functions /////
    ///////////////////

    /**
     * @notice Updates the decider address (only contract owner)
     * @dev Changes the address authorized to settle disputed assertions.
     *      Emits DeciderUpdated event with old and new addresses.
     * @param _decider The new address that will act as decider for disputed assertions
     */
    function setDecider(address _decider) external onlyOwner {
        address oldDecider = address(decider);
        decider = _decider;
        emit DeciderUpdated(oldDecider, _decider);
    }

    /**
     * @notice Returns the complete assertion details for a given assertion ID
     * @dev Provides access to all fields of the EventAssertion struct
     * @param assertionId The unique identifier of the assertion to retrieve
     * @return The complete EventAssertion struct containing all assertion data
     */
    function getAssertion(uint256 assertionId) external view returns (EventAssertion memory) {
        return assertions[assertionId];
    }

    /**
     * @notice Creates a new assertion about an event with a true/false outcome
     * @dev Requires ETH payment as reward for correct proposers. Bond requirement is 2x the reward.
     *      Sets default timestamps if not provided. Validates timing requirements.
     * @param description Human-readable description of the event (e.g. "Did X happen by time Y?")
     * @param startTime When proposals can begin (0 for current block timestamp)
     * @param endTime When the assertion expires (0 for startTime + minimum window)
     * @return The unique assertion ID for the newly created assertion
     */
    function assertEvent(string memory description, uint256 startTime, uint256 endTime)
        external
        payable
        returns (uint256)
    {
        // ensure reward is greater than 0
        if (msg.value == 0) revert InvalidValue();

        // set startTime and accept 0 as current block timestamp
        startTime = startTime == 0 ? block.timestamp : startTime;

        // set endTime and accept 0
        endTime = endTime == 0 ? startTime + MINIMUM_ASSERTION_WINDOW : endTime;

        // validate that startTime is not in the past
        if (startTime < block.timestamp) revert InvalidTime();

        // validate that the time window given is greater than the MINIMUM_ASSERTION_WINDOW
        if (endTime - startTime < MINIMUM_ASSERTION_WINDOW) revert InvalidTime();

        // create new EventAssertion struct
        uint256 assertionId = nextAssertionId;
        assertions[assertionId] = EventAssertion({
            asserter: msg.sender,
            proposer: address(0),
            disputer: address(0),
            proposedOutcome: false,
            resolvedOutcome: false,
            reward: msg.value,
            bond: msg.value * 2,
            startTime: startTime,
            endTime: endTime,
            claimed: false,
            winner: address(0),
            description: description
        });

        // increment assertion ID for next assertion
        nextAssertionId++;

        // emit event
        emit EventAsserted(assertionId, msg.sender, description, msg.value);

        // return the assertion ID
        return assertionId;
    }

    /**
     * @notice Proposes the outcome (true or false) for an asserted event
     * @dev Requires bonding ETH equal to 2x the original reward. Sets dispute window deadline.
     *      Can only be called once per assertion and within the assertion time window.
     * @param assertionId The unique identifier of the assertion to propose an outcome for
     * @param outcome The proposed boolean outcome (true or false) for the event
     */
    function proposeOutcome(uint256 assertionId, bool outcome) external payable {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // check that the assertion exists
        if (assertion.asserter == address(0)) revert AssertionNotFound();

        // check that assertion has not been proposed yet
        if (assertion.proposer != address(0)) revert AssertionProposed();

        // validate timing constraints
        if (block.timestamp < assertion.startTime || block.timestamp > assertion.endTime) {
            revert InvalidTime();
        }

        // validate corect bond amount is provided
        if (msg.value != assertion.bond) revert InvalidValue();

        // update the assertion with the proposal
        assertion.proposer = msg.sender;
        assertion.proposedOutcome = outcome;

        // set endTime
        assertion.endTime = block.timestamp + DISPUTE_WINDOW;

        // emit event
        emit OutcomeProposed(assertionId, msg.sender, outcome);
    }

    /**
     * @notice Disputes a proposed outcome by bonding ETH
     * @dev Requires bonding ETH equal to the bond amount. Can only dispute once per assertion
     *      and must be within the dispute window after proposal.
     * @param assertionId The unique identifier of the assertion to dispute
     */
    function disputeOutcome(uint256 assertionId) external payable {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // check proposal exists
        if (assertion.proposer == address(0)) revert NotProposedAssertion();
        // check if proposal has not been disputed yet
        if (assertion.disputer != address(0)) revert ProposalDisputed();

        // validate to ensure endTime has not passed
        if (block.timestamp > assertion.endTime) revert InvalidTime();

        // ensure correct bond amount
        if (msg.value != assertion.bond) revert InvalidValue();

        // record address of the disputer
        assertion.disputer = msg.sender;

        // emit event
        emit OutcomeDisputed(assertionId, msg.sender);
    }

    /**
     * @notice Claims reward for undisputed assertions after dispute window expires
     * @dev Anyone can trigger this function. Transfers reward + bond to the proposer.
     *      Can only be called after dispute window has passed without disputes.
     * @param assertionId The unique identifier of the assertion to claim rewards for
     */
    function claimUndisputedReward(uint256 assertionId) external {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // check proposal exists
        if (assertion.proposer == address(0)) revert NotProposedAssertion();

        // check that no dispute has been raised
        if (assertion.disputer != address(0)) revert ProposalDisputed();

        // ensure current time is after the dispute endTime
        if (block.timestamp <= assertion.endTime) revert InvalidTime();

        // ensure reward has not been claimed
        if (assertion.claimed == true) revert AlreadyClaimed();

        // mark as claimed
        assertion.claimed = true;
        // set resolvedOutcome to the proposed outcome
        assertion.resolvedOutcome = assertion.proposedOutcome;
        // set the winner to the proposer
        assertion.winner = assertion.proposer;

        // // transfer reward to proposer
        // (bool rewardSuccess,) = payable(assertion.proposer).call{value: assertion.reward}("");
        // if (!rewardSuccess) revert TransferFailed();

        // // transfer proposer bond back to proposer
        // (bool bondSuccess,) = payable(assertion.proposer).call{value: assertion.bond}("");
        // if (!bondSuccess) revert TransferFailed();

        // transfer both reward and bond in one transfer - more efficient
        uint256 totalAmount = assertion.reward + assertion.bond;
        (bool success,) = payable(assertion.proposer).call{value: totalAmount}("");
        if (!success) revert TransferFailed();

        // emit event
        emit RewardClaimed(assertionId, assertion.proposer, totalAmount);
    }

    /**
     * @notice Claims reward for disputed assertions after decider settlement
     * @dev Anyone can trigger this function. Pays decider fee and transfers remaining rewards to winner.
     *      Can only be called after decider has settled the dispute.
     * @param assertionId The unique identifier of the disputed assertion to claim rewards for
     */
    function claimDisputedReward(uint256 assertionId) external {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // check proposal exists
        if (assertion.proposer == address(0)) revert NotProposedAssertion();

        // dispute must exist
        if (assertion.disputer == address(0)) revert NotDisputedAssertion();

        // winner must already have been set
        if (assertion.winner == address(0)) revert AwaitingDecider();

        // ensure reward has not already been claimed
        if (assertion.claimed) revert AlreadyClaimed();

        // set claimed to true
        assertion.claimed = true;

        // transfer loser's bond to the decider
        (bool deciderSuccess,) = payable(decider).call{value: assertion.bond}("");
        if (!deciderSuccess) revert TransferFailed();

        // transfer reward and bond to the winner
        uint256 totalAmount = assertion.reward + assertion.bond;
        (bool success,) = payable(assertion.winner).call{value: totalAmount}("");
        if (!success) revert TransferFailed();

        // emit event
        emit RewardClaimed(assertionId, assertion.winner, totalAmount);
    }

    /**
     * @notice Claims refund for assertions that receive no proposals before deadline
     * @dev Anyone can trigger this function. Returns the original reward to the asserter.
     *      Can only be called after assertion deadline has passed without any proposals.
     * @param assertionId The unique identifier of the expired assertion to claim refund for
     */
    function claimRefund(uint256 assertionId) external {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // check if proposer exists to prevent duplicate proposals
        if (assertion.proposer != address(0)) revert AssertionProposed();

        // ensure time is after assertion endTime
        if (block.timestamp <= assertion.endTime) revert InvalidTime();

        // ensure reward has not already been claimed
        if (assertion.claimed) revert AlreadyClaimed();

        // set claimed to true
        assertion.claimed = true;

        // refund reward to the asserter
        (bool success,) = payable(assertion.asserter).call{value: assertion.reward}("");
        if (!success) revert TransferFailed();

        // emit event
        emit RefundClaimed(assertionId, assertion.asserter, assertion.reward);
    }

    /**
     * @notice Resolves disputed assertions by determining the correct outcome (only decider)
     * @dev Sets the resolved outcome and determines winner based on proposal accuracy.
     * @param assertionId The unique identifier of the disputed assertion to settle
     * @param resolvedOutcome The decider's determination of the true outcome
     */
    function settleAssertion(uint256 assertionId, bool resolvedOutcome) external onlyDecider {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // ensure assertion has been proposed
        if (assertion.proposer == address(0)) revert NotProposedAssertion();

        // ensure assertion has been disputed
        if (assertion.disputer == address(0)) revert NotDisputedAssertion();

        // ensure winner has not already been set
        if (assertion.winner != address(0)) revert AlreadySettled();

        // set resolvedOutcome
        assertion.resolvedOutcome = resolvedOutcome;

        // set winner to either proposer or disputer
        assertion.winner =
            assertion.proposedOutcome == assertion.resolvedOutcome ? assertion.proposer : assertion.disputer;

        // emit event
        emit AssertionSettled(assertionId, resolvedOutcome, assertion.winner);
    }

    /**
     * @notice Returns the current state of an assertion based on its lifecycle stage
     * @dev Evaluates assertion progress through states: Invalid, Asserted, Proposed, Disputed, Settled, Expired
     * @param assertionId The unique identifier of the assertion to check state for
     * @return The current State enum value representing the assertion's status
     */
    function getState(uint256 assertionId) external view returns (State) {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // no assertion
        if (assertion.asserter == address(0)) return State.Invalid;

        // if there is a winner, it is settled
        if (assertion.winner != address(0)) return State.Settled;

        // if there is a dispute, it is disputed
        if (assertion.disputer != address(0)) return State.Disputed;

        // if not proposal yet, check if deadline has passed
        if (assertion.proposer == address(0)) {
            if (block.timestamp > assertion.endTime) return State.Expired;
            return State.Asserted;
        }

        // If no dispute and deadline passed, it's settled (can be claimed)
        if (block.timestamp > assertion.endTime) return State.Settled;

        // other it is proposed
        return State.Proposed;
    }

    /**
     * @notice Returns the final resolved outcome of a settled assertion
     * @dev For undisputed assertions, returns the proposed outcome after dispute window.
     *      For disputed assertions, returns the decider's resolved outcome.
     * @param assertionId The unique identifier of the assertion to get resolution for
     * @return The final boolean outcome of the assertion
     */
    function getResolution(uint256 assertionId) external view returns (bool) {
        // storage reference for EventAssertion struct
        EventAssertion storage assertion = assertions[assertionId];

        // revert if assertion does not exist
        if (assertion.asserter == address(0)) revert AssertionNotFound();

        // revert if no proposal was ever made
        if (assertion.proposer == address(0)) revert NotProposedAssertion();

        // check to see if anyone disputed and the dispute window has ended
        // check if anyone disputed
        if (assertion.disputer != address(0)) {
            // Someone disputed - check if dispute window has ended
            if (block.timestamp <= assertion.endTime + DISPUTE_WINDOW) {
                revert InvalidTime();
            }
            return assertion.resolvedOutcome;
        } else {
            // No one disputed - check if assertion window has ended
            if (block.timestamp <= assertion.endTime + DISPUTE_WINDOW) {
                revert InvalidTime();
            }
            return assertion.proposedOutcome;
        }
    }
}
