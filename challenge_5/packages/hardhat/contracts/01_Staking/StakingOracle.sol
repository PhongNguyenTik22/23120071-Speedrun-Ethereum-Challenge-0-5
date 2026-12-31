// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import { ORA } from "./OracleToken.sol";
import { StatisticsUtils } from "../utils/StatisticsUtils.sol";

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
        uint256 firstBucket; // bucket when node registered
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

    function registerNode(uint256 amount) public {
        if (nodes[msg.sender].active) revert NodeAlreadyRegistered();
        if (amount < MINIMUM_STAKE) revert InsufficientStake();
        if (!oracleToken.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();

        nodes[msg.sender] = OracleNode({
            stakedAmount: amount,
            lastReportedBucket: 0,
            reportCount: 0,
            claimedReportCount: 0,
            firstBucket: getCurrentBucketNumber(),
            active: true
        });
        nodeAddresses.push(msg.sender);

        emit NodeRegistered(msg.sender, amount);
    }

    function reportPrice(uint256 price) public onlyNode {
        if (price == 0) revert InvalidPrice();
        if (getEffectiveStake(msg.sender) < MINIMUM_STAKE) revert InsufficientStake();

        uint256 currentBucket = getCurrentBucketNumber();
        OracleNode storage node = nodes[msg.sender];
        if (node.lastReportedBucket == currentBucket) revert AlreadyReportedInCurrentBucket();

        node.lastReportedBucket = currentBucket;
        node.reportCount++;

        BlockBucket storage bucket = blockBuckets[currentBucket];
        bucket.reporters.push(msg.sender);
        bucket.prices.push(price);

        emit PriceReported(msg.sender, price, currentBucket);
    }

    function claimReward() public {
        OracleNode storage node = nodes[msg.sender];
        uint256 unclaimedReports = node.reportCount - node.claimedReportCount;
        if (unclaimedReports == 0) revert NoRewardsAvailable();

        node.claimedReportCount = node.reportCount;
        uint256 reward = unclaimedReports * REWARD_PER_REPORT;
        oracleToken.mint(msg.sender, reward);

        emit NodeRewarded(msg.sender, reward);
    }

    function addStake(uint256 amount) public onlyNode {
        if (amount == 0) revert InsufficientStake();
        if (!oracleToken.transferFrom(msg.sender, address(this), amount)) revert TransferFailed();

        nodes[msg.sender].stakedAmount += amount;
        emit StakeAdded(msg.sender, amount);
    }

    function recordBucketMedian(uint256 bucketNumber) public {
        if (bucketNumber >= getCurrentBucketNumber()) revert OnlyPastBucketsAllowed();

        BlockBucket storage bucket = blockBuckets[bucketNumber];
        if (bucket.medianPrice != 0) revert BucketMedianAlreadyRecorded();

        uint256[] memory pricesCopy = bucket.prices;
        if (pricesCopy.length == 0) revert MedianNotRecorded();

        pricesCopy.sort();
        uint256 median = pricesCopy.getMedian();
        bucket.medianPrice = median;

        emit BucketMedianRecorded(bucketNumber, median);
    }

    function slashNode(
        address nodeToSlash,
        uint256 bucketNumber,
        uint256 reportIndex,
        uint256 nodeAddressesIndex
    ) public {
        if (bucketNumber >= getCurrentBucketNumber()) revert OnlyPastBucketsAllowed();

        BlockBucket storage bucket = blockBuckets[bucketNumber];
        if (bucket.medianPrice == 0) revert MedianNotRecorded();
        if (bucket.slashedOffenses[nodeToSlash]) revert NodeAlreadySlashed();
        if (reportIndex >= bucket.reporters.length) revert IndexOutOfBounds();
        if (bucket.reporters[reportIndex] != nodeToSlash) revert NodeNotAtGivenIndex();

        uint256 reportedPrice = bucket.prices[reportIndex];
        if (!_checkPriceDeviated(reportedPrice, bucket.medianPrice)) revert NotDeviated();

        bucket.slashedOffenses[nodeToSlash] = true;

        OracleNode storage node = nodes[nodeToSlash];
        uint256 actualPenalty = node.stakedAmount < MISREPORT_PENALTY ? node.stakedAmount : MISREPORT_PENALTY;
        node.stakedAmount -= actualPenalty;

        if (node.stakedAmount == 0) {
            _removeNode(nodeToSlash, nodeAddressesIndex);
        }

        uint256 slasherReward = (actualPenalty * SLASHER_REWARD_PERCENTAGE) / 100;
        if (slasherReward > 0) {
            if (!oracleToken.transfer(msg.sender, slasherReward)) revert TransferFailed();
        }

        emit NodeSlashed(nodeToSlash, actualPenalty);
    }

    function exitNode(uint256 index) public onlyNode {
        OracleNode storage node = nodes[msg.sender];
        uint256 currentBucket = getCurrentBucketNumber();
        if (node.lastReportedBucket != 0 && currentBucket < node.lastReportedBucket + WAITING_PERIOD) {
            revert WaitingPeriodNotOver();
        }

        uint256 effectiveStake = getEffectiveStake(msg.sender);
        _removeNode(msg.sender, index);

        if (effectiveStake > 0) {
            if (!oracleToken.transfer(msg.sender, effectiveStake)) revert TransferFailed();
        }

        emit NodeExited(msg.sender, effectiveStake);
    }

    ////////////////////////
    /// View Functions /////
    ////////////////////////

    function getCurrentBucketNumber() public view returns (uint256) {
        return (block.number / BUCKET_WINDOW) + 1;
    }

    function getNodeAddresses() public view returns (address[] memory) {
        return nodeAddresses;
    }

    function getLatestPrice() public view returns (uint256) {
        uint256 currentBucket = getCurrentBucketNumber();
        if (currentBucket <= 1) revert MedianNotRecorded();
        uint256 median = blockBuckets[currentBucket - 1].medianPrice;
        if (median == 0) revert MedianNotRecorded();
        return median;
    }

    function getPastPrice(uint256 bucketNumber) public view returns (uint256) {
        uint256 median = blockBuckets[bucketNumber].medianPrice;
        if (median == 0) revert MedianNotRecorded();
        return median;
    }

    function getSlashedStatus(
        address nodeAddress,
        uint256 bucketNumber
    ) public view returns (uint256 price, bool slashed) {
        BlockBucket storage bucket = blockBuckets[bucketNumber];
        uint256 len = bucket.reporters.length;
        for (uint256 i = 0; i < len; i++) {
            if (bucket.reporters[i] == nodeAddress) {
                price = bucket.prices[i];
                break;
            }
        }
        slashed = bucket.slashedOffenses[nodeAddress];
    }

    function getEffectiveStake(address nodeAddress) public view returns (uint256) {
        OracleNode storage node = nodes[nodeAddress];
        if (!node.active) return 0;

        uint256 currentBucket = getCurrentBucketNumber();
        uint256 expectedReports = currentBucket > node.firstBucket ? currentBucket - node.firstBucket : 0;
        uint256 missedBuckets = expectedReports > node.reportCount ? expectedReports - node.reportCount : 0;
        uint256 penalty = missedBuckets * INACTIVITY_PENALTY;

        if (penalty >= node.stakedAmount) return 0;
        return node.stakedAmount - penalty;
    }

    function getOutlierNodes(uint256 bucketNumber) public view returns (address[] memory) {
        BlockBucket storage bucket = blockBuckets[bucketNumber];
        uint256 median = bucket.medianPrice;
        if (median == 0) revert MedianNotRecorded();

        uint256 len = bucket.reporters.length;
        address[] memory tempOutliers = new address[](len);
        uint256 count = 0;

        for (uint256 i = 0; i < len; i++) {
            if (_checkPriceDeviated(bucket.prices[i], median)) {
                tempOutliers[count] = bucket.reporters[i];
                count++;
            }
        }

        address[] memory outliers = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            outliers[i] = tempOutliers[i];
        }
        return outliers;
    }

    //////////////////////////
    /// Internal Functions ///
    //////////////////////////

    function _removeNode(address nodeAddress, uint256 index) internal {
        if (index >= nodeAddresses.length) revert IndexOutOfBounds();
        if (nodeAddresses[index] != nodeAddress) revert NodeNotAtGivenIndex();

        if (index != nodeAddresses.length - 1) {
            nodeAddresses[index] = nodeAddresses[nodeAddresses.length - 1];
        }
        nodeAddresses.pop();
        delete nodes[nodeAddress];
    }

    function _checkPriceDeviated(uint256 reportedPrice, uint256 medianPrice) internal pure returns (bool) {
        uint256 diff = reportedPrice > medianPrice ? reportedPrice - medianPrice : medianPrice - reportedPrice;
        return (diff * 10000) > (medianPrice * MAX_DEVIATION_BPS);
    }
}
