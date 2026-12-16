// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {DCAOnchain} from "../../src/DCAOnchain.sol";
import {CompositeFeed} from "../../src/CompositeFeed.sol";
import {KeeperExecutor} from "../../src/KeeperExecutor.sol";
import {IPriceFeed} from "../../src/interfaces/IPriceFeed.sol";

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

/// @dev Runs against an Ethereum mainnet fork. Set MAINNET_RPC_URL and run with FOUNDRY_PROFILE=fork; without the
///      variable every test is skipped.
contract KeeperExecutorForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26_442_000;

    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address internal constant USDC_WETH_005 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address internal constant WBTC_WETH_005 = 0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0;
    address internal constant USDT_WETH_005 = 0x11b815efB8f581194ae79006d24E0d814B7697F6;
    address internal constant USDT_WBTC_005 = 0x56534741CD8B152df6d48AdF7ac51f75169A83b2;
    address internal constant USDC_USD = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;
    address internal constant USDT_USD = 0x3E7d1eAB13ad0104d2750B8863b489D65364e32D;
    address internal constant ETH_USD = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
    address internal constant WBTC_BTC = 0xfdFD9C85aD200c506Cf9e21F1FD8dd01932FBB23;
    address internal constant BTC_USD = 0xF4030086522a5bEEa4988F8cA5B36dbC97BeE88c;

    uint96 internal constant AMOUNT = 100e6;
    // A typical border for these pairs.
    uint16 internal constant BORDER_BPS = 75;

    DCAOnchain internal dca;
    KeeperExecutor internal keeperCode;
    address internal keeper;
    uint256 internal keeperKey;
    address internal wbtcFeed;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);
        dca = new DCAOnchain();
        keeperCode = new KeeperExecutor(dca);
        wbtcFeed = address(new CompositeFeed(IPriceFeed(WBTC_BTC), 25 hours, IPriceFeed(BTC_USD), 2 hours));
        (keeper, keeperKey) = makeAddrAndKey("keeper");
        vm.signAndAttachDelegation(address(keeperCode), keeperKey);
    }

    function _keeper() internal view returns (KeeperExecutor) {
        return KeeperExecutor(payable(keeper));
    }

    function _create(address buyToken, address buyFeed, uint32 buyMaxAge) internal returns (uint256 id) {
        return _create(USDC, USDC_USD, buyToken, buyFeed, buyMaxAge);
    }

    function _create(address sellToken, address sellFeed, address buyToken, address buyFeed, uint32 buyMaxAge)
        internal
        returns (uint256 id)
    {
        address owner = makeAddr(string.concat("owner", vm.toString(dca.strategyCount())));
        deal(sellToken, owner, 1_000e6);
        DCAOnchain.Strategy memory s;
        s.feeBps = 15;
        s.owner = owner;
        s.amount = AMOUNT;
        s.executor = keeper;
        s.nextExecution = uint40(block.timestamp);
        s.period = 1 days;
        s.maxSlippageBps = BORDER_BPS;
        s.sellToken = sellToken;
        s.sellMaxAge = 2 days;
        s.buyToken = buyToken;
        s.buyMaxAge = buyMaxAge;
        s.sellFeed = sellFeed;
        s.buyFeed = buyFeed;
        vm.startPrank(owner);
        // USDT's approve returns nothing, so it is called without expecting a bool.
        (bool ok,) =
            sellToken.call(abi.encodeWithSignature("approve(address,uint256)", dca.predictSpender(s, 0), 500e6));
        require(ok, "approve failed");
        id = dca.createStrategy(s, 0);
        vm.stopPrank();
    }

    function _wethRoute() internal pure returns (address[] memory path, address[] memory pools) {
        path = new address[](2);
        (path[0], path[1]) = (USDC, WETH);
        pools = new address[](1);
        pools[0] = USDC_WETH_005;
    }

    function _wbtcRoute() internal pure returns (address[] memory path, address[] memory pools) {
        path = new address[](3);
        (path[0], path[1], path[2]) = (USDC, WETH, WBTC);
        pools = new address[](2);
        (pools[0], pools[1]) = (USDC_WETH_005, WBTC_WETH_005);
    }

    function _route(address tokenIn, address tokenOut, address pool)
        internal
        pure
        returns (address[] memory path, address[] memory pools)
    {
        path = new address[](2);
        (path[0], path[1]) = (tokenIn, tokenOut);
        pools = new address[](1);
        pools[0] = pool;
    }

    function _buy(uint256 id, uint256 deliver, address[] memory path, address[] memory pools)
        internal
        returns (uint256 gasUsed)
    {
        vm.prank(keeper);
        uint256 before = gasleft();
        _keeper().buy(id, deliver, 0, path, pools);
        gasUsed = before - gasleft();
    }

    function test_fork_wethBuyDeliversTheFloorAndKeepsTheRest() public {
        uint256 id = _create(WETH, ETH_USD, 2 hours);
        uint256 floor = dca.minAmountOut(id);
        (address[] memory path, address[] memory pools) = _wethRoute();

        uint256 gasUsed = _buy(id, 0, path, pools);
        uint256 kept = IERC20Like(USDC).balanceOf(keeper);
        console2.log("WETH buy, gas:", gasUsed);
        console2.log("WETH buy, keeper kept (USDC units):", kept);

        assertEq(IERC20Like(WETH).balanceOf(dca.getStrategy(id).owner), floor, "the owner gets exactly the floor");
        assertGt(kept, 0, "the floor costs less than the strategy paid");
        assertEq(IERC20Like(WETH).balanceOf(keeper), 0);
        assertEq(IERC20Like(WETH).balanceOf(address(dca)), 0);
        assertEq(dca.getStrategy(id).nextExecution, block.timestamp + 1 days);
    }

    function test_fork_buyKeepsTheMinimumItWasGiven() public {
        uint256 id = _create(WETH, ETH_USD, 2 hours);
        (address[] memory path, address[] memory pools) = _wethRoute();
        uint256 snapshot = vm.snapshotState();
        _buy(id, 0, path, pools);
        uint256 margin = IERC20Like(USDC).balanceOf(keeper);
        vm.revertToState(snapshot);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(KeeperExecutor.KeepBelowMinimum.selector, margin, margin + 1));
        _keeper().buy(id, 0, margin + 1, path, pools);

        vm.prank(keeper);
        _keeper().buy(id, 0, margin / 2, path, pools);
        assertEq(IERC20Like(USDC).balanceOf(keeper), margin, "the keeper keeps the whole margin it priced");
    }

    function test_fork_wethBuyCanDeliverMoreThanTheFloor() public {
        uint256 id = _create(WETH, ETH_USD, 2 hours);
        uint256 floor = dca.minAmountOut(id);
        (address[] memory path, address[] memory pools) = _wethRoute();

        _buy(id, floor + floor / 1_000, path, pools);

        assertEq(IERC20Like(WETH).balanceOf(dca.getStrategy(id).owner), floor + floor / 1_000);
    }

    function test_fork_wbtcThroughWethWithTheCompositeFeed() public {
        uint256 id = _create(WBTC, wbtcFeed, 2 days);
        uint256 floor = dca.minAmountOut(id);
        (address[] memory path, address[] memory pools) = _wbtcRoute();

        uint256 gasUsed = _buy(id, 0, path, pools);
        console2.log("WBTC buy over two pools, gas:", gasUsed);
        console2.log("WBTC buy, keeper kept (USDC units):", IERC20Like(USDC).balanceOf(keeper));

        assertEq(IERC20Like(WBTC).balanceOf(dca.getStrategy(id).owner), floor);
        assertEq(IERC20Like(WETH).balanceOf(keeper), 0, "the middle hop leaves nothing behind");
        assertGt(IERC20Like(USDC).balanceOf(keeper), 0);
    }

    // USDT returns nothing from transfer, transferFrom and approve, and answers decimals() as a uint256; the
    // contracts must accept all of that.
    function test_fork_usdtBuysWethAndTheKeeperKeepsUsdt() public {
        uint256 id = _create(USDT, USDT_USD, WETH, ETH_USD, 2 hours);
        uint256 floor = dca.minAmountOut(id);
        (address[] memory path, address[] memory pools) = _route(USDT, WETH, USDT_WETH_005);

        uint256 gasUsed = _buy(id, 0, path, pools);
        console2.log("USDT to WETH buy, gas:", gasUsed);
        console2.log("USDT to WETH buy, keeper kept (USDT units):", IERC20Like(USDT).balanceOf(keeper));

        address owner = dca.getStrategy(id).owner;
        assertEq(IERC20Like(WETH).balanceOf(owner), floor, "the owner gets exactly the floor");
        assertEq(IERC20Like(USDT).balanceOf(owner), 1_000e6 - AMOUNT, "exactly one amount left the wallet");
        assertGt(IERC20Like(USDT).balanceOf(keeper), 0);
        assertEq(IERC20Like(WETH).balanceOf(address(dca)), 0);

        uint256 kept = IERC20Like(USDT).balanceOf(keeper);
        vm.prank(keeper);
        (bool ok,) = USDT.call(abi.encodeWithSignature("transfer(address,uint256)", address(this), kept));
        assertTrue(ok);
        assertEq(IERC20Like(USDT).balanceOf(keeper), 0, "and its key moves it out with a plain transfer");
    }

    function test_fork_usdtBuysWbtcThroughOnePool() public {
        uint256 id = _create(USDT, USDT_USD, WBTC, wbtcFeed, 2 days);
        uint256 floor = dca.minAmountOut(id);
        (address[] memory path, address[] memory pools) = _route(USDT, WBTC, USDT_WBTC_005);

        uint256 gasUsed = _buy(id, 0, path, pools);
        console2.log("USDT to WBTC buy over one pool, gas:", gasUsed);
        console2.log("USDT to WBTC buy, keeper kept (USDT units):", IERC20Like(USDT).balanceOf(keeper));

        assertEq(IERC20Like(WBTC).balanceOf(dca.getStrategy(id).owner), floor);
        assertGt(IERC20Like(USDT).balanceOf(keeper), 0);
    }

    function test_fork_revokedAllowanceStopsTheBuy() public {
        uint256 id = _create(WETH, ETH_USD, 2 hours);
        address spender = dca.spenderOf(id);
        vm.prank(dca.getStrategy(id).owner);
        IERC20Like(USDC).approve(spender, 0);
        (address[] memory path, address[] memory pools) = _wethRoute();

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(DCAOnchain.TokenCallFailed.selector, USDC));
        _keeper().buy(id, 0, 0, path, pools);
    }

    function test_fork_onlyTheKeeperAccountCanBuy() public {
        uint256 id = _create(WETH, ETH_USD, 2 hours);
        (address[] memory path, address[] memory pools) = _wethRoute();

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(KeeperExecutor.NotSelf.selector);
        _keeper().buy(id, 0, 0, path, pools);

        vm.prank(USDC_WETH_005);
        vm.expectRevert(KeeperExecutor.UnexpectedCaller.selector);
        _keeper().uniswapV3SwapCallback(1, -1, abi.encode(uint256(0), path, pools));

        vm.prank(address(dca));
        vm.expectRevert(KeeperExecutor.UnexpectedCaller.selector);
        _keeper().onDCAExecute(0, 0, "");
    }

    function test_fork_keeperAccountStillReceivesEth() public {
        (bool ok,) = keeper.call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(keeper.balance, 1 ether);
    }
}
