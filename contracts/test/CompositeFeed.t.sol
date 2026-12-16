// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {CompositeFeed} from "../src/CompositeFeed.sol";
import {DCAOnchain} from "../src/DCAOnchain.sol";
import {MockERC20, MockFeed, MockExecutor} from "./mocks/Mocks.sol";

contract CompositeFeedTest is Test {
    MockFeed internal wbtcToBtc;
    MockFeed internal btcToUsd;
    CompositeFeed internal feed;

    function setUp() public {
        vm.warp(1_800_000_000);
        wbtcToBtc = new MockFeed(8, 0.998e8);
        btcToUsd = new MockFeed(8, 64_000e8);
        feed = new CompositeFeed(wbtcToBtc, 25 hours, btcToUsd, 2 hours);
    }

    function test_eachFeedIsHeldToItsOwnMaximumAge() public {
        // The slow feed may be a day old...
        wbtcToBtc.set(0.998e8, block.timestamp - 24 hours);
        (, int256 answer,,,) = feed.latestRoundData();
        assertEq(answer, 63_872e8);

        // ...but the fast one may not, even though a consumer would accept a day-old composite answer.
        btcToUsd.set(64_000e8, block.timestamp - 2 hours - 1);
        (, answer,,,) = feed.latestRoundData();
        assertEq(answer, 0);

        btcToUsd.set(64_000e8, block.timestamp);
        wbtcToBtc.set(0.998e8, block.timestamp - 25 hours - 1);
        (, answer,,,) = feed.latestRoundData();
        assertEq(answer, 0);

        wbtcToBtc.set(0.998e8, block.timestamp + 1); // an answer from the future is not trusted either
        (, answer,,,) = feed.latestRoundData();
        assertEq(answer, 0);
    }

    function test_answersTheProductInTheUsdFeedsDecimals() public view {
        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        assertEq(feed.decimals(), 8);
        assertEq(answer, 63_872e8);
        assertEq(updatedAt, block.timestamp);
    }

    function test_reportsTheOlderUpdateTime() public {
        wbtcToBtc.set(1e8, block.timestamp - 20 hours);
        (,,, uint256 updatedAt,) = feed.latestRoundData();
        assertEq(updatedAt, block.timestamp - 20 hours);

        btcToUsd.set(64_000e8, block.timestamp - 21 hours);
        (,,, updatedAt,) = feed.latestRoundData();
        assertEq(updatedAt, block.timestamp - 21 hours);
    }

    /// @dev Over any answers and ages: the product when both inputs are positive and fresh by
    ///      their own limits, zero otherwise, and always the older update time.
    function testFuzz_productOrNothing(int256 tokenToBase, int256 baseToUsd, uint256 tokenAge, uint256 baseAge) public {
        tokenToBase = bound(tokenToBase, -1e8, 2e8);
        baseToUsd = bound(baseToUsd, -1e8, 1_000_000e8);
        tokenAge = bound(tokenAge, 0, 2 days);
        baseAge = bound(baseAge, 0, 1 days);
        wbtcToBtc.set(tokenToBase, block.timestamp - tokenAge);
        btcToUsd.set(baseToUsd, block.timestamp - baseAge);

        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        bool valid = tokenToBase > 0 && baseToUsd > 0 && tokenAge <= 25 hours && baseAge <= 2 hours;
        assertEq(answer, valid ? tokenToBase * baseToUsd / 1e8 : int256(0));
        assertEq(updatedAt, block.timestamp - (tokenAge > baseAge ? tokenAge : baseAge));
    }

    function test_reportsZeroWhenEitherAnswerIsNotPositive() public {
        wbtcToBtc.set(0, block.timestamp);
        (, int256 answer,,,) = feed.latestRoundData();
        assertEq(answer, 0);

        wbtcToBtc.set(1e8, block.timestamp);
        btcToUsd.set(-1, block.timestamp);
        (, answer,,,) = feed.latestRoundData();
        assertEq(answer, 0);
    }

    function test_handlesDifferentInputDecimals() public {
        CompositeFeed mixed = new CompositeFeed(new MockFeed(18, 1e18), 1 days, new MockFeed(8, 64_000e8), 1 hours);
        (, int256 answer,,,) = mixed.latestRoundData();
        assertEq(answer, 64_000e8);
    }

    /// @dev A WBTC strategy priced through the composite feed: 100 USDC at $63,872 per WBTC, a 0.15% fee and no slippage.
    function test_pricesAnEightDecimalBuyTokenInDCAOnchain() public {
        DCAOnchain dca = new DCAOnchain();
        MockERC20 usdc = new MockERC20("USDC", 6);
        MockERC20 wbtc = new MockERC20("WBTC", 8);
        MockExecutor keeper = new MockExecutor(dca, wbtc);
        address owner = makeAddr("owner");

        DCAOnchain.Strategy memory s;
        s.feeBps = 15;
        s.owner = owner;
        s.amount = 100e6;
        s.executor = address(keeper);
        s.nextExecution = uint40(block.timestamp);
        s.period = 1 days;
        s.sellToken = address(usdc);
        s.sellMaxAge = 1 days;
        s.buyToken = address(wbtc);
        s.buyMaxAge = 1 days;
        s.sellFeed = address(new MockFeed(8, 1e8));
        s.buyFeed = address(feed);
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);

        // The 99.85 USDC left after the 0.15% fee: 99.85 / 63,872 WBTC = 0.00156328... WBTC, rounded up to 156,329 satoshi.
        assertEq(dca.minAmountOut(id), 156_329);
    }
}
