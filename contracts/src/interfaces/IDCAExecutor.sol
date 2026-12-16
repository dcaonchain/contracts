// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Implemented by whoever executes DCAOnchain buys.
interface IDCAExecutor {
    /// @notice Called by DCAOnchain right after it moved the strategy's net input, its `amount` less the protocol
    ///         fee, of sell token from the owner to the executor. Before returning, the executor must transfer at least `minAmountOut` of the
    ///         buy token to DCAOnchain, or the whole buy reverts.
    /// @param id           The strategy being executed.
    /// @param minAmountOut The least buy token DCAOnchain accepts for this buy.
    /// @param data         Passed through unchanged from `execute`.
    function onDCAExecute(uint256 id, uint256 minAmountOut, bytes calldata data) external;
}
