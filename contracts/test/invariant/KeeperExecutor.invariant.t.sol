// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DCAOnchain} from "../../src/DCAOnchain.sol";
import {KeeperExecutor} from "../../src/KeeperExecutor.sol";
import {ForgingPool, MockERC20, MockFeed, MockPool} from "../mocks/Mocks.sol";

/// @dev Drives the keeper account through buys along fair, dear and wrong routes, with prices that move away from
///      the pools, while strangers call every entry point. Records each broken promise (K-1, K-2, K-3, listed
///      on KeeperExecutorInvariantTest). The account is the contract itself; a call from the account is a prank from its own address, which
///      is what an EIP-7702 account calling itself looks like.
contract KeeperExecutorHandler is Test {
    uint256 internal constant STRATEGIES = 6;
    uint96 internal constant AMOUNT = 100e6;

    DCAOnchain public immutable dca;
    KeeperExecutor public immutable keeper;
    MockERC20 public immutable usdc;
    MockERC20 public immutable weth;
    MockERC20 public immutable wbtc;
    MockFeed public immutable usdcFeed;
    MockFeed public immutable ethFeed;
    MockFeed public immutable btcFeed;
    /// @dev USDC/WETH pools at the feed's starting price, 0.5% dearer and 5% dearer; WETH/WBTC fair and 1% dearer.
    MockPool[3] internal usdcWeth;
    MockPool[2] internal wethWbtc;
    /// @dev A first pool outside the factory that bills in WBTC, a token the account holds but did not receive.
    ForgingPool internal forging;
    address public immutable stranger = makeAddr("stranger");

    uint256 public violations;
    string public lastViolation;
    uint256 public buys;
    uint256 public swept;

    constructor() {
        dca = new DCAOnchain();
        keeper = new KeeperExecutor(dca);
        usdc = new MockERC20("USDC", 6);
        weth = new MockERC20("WETH", 18);
        wbtc = new MockERC20("WBTC", 8);
        usdcFeed = new MockFeed(8, 1e8);
        ethFeed = new MockFeed(8, 2_000e8);
        btcFeed = new MockFeed(8, 64_000e8);
        // At $2,000 one USDC unit buys 5e8 wei; a dearer pool gives less.
        usdcWeth[0] = new MockPool(address(usdc), address(weth), 5e8, 1);
        usdcWeth[1] = new MockPool(address(usdc), address(weth), 5e8 * 995, 1_000);
        usdcWeth[2] = new MockPool(address(usdc), address(weth), 5e8 * 95, 100);
        // One ETH is 1/32 BTC: 1e18 wei buys 3,125,000 satoshi.
        wethWbtc[0] = new MockPool(address(weth), address(wbtc), 3_125_000, 1e18);
        wethWbtc[1] = new MockPool(address(weth), address(wbtc), 3_125_000 * 99, 1e18 * 100);
        for (uint256 i; i < 3; i++) {
            weth.mint(address(usdcWeth[i]), 1_000_000 ether);
        }
        for (uint256 i; i < 2; i++) {
            wbtc.mint(address(wethWbtc[i]), 1_000_000e8);
        }
        forging = new ForgingPool(address(weth), address(wbtc), 50e6);
        weth.mint(address(forging), 1_000_000 ether);

        // Revenue and stray tokens the account already holds; no buy may spend them.
        usdc.mint(address(keeper), 1_000e6);
        weth.mint(address(keeper), 1 ether);
        wbtc.mint(address(keeper), 1e8);

        for (uint256 i; i < STRATEGIES; i++) {
            address owner = makeAddr(string.concat("owner", vm.toString(i)));
            usdc.mint(owner, 1_000_000e6);
            DCAOnchain.Strategy memory s;
            s.owner = owner;
            s.amount = AMOUNT;
            s.executor = address(keeper);
            s.nextExecution = uint40(block.timestamp);
            s.period = 1 hours;
            s.feeBps = uint16(15 + (i % 5) * 21);
            s.maxSlippageBps = uint16(50 + 50 * i);
            s.sellToken = address(usdc);
            s.sellMaxAge = 1 days;
            (s.buyToken, s.buyFeed) = i % 2 == 0 ? (address(weth), address(ethFeed)) : (address(wbtc), address(btcFeed));
            s.buyMaxAge = 1 days;
            s.sellFeed = address(usdcFeed);
            vm.startPrank(owner);
            usdc.approve(dca.predictSpender(s, 0), type(uint256).max);
            dca.createStrategy(s, 0);
            vm.stopPrank();
        }
    }

    function buy(uint256 idSeed, uint256 deliverSeed, uint256 routeSeed, uint256 minKeepSeed) external {
        uint256 id = idSeed % STRATEGIES;
        DCAOnchain.Strategy memory s = dca.getStrategy(id);
        (address[] memory path, address[] memory pools) = _route(s.buyToken == address(weth), routeSeed);
        uint256 deliver = bound(deliverSeed, 0, 0.06 ether);
        if (s.buyToken == address(wbtc)) deliver = bound(deliverSeed, 0, 0.002e8);

        // Up to 2 USDC: about what a 100 USDC buy keeps at these borders, so both outcomes occur.
        uint256 minKeep = bound(minKeepSeed, 0, 2e6);

        uint256 usdcBefore = usdc.balanceOf(address(keeper));
        uint256 wethBefore = weth.balanceOf(address(keeper));
        uint256 wbtcBefore = wbtc.balanceOf(address(keeper));
        vm.prank(address(keeper));
        try keeper.buy(id, deliver, minKeep, path, pools) {
            buys++;
            uint256 usdcAfter = usdc.balanceOf(address(keeper));
            if (usdcAfter < usdcBefore) _violate("K-1: a buy spent sell token the account already held");
            if (usdcAfter < usdcBefore + minKeep) _violate("K-3: a buy kept less than the minimum it was given");
            if (usdcAfter > usdcBefore + s.amount - uint256(s.amount) * s.feeBps / 10_000) {
                _violate("K-1: a buy kept more than the strategy paid in");
            }
            if (weth.balanceOf(address(keeper)) != wethBefore || wbtc.balanceOf(address(keeper)) != wbtcBefore) {
                _violate("K-1: a buy moved a token other than the sell token");
            }
        } catch {}
    }

    function strangerCalls(uint256 which, uint256 idSeed, uint256 routeSeed) external {
        (address[] memory path, address[] memory pools) = _route(routeSeed % 2 == 0, routeSeed);
        uint256 id = idSeed % STRATEGIES;
        uint256 pick = which % 3;
        vm.prank(stranger);
        if (pick == 0) {
            try keeper.buy(id, 0, 0, path, pools) {
                _violate("K-2: a stranger started a buy");
            } catch {}
        } else if (pick == 1) {
            try keeper.uniswapV3SwapCallback(1, -1, abi.encode(uint256(0), path, pools)) {
                _violate("K-2: a stranger was paid through the swap callback");
            } catch {}
        } else {
            try keeper.onDCAExecute(id, 0, abi.encode(uint256(0), path, pools)) {
                _violate("K-2: a stranger ran the execution callback");
            } catch {}
        }
    }

    /// @dev The account's key moves its revenue out with a plain token transfer.
    function moveRevenueOut(uint256 amount) external {
        uint256 held = usdc.balanceOf(address(keeper));
        amount = bound(amount, 0, held);
        vm.prank(address(keeper));
        usdc.transfer(address(this), amount);
        swept += amount;
    }

    /// @dev Moves time; the feeds keep publishing, so only the schedule decides what is due.
    function warp(uint256 seconds_) external {
        vm.warp(block.timestamp + bound(seconds_, 1, 2 hours));
        usdcFeed.set(usdcFeed.answer(), block.timestamp);
        ethFeed.set(ethFeed.answer(), block.timestamp);
        btcFeed.set(btcFeed.answer(), block.timestamp);
    }

    /// @dev Moves the feeds away from the fixed pool prices, so some buys cost more than they are paid.
    function setPrice(uint256 ethPrice, uint256 btcPrice) external {
        ethFeed.set(int256(bound(ethPrice, 1_800e8, 2_200e8)), block.timestamp);
        btcFeed.set(int256(bound(btcPrice, 57_600e8, 70_400e8)), block.timestamp);
    }

    /// @dev A WETH or WBTC route, sometimes through a dear pool, a forging first pool, or for the wrong token.
    function _route(bool forWeth, uint256 seed) internal view returns (address[] memory path, address[] memory pools) {
        bool wrong = seed % 7 == 0;
        if (forWeth != wrong) {
            path = new address[](2);
            (path[0], path[1]) = (address(usdc), address(weth));
            pools = new address[](1);
            pools[0] = address(usdcWeth[(seed / 7) % 3]);
        } else {
            path = new address[](3);
            (path[0], path[1], path[2]) = (address(usdc), address(weth), address(wbtc));
            pools = new address[](2);
            (pools[0], pools[1]) = (address(usdcWeth[(seed / 7) % 3]), address(wethWbtc[(seed / 21) % 2]));
        }
        if (seed % 5 == 0) pools[0] = address(forging);
    }

    function _violate(string memory why) internal {
        violations++;
        lastViolation = why;
    }
}

/// @dev The promises the keeper account's code keeps:
///      K-1 A buy spends only the sell token it received, never what the account already held, and moves no
///          other token.
///      K-2 Only the account itself starts a buy, and the callbacks accept only the pool being waited on.
///      K-3 A buy that succeeds leaves the account at least `minKeep` more sell token than before it.
contract KeeperExecutorInvariantTest is Test {
    KeeperExecutorHandler internal handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        handler = new KeeperExecutorHandler();
        targetContract(address(handler));
    }

    function invariant_everyCallKeptItsPromises() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());
    }

    /// @dev K-1 across the whole run: the revenue the account started with is never spent by buys, and tokens
    ///      other than the sell token never move.
    function invariant_buysNeverSpendTheAccountsHoldings() public view {
        KeeperExecutor keeper = handler.keeper();
        assertGe(handler.usdc().balanceOf(address(keeper)) + handler.swept(), 1_000e6, "K-1: revenue was spent");
        assertEq(handler.weth().balanceOf(address(keeper)), 1 ether, "K-1: WETH moved");
        assertEq(handler.wbtc().balanceOf(address(keeper)), 1e8, "K-1: WBTC moved");
    }
}
