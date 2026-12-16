// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {DCAOnchain} from "../../src/DCAOnchain.sol";
import {KeeperExecutor} from "../../src/KeeperExecutor.sol";

abstract contract GasForkBase is Test {
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    DCAOnchain dca;
    address keeper;
    address owner;
    DCAOnchain.Strategy s;

    function setUp() public virtual {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, 26_442_000);
        dca = new DCAOnchain();
        uint256 key;
        (keeper, key) = makeAddrAndKey("gas keeper");
        vm.signAndAttachDelegation(address(new KeeperExecutor(dca)), key);
        owner = makeAddr("gas owner");
        deal(USDC, owner, 1_000e6);
        s.owner = owner;
        s.amount = 100e6;
        s.executor = keeper;
        s.nextExecution = uint40(block.timestamp);
        s.period = 15 minutes;
        s.maxSlippageBps = 60;
        s.feeBps = 15;
        s.sellToken = USDC;
        s.sellMaxAge = 90_000;
        s.buyToken = WETH;
        s.buyMaxAge = 7_200;
        s.sellFeed = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;
        s.buyFeed = 0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419;
    }

    function _register() internal {
        address spender = dca.predictSpender(s, 0);
        vm.startPrank(owner);
        (bool ok,) = USDC.call(abi.encodeWithSignature("approve(address,uint256)", spender, 500e6));
        require(ok);
        dca.createStrategy(s, 0);
        vm.stopPrank();
    }

    function _buy() internal returns (uint256 used) {
        address[] memory path = new address[](2);
        path[0] = USDC;
        path[1] = WETH;
        address[] memory pools = new address[](1);
        pools[0] = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
        vm.prank(keeper);
        uint256 before = gasleft();
        KeeperExecutor(payable(keeper)).buy(0, 0, 0, path, pools);
        used = before - gasleft();
    }
}

contract CreationGasForkTest is GasForkBase {
    function test_gas_creation() public {
        DCAOnchain.Strategy memory strategy = s;
        vm.prank(owner);
        uint256 before = gasleft();
        dca.createStrategy(strategy, 0);
        uint256 used = before - gasleft();
        console2.log("creation call gas", used);
        assertEq(dca.strategyCount(), 1);
    }
}

contract FirstBuyGasForkTest is GasForkBase {
    function setUp() public override {
        super.setUp();
        _register();
    }

    function test_gas_firstBuy() public {
        uint256 used = _buy();
        console2.log("first buy call gas", used);
        assertGt(used, 0);
    }
}

contract LaterBuyGasForkTest is GasForkBase {
    function setUp() public override {
        super.setUp();
        _register();
        _buy();
        vm.warp(block.timestamp + 15 minutes);
    }

    function test_gas_laterBuy() public {
        uint256 used = _buy();
        console2.log("later buy call gas", used);
        assertGt(used, 0);
    }
}
