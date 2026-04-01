//SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "./SimpleOracle.sol";
import {StatisticsUtils} from "../utils/StatisticsUtils.sol";

contract WhitelistOracle {
    using StatisticsUtils for uint256[];

    /////////////////
    /// Errors //////
    /////////////////

    error OnlyOwner();
    error IndexOutOfBounds();
    error NoOraclesAvailable();

    //////////////////////
    /// State Variables //
    //////////////////////

    address public owner;
    SimpleOracle[] public oracles;
    uint256 public constant STALE_DATA_WINDOW = 24 seconds;

    ////////////////
    /// Events /////
    ////////////////

    event OracleAdded(address oracleAddress, address oracleOwner);
    event OracleRemoved(address oracleAddress);

    ///////////////////
    /// Modifiers /////
    ///////////////////

    /**
     * @notice Modifier to restrict function access to the contract owner
     * @dev Currently disabled to make it easy for you to impersonate the owner
     */
    modifier onlyOwner() {
        // if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    ///////////////////
    /// Constructor ///
    ///////////////////

    constructor() {
        owner = msg.sender;
    }

    ///////////////////
    /// Functions /////
    ///////////////////

    /**
     * @notice Adds a new oracle to the whitelist by deploying a SimpleOracle contract (only contract owner)
     * @dev Creates a new SimpleOracle instance and adds it to the oracles array.
     * @param _owner The address that will own the newly created oracle and can update its price
     */
    function addOracle(address _owner) public onlyOwner {
        // create a new instance of the SimpleOracle contract
        SimpleOracle newOracle = new SimpleOracle(_owner);
        // convert the contract reference to its Ethereum address
        address oracleAddress = address(newOracle);
        // add the newly created instance to the array oracles
        oracles.push(newOracle);
        // emit the event
        emit OracleAdded(oracleAddress, _owner);
    }

    /**
     * @notice Removes an oracle from the whitelist by its array index (only contract owner)
     * @dev Uses swap-and-pop pattern for gas-efficient removal. Order is not preserved.
     *      Reverts with IndexOutOfBounds, if the provided index is >= oracles.length.
     * @param index The index of the oracle to remove from the oracles array
     */
    function removeOracle(uint256 index) public onlyOwner {
        // validate to ensure the provided index is within bounds
        if (index >= oracles.length) revert IndexOutOfBounds();

        // get the address of the oracle to be removed at the requried index
        address oracleAddress = address(oracles[index]);

        // swap the element at index with the last element
        oracles[index] = oracles[oracles.length - 1];

        // remove the last element
        oracles.pop();

        // emit event
        emit OracleRemoved(oracleAddress);
    }

    /**
     * @notice Returns the aggregated price from all active oracles using median calculation
     * @dev Filters oracles with timestamps older than STALE_DATA_WINDOW, then calculates median
     *      of remaining valid prices. Uses StatisticsUtils for sorting and median calculation.
     * @return The median price from all active oracles
     */
    function getPrice() public view returns (uint256) {
        // validate to check if oracles exist in the whitelist
        if (oracles.length == 0) revert NoOraclesAvailable();

        // first pass: count valid oracles and loop through each oracle
        uint256 validCount = 0;
        for (uint256 i = 0; i < oracles.length; i++) {
            SimpleOracle currentOracle = oracles[i];
            (, uint256 timestamp) = currentOracle.getPrice();

            // filter out stale prices
            if (block.timestamp - timestamp <= STALE_DATA_WINDOW) {
                validCount++;
            }
        }

        // second pass: collect fresh prices into properly sized array
        uint256[] memory freshPrices = new uint256[](validCount);
        uint256 index = 0;

        for (uint256 i = 0; i < oracles.length; i++) {
            SimpleOracle currentOracle = oracles[i];
            (uint256 price, uint256 timestamp) = currentOracle.getPrice();

            // Check if the timestamp is within the last STALE_DATA_WINDOW
            if (block.timestamp - timestamp <= STALE_DATA_WINDOW) {
                freshPrices[index] = price;
                index++;
            }
        }

        // sort prices
        StatisticsUtils.sort(freshPrices);
        // get median
        uint256 median = StatisticsUtils.getMedian(freshPrices);

        return median;
    }

    /**
     * @notice Returns the addresses of all oracles that have updated their price within the last STALE_DATA_WINDOW
     * @dev Iterates through all oracles and filters those with recent timestamps (within STALE_DATA_WINDOW).
     *      Uses a temporary array to collect active nodes, then creates a right-sized return array
     *      for gas optimization.
     * @return An array of addresses representing the currently active oracle contracts
     */
    function getActiveOracleNodes() public view returns (address[] memory) {
        // validate to check if oracles exist in the whitelist, if not return empty array
        if (oracles.length == 0) return new address[](0);

        // first pass: count valid oracles and loop through each oracle
        uint256 validCount = 0;
        for (uint256 i = 0; i < oracles.length; i++) {
            SimpleOracle currentOracle = oracles[i];
            (, uint256 timestamp) = currentOracle.getPrice();

            // filter out stale prices
            if (block.timestamp - timestamp <= STALE_DATA_WINDOW) {
                validCount++;
            }
        }

        // If no valid oracles, return empty array
        if (validCount == 0) {
            return new address[](0); // Return empty array
        }

        // second pass: collect valid oracle addresses
        address[] memory validAddresses = new address[](validCount);
        uint256 index = 0;

        for (uint256 i = 0; i < oracles.length; i++) {
            SimpleOracle currentOracle = oracles[i];
            (, uint256 timestamp) = currentOracle.getPrice();

            // Check if the timestamp is within the last STALE_DATA_WINDOW
            if (block.timestamp - timestamp <= STALE_DATA_WINDOW) {
                validAddresses[index] = address(currentOracle);
                index++;
            }
        }

        return validAddresses;
    }
}
