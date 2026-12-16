// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPriceFeed} from "./interfaces/IPriceFeed.sol";

/// @title CompositeFeed
/// @notice A Chainlink-shaped feed for a token that has no direct USD feed: the product of a token/base feed and a
///         base/USD feed, for example WBTC/BTC x BTC/USD. Immutable, no owner.
/// @dev Answers in the base/USD feed's decimals. Each input feed has its own maximum age, because the two
///      usually update on very different schedules; if either answer is older than its own limit, from the
///      future, or not positive, the answer is zero, which consumers reject. `updatedAt` is the older of the two
///      answers, so a consumer's own staleness check still applies on top. Round ids are returned as zero.
contract CompositeFeed is IPriceFeed {
    IPriceFeed public immutable TOKEN_TO_BASE;
    IPriceFeed public immutable BASE_TO_USD;
    uint256 public immutable TOKEN_TO_BASE_MAX_AGE;
    uint256 public immutable BASE_TO_USD_MAX_AGE;
    uint8 public immutable decimals;
    uint256 private immutable TOKEN_TO_BASE_UNIT;

    constructor(IPriceFeed tokenToBase, uint256 tokenToBaseMaxAge, IPriceFeed baseToUsd, uint256 baseToUsdMaxAge) {
        TOKEN_TO_BASE = tokenToBase;
        BASE_TO_USD = baseToUsd;
        TOKEN_TO_BASE_MAX_AGE = tokenToBaseMaxAge;
        BASE_TO_USD_MAX_AGE = baseToUsdMaxAge;
        decimals = baseToUsd.decimals();
        TOKEN_TO_BASE_UNIT = 10 ** tokenToBase.decimals();
    }

    function latestRoundData() external view returns (uint80, int256 answer, uint256, uint256 updatedAt, uint80) {
        // Round ids and start times say nothing the ages and the answers do not.
        // slither-disable-next-line unused-return
        (, int256 tokenToBase,, uint256 tokenUpdatedAt,) = TOKEN_TO_BASE.latestRoundData();
        // slither-disable-next-line unused-return
        (, int256 baseToUsd,, uint256 baseUpdatedAt,) = BASE_TO_USD.latestRoundData();
        updatedAt = tokenUpdatedAt < baseUpdatedAt ? tokenUpdatedAt : baseUpdatedAt;
        if (
            tokenToBase > 0 && baseToUsd > 0 && _fresh(tokenUpdatedAt, TOKEN_TO_BASE_MAX_AGE)
                && _fresh(baseUpdatedAt, BASE_TO_USD_MAX_AGE)
        ) {
            // forge-lint: disable-next-line(unsafe-typecast) both answers are positive and far below 2^127
            answer = int256(uint256(tokenToBase) * uint256(baseToUsd) / TOKEN_TO_BASE_UNIT);
        }
        return (0, answer, 0, updatedAt, 0);
    }

    function _fresh(uint256 updatedAt, uint256 maxAge) private view returns (bool) {
        return updatedAt <= block.timestamp && block.timestamp - updatedAt <= maxAge;
    }
}
