// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, Vm} from "forge-std/Test.sol";
import {StrategySpender} from "../src/StrategySpender.sol";
import {IDCAExecutor} from "../src/interfaces/IDCAExecutor.sol";
import {DCAOnchain} from "../src/DCAOnchain.sol";
import {MockERC20, MockFeed, MockExecutor} from "./mocks/Mocks.sol";
import {LedgerEntry, MockElasticToken, MockShareToken, SharedLedger} from "./mocks/OddTokens.sol";

contract DCAOnchainTest is Test {
    uint256 internal constant START = 1_800_000_000;
    uint32 internal constant DAY = 1 days;
    uint96 internal constant AMOUNT = 100e6; // 100 USDC
    uint256 internal constant FEE_BPS = 15;
    uint256 internal constant NET = AMOUNT - AMOUNT * FEE_BPS / 10_000;
    // The 99.85 USDC left after the fee, at $2,000 per ETH; the floor is 1% below that.
    uint256 internal constant FAIR_OUT = NET * 1e12 / 2_000;
    uint256 internal constant MIN_OUT = FAIR_OUT * 9_900 / 10_000;

    DCAOnchain internal dca;
    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockFeed internal usdcFeed;
    MockFeed internal ethFeed;
    MockExecutor internal keeper;
    address internal owner = makeAddr("owner");

    event StrategyCreated(uint256 indexed id, address indexed owner, DCAOnchain.Strategy strategy, address spender);
    event Executed(uint256 indexed id, address indexed executor, uint256 amountIn, uint256 amountOut);
    event FeesClaimed(address indexed token, address indexed recipient, uint256 amount);

    function setUp() public {
        vm.warp(START);
        dca = new DCAOnchain();
        usdc = new MockERC20("USDC", 6);
        weth = new MockERC20("WETH", 18);
        usdcFeed = new MockFeed(8, 1e8);
        ethFeed = new MockFeed(8, 2_000e8);
        keeper = new MockExecutor(dca, weth);
        weth.mint(address(keeper), 100 ether);
        usdc.mint(owner, 10_000e6);
        vm.prank(owner);
        usdc.approve(address(dca), type(uint256).max);
    }

    function _strategy() internal view returns (DCAOnchain.Strategy memory s) {
        s.owner = owner;
        s.amount = AMOUNT;
        s.executor = address(keeper);
        s.nextExecution = uint40(START);
        s.period = DAY;
        s.maxSlippageBps = 100;
        s.sellToken = address(usdc);
        s.sellMaxAge = 1 days;
        s.buyToken = address(weth);
        s.buyMaxAge = 1 hours;
        s.sellFeed = address(usdcFeed);
        s.buyFeed = address(ethFeed);
        s.feeBps = uint16(FEE_BPS);
    }

    uint256 internal nonce;

    function _approve(uint256 id) internal {
        address spender = dca.spenderOf(id);
        vm.prank(owner);
        usdc.approve(spender, type(uint256).max);
    }

    function _create() internal returns (uint256 id) {
        vm.prank(owner);
        id = dca.createStrategy(_strategy(), nonce++);
        _approve(id);
    }

    // ---------------------------------------------------------------- creation

    function test_createStrategy_storesTheStrategyAndEmits() public {
        vm.expectEmit(address(dca));
        emit StrategyCreated(0, owner, _strategy(), dca.predictSpender(_strategy(), 0));
        uint256 id = _create();

        assertEq(id, 0);
        assertEq(dca.strategyCount(), 1);
        DCAOnchain.Strategy memory s = dca.getStrategy(id);
        assertEq(s.owner, owner);
        assertEq(s.amount, AMOUNT);
        assertEq(s.nextExecution, START);
        assertEq(dca.minAmountOut(id), MIN_OUT);
    }

    function test_createStrategy_rejectsInvalidFields() public {
        DCAOnchain.Strategy memory s;

        s = _strategy();
        vm.expectRevert(DCAOnchain.InvalidStrategy.selector);
        dca.createStrategy(s, 0); // caller is not the owner

        s = _strategy();
        s.amount = 0;
        _expectInvalid(s);

        s = _strategy();
        s.period = 0;
        _expectInvalid(s);

        s = _strategy();
        s.paused = true;
        _expectInvalid(s);

        s = _strategy();
        s.maxSlippageBps = uint16(dca.MAX_SLIPPAGE_BPS() + 1);
        _expectInvalid(s);

        s = _strategy();
        s.buyToken = address(usdc);
        _expectInvalid(s);
    }

    /// @dev 2,995.50 USDC net at $1,000 per whole unit of a zero-decimal token and a 1 bp border is 2.9952 units.
    ///      Rounded up the floor is 3, so an executor cannot deliver fewer units and keep the difference.
    function test_createStrategy_floorRoundsUpForACoarseUnit() public {
        DCAOnchain.Strategy memory s = _strategy();
        s.amount = 3_000e6;
        s.maxSlippageBps = 1;
        s.buyToken = address(new MockERC20("coarse", 0));
        s.buyFeed = address(new MockFeed(8, 1_000e8));
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        assertEq(dca.minAmountOut(id), 3);
    }

    /// @dev 50 of an 18-decimal token at $3,000, both feeds with 18 decimals: 74.8875 WETH at $2,000, less 1%.
    function test_createStrategy_floorDoesNotOverflowWithEighteenDecimalFeeds() public {
        DCAOnchain.Strategy memory s = _strategy();
        s.amount = 50e18;
        s.sellToken = address(new MockERC20("sell", 18));
        s.sellFeed = address(new MockFeed(18, 3_000e18));
        s.buyFeed = address(new MockFeed(18, 2_000e18));
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        assertEq(dca.minAmountOut(id), 74.138625e18);
    }

    /// @dev The floor exactly: the least whole amount at or above the fair amount of the net input less the border, with
    ///      token and feed decimals all varied independently. Checked by cross-multiplication, without `mulDiv`.
    function testFuzz_floorIsTheFairAmountLessTheBorderRoundedUp(
        uint96 amount,
        uint64 buyPrice,
        uint8 buyDecimals,
        uint8 sellFeedDecimals,
        uint8 buyFeedDecimals,
        uint16 bps
    ) public {
        DCAOnchain.Strategy memory s = _strategy();
        s.amount = uint96(bound(amount, 1, 1e15));
        s.maxSlippageBps = uint16(bound(bps, 0, 300));
        buyDecimals = uint8(bound(buyDecimals, 0, 18));
        sellFeedDecimals = uint8(bound(sellFeedDecimals, 0, 18));
        buyFeedDecimals = uint8(bound(buyFeedDecimals, 0, 18));
        s.buyToken = address(new MockERC20("buy", buyDecimals));
        s.sellFeed = address(new MockFeed(sellFeedDecimals, int256(10 ** uint256(sellFeedDecimals))));
        s.buyFeed = address(new MockFeed(buyFeedDecimals, int256(bound(buyPrice, 1, type(uint64).max))));
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);

        uint256 fairTimesDen = (s.amount - uint256(s.amount) * FEE_BPS / 10_000) * 10 ** uint256(sellFeedDecimals) * 10
            ** (uint256(buyDecimals) + buyFeedDecimals) * (10_000 - s.maxSlippageBps);
        uint256 den = uint256(MockFeed(s.buyFeed).answer()) * 10 ** (6 + uint256(sellFeedDecimals)) * 10_000;
        uint256 floor = dca.minAmountOut(id);
        assertGe(floor * den, fairTimesDen, "below the fair amount less the border");
        assertLt((floor - 1) * den, fairTimesDen, "more than one unit above it");
    }

    /// @dev An 8-decimal sell feed against an 18-decimal buy feed: each price is scaled by its own feed's decimals.
    function test_createStrategy_floorScalesEachFeedByItsOwnDecimals() public {
        DCAOnchain.Strategy memory s = _strategy();
        s.buyFeed = address(new MockFeed(18, 2_000e18));
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        assertEq(dca.minAmountOut(id), MIN_OUT);
    }

    /// @dev A product wider than 256 bits whose division leaves a remainder: 50 tokens at $3,000, bought at
    ///      $2,001.70 less 1 bp, is just under 74.816417295298995854 WETH and rounds up to it. Computed outside Solidity.
    function test_createStrategy_floorRoundsUpAWideProductWithARemainder() public {
        DCAOnchain.Strategy memory s = _strategy();
        s.amount = 50e18;
        s.maxSlippageBps = 1;
        s.sellToken = address(new MockERC20("sell", 18));
        s.sellFeed = address(new MockFeed(18, 3_000e18));
        s.buyFeed = address(new MockFeed(18, 2_001.7e18));
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        assertEq(dca.minAmountOut(id), 74_816_417_295_298_995_854);
    }

    function test_createStrategy_rejectsATokenWithoutCode() public {
        DCAOnchain.Strategy memory s = _strategy();
        s.buyToken = makeAddr("notAToken");
        vm.prank(owner);
        vm.expectRevert();
        dca.createStrategy(s, 0);
    }

    function _expectInvalid(DCAOnchain.Strategy memory s) internal {
        uint256 n = dca.ownerNonce(owner);
        vm.prank(owner);
        vm.expectRevert(DCAOnchain.InvalidStrategy.selector);
        dca.createStrategy(s, n);
    }

    function test_createStrategy_rejectsAStaleOrBrokenFeed() public {
        ethFeed.set(2_000e8, START - 1 hours - 1);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.StalePrice.selector, address(ethFeed)));
        dca.createStrategy(_strategy(), 0);

        ethFeed.set(0, START);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.StalePrice.selector, address(ethFeed)));
        dca.createStrategy(_strategy(), 0);

        ethFeed.set(2_000e8, START + 1); // an answer from the future is not trusted either
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.StalePrice.selector, address(ethFeed)));
        dca.createStrategy(_strategy(), 0);
    }

    // ---------------------------------------------------------------- execution

    function test_execute_movesExactlyAmountAndForwardsTheWholeDelivery() public {
        uint256 id = _create();
        keeper.configure(0.001 ether, 0);

        vm.expectEmit(address(dca));
        emit Executed(id, address(keeper), AMOUNT, MIN_OUT + 0.001 ether);
        uint256 out = keeper.run(id, "route");

        assertEq(out, MIN_OUT + 0.001 ether);
        assertEq(weth.balanceOf(owner), out, "owner receives all of it");
        assertEq(weth.balanceOf(address(dca)), 0, "nothing stays behind");
        assertEq(usdc.balanceOf(owner), 10_000e6 - AMOUNT);
        assertEq(usdc.balanceOf(address(keeper)), NET, "the executor receives one buy's amount less the fee");
        assertEq(usdc.balanceOf(address(dca)), AMOUNT - NET, "the fee stays in the core");
        assertEq(keeper.lastMinAmountOut(), MIN_OUT);
        assertEq(keeper.lastData(), "route");
        assertEq(dca.getStrategy(id).nextExecution, START + DAY);
    }

    function test_execute_revertsBeforeTheSlotOpens() public {
        uint256 id = _create();
        keeper.run(id, "");
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.NotDue.selector, START + DAY));
        keeper.run(id, "");

        vm.warp(START + DAY - 1);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.NotDue.selector, START + DAY));
        keeper.run(id, "");
    }

    function test_execute_skipsMissedSlotsWithoutBunchingThem() public {
        uint256 id = _create();
        vm.warp(START + 2 * DAY + 12 hours);
        _refreshFeeds();

        keeper.run(id, "");

        assertEq(dca.getStrategy(id).nextExecution, START + 3 * DAY, "next slot of the original grid");
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.NotDue.selector, START + 3 * DAY));
        keeper.run(id, "");
    }

    function test_execute_onlyTheNamedExecutor() public {
        uint256 id = _create();
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(DCAOnchain.NotExecutor.selector);
        dca.execute(id, "");
    }

    function test_execute_anyoneWhenNoExecutorIsNamed() public {
        DCAOnchain.Strategy memory s = _strategy();
        s.executor = address(0);
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        _approve(id);

        MockExecutor other = new MockExecutor(dca, weth);
        weth.mint(address(other), 1 ether);
        assertEq(other.run(id, ""), MIN_OUT);
    }

    function test_execute_revertsOnShortDeliveryAndRollsEverythingBack() public {
        uint256 id = _create();
        keeper.configure(0, 1);

        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InsufficientOutput.selector, MIN_OUT - 1, MIN_OUT));
        keeper.run(id, "");

        assertEq(usdc.balanceOf(owner), 10_000e6);
        assertEq(dca.getStrategy(id).nextExecution, START, "the slot is still open");
    }

    function test_execute_aDonationCannotStandInForDelivery() public {
        uint256 id = _create();
        weth.mint(address(dca), 1 ether);
        keeper.configure(0, MIN_OUT);

        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InsufficientOutput.selector, 0, MIN_OUT));
        keeper.run(id, "");
    }

    function test_execute_blocksANestedBuy() public {
        uint256 first = _create();
        uint256 second = _create();
        keeper.setReenter(second);

        vm.expectRevert(DCAOnchain.Reentrancy.selector);
        keeper.run(first, "");
    }

    function test_execute_refusesAStalePrice() public {
        uint256 id = _create();
        vm.warp(START + 1 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.StalePrice.selector, address(ethFeed)));
        keeper.run(id, "");
    }

    function test_execute_refusesAStaleSellPrice() public {
        uint256 id = _create();
        vm.warp(START + 1 hours);
        ethFeed.set(2_000e8, block.timestamp);
        usdcFeed.set(1e8, block.timestamp - 1 days - 1);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.StalePrice.selector, address(usdcFeed)));
        keeper.run(id, "");
    }

    function test_execute_rejectsATokenThatReturnsFalse() public {
        uint256 id = _create();
        usdc.setReturnsFalse(true);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(usdc)));
        keeper.run(id, "");
    }

    function test_execute_takesTheAmountSetByTheLatestUpdate() public {
        uint256 id = _create();
        vm.prank(owner);
        dca.update(id, 50e6, DAY, 100, address(keeper));

        keeper.run(id, "");
        assertEq(usdc.balanceOf(owner), 10_000e6 - 50e6);
        assertEq(weth.balanceOf(owner), MIN_OUT / 2, "half the amount, half the floor");
    }

    function test_execute_needsOneUnitWhenTheAmountBuysLessAfterAnUpdate() public {
        // A token priced at $1e14: 100 USDC still buys 1e6 of its smallest units, one USDC unit buys a hundredth.
        DCAOnchain.Strategy memory s = _strategy();
        s.buyFeed = address(new MockFeed(8, 1e22));
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        _approve(id);
        vm.prank(owner);
        dca.update(id, 1, DAY, 100, address(keeper));
        assertEq(dca.minAmountOut(id), 1, "the floor rounds up, never to zero");
        keeper.configure(0, 1);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InsufficientOutput.selector, 0, 1));
        keeper.run(id, "");
    }

    function test_execute_stopsWhenTheAllowanceIsRevoked() public {
        uint256 id = _create();
        address spender = dca.spenderOf(id);
        vm.prank(owner);
        usdc.approve(spender, 0);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(usdc)));
        keeper.run(id, "");
    }

    function test_execute_acceptsATokenThatReturnsNothing() public {
        uint256 id = _create();
        usdc.setReturnsNothing(true);
        weth.setReturnsNothing(true);
        assertEq(keeper.run(id, ""), MIN_OUT);
        assertEq(weth.balanceOf(owner), MIN_OUT);
    }

    function test_execute_unknownStrategy() public {
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.UnknownStrategy.selector, 7));
        keeper.run(7, "");
    }

    // ---------------------------------------------------------------- owner controls

    function test_pauseAndResume() public {
        uint256 id = _create();
        vm.prank(owner);
        dca.pause(id);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.StrategyIsPaused.selector, id));
        keeper.run(id, "");

        vm.warp(START + 3 * DAY + 1);
        _refreshFeeds();
        vm.prank(owner);
        dca.resume(id);
        keeper.run(id, "");
        assertEq(dca.getStrategy(id).nextExecution, START + 4 * DAY, "slots passed while paused are dropped");
    }

    function test_update_changesOnlyTheOwnerFields() public {
        uint256 id = _create();
        address newExecutor = makeAddr("newExecutor");
        vm.prank(owner);
        dca.update(id, 50e6, 7 days, 200, newExecutor);

        DCAOnchain.Strategy memory s = dca.getStrategy(id);
        assertEq(s.amount, 50e6);
        assertEq(s.period, 7 days);
        assertEq(s.maxSlippageBps, 200);
        assertEq(s.executor, newExecutor);
        assertEq(s.nextExecution, START, "the grid keeps its next slot");
    }

    function test_update_rejectsInvalidValues() public {
        uint256 id = _create();
        vm.startPrank(owner);
        vm.expectRevert(DCAOnchain.InvalidStrategy.selector);
        dca.update(id, 0, DAY, 100, address(keeper));
        vm.expectRevert(DCAOnchain.InvalidStrategy.selector);
        dca.update(id, AMOUNT, 0, 100, address(keeper));
        vm.expectRevert(DCAOnchain.InvalidStrategy.selector);
        dca.update(id, AMOUNT, DAY, 1_001, address(keeper));
        vm.stopPrank();
    }

    function test_ownerControls_rejectEveryoneElse() public {
        uint256 id = _create();
        vm.startPrank(address(keeper));
        vm.expectRevert(DCAOnchain.NotOwner.selector);
        dca.update(id, AMOUNT, DAY, 100, address(keeper));
        vm.expectRevert(DCAOnchain.NotOwner.selector);
        dca.pause(id);
        vm.expectRevert(DCAOnchain.NotOwner.selector);
        dca.resume(id);
        vm.expectRevert(DCAOnchain.NotOwner.selector);
        dca.cancel(id);
        vm.stopPrank();
    }

    function test_cancel_removesTheStrategy() public {
        uint256 id = _create();
        vm.prank(owner);
        dca.cancel(id);
        assertEq(dca.getStrategy(id).owner, address(0));
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.UnknownStrategy.selector, id));
        keeper.run(id, "");
    }

    // ---------------------------------------------------------------- schedule properties

    /// @dev Whenever a buy runs, the next slot is on the original grid, in the future, at most one period away,
    ///      and the same slot cannot be bought again.
    function testFuzz_schedule_staysOnTheGrid(uint32 period, uint32 delay) public {
        period = uint32(bound(period, 15 minutes, 365 days));
        DCAOnchain.Strategy memory s = _strategy();
        s.period = period;
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        _approve(id);

        vm.warp(START + delay);
        _refreshFeeds();
        keeper.run(id, "");

        uint256 next = dca.getStrategy(id).nextExecution;
        assertGt(next, block.timestamp);
        assertLe(next - block.timestamp, period);
        assertEq((next - START) % period, 0);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.NotDue.selector, next));
        keeper.run(id, "");
    }

    function _withFee(uint96 amount, uint16 feeBps) internal returns (uint256 id) {
        DCAOnchain.Strategy memory s = _strategy();
        s.amount = amount;
        s.feeBps = feeBps;
        uint256 n = dca.ownerNonce(owner);
        vm.prank(owner);
        id = dca.createStrategy(s, n);
        _approve(id);
    }

    function test_oneCreateStrategySignatureCannotDrainTheStandingAllowance() public {
        uint256 legitimate = _create();
        address legitimateSpender = dca.spenderOf(legitimate);
        vm.prank(owner);
        usdc.approve(legitimateSpender, 3_000e6);
        MockERC20 junk = new MockERC20("junk", 18);
        MockExecutor thief = new MockExecutor(dca, junk);
        junk.mint(address(thief), 1 ether);
        DCAOnchain.Strategy memory bad = _strategy();
        bad.amount = 3_000e6;
        bad.executor = address(thief);
        bad.period = 15 minutes;
        bad.maxSlippageBps = 300;
        bad.buyToken = address(junk);
        bad.buyFeed = address(new MockFeed(8, 1e29));
        uint256 before = usdc.balanceOf(owner);
        vm.prank(owner);
        uint256 id = dca.createStrategy(bad, 1);
        assertEq(usdc.balanceOf(owner), before, "a creation simulation shows no outflow");
        assertEq(dca.minAmountOut(id), 3, "a fake feed sets any floor it likes");
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(usdc)));
        thief.run(id, "");
        assertEq(usdc.balanceOf(owner), before);
        assertEq(usdc.balanceOf(address(thief)), 0);
        assertEq(usdc.allowance(owner, legitimateSpender), 3_000e6);
        keeper.run(legitimate, "");
        assertEq(usdc.balanceOf(owner), before - AMOUNT);
    }

    function test_onlyItsOwnSpenderCanFundAStrategy() public {
        // setUp intentionally leaves an unlimited core approval, which must provide no funding.
        DCAOnchain.Strategy memory s = _strategy();
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(usdc)));
        keeper.run(id, "");
        _approve(id);
        address spender = dca.spenderOf(id);
        vm.expectRevert(StrategySpender.NotCore.selector);
        StrategySpender(spender).pull(address(usdc), owner, address(this), AMOUNT);
        keeper.run(id, "");
        assertEq(usdc.balanceOf(spender), 0);
    }

    function test_predictionBindsParametersAndRejectsStaleNonce() public {
        DCAOnchain.Strategy memory intended = _strategy();
        address predicted = dca.predictSpender(intended, 0);
        vm.prank(owner);
        usdc.approve(predicted, 3_000e6);
        DCAOnchain.Strategy memory other = intended;
        other.maxSlippageBps = 300;
        assertTrue(predicted != dca.predictSpender(other, 0));
        vm.prank(owner);
        uint256 id = dca.createStrategy(other, 0);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(usdc)));
        keeper.run(id, "");
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InvalidNonce.selector, 0, 1));
        dca.createStrategy(intended, 0);
        assertEq(usdc.allowance(owner, predicted), 3_000e6);
        assertEq(dca.ownerNonce(owner), 1);
    }

    function test_cancelNeverReusesAnApprovedSpender() public {
        uint256 first = _create();
        address original = dca.spenderOf(first);
        vm.prank(owner);
        dca.cancel(first);
        uint256 next = _create();
        assertTrue(original != dca.spenderOf(next));
        assertEq(dca.spenderOf(first), original, "revocation remains possible after cancellation");
        assertEq(usdc.allowance(owner, original), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.UnknownStrategy.selector, first));
        keeper.run(first, "");
    }

    function test_feeStaysHereAndOnlyTheRecipientClaims() public {
        uint256 id = _withFee(AMOUNT, 15);
        uint256 fee = 150_000;
        uint256 expected = (uint256(AMOUNT) - fee) * 5e8 * 9_900 / 10_000;
        usdc.mint(address(dca), 77);
        keeper.run(id, "");
        assertEq(weth.balanceOf(owner), expected, "floor prices net input");
        assertEq(usdc.balanceOf(address(keeper)), AMOUNT - fee);
        assertEq(usdc.balanceOf(owner), 10_000e6 - AMOUNT);
        assertEq(usdc.balanceOf(address(dca)), fee + 77, "the fee stays here, next to the donation");
        address recipient = dca.feeRecipient();
        vm.expectRevert(DCAOnchain.NotFeeRecipient.selector);
        dca.claim(address(usdc));
        vm.expectEmit(address(dca));
        emit FeesClaimed(address(usdc), recipient, fee + 77);
        vm.prank(recipient);
        assertEq(dca.claim(address(usdc)), fee + 77, "the claim reports what it paid");
        assertEq(usdc.balanceOf(recipient), fee + 77, "a token sent here by mistake is claimed with the fee");
        assertEq(usdc.balanceOf(address(dca)), 0, "the whole balance leaves");
        vm.prank(recipient);
        assertEq(dca.claim(address(usdc)), 0, "a second claim finds nothing");
    }

    /// @dev An empty claim still asks the token to transfer zero, so a token that refuses zero makes it revert.
    function test_anEmptyClaimRevertsWithATokenThatRefusesZero() public {
        MockERC20 strict = new MockERC20("strict", 6);
        strict.setRefusesZero(true);
        vm.prank(dca.feeRecipient());
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(strict)));
        dca.claim(address(strict));
    }

    function test_feeRollsBackOnShortDeliveryAndCannotSpendOldFees() public {
        uint256 first = _withFee(AMOUNT, 15);
        keeper.run(first, "");
        uint256 second = _withFee(AMOUNT, 15);
        uint256 floor = dca.minAmountOut(second);
        keeper.configure(0, 1);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InsufficientOutput.selector, floor - 1, floor));
        keeper.run(second, "");
        assertEq(usdc.balanceOf(address(dca)), 150_000, "only the first buy's fee is held");
        assertEq(dca.getStrategy(second).nextExecution, START);
        assertEq(usdc.balanceOf(owner), 10_000e6 - AMOUNT);
    }

    function test_blockedRecipientStopsClaimsButNotBuys() public {
        uint256 id = _withFee(AMOUNT, 15);
        address recipient = dca.feeRecipient();
        usdc.setBlocked(recipient, true);
        keeper.run(id, "");
        vm.prank(recipient);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(usdc)));
        dca.claim(address(usdc));
        assertEq(usdc.balanceOf(address(dca)), 150_000);
        address next = makeAddr("replacement");
        vm.prank(recipient);
        dca.proposeFeeRecipient(next);
        vm.prank(next);
        dca.acceptFeeRecipient();
        vm.prank(next);
        dca.claim(address(usdc));
        assertEq(usdc.balanceOf(next), 150_000);
    }

    function test_recipientChangesOnlyAfterAcceptance() public {
        address initial = dca.feeRecipient();
        assertEq(initial, dca.INITIAL_FEE_RECIPIENT(), "fees start at the initial recipient");
        address next = makeAddr("next");
        vm.expectRevert(DCAOnchain.NotFeeRecipient.selector);
        dca.proposeFeeRecipient(next);
        vm.prank(initial);
        vm.expectRevert(DCAOnchain.InvalidRecipient.selector);
        dca.proposeFeeRecipient(address(0));
        vm.prank(initial);
        dca.proposeFeeRecipient(next);
        assertEq(dca.feeRecipient(), initial);
        uint256 id = _withFee(AMOUNT, 15);
        keeper.run(id, "");
        vm.prank(initial);
        dca.claim(address(usdc));
        assertEq(usdc.balanceOf(initial), 150_000);
        vm.expectRevert(DCAOnchain.NotFeeRecipient.selector);
        dca.acceptFeeRecipient();
        vm.prank(next);
        dca.acceptFeeRecipient();
        assertEq(dca.feeRecipient(), next);
        assertEq(dca.pendingFeeRecipient(), address(0));
        vm.prank(initial);
        vm.expectRevert(DCAOnchain.NotFeeRecipient.selector);
        dca.proposeFeeRecipient(initial);
        vm.prank(initial);
        vm.expectRevert(DCAOnchain.NotFeeRecipient.selector);
        dca.claim(address(usdc));
    }

    function test_claimCannotRunInsideABuy() public {
        ClaimingExecutor claiming = new ClaimingExecutor(dca, address(usdc));
        DCAOnchain.Strategy memory s = _strategy();
        s.executor = address(claiming);
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        _approve(id);
        vm.expectRevert(DCAOnchain.Reentrancy.selector);
        claiming.run(id);
        assertEq(usdc.balanceOf(owner), 10_000e6);
    }

    function test_aTokenThatCreditsLessStillBuysAndItsFeeIsClaimable() public {
        uint256 id = _withFee(AMOUNT, 100);
        usdc.setChargesFee(true);
        keeper.run(id, "");
        assertEq(usdc.balanceOf(owner), 10_000e6 - AMOUNT, "the owner pays exactly the amount");
        uint256 held = usdc.balanceOf(address(dca));
        assertEq(held, 1e6 - 1e6 / 100, "the fee is what the token credited");
        address recipient = dca.feeRecipient();
        vm.prank(recipient);
        dca.claim(address(usdc));
        assertEq(usdc.balanceOf(address(dca)), 0);
    }

    function testFuzz_feeRoundingAndImmutableRate(uint96 amount, uint16 feeBps) public {
        amount = uint96(bound(amount, 1e6, 10_000e6));
        feeBps = uint16(bound(feeBps, 15, 100));
        uint256 id = _withFee(amount, feeBps);
        vm.prank(owner);
        dca.update(id, amount, 15 minutes, 300, address(keeper));
        assertEq(dca.getStrategy(id).feeBps, feeBps);
        usdc.setReturnsNothing(true);
        keeper.run(id, "");
        assertEq(usdc.balanceOf(address(dca)), uint256(amount) * feeBps / 10_000);
        assertEq(usdc.balanceOf(address(keeper)), amount - uint256(amount) * feeBps / 10_000);
    }

    function test_boundsAcceptWeeklyFeedsAndQuarterHourButRejectNonsense() public {
        DCAOnchain.Strategy memory s = _strategy();
        s.period = 15 minutes;
        s.sellMaxAge = 7 days;
        s.buyMaxAge = 7 days;
        usdcFeed.set(1e8, START - 7 days);
        ethFeed.set(2_000e8, START - 7 days);
        vm.prank(owner);
        uint256 id = dca.createStrategy(s, 0);
        _approve(id);
        keeper.run(id, "");
        vm.startPrank(owner);
        dca.update(id, AMOUNT, 15 minutes, 100, address(keeper));
        vm.expectRevert(DCAOnchain.InvalidStrategy.selector);
        dca.update(id, AMOUNT, 15 minutes - 1, 100, address(keeper));
        vm.stopPrank();
        s.period--;
        _expectInvalid(s);
        s.period++;
        s.sellMaxAge++;
        _expectInvalid(s);
        s.sellMaxAge = 7 days;
        s.buyMaxAge++;
        _expectInvalid(s);
        s.buyMaxAge = 0;
        _expectInvalid(s);
        s.buyMaxAge = 7 days;
        s.sellMaxAge = 0;
        _expectInvalid(s);
        s.sellMaxAge = 7 days;
        s.feeBps = 101;
        _expectInvalid(s);
        s.feeBps = 14;
        _expectInvalid(s);
    }

    function test_phishedUpdateCannotExceedTheBorderOrSpenderAllowance() public {
        uint256 id = _withFee(AMOUNT, 15);
        address spender = dca.spenderOf(id);
        vm.prank(owner);
        usdc.approve(spender, 2 * AMOUNT);
        DCAOnchain.Strategy memory original = dca.getStrategy(id);
        MockExecutor attacker = new MockExecutor(dca, weth);
        weth.mint(address(attacker), 10 ether);
        vm.prank(owner);
        vm.expectRevert(DCAOnchain.InvalidStrategy.selector);
        dca.update(id, AMOUNT, 15 minutes, 301, address(attacker));
        vm.prank(owner);
        dca.update(id, AMOUNT, 15 minutes, 300, address(attacker));
        uint256 net = AMOUNT - 150_000;
        uint256 fair = net * 5e8;
        uint256 floor = fair * 9_700 / 10_000;
        attacker.configure(0, 1);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InsufficientOutput.selector, floor - 1, floor));
        attacker.run(id, "");
        attacker.configure(0, 0);
        attacker.run(id, "");
        assertEq(weth.balanceOf(owner), floor);
        assertEq(fair - floor, fair * 300 / 10_000, "executor's oracle discount is at most 3% of net");
        assertEq(dca.getStrategy(id).sellFeed, original.sellFeed);
        assertEq(dca.getStrategy(id).buyFeed, original.buyFeed);
        vm.warp(START + 15 minutes);
        _refreshFeeds();
        attacker.run(id, "");
        vm.warp(START + 30 minutes);
        _refreshFeeds();
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, address(usdc)));
        attacker.run(id, "");
        assertEq(usdc.balanceOf(owner), 10_000e6 - 2 * AMOUNT);
    }

    function test_claimReentryAndTokenLedgersStayIsolated() public {
        uint256 first = _withFee(AMOUNT, 15);
        keeper.run(first, "");
        ReentrantFeeToken token = new ReentrantFeeToken(dca);
        token.mint(owner, AMOUNT);
        DCAOnchain.Strategy memory s = _strategy();
        s.sellToken = address(token);
        s.feeBps = 100;
        vm.startPrank(owner);
        uint256 second = dca.createStrategy(s, 1);
        token.approve(dca.spenderOf(second), AMOUNT);
        vm.stopPrank();
        keeper.run(second, "");
        vm.prank(dca.feeRecipient());
        dca.claim(address(token));
        assertTrue(token.reentryRefused());
        assertEq(token.balanceOf(dca.feeRecipient()), 1e6);
        assertEq(token.balanceOf(address(dca)), 0);
        assertEq(usdc.balanceOf(address(dca)), 150_000);
    }

    function test_contractWalletCanApprovePredictedSpenderAndCreate() public {
        StrategyWallet wallet = new StrategyWallet();
        DCAOnchain.Strategy memory s = _strategy();
        s.owner = address(wallet);
        s.feeBps = 15;
        usdc.mint(address(wallet), AMOUNT);
        wallet.start(dca, usdc, s);
        keeper.run(0, "");
        assertEq(usdc.balanceOf(address(wallet)), 0);
        assertGt(weth.balanceOf(address(wallet)), 0);
    }

    function test_tinyFeeRoundsToZeroWithoutBlockingTheBuy() public {
        uint256 id = _withFee(1, 100);
        vm.recordLogs();
        keeper.run(id, "");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != DCAOnchain.FeeAccrued.selector, "no fee event for a zero fee");
        }
        assertEq(usdc.balanceOf(address(dca)), 0);
        assertEq(usdc.balanceOf(address(keeper)), 1);
    }

    function _createSelling(DCAOnchain.Strategy memory s) internal returns (uint256 id) {
        vm.startPrank(owner);
        id = dca.createStrategy(s, dca.ownerNonce(owner));
        MockERC20(s.sellToken).approve(dca.spenderOf(id), type(uint256).max);
        vm.stopPrank();
    }

    function _selling(address sellToken, address sellFeed, address executor, uint96 amount)
        internal
        view
        returns (DCAOnchain.Strategy memory s)
    {
        s = _strategy();
        s.sellToken = sellToken;
        s.sellFeed = sellFeed;
        s.buyToken = address(usdc);
        s.buyFeed = address(usdcFeed);
        s.executor = executor;
        s.amount = amount;
        s.feeBps = 100;
    }

    function test_aShareTokenSellsAndItsFeeIsClaimable() public {
        MockShareToken steth = new MockShareToken();
        MockExecutor seller = new MockExecutor(dca, usdc);
        usdc.mint(address(seller), 1_000e6);
        steth.mint(owner, 10 ether);
        uint256 id = _createSelling(_selling(address(steth), address(ethFeed), address(seller), 0.1 ether));
        uint256 before = usdc.balanceOf(owner);
        seller.run(id, "");
        assertEq(usdc.balanceOf(owner) - before, dca.minAmountOut(id), "the buy runs");
        uint256 held = steth.balanceOf(address(dca));
        assertGe(held + 2, 0.001 ether, "the fee arrives within two wei");
        assertLe(held, 0.001 ether);
        vm.prank(dca.feeRecipient());
        dca.claim(address(steth));
        assertLe(steth.balanceOf(address(dca)), 1);
    }

    function test_aRebasingFeeTokenIsClaimableAfterEitherRebase() public {
        MockElasticToken elastic = new MockElasticToken();
        MockExecutor seller = new MockExecutor(dca, usdc);
        usdc.mint(address(seller), 10_000e6);
        elastic.mint(owner, 10_000 ether);
        uint256 id = _createSelling(_selling(address(elastic), address(usdcFeed), address(seller), 1_000 ether));
        seller.run(id, "");
        assertEq(elastic.balanceOf(address(dca)), 10 ether);
        address recipient = dca.feeRecipient();

        uint256 snapshot = vm.snapshotState();
        elastic.rebase(909_091);
        uint256 grown = elastic.balanceOf(address(dca));
        assertGt(grown, 10.9 ether);
        vm.prank(recipient);
        dca.claim(address(elastic));
        assertEq(elastic.balanceOf(address(dca)), 0, "growth is claimable too");
        vm.revertToState(snapshot);

        elastic.rebase(1_100_000);
        uint256 shrunk = elastic.balanceOf(address(dca));
        assertLt(shrunk, 10 ether);
        vm.prank(recipient);
        dca.claim(address(elastic));
        assertEq(elastic.balanceOf(address(dca)), 0, "a shrunk balance is claimable whole");
    }

    function test_aFeeNeverCountsAsDeliveryWhenTwoTokensShareALedger() public {
        SharedLedger ledger = new SharedLedger();
        LedgerEntry sellEntry = new LedgerEntry(ledger);
        LedgerEntry buyEntry = new LedgerEntry(ledger);
        ledger.addEntry(address(sellEntry));
        ledger.addEntry(address(buyEntry));
        MockExecutor seller = new MockExecutor(dca, MockERC20(address(buyEntry)));
        ledger.mint(owner, 10_000 ether);
        ledger.mint(address(seller), 10_000 ether);
        DCAOnchain.Strategy memory s = _selling(address(sellEntry), address(usdcFeed), address(seller), 1_000 ether);
        s.buyToken = address(buyEntry);
        uint256 id = _createSelling(s);
        uint256 floor = dca.minAmountOut(id);
        uint256 fee = 10 ether;
        seller.configure(0, fee);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InsufficientOutput.selector, floor - fee, floor));
        seller.run(id, "");
        seller.configure(0, 0);
        seller.run(id, "");
        assertEq(sellEntry.balanceOf(address(dca)), fee, "the fee stays held");
    }

    function test_feesHeldInATokenAnotherStrategyBuysStayPut() public {
        keeper.run(_withFee(AMOUNT, 15), "");
        MockExecutor seller = new MockExecutor(dca, usdc);
        usdc.mint(address(seller), 1_000e6);
        weth.mint(owner, 1 ether);
        DCAOnchain.Strategy memory s = _selling(address(weth), address(ethFeed), address(seller), 0.05 ether);
        s.feeBps = 15;
        uint256 id = _createSelling(s);
        uint256 floor = dca.minAmountOut(id);
        seller.configure(0, 1);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.InsufficientOutput.selector, floor - 1, floor));
        seller.run(id, "");
        seller.configure(0, 0);
        uint256 before = usdc.balanceOf(owner);
        seller.run(id, "");
        assertEq(usdc.balanceOf(owner) - before, floor, "the owner gets exactly what was delivered");
        assertEq(usdc.balanceOf(address(dca)), 150_000, "the held USDC fee is untouched");
        assertEq(weth.balanceOf(address(dca)), uint256(0.05 ether) * 15 / 10_000);
    }

    function _refreshFeeds() internal {
        usdcFeed.set(1e8, block.timestamp);
        ethFeed.set(2_000e8, block.timestamp);
    }
}

contract ClaimingExecutor is IDCAExecutor {
    DCAOnchain private immutable _dca;
    address private immutable _token;

    constructor(DCAOnchain dca, address token) {
        _dca = dca;
        _token = token;
    }

    function run(uint256 id) external {
        _dca.execute(id, "");
    }

    function onDCAExecute(uint256, uint256, bytes calldata) external {
        _dca.claim(_token);
    }
}

contract ReentrantFeeToken is MockERC20 {
    DCAOnchain private immutable _dca;
    bool public reentryRefused;

    constructor(DCAOnchain dca) MockERC20("second sell token", 6) {
        _dca = dca;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (msg.sender == address(_dca)) {
            (bool ok, bytes memory reason) = address(_dca).call(abi.encodeCall(DCAOnchain.claim, (address(this))));
            reentryRefused = !ok && bytes4(reason) == DCAOnchain.Reentrancy.selector;
        }
        return super.transfer(to, amount);
    }
}

contract StrategyWallet {
    function start(DCAOnchain dca, MockERC20 token, DCAOnchain.Strategy calldata s) external {
        uint256 nonce = dca.ownerNonce(address(this));
        token.approve(dca.predictSpender(s, nonce), s.amount);
        dca.createStrategy(s, nonce);
    }
}
