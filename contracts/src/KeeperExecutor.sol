// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IDCAExecutor} from "./interfaces/IDCAExecutor.sol";
import {DCAOnchain} from "./DCAOnchain.sol";

interface IUniswapV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
}

/// @title KeeperExecutor
/// @notice Code for a keeper account to run through EIP-7702. It executes one DCAOnchain strategy at a time: it
///         receives the strategy's sell token, buys exactly the amount it chooses to deliver along a Uniswap V3
///         route of one or more pools, has it sent straight to DCAOnchain, and keeps the sell token it did not
///         need.
/// @dev The route is bought backwards, as an exact-output swap: the last pool pays the bought token to
///      DCAOnchain first, and each pool's callback pays it by buying its input from the pool before it, until
///      the first pool is paid in the sell token. Only the account itself can start a buy, the callbacks only
///      accept the pool the account is waiting on, and the sell token paid can never exceed what this buy
///      received, so a buy cannot spend what the account already held. That holds for sell tokens whose balance
///      moves only by the amounts transferred: a token that rebases during the pull, or charges its sender more
///      than the amount, can still reach earlier holdings. The code keeps no storage, only
///      transient state, so the account can move to new code without leftovers.
contract KeeperExecutor is IDCAExecutor {
    uint160 private constant MIN_SQRT_RATIO_PLUS_ONE = 4_295_128_740;
    uint160 private constant MAX_SQRT_RATIO_MINUS_ONE =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341;

    DCAOnchain public immutable DCA;

    /// @dev Set by `buy` for the duration of one execution.
    bool private transient _buying;
    /// @dev Sell token this account held before the buy; what is above it was received from the owner.
    uint256 private transient _sellBalanceBefore;
    /// @dev The token this buy received and pays the first pool in, whatever the pool's callback data names.
    address private transient _sellToken;
    /// @dev The sell token this buy may still spend: what it received, until the first pool is paid once.
    uint256 private transient _sellBudget;
    /// @dev The least sell token this buy must leave the account, set by `buy`.
    uint256 private transient _minKeep;
    /// @dev The only pool whose callback is accepted right now.
    address private transient _expectedPool;

    error NotSelf();
    error UnexpectedCaller();
    error InvalidRoute();
    error CostAboveAmount(uint256 cost, uint256 received);
    error KeepBelowMinimum(uint256 kept, uint256 minKeep);
    error PartialFill(uint256 received, uint256 requested);
    error TokenCallFailed(address token);

    modifier onlySelf() {
        if (msg.sender != address(this)) revert NotSelf();
        _;
    }

    constructor(DCAOnchain dca) {
        DCA = dca;
    }

    /// @notice Lets the account be topped up with ETH for gas by a plain transfer.
    /// @dev The account's own key spends its ETH, and moves its tokens with plain token transfers, in ordinary
    ///      transactions; this code only has to accept ETH.
    // slither-disable-next-line locked-ether
    receive() external payable {}

    /// @notice Executes strategy `id`, delivering `deliver` of the buy token, or the strategy's floor if that is
    ///         higher, bought along `path` through `pools`.
    /// @param minKeep The least sell token the buy must leave this account. The strategy is read again when the
    ///                buy lands, so an owner who lowers the amount or the border after the buy was priced, or a
    ///                pool that moved, makes the buy revert once the account would keep less than this. A
    ///                smaller change still succeeds, and the owner gets what it takes from the margin.
    /// @param path  Tokens from the strategy's sell token to its buy token; `pools[i]` trades `path[i]` for
    ///              `path[i + 1]`.
    /// @dev Reverts if the route is malformed, if it costs more sell token than the strategy paid in, if it
    ///      leaves less than `minKeep`, or if DCAOnchain refuses the delivery. A route with the wrong tokens
    ///      fails one of these.
    function buy(uint256 id, uint256 deliver, uint256 minKeep, address[] calldata path, address[] calldata pools)
        external
        onlySelf
    {
        if (pools.length == 0 || path.length != pools.length + 1) revert InvalidRoute();
        _buying = true;
        _minKeep = minKeep;
        _sellBalanceBefore = IERC20Balance(path[0]).balanceOf(address(this));
        // DCAOnchain checks the delivery itself; the amount it reports adds nothing here.
        // slither-disable-next-line unused-return
        DCA.execute(id, abi.encode(deliver, path, pools));
        _buying = false;
    }

    /// @inheritdoc IDCAExecutor
    function onDCAExecute(uint256, uint256 minAmountOut, bytes calldata data) external {
        if (msg.sender != address(DCA) || !_buying) revert UnexpectedCaller();
        (uint256 deliver, address[] memory path, address[] memory pools) =
            abi.decode(data, (uint256, address[], address[]));
        _sellToken = path[0];
        _sellBudget = IERC20Balance(path[0]).balanceOf(address(this)) - _sellBalanceBefore;
        uint256 amountOut = deliver > minAmountOut ? deliver : minAmountOut;
        _buyExactOutput(pools.length - 1, amountOut, address(DCA), path, pools);
        _expectedPool = address(0);
    }

    /// @notice Uniswap V3 swap callback: pays the pool that is owed, buying its input from the previous pool
    ///         on the route, or paying it from this buy's budget when it is the first pool.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        if (msg.sender != _expectedPool || msg.sender == address(0)) revert UnexpectedCaller();
        // forge-lint: disable-next-line(unsafe-typecast) the positive delta is what this account owes the pool
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        (uint256 hop, address[] memory path, address[] memory pools) = abi.decode(data, (uint256, address[], address[]));
        if (hop == 0) {
            uint256 budget = _sellBudget;
            if (owed > budget) revert CostAboveAmount(owed, budget);
            if (budget - owed < _minKeep) revert KeepBelowMinimum(budget - owed, _minKeep);
            // One payment per buy, even from a pool that calls back again.
            _sellBudget = 0;
            _transfer(_sellToken, msg.sender, owed);
        } else {
            _buyExactOutput(hop - 1, owed, msg.sender, path, pools);
        }
    }

    /// @dev Buys exactly `amountOut` of `path[hop + 1]` from `pools[hop]`, sent to `recipient`.
    function _buyExactOutput(
        uint256 hop,
        uint256 amountOut,
        address recipient,
        address[] memory path,
        address[] memory pools
    ) private {
        bool zeroForOne = path[hop] < path[hop + 1];
        _expectedPool = pools[hop];
        (int256 amount0, int256 amount1) = IUniswapV3Pool(pools[hop])
            .swap(
                recipient,
                zeroForOne,
                // forge-lint: disable-next-line(unsafe-typecast) amounts are far below 2^255
                -int256(amountOut),
                zeroForOne ? MIN_SQRT_RATIO_PLUS_ONE : MAX_SQRT_RATIO_MINUS_ONE,
                abi.encode(hop, path, pools)
            );
        // A pool short of liquidity fills only part of an exact-output swap; the owner would still get the
        // floor but lose what was promised above it.
        // forge-lint: disable-next-line(unsafe-typecast) the output delta is negative
        uint256 received = uint256(-(zeroForOne ? amount1 : amount0));
        if (received != amountOut) revert PartialFill(received, amountOut);
    }

    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, bytes memory result) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!ok || token.code.length == 0 || (result.length > 0 && !abi.decode(result, (bool)))) {
            revert TokenCallFailed(token);
        }
    }
}
