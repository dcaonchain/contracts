// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {StrategySpender} from "./StrategySpender.sol";
import {IPriceFeed} from "./interfaces/IPriceFeed.sol";
import {IDCAExecutor} from "./interfaces/IDCAExecutor.sol";

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function decimals() external view returns (uint8);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title DCAOnchain
/// @notice Recurring purchases from the owner's wallet through an allowance unique to each strategy.
///         Each buy keeps the strategy's protocol fee in the sell token, pays the net input to its executor,
///         and forwards all callback delivery to the owner after checking the oracle floor on that net input.
/// @dev No protocol owner, pause, upgrades or constructor arguments. Outside a buy this contract holds only
///      fees and tokens sent to it directly; the fee recipient may claim any of them, and controls nothing else.
///      Executor-supplied calldata can never authorize an allowance pull.
contract DCAOnchain {
    /// @notice A recurring buy. `owner == address(0)` means the strategy does not exist or was cancelled.
    struct Strategy {
        /// @dev Pays the sell token and receives the buy token. Always the creator.
        address owner;
        /// @dev Sell token taken per buy. Changeable by the owner.
        uint96 amount;
        /// @dev The only address allowed to execute, or `address(0)` for anyone. Changeable by the owner; `update`
        ///      always sets it, so passing `address(0)` there opens the strategy rather than keeping the executor.
        address executor;
        /// @dev Start of the next slot. Set by the creator as the first buy time; each buy moves it forward by
        ///      whole periods, as `period` is at that buy, to the first slot that starts after the buy, so missed
        ///      slots are skipped. A changed period takes effect from the current `nextExecution`.
        uint40 nextExecution;
        /// @dev Seconds between slots. Changeable by the owner.
        uint32 period;
        /// @dev How far below the Chainlink-fair amount a delivery may fall, in basis points. It covers the
        ///      executor's costs and reward. At most `MAX_SLIPPAGE_BPS`. Changeable by the owner. The floor follows
        ///      the feeds, which may trail the market by their deviation threshold: an executor that buys at such a
        ///      moment keeps that lag on top of the border, and a price that multiplies two feeds carries both.
        uint16 maxSlippageBps;
        /// @dev Set by the owner to stop buys without cancelling.
        bool paused;
        address sellToken;
        /// @dev Oldest accepted age, in seconds, of the sell feed's answer.
        uint32 sellMaxAge;
        address buyToken;
        /// @dev Oldest accepted age, in seconds, of the buy feed's answer.
        uint32 buyMaxAge;
        /// @dev Chainlink-shaped USD price feeds for the sell and buy tokens. Use feeds that their operator updates,
        ///      such as Chainlink's: with a feed that anyone can update by submitting a signed price, an open
        ///      executor could submit the most favourable recent price just before it buys. Nothing binds a feed to
        ///      its token: swapped or wrong feeds set a wrong floor, so check `minAmountOut` before approving.
        address sellFeed;
        address buyFeed;
        /// @dev Protocol fee on gross input, in basis points, from MIN_FEE_BPS to MAX_FEE_BPS. Fixed at creation.
        uint16 feeBps;
    }

    uint256 public constant MAX_SLIPPAGE_BPS = 300;
    uint256 public constant MIN_FEE_BPS = 15;
    uint256 public constant MAX_FEE_BPS = 100;
    uint256 public constant MAX_PRICE_AGE = 7 days;
    uint256 public constant MIN_PERIOD = 15 minutes;
    /// @dev The protocol treasury, a 2-of-3 Safe. Fixed in the bytecode so the constructor takes no arguments.
    address public constant INITIAL_FEE_RECIPIENT = 0x310d228297ce1014b33B93F052008FEC3A0329E5;
    address private immutable _spenderImplementation;
    address public feeRecipient = INITIAL_FEE_RECIPIENT;
    address public pendingFeeRecipient;
    mapping(address owner => uint256) public ownerNonce;
    mapping(uint256 id => address) public spenderOf;
    uint256 private constant BPS = 10_000;

    uint256 public strategyCount;
    mapping(uint256 id => Strategy) private _strategies;
    bool private transient _executing;

    event StrategyCreated(uint256 indexed id, address indexed owner, Strategy strategy, address spender);
    /// @dev `amount` is the fee requested from the spender; a token may credit less.
    event FeeAccrued(uint256 indexed id, address indexed token, uint256 amount);
    /// @dev `amount` is the balance sent; a token may credit the recipient less.
    event FeesClaimed(address indexed token, address indexed recipient, uint256 amount);
    event FeeRecipientProposed(address indexed current, address indexed proposed);
    event FeeRecipientAccepted(address indexed previous, address indexed current);
    event StrategyUpdated(uint256 indexed id, uint96 amount, uint32 period, uint16 maxSlippageBps, address executor);
    event StrategyPaused(uint256 indexed id);
    event StrategyResumed(uint256 indexed id);
    event StrategyCancelled(uint256 indexed id);
    event Executed(uint256 indexed id, address indexed executor, uint256 amountIn, uint256 amountOut);

    error InvalidStrategy();
    error InvalidNonce(uint256 expected, uint256 actual);
    error NotFeeRecipient();
    error InvalidRecipient();
    error UnknownStrategy(uint256 id);
    error NotOwner();
    error NotExecutor();
    error StrategyIsPaused(uint256 id);
    error NotDue(uint256 nextExecution);
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error StalePrice(address feed);
    error Reentrancy();
    error TokenCallFailed(address token);

    modifier onlyOwner(uint256 id) {
        if (_strategies[id].owner != msg.sender) revert NotOwner();
        _;
    }

    constructor() {
        _spenderImplementation = address(new StrategySpender(address(this)));
    }

    modifier nonReentrant() {
        if (_executing) revert Reentrancy();
        _executing = true;
        _;
        _executing = false;
    }

    /// @notice Predicts the spender for these exact initial parameters and owner nonce, before creation.
    /// @dev A different strategy or nonce predicts a different address. Updates keep the original spender.
    function predictSpender(Strategy calldata strategy, uint256 nonce) public view returns (address) {
        return Clones.predictDeterministicAddress(_spenderImplementation, _salt(strategy, nonce), address(this));
    }

    /// @notice Registers a strategy for its caller and deploys its unique spender. Approve that spender only.
    /// @dev Reverts on a stale owner nonce, invalid parameters or broken/stale feeds.
    function createStrategy(Strategy calldata strategy, uint256 expectedNonce) external returns (uint256 id) {
        if (
            strategy.owner != msg.sender || strategy.amount == 0 || strategy.period < MIN_PERIOD || strategy.paused
                || strategy.maxSlippageBps > MAX_SLIPPAGE_BPS || strategy.sellToken == strategy.buyToken
                || strategy.feeBps < MIN_FEE_BPS || strategy.feeBps > MAX_FEE_BPS || strategy.sellMaxAge == 0
                || strategy.sellMaxAge > MAX_PRICE_AGE || strategy.buyMaxAge == 0 || strategy.buyMaxAge > MAX_PRICE_AGE
        ) revert InvalidStrategy();
        uint256 nonce = ownerNonce[msg.sender];
        if (nonce != expectedNonce) revert InvalidNonce(expectedNonce, nonce);
        _minAmountOut(strategy); // reverts on a broken or stale feed

        ownerNonce[msg.sender] = nonce + 1;
        id = strategyCount++;
        address spender = Clones.cloneDeterministic(_spenderImplementation, _salt(strategy, nonce));
        spenderOf[id] = spender;
        _strategies[id] = strategy;
        emit StrategyCreated(id, msg.sender, strategy, spender);
    }

    function _salt(Strategy calldata strategy, uint256 nonce) private pure returns (bytes32) {
        return keccak256(abi.encode(strategy.owner, nonce, keccak256(abi.encode(strategy))));
    }

    /// @notice Changes the fields the owner may change. The schedule's grid keeps its current `nextExecution`.
    /// @dev Every field is set, `executor` included: restate the current executor to keep it.
    function update(uint256 id, uint96 amount, uint32 period, uint16 maxSlippageBps, address executor)
        external
        onlyOwner(id)
    {
        if (amount == 0 || period < MIN_PERIOD || maxSlippageBps > MAX_SLIPPAGE_BPS) revert InvalidStrategy();
        Strategy storage s = _strategies[id];
        s.amount = amount;
        s.period = period;
        s.maxSlippageBps = maxSlippageBps;
        s.executor = executor;
        emit StrategyUpdated(id, amount, period, maxSlippageBps, executor);
    }

    function pause(uint256 id) external onlyOwner(id) {
        _strategies[id].paused = true;
        emit StrategyPaused(id);
    }

    /// @notice Lets buys run again. Slots that passed while paused are not made up: the next buy may run at once,
    ///         and the one after it waits for the next slot of the strategy's schedule.
    function resume(uint256 id) external onlyOwner(id) {
        _strategies[id].paused = false;
        emit StrategyResumed(id);
    }

    function cancel(uint256 id) external onlyOwner(id) {
        delete _strategies[id];
        emit StrategyCancelled(id);
    }

    /// @notice Runs one due buy: sends the net input through its spender to the caller, keeps the fee, calls the caller's
    ///         `onDCAExecute`, checks that at least `minAmountOut(id)` of the buy token arrived here, and forwards
    ///         all of it to the owner.
    /// @dev Reverts if the strategy is unknown, paused, not yet due, called by anyone but its executor, priced from
    ///      a stale feed, started from inside another buy, or delivered less than the floor, or if the owner's
    ///      balance or allowance cannot cover `amount`.
    // The buy token balance is read after the fee pull, so a fee never counts as delivery, and before the
    // executor's callback: the difference is the delivery. A nested buy or a claim is refused, so nothing else
    // can move that balance in between.
    // slither-disable-next-line reentrancy-balance,reentrancy-no-eth
    function execute(uint256 id, bytes calldata data) external nonReentrant returns (uint256 amountOut) {
        Strategy memory s = _strategies[id];
        if (s.owner == address(0)) revert UnknownStrategy(id);
        if (s.paused) revert StrategyIsPaused(id);
        if (s.executor != address(0) && s.executor != msg.sender) revert NotExecutor();
        if (block.timestamp < s.nextExecution) revert NotDue(s.nextExecution);
        // Written before the callback, so the same slot cannot be bought twice.
        uint256 slotsPassed = (block.timestamp - s.nextExecution) / s.period + 1;
        _strategies[id].nextExecution = uint40(s.nextExecution + slotsPassed * s.period);

        uint256 minOut = _minAmountOut(s);
        uint256 fee = uint256(s.amount) * s.feeBps / BPS;
        StrategySpender spender = StrategySpender(spenderOf[id]);
        spender.pull(s.sellToken, s.owner, msg.sender, s.amount - fee);
        if (fee != 0) {
            spender.pull(s.sellToken, s.owner, address(this), fee);
            emit FeeAccrued(id, s.sellToken, fee);
        }
        uint256 balanceBefore = IERC20(s.buyToken).balanceOf(address(this));
        IDCAExecutor(msg.sender).onDCAExecute(id, minOut, data);
        amountOut = IERC20(s.buyToken).balanceOf(address(this)) - balanceBefore;
        if (amountOut < minOut) revert InsufficientOutput(amountOut, minOut);
        _callToken(s.buyToken, abi.encodeCall(IERC20.transfer, (s.owner, amountOut)));

        emit Executed(id, msg.sender, s.amount, amountOut);
    }

    function getStrategy(uint256 id) external view returns (Strategy memory) {
        return _strategies[id];
    }

    /// @notice The least buy token the next buy of strategy `id` must deliver at current prices. Reverts with
    ///         `UnknownStrategy` or `StalePrice`.
    function minAmountOut(uint256 id) external view returns (uint256) {
        Strategy memory s = _strategies[id];
        if (s.owner == address(0)) revert UnknownStrategy(id);
        return _minAmountOut(s);
    }

    /// @dev amount x sellPrice / buyPrice, rescaled from token and feed decimals, minus the slippage band, in one
    ///      division rounded up: the floor is never below the fair amount less the band, and never zero.
    ///      `amount` is a uint96, so realistic prices and decimals cannot overflow; extreme ones revert.
    function _minAmountOut(Strategy memory s) internal view returns (uint256) {
        (uint256 sellPrice, uint256 sellPriceDecimals) = _price(s.sellFeed, s.sellMaxAge);
        (uint256 buyPrice, uint256 buyPriceDecimals) = _price(s.buyFeed, s.buyMaxAge);
        uint256 netAmount = s.amount - uint256(s.amount) * s.feeBps / BPS;
        uint256 buyScale = 10 ** (IERC20(s.buyToken).decimals() + buyPriceDecimals);
        uint256 sellScale = 10 ** (IERC20(s.sellToken).decimals() + sellPriceDecimals);
        return Math.mulDiv(
            netAmount * sellPrice, buyScale * (BPS - s.maxSlippageBps), buyPrice * sellScale * BPS, Math.Rounding.Ceil
        );
    }

    function _price(address feed, uint256 maxAge) internal view returns (uint256 price, uint256 decimals) {
        // Round ids and the start time say nothing the age and the answer do not.
        // slither-disable-next-line unused-return
        (, int256 answer,, uint256 updatedAt,) = IPriceFeed(feed).latestRoundData();
        if (answer <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxAge) {
            revert StalePrice(feed);
        }
        // forge-lint: disable-next-line(unsafe-typecast) answer is positive here
        return (uint256(answer), IPriceFeed(feed).decimals());
    }

    /// @notice Sends this contract's whole balance of `token` to the fee recipient. Only the fee recipient may call it.
    /// @dev This contract's balance is the claimable amount: a buy leaves only its fee behind, so whatever a token
    ///      credits for a fee, or adds or removes by rebasing, is claimed whole without the caller naming an amount.
    ///      Refused during a buy. Reverts if the token refuses the transfer, as some do for a zero amount.
    function claim(address token) external nonReentrant returns (uint256 amount) {
        if (msg.sender != feeRecipient) revert NotFeeRecipient();
        amount = IERC20(token).balanceOf(address(this));
        _callToken(token, abi.encodeCall(IERC20.transfer, (msg.sender, amount)));
        emit FeesClaimed(token, msg.sender, amount);
    }

    /// @notice Proposes a new fee recipient without changing the current payment destination.
    function proposeFeeRecipient(address next) external {
        if (msg.sender != feeRecipient) revert NotFeeRecipient();
        if (next == address(0) || next == address(this)) revert InvalidRecipient();
        pendingFeeRecipient = next;
        emit FeeRecipientProposed(msg.sender, next);
    }

    /// @notice Accepts the right to claim everything this contract holds. Only the proposed recipient may accept.
    function acceptFeeRecipient() external {
        if (msg.sender != pendingFeeRecipient) revert NotFeeRecipient();
        address previous = feeRecipient;
        feeRecipient = msg.sender;
        pendingFeeRecipient = address(0);
        emit FeeRecipientAccepted(previous, msg.sender);
    }

    /// @dev Makes an ERC-20 call that must succeed, accepting tokens that return nothing instead of `true`.
    function _callToken(address token, bytes memory call) private {
        (bool ok, bytes memory result) = token.call(call);
        if (!ok || token.code.length == 0 || (result.length > 0 && !abi.decode(result, (bool)))) {
            revert TokenCallFailed(token);
        }
    }
}
