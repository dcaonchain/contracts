// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPriceFeed} from "../../src/interfaces/IPriceFeed.sol";
import {IDCAExecutor} from "../../src/interfaces/IDCAExecutor.sol";
import {DCAOnchain} from "../../src/DCAOnchain.sol";

contract MockERC20 {
    string public name;
    uint8 public immutable decimals;
    bool public returnsNothing;
    /// @dev Refuses every transfer by returning false instead of reverting, as some tokens do.
    bool public returnsFalse;
    mapping(address => bool) public blocked;
    bool public chargesFee;
    /// @dev Reverts on a transfer of zero, as some tokens do.
    bool public refusesZero;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory name_, uint8 decimals_) {
        name = name_;
        decimals = decimals_;
    }

    function setReturnsNothing(bool value) external {
        returnsNothing = value;
    }

    function setReturnsFalse(bool value) external {
        returnsFalse = value;
    }

    function setBlocked(address to, bool value) external {
        blocked[to] = value;
    }

    function setChargesFee(bool value) external {
        chargesFee = value;
    }

    function setRefusesZero(bool value) external {
        refusesZero = value;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += chargesFee ? amount - amount / 100 : amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) public virtual returns (bool) {
        if (returnsFalse) return false;
        _move(msg.sender, to, amount);
        return _result();
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (returnsFalse) return false;
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return _result();
    }

    function _move(address from, address to, uint256 amount) private {
        require(!refusesZero || amount != 0, "zero amount");
        require(!blocked[to], "blocked recipient");
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += chargesFee ? amount - amount / 100 : amount;
    }

    function _result() private view returns (bool) {
        if (returnsNothing) {
            assembly {
                return(0, 0)
            }
        }
        return true;
    }
}

