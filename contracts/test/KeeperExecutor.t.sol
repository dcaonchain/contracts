// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DCAOnchain} from "../src/DCAOnchain.sol";
import {KeeperExecutor} from "../src/KeeperExecutor.sol";
import {
    DoubleBillingPool,
    ForgingHopPool,
    ForgingPool,
    MockERC20,
    MockFeed,
    MockPool,
    SpoofingPool
} from "./mocks/Mocks.sol";

/// @dev Runs the keeper as an ordinary contract against fixed-price pools, so its accounting is covered without a
///      mainnet fork. A call "from the keeper account" is a prank from the contract's own address, which is what
///      an EIP-7702 account calling itself looks like.
contract KeeperExecutorTest is Test {
    /// @dev What the keeper receives per buy, after the core keeps its 0.15% fee.
    uint96 internal constant AMOUNT = 100e6;
    uint16 internal constant FEE_BPS = 15;
    uint16 internal constant BORDER_BPS = 100;
    // At $2,000 per ETH one USDC unit buys 5e8 wei, and the pool trades exactly at that price.
    uint256 internal constant WEI_PER_USDC_UNIT = 5e8;
    // 100 USDC at $2,000 is 0.05 ETH; the floor is 1% below.
    uint256 internal constant WETH_FLOOR = 0.0495 ether;

    DCAOnchain internal dca;
    KeeperExecutor internal keeper;
    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockERC20 internal wbtc;
    MockFeed internal usdcFeed;
    MockFeed internal ethFeed;
    MockFeed internal btcFeed;
    MockPool internal usdcWeth;
    MockPool internal wethWbtc;

    function setUp() public {
        vm.warp(1_800_000_000);
        dca = new DCAOnchain();
        keeper = new KeeperExecutor(dca);
        usdc = new MockERC20("USDC", 6);
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        usdcFeed = new MockFeed(8, 1e8);
        ethFeed = new MockFeed(8, 2_000e8);
        btcFeed = new MockFeed(8, 64_000e8);
        usdcWeth = new MockPool(address(usdc), address(weth), WEI_PER_USDC_UNIT, 1);
        // One ETH is 1/32 BTC: 1e18 wei buys 3,125,000 satoshi.
        wethWbtc = new MockPool(address(weth), address(wbtc), 3_125_000, 1e18);
        weth.mint(address(usdcWeth), 1_000 ether);
        wbtc.mint(address(wethWbtc), 100e8);
    }

    function _strategy(address buyToken, address buyFeed) internal returns (uint256 id) {
        address owner = makeAddr(string.concat("owner", vm.toString(dca.strategyCount())));
        usdc.mint(owner, 10_000e6);
        DCAOnchain.Strategy memory s;
        s.feeBps = FEE_BPS;
        s.owner = owner;
        s.amount = _gross(AMOUNT);
        s.executor = address(keeper);
        s.nextExecution = uint40(block.timestamp);
        s.period = 1 days;
        s.maxSlippageBps = BORDER_BPS;
        s.sellToken = address(usdc);
        s.sellMaxAge = 1 days;
        s.buyToken = buyToken;
        s.buyMaxAge = 1 hours;
        s.sellFeed = address(usdcFeed);
        s.buyFeed = buyFeed;
        vm.startPrank(owner);
        usdc.approve(dca.predictSpender(s, 0), type(uint256).max);
        id = dca.createStrategy(s, 0);
        vm.stopPrank();
    }

    /// @dev The strategy amount whose net, after the fee, is exactly `net`.
    function _gross(uint96 net) internal pure returns (uint96 gross) {
        gross = uint96(uint256(net) * 10_000 / (10_000 - FEE_BPS));
        require(gross - uint256(gross) * FEE_BPS / 10_000 == net, "no exact gross for this net");
    }

    function _wethRoute() internal view returns (address[] memory path, address[] memory pools) {
        path = new address[](2);
        (path[0], path[1]) = (address(usdc), address(weth));
        pools = new address[](1);
        pools[0] = address(usdcWeth);
    }

    function _wbtcRoute() internal view returns (address[] memory path, address[] memory pools) {
        path = new address[](3);
        (path[0], path[1], path[2]) = (address(usdc), address(weth), address(wbtc));
        pools = new address[](2);
        (pools[0], pools[1]) = (address(usdcWeth), address(wethWbtc));
    }

    function _buy(uint256 id, uint256 deliver, address[] memory path, address[] memory pools) internal {
        vm.prank(address(keeper));
        keeper.buy(id, deliver, 0, path, pools);
    }

    function _owner(uint256 id) internal view returns (address) {
        return dca.getStrategy(id).owner;
    }

    function test_buy_deliversTheFloorAndKeepsTheRest() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();

        _buy(id, 0, path, pools);

        assertEq(weth.balanceOf(_owner(id)), WETH_FLOOR, "the owner gets exactly the floor");
        assertEq(usdc.balanceOf(address(usdcWeth)), 99e6, "the floor costs 99 USDC at the pool's price");
        assertEq(usdc.balanceOf(address(keeper)), 1e6, "the keeper keeps what it saved below the border");
        assertEq(weth.balanceOf(address(keeper)), 0);
        assertEq(weth.balanceOf(address(dca)), 0);
    }

    function test_buy_deliversMoreWhenTheKeeperChooses() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();

        _buy(id, 0.0497 ether, path, pools);

        assertEq(weth.balanceOf(_owner(id)), 0.0497 ether);
        assertEq(usdc.balanceOf(address(keeper)), AMOUNT - 99.4e6);
    }

    function test_buy_neverDeliversLessThanTheFloor() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();

        _buy(id, 1, path, pools);

        assertEq(weth.balanceOf(_owner(id)), WETH_FLOOR, "a request below the floor is raised to it");
    }

    function test_buy_throughTwoPools() public {
        uint256 id = _strategy(address(wbtc), address(btcFeed));
        (address[] memory path, address[] memory pools) = _wbtcRoute();
        // 100 USDC at $64,000 is 156,250 satoshi; 1% below is 154,687.5, rounded up.
        uint256 floor = 154_688;
        uint256 wethNeeded = (floor * 1e18 + 3_125_000 - 1) / 3_125_000;
        uint256 usdcNeeded = (wethNeeded + WEI_PER_USDC_UNIT - 1) / WEI_PER_USDC_UNIT;

        _buy(id, 0, path, pools);

        assertEq(wbtc.balanceOf(_owner(id)), floor);
        assertEq(weth.balanceOf(address(wethWbtc)), wethNeeded, "the first pool paid the second one directly");
        assertEq(weth.balanceOf(address(keeper)), 0, "no WETH passes through the keeper");
        assertEq(usdc.balanceOf(address(keeper)), AMOUNT - usdcNeeded);
    }

    /// @dev The keeper holds revenue from earlier buys. A route that costs more than this buy received must fail
    ///      rather than make up the difference from that revenue.
    function test_buy_neverSpendsWhatTheAccountAlreadyHeld() public {
        usdc.mint(address(keeper), 1_000e6);
        uint256 id = _strategy(address(weth), address(ethFeed));
        // A pool that prices ETH about 2% above Chainlink: the floor costs more than 100 USDC.
        MockPool dear = new MockPool(address(usdc), address(weth), 4.9e8, 1);
        weth.mint(address(dear), 10 ether);
        (address[] memory path,) = _wethRoute();
        address[] memory pools = new address[](1);
        pools[0] = address(dear);
        uint256 cost = (WETH_FLOOR + 4.9e8 - 1) / 4.9e8;

        vm.prank(address(keeper));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutor.CostAboveAmount.selector, cost, AMOUNT));
        keeper.buy(id, 0, 0, path, pools);
    }

    /// @dev The keeper priced this buy to keep 1 USDC (the floor costs 99) and accepts no less than half of it.
    uint256 internal constant PLANNED_KEEP_HALF = 0.5e6;

    function test_buy_keepsAtLeastTheMinimumWhenNothingChanged() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();

        vm.prank(address(keeper));
        keeper.buy(id, WETH_FLOOR, PLANNED_KEEP_HALF, path, pools);

        assertEq(usdc.balanceOf(address(keeper)), 1e6, "the keeper keeps what it priced");
    }

    /// @dev The owner lowers the amount after the keeper priced the buy: the delivery still costs 99 USDC, so the
    ///      keeper would keep 0.4 USDC of the 1 it priced.
    function test_buy_revertsWhenTheOwnerLowersTheAmountAfterPricing() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();
        vm.prank(_owner(id));
        dca.update(id, _gross(99.4e6), 1 days, BORDER_BPS, address(keeper));

        vm.prank(address(keeper));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutor.KeepBelowMinimum.selector, 0.4e6, PLANNED_KEEP_HALF));
        keeper.buy(id, WETH_FLOOR, PLANNED_KEEP_HALF, path, pools);
    }

    /// @dev The owner lowers the border to 0.2%: the floor rises to 0.0499 ETH, which costs 99.8 USDC.
    function test_buy_revertsWhenTheOwnerLowersTheBorderAfterPricing() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();
        vm.prank(_owner(id));
        dca.update(id, _gross(AMOUNT), 1 days, 20, address(keeper));

        vm.prank(address(keeper));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutor.KeepBelowMinimum.selector, 0.2e6, PLANNED_KEEP_HALF));
        keeper.buy(id, WETH_FLOOR, PLANNED_KEEP_HALF, path, pools);
    }

    /// @dev The pool's price moved 0.7% against the keeper after pricing: the same delivery costs about 99.7 USDC.
    function test_buy_revertsWhenThePoolMovedAfterPricing() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        MockPool moved = new MockPool(address(usdc), address(weth), WEI_PER_USDC_UNIT * 993, 1_000);
        weth.mint(address(moved), 10 ether);
        (address[] memory path,) = _wethRoute();
        address[] memory pools = new address[](1);
        pools[0] = address(moved);

        vm.prank(address(keeper));
        vm.expectPartialRevert(KeeperExecutor.KeepBelowMinimum.selector);
        keeper.buy(id, WETH_FLOOR, PLANNED_KEEP_HALF, path, pools);
    }

    /// @dev The pool asks for 100e6 units, the whole budget, but names WBTC: 1 WBTC of the account's revenue. The
    ///      account pays the token this buy received instead.
    function test_buy_paysTheFirstPoolInTheTokenItReceived() public {
        wbtc.mint(address(keeper), 1e8);
        uint256 id = _strategy(address(weth), address(ethFeed));
        ForgingPool pool = new ForgingPool(address(weth), address(wbtc), AMOUNT);
        weth.mint(address(pool), 1 ether);
        (address[] memory path,) = _wethRoute();
        address[] memory pools = new address[](1);
        pools[0] = address(pool);

        vm.prank(address(keeper));
        keeper.buy(id, WETH_FLOOR, 0, path, pools);

        assertEq(wbtc.balanceOf(address(keeper)), 1e8, "the account's WBTC is untouched");
        assertEq(usdc.balanceOf(address(pool)), AMOUNT, "the pool got the sell token, at most the budget");
    }

    /// @dev A pool outside the factory can still choose the hop and route of its callback. What it can take is
    ///      bounded by this buy: at most the margin above `minKeep`, never what the account already held.
    function test_buy_aForgedHopTakesNoMoreThanTheMarginAboveTheMinimum() public {
        usdc.mint(address(keeper), 50e6);
        weth.mint(address(keeper), 1 ether);
        uint256 minKeep = 0.5e6;
        // As much WETH as the budget less minKeep buys from the genuine pool: 99.5 USDC.
        uint256 owed = (AMOUNT - minKeep) * WEI_PER_USDC_UNIT;
        (address[] memory path,) = _wethRoute();
        address[] memory pools = new address[](1);

        uint256 id = _strategy(address(weth), address(ethFeed));
        ForgingHopPool pool = new ForgingHopPool(address(weth), address(usdc), address(weth), address(usdcWeth), owed);
        weth.mint(address(pool), 1 ether);
        pools[0] = address(pool);
        vm.prank(address(keeper));
        keeper.buy(id, WETH_FLOOR, minKeep, path, pools);

        assertEq(usdc.balanceOf(address(keeper)), 50e6 + minKeep, "the account keeps its revenue and minKeep");
        assertEq(weth.balanceOf(address(keeper)), 1 ether, "and its WETH");
        assertEq(weth.balanceOf(address(pool)), 1 ether + owed - WETH_FLOOR, "the pool nets the margin above it");

        uint256 next = _strategy(address(weth), address(ethFeed));
        ForgingHopPool greedy = new ForgingHopPool(
            address(weth), address(usdc), address(weth), address(usdcWeth), owed + WEI_PER_USDC_UNIT
        );
        weth.mint(address(greedy), 1 ether);
        pools[0] = address(greedy);
        vm.prank(address(keeper));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutor.KeepBelowMinimum.selector, minKeep - 1, minKeep));
        keeper.buy(next, WETH_FLOOR, minKeep, path, pools);
    }

    /// @dev Each bill fits within what this buy received, but together they would spend the account's revenue.
    function test_buy_paysTheFirstPoolOnlyOnce() public {
        usdc.mint(address(keeper), 1_000e6);
        uint256 id = _strategy(address(weth), address(ethFeed));
        DoubleBillingPool pool = new DoubleBillingPool(address(weth), 60e6);
        weth.mint(address(pool), 1 ether);
        (address[] memory path,) = _wethRoute();
        address[] memory pools = new address[](1);
        pools[0] = address(pool);

        vm.prank(address(keeper));
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutor.CostAboveAmount.selector, 60e6, 0));
        keeper.buy(id, WETH_FLOOR, 0, path, pools);
    }

    function test_buy_refusesAPoolThatFillsOnlyPartOfTheDelivery() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();
        usdcWeth.setFillBps(9_990);
        uint256 promised = 0.0497 ether;

        vm.prank(address(keeper));
        vm.expectRevert(
            abi.encodeWithSelector(KeeperExecutor.PartialFill.selector, promised * 9_990 / 10_000, promised)
        );
        keeper.buy(id, promised, 0, path, pools);
    }

    function test_buy_refusesACallbackFromAnythingButThePoolItIsWaitingOn() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path,) = _wethRoute();
        address[] memory pools = new address[](1);
        pools[0] = address(new SpoofingPool());

        vm.prank(address(keeper));
        vm.expectRevert(KeeperExecutor.UnexpectedCaller.selector);
        keeper.buy(id, 0, 0, path, pools);
    }

    function test_buy_failsOnARouteThatDoesNotMatchTheStrategy() public {
        uint256 wbtcId = _strategy(address(wbtc), address(btcFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();

        // WETH delivered to a WBTC strategy is not WBTC: DCAOnchain sees nothing arrive.
        vm.prank(address(keeper));
        vm.expectPartialRevert(DCAOnchain.InsufficientOutput.selector);
        keeper.buy(wbtcId, 0, 0, path, pools);

        // A route that starts from another token has no budget to pay with.
        uint256 wethId = _strategy(address(weth), address(ethFeed));
        address[] memory wrongStart = new address[](2);
        (wrongStart[0], wrongStart[1]) = (address(wbtc), address(weth));
        vm.prank(address(keeper));
        vm.expectPartialRevert(KeeperExecutor.CostAboveAmount.selector);
        keeper.buy(wethId, 0, 0, wrongStart, pools);

        vm.prank(address(keeper));
        vm.expectRevert(KeeperExecutor.InvalidRoute.selector);
        keeper.buy(wbtcId, 0, 0, path, new address[](0));
    }

    function test_onlyTheAccountItselfCanBuy() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        (address[] memory path, address[] memory pools) = _wethRoute();
        address stranger = makeAddr("stranger");

        vm.prank(stranger);
        vm.expectRevert(KeeperExecutor.NotSelf.selector);
        keeper.buy(id, 0, 0, path, pools);
    }

    function test_callbacksAreRefusedOutsideABuy() public {
        vm.prank(address(usdcWeth));
        vm.expectRevert(KeeperExecutor.UnexpectedCaller.selector);
        keeper.uniswapV3SwapCallback(1, -1, abi.encode(uint256(0), new address[](2), new address[](1)));

        vm.prank(address(dca));
        vm.expectRevert(KeeperExecutor.UnexpectedCaller.selector);
        keeper.onDCAExecute(0, 0, "");
    }

    function test_theAccountAcceptsPlainEth() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(keeper).call{value: 1 ether}("");
        assertTrue(ok);
    }

    /// @dev A strategy that names the keeper but is executed by someone else never reaches the keeper's callback,
    ///      because DCAOnchain only calls back its caller.
    function test_nobodyElseCanExecuteAStrategyThatNamesTheKeeper() public {
        uint256 id = _strategy(address(weth), address(ethFeed));
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(DCAOnchain.NotExecutor.selector);
        dca.execute(id, "");
    }
}
