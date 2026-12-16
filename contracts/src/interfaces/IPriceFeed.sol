// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice The part of Chainlink's AggregatorV3Interface that this protocol reads.
interface IPriceFeed {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}