contract MockFeed is IPriceFeed {
    uint8 public immutable decimals;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        set(answer_, block.timestamp);
    }

    function set(int256 answer_, uint256 updatedAt_) public {
        answer = answer_;
        updatedAt = updatedAt_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

/// @dev Delivers a configurable amount of the buy token from its own inventory.
contract MockExecutor is IDCAExecutor {
    DCAOnchain public immutable dca;
    MockERC20 public immutable buyToken;
    /// @dev Delivered = minAmountOut + bonus - shortfall.
    uint256 public bonus;
    uint256 public shortfall;
    uint256 public reenterId = type(uint256).max;
    uint256 public lastMinAmountOut;
    bytes public lastData;

    constructor(DCAOnchain dca_, MockERC20 buyToken_) {
        dca = dca_;
        buyToken = buyToken_;
    }

    function configure(uint256 bonus_, uint256 shortfall_) external {
        bonus = bonus_;
        shortfall = shortfall_;
    }

    function setReenter(uint256 id) external {
        reenterId = id;
    }

    function run(uint256 id, bytes calldata data) external returns (uint256) {
        return dca.execute(id, data);
    }

    function onDCAExecute(uint256, uint256 minAmountOut, bytes calldata data) external {
        require(msg.sender == address(dca), "caller");
        lastMinAmountOut = minAmountOut;
        lastData = data;
        if (reenterId != type(uint256).max) dca.execute(reenterId, "");
        (bool ok,) =
            address(buyToken).call(abi.encodeCall(MockERC20.transfer, (address(dca), minAmountOut + bonus - shortfall)));
        require(ok, "delivery");
    }
}

interface IUniswapV3SwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// @dev A Uniswap V3 pool stand-in with a fixed price: selling `in` of tokenA returns `in * num / den` of tokenB,
///      and the reverse uses the inverse. Like the real pool it pays out first, then calls back and checks that it
///      was paid. `fillBps` below 10,000 simulates a pool that runs out of liquidity on an exact-input swap.
contract MockPool {
    address public immutable token0;
    address public immutable token1;
    address public immutable tokenA;
    uint256 public immutable num;
    uint256 public immutable den;
    uint256 public fillBps = 10_000;

    constructor(address tokenA_, address tokenB, uint256 num_, uint256 den_) {
        (token0, token1) = tokenA_ < tokenB ? (tokenA_, tokenB) : (tokenB, tokenA_);
        tokenA = tokenA_;
        num = num_;
        den = den_;
    }

    function setFillBps(uint256 value) external {
        fillBps = value;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        (address tokenIn, address tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 amountIn;
        uint256 amountOut;
        if (amountSpecified > 0) {
            amountIn = uint256(amountSpecified) * fillBps / 10_000;
            amountOut = tokenIn == tokenA ? amountIn * num / den : amountIn * den / num;
        } else {
            // Exact output, rounded up against the buyer like the real pool.
            amountOut = uint256(-amountSpecified) * fillBps / 10_000;
            (uint256 n, uint256 d) = tokenIn == tokenA ? (den, num) : (num, den);
            amountIn = (amountOut * n + d - 1) / d;
        }
        MockERC20(tokenOut).transfer(recipient, amountOut);
        (amount0, amount1) =
            zeroForOne ? (int256(amountIn), -int256(amountOut)) : (-int256(amountOut), int256(amountIn));
        uint256 balanceBefore = MockERC20(tokenIn).balanceOf(address(this));
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(MockERC20(tokenIn).balanceOf(address(this)) >= balanceBefore + amountIn, "IIA");
    }
}

/// @dev A pool that, instead of calling back itself, has another contract call the keeper's swap callback, as
///      a malicious pool on a route would.
contract SpoofingPool {
    Accomplice public immutable accomplice = new Accomplice();

    function swap(address, bool, int256, uint160, bytes calldata data) external returns (int256, int256) {
        accomplice.callBack(msg.sender, data);
        return (0, 0);
    }
}

contract Accomplice {
    function callBack(address keeper, bytes calldata data) external {
        IUniswapV3SwapCallback(keeper).uniswapV3SwapCallback(1, -1, data);
    }
}

/// @dev A pool that bills the keeper's callback twice for one swap, as a malicious pool on a route could.
contract DoubleBillingPool {
    address public immutable tokenOut;
    uint256 public immutable owedEach;

    constructor(address tokenOut_, uint256 owedEach_) {
        tokenOut = tokenOut_;
        owedEach = owedEach_;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        uint256 amountOut = uint256(-amountSpecified);
        MockERC20(tokenOut).transfer(recipient, amountOut);
        (amount0, amount1) =
            zeroForOne ? (int256(owedEach), -int256(amountOut)) : (-int256(amountOut), int256(owedEach));
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
    }
}

/// @dev A pool that rewrites the route in its callback data, so the keeper's first payment names another token,
///      as a malicious pool on a route could.
contract ForgingPool {
    address public immutable tokenOut;
    address public immutable forgedToken;
    uint256 public immutable owed;

    constructor(address tokenOut_, address forgedToken_, uint256 owed_) {
        tokenOut = tokenOut_;
        forgedToken = forgedToken_;
        owed = owed_;
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        uint256 amountOut = uint256(-amountSpecified);
        MockERC20(tokenOut).transfer(recipient, amountOut);
        (uint256 hop, address[] memory path, address[] memory pools) = abi.decode(data, (uint256, address[], address[]));
        path[0] = forgedToken;
        (amount0, amount1) = zeroForOne ? (int256(owed), -int256(amountOut)) : (-int256(amountOut), int256(owed));
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, abi.encode(hop, path, pools));
    }
}

/// @dev A first pool outside the factory that pays the delivery itself, then calls back as if it were a later hop
///      with a route of its own, so the account buys `owed` of `forgedOut` from `target` and sends it here.
contract ForgingHopPool {
    address public immutable tokenOut;
    address public immutable forgedIn;
    address public immutable forgedOut;
    address public immutable target;
    uint256 public immutable owed;

    constructor(address tokenOut_, address forgedIn_, address forgedOut_, address target_, uint256 owed_) {
        (tokenOut, forgedIn, forgedOut, target, owed) = (tokenOut_, forgedIn_, forgedOut_, target_, owed_);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata)
        external
        returns (int256 amount0, int256 amount1)
    {
        uint256 amountOut = uint256(-amountSpecified);
        MockERC20(tokenOut).transfer(recipient, amountOut);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (forgedIn, forgedOut);
        address[] memory pools = new address[](1);
        pools[0] = target;
        (int256 a0, int256 a1) = zeroForOne ? (int256(owed), int256(0)) : (int256(0), int256(owed));
        IUniswapV3SwapCallback(msg.sender).uniswapV3SwapCallback(a0, a1, abi.encode(uint256(1), path, pools));
        (amount0, amount1) = zeroForOne ? (int256(0), -int256(amountOut)) : (-int256(amountOut), int256(0));
    }
}
