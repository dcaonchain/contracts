// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface ISpenderToken {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title StrategySpender
/// @notice An allowance endpoint for one strategy. Only its immutable core may request a token transfer.
/// @dev Used through immutable minimal proxies. No initialization, custody or recovery function.
contract StrategySpender {
    address private immutable _core;

    error NotCore();
    error TokenCallFailed(address token);

    constructor(address core) {
        _core = core;
    }

    /// @notice Transfers from an owner's allowance to this spender, only when requested by its core.
    /// @dev Accepts tokens returning no value; reverts for absent code, a failed call or a false result.
    function pull(address token, address owner, address to, uint256 amount) external {
        if (msg.sender != _core) revert NotCore();
        (bool ok, bytes memory result) = token.call(abi.encodeCall(ISpenderToken.transferFrom, (owner, to, amount)));
        if (!ok || token.code.length == 0 || (result.length > 0 && !abi.decode(result, (bool)))) {
            revert TokenCallFailed(token);
        }
    }
}
