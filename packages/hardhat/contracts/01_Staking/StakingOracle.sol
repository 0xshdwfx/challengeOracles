// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import {ORA} from "./OracleToken.sol";
import {StatisticsUtils} from "../utils/StatisticsUtils.sol";

contract StakingOracle {
    using StatisticsUtils for uint256[];

    /////////////////
    /// Errors //////
    /////////////////

    error NodeNotRegistered();
    error InsufficientStake();
    error NodeAlreadyRegistered();
    error NoRewardsAvailable();
    error OnlyPastBucketsAllowed();
    error NodeAlreadySlashed();
    error AlreadyReportedInCurrentBucket();
    error NotDeviated();
    error WaitingPeriodNotOver();
    error InvalidPrice();
    error IndexOutOfBounds();
    error NodeNotAtGivenIndex();
    error TransferFailed();
    error MedianNotRecorded();
    error BucketMedianAlreadyRecorded();
    error NodeDidNotReport();

    //////////////////////
    /// State Variables //
    //////////////////////

    ORA public oracleToken;

    struct OracleNode {
        uint256 stakedAmount;
        uint256 lastReportedBucket;
        uint256 reportCount;
        uint256 claimedReportCount;
        uint256 firstBucket; // block when node registered
        bool active;
    }

    struct BlockBucket {
        mapping(address => bool) slashedOffenses;
        address[] reporters;
        uint256[] prices;
        uint256 medianPrice;
    }

    mapping(address => OracleNode) public nodes;
    mapping(uint256 => BlockBucket) public blockBuckets; // one bucket per 24 blocks
    address[] public nodeAddresses;

    uint256 public constant MINIMUM_STAKE = 100 ether;
    uint256 public constant BUCKET_WINDOW = 24; // 24 blocks
    uint256 public constant SLASHER_REWARD_PERCENTAGE = 10;
    uint256 public constant REWARD_PER_REPORT = 1 ether; // ORA Token reward per report
    uint256 public constant INACTIVITY_PENALTY = 1 ether;
    uint256 public constant MISREPORT_PENALTY = 100 ether;
    uint256 public constant MAX_DEVIATION_BPS = 1000; // 10% default threshold
    uint256 public constant WAITING_PERIOD = 2; // 2 buckets after last report before exit allowed

    ////////////////
    /// Events /////
    ////////////////

    event NodeRegistered(address indexed node, uint256 stakedAmount);
    event PriceReported(address indexed node, uint256 price, uint256 bucketNumber);
    event BucketMedianRecorded(uint256 indexed bucketNumber, uint256 medianPrice);
    event NodeSlashed(address indexed node, uint256 amount);
    event NodeRewarded(address indexed node, uint256 amount);
    event StakeAdded(address indexed node, uint256 amount);
    event NodeExited(address indexed node, uint256 amount);

    ///////////////////
    /// Modifiers /////
    ///////////////////

    /**
     * @notice Modifier to restrict function access to registered oracle nodes
     * @dev Checks if the sender has a registered node in the mapping
     */
    modifier onlyNode() {
        if (nodes[msg.sender].active == false) revert NodeNotRegistered();
        _;
    }

    ///////////////////
    /// Constructor ///
    ///////////////////

    constructor(address oraTokenAddress) {
        oracleToken = ORA(payable(oraTokenAddress));
    }

    ///////////////////
    /// Functions /////
    ///////////////////

    /**
     * @notice Registers a new oracle node with initial ORA token stake
     * @dev Creates a new OracleNode struct and adds the sender to the nodeAddresses array.
     *      Requires minimum stake amount and prevents duplicate registrations.
     */
    function registerNode(uint256 amount) public {
        // check to ensure user has minumum required ether to stake
        if (amount < MINIMUM_STAKE) revert InsufficientStake();
        // check to ensure node is not already registered
        if (nodes[msg.sender].stakedAmount != 0) revert NodeAlreadyRegistered();

        // transfer ORA from user to contract
        bool success = oracleToken.transferFrom(msg.sender, address(this), amount);
        if (!success) revert TransferFailed();

        // create new OracleNode
        nodes[msg.sender] = OracleNode({
            stakedAmount: amount,
            lastReportedBucket: 0,
            reportCount: 0,
            claimedReportCount: 0,
            firstBucket: getCurrentBucketNumber(),
            active: true
        });

        // add node address to nodeAddresses array
        nodeAddresses.push(msg.sender);

        // emit event
        emit NodeRegistered(msg.sender, amount);
    }

    /**
     * @notice Updates the price reported by an oracle node (only registered nodes)
     * @dev Updates the node's lastReportedBucket and price in that bucket. Requires sufficient stake.
     * @param price The new price value to report
     */
    function reportPrice(uint256 price) public onlyNode {
        // verify price is not zero
        if (price == 0) revert InvalidPrice();

        // verify node has sufficent effective stake
        if (getEffectiveStake(msg.sender) < MINIMUM_STAKE) revert InsufficientStake();

        // create reference to node's data in storage
        OracleNode storage node = nodes[msg.sender];

        // prevent reporting twice in the same bucket & update node's last reported bucket
        uint256 currentBucket = getCurrentBucketNumber();
        if (node.lastReportedBucket == currentBucket) revert AlreadyReportedInCurrentBucket();

        // create a reference to the current bucket's data
        BlockBucket storage bucket = blockBuckets[currentBucket];

        // store node's report - reporter and price
        // store the reporters address
        bucket.reporters.push(msg.sender);
        // store the price they reported
        bucket.prices.push(price);

        // update node's lastReportedBucket
        node.lastReportedBucket = currentBucket;

        // increment reportCount
        node.reportCount++;

        // emit event
        emit PriceReported(msg.sender, price, currentBucket);
    }

    /**
     * @notice Allows active and inactive nodes to claim accumulated ORA token rewards
     * @dev Calculates rewards based on time elapsed since last claim.
     */
    function claimReward() public {
        // create reference to node's data in storage
        OracleNode storage node = nodes[msg.sender];

        // calculate unclaimed reports - ie how many rewards they are owed
        uint256 reportsDelta = node.reportCount - node.claimedReportCount;
        // revert with error if difference between the two is 0
        if (reportsDelta == 0) revert NoRewardsAvailable();

        // update claimedReportCount count
        node.claimedReportCount = node.reportCount;

        // mint reward ORA tokens
        uint256 amount = reportsDelta * REWARD_PER_REPORT;
        oracleToken.mint(msg.sender, amount);

        // emit event
        emit NodeRewarded(msg.sender, amount);
    }

    /**
     * @notice Allows a registered node to increase its ORA token stake
     */
    function addStake(uint256 amount) public onlyNode {
        // check to ensure amount staked is not 0
        if (amount == 0) revert InsufficientStake();

        // transfer ORA from user to contract
        bool success = oracleToken.transferFrom(msg.sender, address(this), amount);
        if (!success) revert TransferFailed();

        // increment stakedAmount
        nodes[msg.sender].stakedAmount += amount;

        // emit event
        emit StakeAdded(msg.sender, amount);
    }

    /**
     * @notice Records the median price for a bucket once sufficient reports are available
     * @dev Anyone who uses the oracle's price feed can call this function to record the median price for a bucket.
     * @param bucketNumber The bucket number to finalize
     */
    function recordBucketMedian(uint256 bucketNumber) public {
        // create a reference to the bucket's data
        BlockBucket storage bucket = blockBuckets[bucketNumber];

        // add validation - revert if median price is already set
        if (bucket.medianPrice != 0) revert BucketMedianAlreadyRecorded();

        // ensure only past buckets are used
        uint256 currentBucket = getCurrentBucketNumber();
        if (bucketNumber >= currentBucket) revert OnlyPastBucketsAllowed();

        // calculate median
        // create memory copy of prices[]
        uint256[] memory prices = bucket.prices;
        // sort prices
        prices.sort();
        // store median price in the bucket
        bucket.medianPrice = prices.getMedian();

        // emit event
        emit BucketMedianRecorded(bucketNumber, bucket.medianPrice);
    }

    /**
     * @notice Slashes a node for giving a price that is deviated too far from the average
     * @param nodeToSlash The address of the node to slash
     * @param bucketNumber The bucket number to slash the node from
     * @param reportIndex The index of node in the prices and reporters arrays
     * @param nodeAddressesIndex The index of the node to slash in the nodeAddresses array
     */
    function slashNode(address nodeToSlash, uint256 bucketNumber, uint256 reportIndex, uint256 nodeAddressesIndex)
        public
    {
        // check if node exists and is active
        if (!nodes[nodeToSlash].active) revert NodeNotRegistered();

        // create storage reference for historical buckets
        BlockBucket storage bucket = blockBuckets[bucketNumber];

        // create storage reference for node's data
        OracleNode storage node = nodes[nodeToSlash];

        // ensure only past buckets are allowed
        uint256 currentBucket = getCurrentBucketNumber();
        if (currentBucket == bucketNumber) revert OnlyPastBucketsAllowed();

        // ensure bucket median is recorded
        if (bucket.medianPrice == 0) revert MedianNotRecorded();

        // check to ensure node has not already been slashed
        if (bucket.slashedOffenses[nodeToSlash]) revert NodeAlreadySlashed();

        // verify provided report Index and node Index are valid
        if (reportIndex >= bucket.reporters.length) revert IndexOutOfBounds();
        if (nodeToSlash != bucket.reporters[reportIndex]) revert NodeNotAtGivenIndex();

        // check if price deviation is less than MAX_DEVIATION_BPS
        uint256 reportedPrice = bucket.prices[reportIndex];
        if (reportedPrice == 0) revert NodeDidNotReport();
        if (!_checkPriceDeviated(reportedPrice, bucket.medianPrice)) revert NotDeviated();

        // calculate slashAmount based on how much stake the node has
        uint256 slashAmount = node.stakedAmount > MISREPORT_PENALTY ? MISREPORT_PENALTY : node.stakedAmount;
        // remove slashed amount from node's stake
        node.stakedAmount -= slashAmount;
        // remove node from nodeAddresses array if they have no stake left
        if (node.stakedAmount == 0) {
            _removeNode(nodeToSlash, nodeAddressesIndex);
            emit NodeExited(nodeToSlash, 0);
        }
        // mark node as slashed
        bucket.slashedOffenses[nodeToSlash] = true;

        // calculate reward for the slasher
        uint256 reward = (slashAmount * SLASHER_REWARD_PERCENTAGE) / 100;
        // transfer reward to the slasher
        bool transferTokens = oracleToken.transfer(msg.sender, reward);
        if (!transferTokens) revert TransferFailed();

        // emit event
        emit NodeSlashed(nodeToSlash, slashAmount);
    }

    /**
     * @notice Allows a registered node to exit the system and withdraw their stake
     * @dev Removes the node from the system and sends the stake to the node.
     *      Requires that the the initial waiting period has passed to ensure the
     *      node has been slashed if it reported a bad price before allowing it to exit.
     * @param index The index of the node to remove in nodeAddresses
     */
    function exitNode(uint256 index) public onlyNode {
        // create storage reference for node's data
        OracleNode storage node = nodes[msg.sender];

        // ensure waiting period has passed before node can exit
        if (node.lastReportedBucket + WAITING_PERIOD > getCurrentBucketNumber()) revert WaitingPeriodNotOver();

        // withdrawable stake after accounting for penalties
        uint256 withdrawableStake = getEffectiveStake(msg.sender);

        // set node stakeAmount to 0
        node.stakedAmount = 0;

        // mark node as inactive
        node.active = false;

        // remove the node using pop and swap - within _removeNode method
        _removeNode(msg.sender, index);

        // send the node it's stake
        bool success = oracleToken.transfer(msg.sender, withdrawableStake);
        if (!success) revert TransferFailed();

        // emit event
        emit NodeExited(msg.sender, withdrawableStake);
    }

    ////////////////////////
    /// View Functions /////
    ////////////////////////

    /**
     * @notice Returns the current bucket number
     * @dev Returns the current bucket number based on the block number
     * @return The current bucket number
     */
    function getCurrentBucketNumber() public view returns (uint256) {
        return (block.number / BUCKET_WINDOW) + 1;
    }

    /**
     * @notice Returns the list of registered oracle node addresses
     * @return Array of registered oracle node addresses
     */
    function getNodeAddresses() public view returns (address[] memory) {
        return nodeAddresses;
    }

    /**
     * @notice Returns the stored median price from the most recently completed bucket
     * @dev Requires that the median for the bucket be recorded via recordBucketMedian
     * @return The median price for the last finalized bucket
     */
    function getLatestPrice() public view returns (uint256) {
        // Get the bucket from one position back (most recent completed bucket)
        // and create a storage reference to it
        BlockBucket storage bucket = blockBuckets[getCurrentBucketNumber() - 1];

        // Check if the median price has been recorded for this bucket
        // If medianPrice is 0, bucket has not been finalised yet
        if (bucket.medianPrice == 0) revert MedianNotRecorded();

        // Return the median price stored in the bucket
        return bucket.medianPrice;
    }

    /**
     * @notice Returns the stored median price from a specified bucket
     * @param bucketNumber The bucket number to read the median price from
     * @return The median price stored for the bucket
     */
    function getPastPrice(uint256 bucketNumber) public view returns (uint256) {
        // create storage reference for historical buckets
        BlockBucket storage bucket = blockBuckets[bucketNumber];

        // verify that only historical buckets are used and revert if bucket is not finalised
        if (bucket.medianPrice == 0) revert MedianNotRecorded();

        // return the median price stored in the historical bucket
        return bucket.medianPrice;
    }

    /**
     * @notice Returns the price and slashed status of a node at a given bucket
     * @param nodeAddress The address of the node to get the data for
     * @param bucketNumber The bucket number to get the data from
     * @return price The price of the node at the specified bucket
     * @return slashed The slashed status of the node at the specified bucket
     */
    function getSlashedStatus(address nodeAddress, uint256 bucketNumber)
        public
        view
        returns (uint256 price, bool slashed)
    {
        // create a reference to the bucket's data
        BlockBucket storage bucket = blockBuckets[bucketNumber];

        // loop through reporters[] to match nodeAddress to prices and slashedOffenses
        for (uint256 i = 0; i < bucket.reporters.length; i++) {
            address reporter = bucket.reporters[i];

            // check if reporter matches nodeAddress
            if (reporter == nodeAddress) {
                price = bucket.prices[i];
                slashed = bucket.slashedOffenses[reporter];
                return (price, slashed);
            }
        }
    }

    /**
     * @notice Returns the effective stake accounting for inactivity penalties via missed buckets
     * @dev Effective stake = stakedAmount - (missedBuckets * INACTIVITY_PENALTY), floored at 0
     */
    function getEffectiveStake(address nodeAddress) public view returns (uint256) {
        OracleNode memory n = nodes[nodeAddress];
        if (!n.active) return 0;
        uint256 currentBucket = getCurrentBucketNumber();
        if (currentBucket == n.firstBucket) return n.stakedAmount;
        // Expected reports are only for fully completed buckets since registration (exclude current bucket)
        uint256 expectedReports = currentBucket - n.firstBucket;
        // Do not assume future reports; penalize only after a bucket has passed
        uint256 actualReportsCompleted = n.reportCount;
        // Exclude a report made in the current bucket from completed reports to avoid reducing past penalties
        if (n.lastReportedBucket == currentBucket && actualReportsCompleted > 0) {
            actualReportsCompleted -= 1;
        }
        if (actualReportsCompleted >= expectedReports) return n.stakedAmount; // no penalty if on target
        uint256 missed = expectedReports - actualReportsCompleted;
        uint256 penalty = missed * INACTIVITY_PENALTY;
        if (penalty > n.stakedAmount) return 0;
        return n.stakedAmount - penalty;
    }

    /**
     * @notice Returns the addresses of nodes in a bucket whose reported price deviates beyond the threshold
     * @param bucketNumber The bucket number to get the outliers from
     * @return Array of node addresses considered outliers
     */
    function getOutlierNodes(uint256 bucketNumber) public view returns (address[] memory) {
        // create a reference to the bucket's data
        BlockBucket storage bucket = blockBuckets[bucketNumber];

        // If medianPrice is 0, bucket has not been finalised yet
        if (bucket.medianPrice == 0) revert MedianNotRecorded();

        // storage variable for node outliers
        uint256 outlierNodeCount = 0;
        // loop through reporters[]
        for (uint256 i = 0; i < bucket.reporters.length; i++) {
            address reporter = bucket.reporters[i];

            // ignore nodes already marked slashed
            if (bucket.slashedOffenses[reporter]) continue;

            uint256 price = bucket.prices[i];
            uint256 medianPrice = bucket.medianPrice;
            bool outlier = _checkPriceDeviated(price, medianPrice);

            // check if _checkPriceDeviated returns true and then increment outlier count
            if (outlier) {
                outlierNodeCount++;
            }
        }

        // create array with exact size and fill it with outlierNodeCount
        address[] memory outlierNodes = new address[](outlierNodeCount);
        uint256 index = 0;

        // second pass to fill array with outlier addresses
        for (uint256 i = 0; i < bucket.reporters.length; i++) {
            address reporter = bucket.reporters[i];

            // ignore nodes already marked slashed
            if (bucket.slashedOffenses[reporter]) continue;

            uint256 price = bucket.prices[i];
            uint256 medianPrice = bucket.medianPrice;
            bool outlier = _checkPriceDeviated(price, medianPrice);

            // if _checkPriceDeviated is true fill outlierNodes array with outlier nodes
            if (outlier) {
                outlierNodes[index] = reporter;
                index++;
            }
        }

        return outlierNodes;
    }

    //////////////////////////
    /// Internal Functions ///
    //////////////////////////

    /**
     * @notice Removes a node from the nodeAddresses array
     * @param nodeAddress The address of the node to remove
     * @param index The index of the node to remove
     */
    function _removeNode(address nodeAddress, uint256 index) internal {
        // revert if index is invalid/out of bounds
        if (index >= nodeAddresses.length) revert IndexOutOfBounds();

        // revert if address at index does not match nodeAddress
        if (nodeAddresses[index] != nodeAddress) revert NodeNotAtGivenIndex();

        // swap the element at index with the last element
        nodeAddresses[index] = nodeAddresses[nodeAddresses.length - 1];

        // remove the last element
        nodeAddresses.pop();

        // update node's status to inactive
        nodes[nodeAddress].active = false;
    }

    /**
     * @notice Checks if the price deviation is greater than the threshold
     * @param reportedPrice The price reported by the node
     * @param medianPrice The average price of the bucket
     * @return True if the price deviation is greater than the threshold, false otherwise
     */
    function _checkPriceDeviated(uint256 reportedPrice, uint256 medianPrice) internal pure returns (bool) {
        // calculate absolute deviation
        uint256 deviation = reportedPrice > medianPrice ? reportedPrice - medianPrice : medianPrice - reportedPrice;
        // convert to Basis Points - BPS
        uint256 deviationBps = (deviation * 10_000) / medianPrice;
        // check if deviation exceeds maximum and return bool
        return deviationBps > MAX_DEVIATION_BPS;
    }
}
