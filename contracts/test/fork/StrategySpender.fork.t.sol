// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DCAOnchain} from "../../src/DCAOnchain.sol";
import {MockERC20, MockFeed, MockExecutor} from "../mocks/Mocks.sol";

contract OwnerBatch {
    function start(DCAOnchain dca, DCAOnchain.Strategy calldata strategy) external returns (uint256) {
        require(msg.sender == address(this), "account only");
        uint256 nonce = dca.ownerNonce(address(this));
        address spender = dca.predictSpender(strategy, nonce);
        (bool zero,) = strategy.sellToken.call(abi.encodeWithSignature("approve(address,uint256)", spender, 0));
        (bool approved,) =
            strategy.sellToken.call(abi.encodeWithSignature("approve(address,uint256)", spender, 3_000e6));
        require(zero && approved, "approve");
        return dca.createStrategy(strategy, nonce);
    }
}

contract StrategySpenderForkTest is Test {
    function test_fork_delegatedOwnerBatchesRealUsdtApprovalAndCreation() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc, 26_442_000);
        address usdt = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
        DCAOnchain dca = new DCAOnchain();
        MockERC20 bought = new MockERC20("buy token", 18);
        MockExecutor executor = new MockExecutor(dca, bought);
        bought.mint(address(executor), 1 ether);
        (address owner, uint256 key) = makeAddrAndKey("delegated owner");
        vm.signAndAttachDelegation(address(new OwnerBatch()), key);
        deal(usdt, owner, 5_000e6);
        DCAOnchain.Strategy memory s;
        s.owner = owner;
        s.amount = 100e6;
        s.executor = address(executor);
        s.nextExecution = uint40(block.timestamp);
        s.period = 15 minutes;
        s.maxSlippageBps = 60;
        s.feeBps = 15;
        s.sellToken = usdt;
        s.sellMaxAge = 90_000;
        s.buyToken = address(bought);
        s.buyMaxAge = 7_200;
        s.sellFeed = address(new MockFeed(8, 1e8));
        s.buyFeed = address(new MockFeed(8, 2_000e8));
        address predicted = dca.predictSpender(s, 0);
        vm.prank(owner);
        uint256 id = OwnerBatch(owner).start(dca, s);
        assertEq(dca.spenderOf(id), predicted);
        assertEq(MockERC20(usdt).allowance(owner, predicted), 3_000e6);
        executor.run(id, "");
        assertEq(MockERC20(usdt).balanceOf(owner), 4_900e6);
        assertEq(MockERC20(usdt).balanceOf(address(executor)), 99_850_000);
        assertEq(MockERC20(usdt).balanceOf(address(dca)), 150_000, "the fee stays in the core");
        assertGt(bought.balanceOf(owner), 0);
    }
}
