// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {console2} from "forge-std/console2.sol";
import {DCAOnchain} from "../../src/DCAOnchain.sol";
import {IDCAExecutor} from "../../src/interfaces/IDCAExecutor.sol";
import {MockERC20, MockFeed} from "../mocks/Mocks.sol";

/// @dev An executor that cheats in whichever way it is armed with, and records whether anything it should not
///      be able to do inside the callback succeeded.
contract CheatingExecutor is IDCAExecutor {
    enum Mode {
        Floor,
        Above,
        Short,
        Nothing,
        Reenter,
        Tamper,
        PullAgain
    }

    uint256 internal constant MODES = 7;

    DCAOnchain public immutable dca;
    Mode public mode;
    uint256 public bonus;
    uint256 public otherId;
    uint256 public delivered;
    uint256 public minOutSeen;
    bool public escaped;

    constructor(DCAOnchain dca_) {
        dca = dca_;
    }

    function arm(uint256 modeSeed, uint256 bonus_, uint256 otherId_) external {
        mode = Mode(modeSeed % MODES);
        bonus = bonus_;
        otherId = otherId_;
        delivered = 0;
        minOutSeen = 0;
        escaped = false;
    }

    function run(uint256 id) external returns (uint256) {
        return dca.execute(id, "");
    }

    function onDCAExecute(uint256 id, uint256 minAmountOut, bytes calldata) external {
        require(msg.sender == address(dca), "caller");
        minOutSeen = minAmountOut;
        DCAOnchain.Strategy memory s = dca.getStrategy(id);
        uint256 out = minAmountOut;
        if (mode == Mode.Above) {
            out += bonus;
        } else if (mode == Mode.Short) {
            out -= 1;
        } else if (mode == Mode.Nothing) {
            out = 0;
        } else if (mode == Mode.Reenter) {
            // Any other strategy that is due and names this executor would do; try them all.
            uint256 count = dca.strategyCount();
            for (uint256 other = otherId % count; other < count; other++) {
                try dca.execute(other, "") {
                    escaped = true;
                } catch {}
            }
        } else if (mode == Mode.Tamper) {
            try dca.cancel(id) {
                escaped = true;
            } catch {}
            try dca.update(id, 1, 1, 0, address(this)) {
                escaped = true;
            } catch {}
            try dca.pause(id) {
                escaped = true;
            } catch {}
        } else if (mode == Mode.PullAgain) {
            try MockERC20(s.sellToken).transferFrom(s.owner, address(this), s.amount) {
                escaped = true;
            } catch {}
        }
        if (out > 0) {
            MockERC20(s.buyToken).mint(address(this), out);
            MockERC20(s.buyToken).transfer(address(dca), out);
        }
        delivered = out;
    }
}

/// @dev Drives DCAOnchain with every caller and every input it accepts, and records each broken promise (M-1 to
///      M-7, listed on DCAOnchainInvariantTest) as it happens, with the reason.
contract DCAOnchainHandler is Test {
    uint256 internal constant OWNERS = 3;
    uint256 internal constant BPS = 10_000;

    DCAOnchain public immutable dca;
    MockERC20 public immutable usdc;
    MockFeed public immutable usdcFeed;
    MockERC20[2] public buyTokens;
    MockFeed[2] public buyFeeds;
    CheatingExecutor[2] public executors;
    address[OWNERS] public owners;
    address public immutable bystander = makeAddr("bystander");
    address public immutable attacker = makeAddr("attacker");

    uint256 public violations;
    string public lastViolation;
    uint256 public buys;
    uint256 public feesEarned;
    uint256 public feesClaimed;
    mapping(address account => uint256) public minted;
    mapping(address account => uint256) public spent;
    mapping(address account => uint256) public sentAway;
    mapping(address token => uint256) public donated;
    mapping(uint256 id => DCAOnchain.Strategy) internal _created;
    mapping(uint256 id => bool) public cancelled;

    constructor(DCAOnchain dca_) {
        dca = dca_;
        usdc = new MockERC20("USDC", 6);
        usdcFeed = new MockFeed(8, 1e8);
        buyTokens[0] = new MockERC20("WETH", 18);
        buyTokens[1] = new MockERC20("WBTC", 8);
        buyFeeds[0] = new MockFeed(8, 2_000e8);
        buyFeeds[1] = new MockFeed(8, 64_000e8);
        executors[0] = new CheatingExecutor(dca);
        executors[1] = new CheatingExecutor(dca);
        for (uint256 i; i < OWNERS; i++) {
            owners[i] = makeAddr(string.concat("owner", vm.toString(i)));
            _fund(owners[i], 1_000_000e6);
            vm.prank(owners[i]);
            usdc.approve(address(dca), type(uint256).max);
        }
        _fund(bystander, 1_000_000e6);
        vm.prank(bystander);
        usdc.approve(address(dca), type(uint256).max);
    }

    // ------------------------------------------------------------------ actions

    function create(
        uint256 ownerSeed,
        uint256 assetSeed,
        uint96 amount,
        uint32 period,
        uint16 bps,
        uint256 execSeed,
        uint32 delay
    ) external {
        DCAOnchain.Strategy memory s =
            _strategy(owners[ownerSeed % OWNERS], assetSeed % 2, amount, period, bps, execSeed, delay);
        uint256 nonce = dca.ownerNonce(s.owner);
        vm.prank(s.owner);
        try dca.createStrategy(s, nonce) returns (uint256 id) {
            _created[id] = s;
            address spender = dca.spenderOf(id);
            vm.prank(s.owner);
            usdc.approve(spender, type(uint256).max);
        } catch {}
    }

    /// @dev Someone tries to register a strategy that pays from another wallet.
    function createForSomeoneElse(uint256 victimSeed, uint256 assetSeed, uint96 amount, uint256 execSeed) external {
        address victim = victimSeed % 2 == 0 ? bystander : owners[victimSeed % OWNERS];
        DCAOnchain.Strategy memory s = _strategy(victim, assetSeed % 2, amount, 1 days, 100, execSeed, 0);
        vm.prank(attacker);
        try dca.createStrategy(s, 0) {
            _violate("M-5: a strategy was created for someone else's wallet");
        } catch {}
    }

    function update(uint256 callerSeed, uint256 idSeed, uint96 amount, uint32 period, uint16 bps, uint256 execSeed)
        external
    {
        (bool any, uint256 id, address caller) = _pick(callerSeed, idSeed);
        if (!any) return;
        address executor = execSeed % 3 == 2 ? address(0) : address(executors[execSeed % 3]);
        vm.prank(caller);
        try dca.update(
            id,
            uint96(bound(amount, 0, 1_000_000e6)),
            uint32(bound(period, 0, 60 days)),
            uint16(bound(bps, 0, 400)),
            executor
        ) {
            _checkOwner(id, caller, "update");
        } catch {}
    }

    function pause(uint256 callerSeed, uint256 idSeed) external {
        (bool any, uint256 id, address caller) = _pick(callerSeed, idSeed);
        if (!any) return;
        vm.prank(caller);
        try dca.pause(id) {
            _checkOwner(id, caller, "pause");
        } catch {}
    }

    function resume(uint256 callerSeed, uint256 idSeed) external {
        (bool any, uint256 id, address caller) = _pick(callerSeed, idSeed);
        if (!any) return;
        vm.prank(caller);
        try dca.resume(id) {
            _checkOwner(id, caller, "resume");
        } catch {}
    }

    function cancel(uint256 callerSeed, uint256 idSeed) external {
        (bool any, uint256 id, address caller) = _pick(callerSeed, idSeed);
        if (!any) return;
        vm.prank(caller);
        try dca.cancel(id) {
            _checkOwner(id, caller, "cancel");
            cancelled[id] = true;
        } catch {}
    }

    struct Before {
        uint256 ownerSell;
        uint256 ownerBuy;
        uint256 callerSell;
        uint256 dcaSell;
        uint256 dcaBuy;
        bool stale;
        uint256 floor;
    }

    function execute(uint256 callerSeed, uint256 idSeed, uint256 modeSeed, uint256 bonus, uint256 otherSeed) external {
        uint256 count = dca.strategyCount();
        if (count == 0) return;
        uint256 id = idSeed % count;
        DCAOnchain.Strategy memory s = dca.getStrategy(id);
        uint256 asset = s.buyToken == address(buyTokens[1]) ? 1 : 0;
        bool fromAttacker = callerSeed % 3 == 2;
        CheatingExecutor ex = executors[callerSeed % 2];
        address caller = fromAttacker ? attacker : address(ex);

        Before memory b;
        b.ownerSell = usdc.balanceOf(s.owner);
        b.ownerBuy = buyTokens[asset].balanceOf(s.owner);
        b.callerSell = usdc.balanceOf(caller);
        b.dcaSell = usdc.balanceOf(address(dca));
        b.dcaBuy = buyTokens[asset].balanceOf(address(dca));
        b.stale = !_fresh(usdcFeed, s.sellMaxAge) || !_fresh(buyFeeds[asset], s.buyMaxAge);
        if (s.owner != address(0) && !b.stale) b.floor = _floor(s, asset);

        bool ok;
        if (fromAttacker) {
            vm.prank(attacker);
            try dca.execute(id, "") {
                ok = true;
            } catch {}
        } else {
            ex.arm(modeSeed, bound(bonus, 1, 1e24), otherSeed % count);
            try ex.run(id) {
                ok = true;
            } catch {}
        }
        if (!ok) return;
        buys++;
        _checkBuy(id, s, asset, caller, ex, fromAttacker, b);
        spent[s.owner] += s.amount;
        feesEarned += uint256(s.amount) * s.feeBps / BPS;
    }

    function _checkBuy(
        uint256 id,
        DCAOnchain.Strategy memory s,
        uint256 asset,
        address caller,
        CheatingExecutor ex,
        bool fromAttacker,
        Before memory b
    ) internal {
        if (s.owner == address(0)) {
            _violate("M-5: a cancelled or unknown strategy bought");
            return;
        }
        if (s.paused) _violate("M-5: a paused strategy bought");
        if (s.executor != address(0) && s.executor != caller) _violate("M-5: someone other than the executor bought");
        if (block.timestamp < s.nextExecution) _violate("M-2: a buy ran before its slot");
        if (b.stale) _violate("M-3: a buy ran at a stale price");
        if (b.ownerSell - usdc.balanceOf(s.owner) != s.amount) _violate("M-1: the owner paid other than amount");
        uint256 fee = uint256(s.amount) * s.feeBps / BPS;
        if (usdc.balanceOf(caller) - b.callerSell != s.amount - fee) {
            _violate("M-1: the caller received other than amount");
        }

        uint256 next = dca.getStrategy(id).nextExecution;
        if (next <= block.timestamp || next - s.period > block.timestamp || (next - s.nextExecution) % s.period != 0) {
            _violate("M-2: the next slot is not the first slot of the grid after the buy");
        }

        uint256 received = buyTokens[asset].balanceOf(s.owner) - b.ownerBuy;
        if (!fromAttacker) {
            if (ex.escaped()) _violate("M-7: the executor did something forbidden inside the callback");
            if (ex.minOutSeen() != b.floor) {
                _violate("M-3: the floor differs from the Chainlink-fair amount less the border");
            }
            if (received != ex.delivered()) _violate("M-3: the owner did not receive everything delivered");
        }
        if (received < b.floor) _violate("M-3: the owner received less than the floor");
        if (usdc.balanceOf(address(dca)) != b.dcaSell + fee || buyTokens[asset].balanceOf(address(dca)) != b.dcaBuy) {
            _violate("M-4: a buy changed the contract's balances");
        }
    }

    /// @dev Moves time; Chainlink keeps publishing three times in four, and goes quiet otherwise.
    function warp(uint256 seconds_, uint256 quietSeed) external {
        vm.warp(block.timestamp + bound(seconds_, 1, 3 days));
        if (quietSeed % 4 == 0) return;
        usdcFeed.set(usdcFeed.answer(), block.timestamp);
        buyFeeds[0].set(buyFeeds[0].answer(), block.timestamp);
        buyFeeds[1].set(buyFeeds[1].answer(), block.timestamp);
    }

    function setPrice(uint256 feedSeed, uint256 price, uint256 age, uint256 brokenSeed) external {
        uint256 which = feedSeed % 3;
        MockFeed feed = which == 0 ? usdcFeed : buyFeeds[which - 1];
        (uint256 lo, uint256 hi) = which == 0 ? (0.9e8, 1.1e8) : which == 1 ? (100e8, 20_000e8) : (1_000e8, 500_000e8);
        int256 answer = brokenSeed % 20 == 0 ? int256(0) : int256(bound(price, lo, hi));
        feed.set(answer, block.timestamp - bound(age, 0, 3 hours));
    }

    function fund(uint256 ownerSeed, uint256 amount) external {
        _fund(owners[ownerSeed % OWNERS], bound(amount, 0, 1_000_000e6));
    }

    function approve(uint256 ownerSeed, uint256 amount) external {
        uint256 count = dca.strategyCount();
        if (count == 0) return;
        uint256 id = ownerSeed % count;
        address who = _created[id].owner;
        address spender = dca.spenderOf(id);
        vm.prank(who);
        usdc.approve(spender, amount % 4 == 0 ? type(uint256).max : bound(amount, 0, 1_000_000e6));
    }

    function claim() external {
        address recipient = dca.feeRecipient();
        uint256 held = usdc.balanceOf(address(dca));
        uint256 before = usdc.balanceOf(recipient);
        vm.prank(recipient);
        uint256 paid = dca.claim(address(usdc));
        if (paid != held || usdc.balanceOf(recipient) != before + held || usdc.balanceOf(address(dca)) != 0) {
            _violate("claim did not pay the whole balance to the accepted recipient");
        }
        feesClaimed = feesEarned;
        donated[address(usdc)] = 0;
    }

    function handover(uint256 seed, bool accept) external {
        address current = dca.feeRecipient();
        address next = address(uint160(0xF000 + seed % 10));
        vm.prank(current);
        dca.proposeFeeRecipient(next);
        if (dca.feeRecipient() != current) _violate("proposal changed recipient before acceptance");
        if (accept) {
            vm.prank(next);
            dca.acceptFeeRecipient();
            if (dca.feeRecipient() != next) _violate("acceptance did not change recipient");
        }
    }

    function sendAway(uint256 ownerSeed, uint256 amount) external {
        address who = owners[ownerSeed % OWNERS];
        amount = bound(amount, 0, usdc.balanceOf(who));
        vm.prank(who);
        usdc.transfer(attacker, amount);
        sentAway[who] += amount;
    }

    function donate(uint256 tokenSeed, uint256 amount) external {
        MockERC20 token = tokenSeed % 3 == 0 ? usdc : buyTokens[tokenSeed % 2];
        amount = bound(amount, 1, 1e24);
        token.mint(address(dca), amount);
        donated[address(token)] += amount;
    }

    // ------------------------------------------------------------------ views for the invariants

    function created(uint256 id) external view returns (DCAOnchain.Strategy memory) {
        return _created[id];
    }

    function owner(uint256 i) external view returns (address) {
        return owners[i];
    }

    function buyToken(uint256 i) external view returns (MockERC20) {
        return buyTokens[i];
    }

    // ------------------------------------------------------------------ helpers

    function _strategy(
        address owner_,
        uint256 asset,
        uint96 amount,
        uint32 period,
        uint16 bps,
        uint256 execSeed,
        uint32 delay
    ) internal view returns (DCAOnchain.Strategy memory s) {
        s.owner = owner_;
        s.amount = uint96(bound(amount, 1, 1_000_000e6));
        s.executor = execSeed % 3 == 2 ? address(0) : address(executors[execSeed % 3]);
        s.nextExecution = uint40(block.timestamp + bound(delay, 0, 3 days));
        s.period = uint32(bound(period, 15 minutes, 60 days));
        s.maxSlippageBps = uint16(bound(bps, 0, 300));
        s.feeBps = uint16(15 + execSeed % 86);
        s.sellToken = address(usdc);
        s.sellMaxAge = 1 days;
        s.buyToken = address(buyTokens[asset]);
        s.buyMaxAge = 2 hours;
        s.sellFeed = address(usdcFeed);
        s.buyFeed = address(buyFeeds[asset]);
    }

    /// @dev A strategy and a caller that is its owner half the time and an attacker otherwise.
    function _pick(uint256 callerSeed, uint256 idSeed) internal view returns (bool any, uint256 id, address caller) {
        uint256 count = dca.strategyCount();
        if (count == 0) return (false, 0, address(0));
        id = idSeed % count;
        address owner_ = dca.getStrategy(id).owner;
        caller = callerSeed % 2 == 0 && owner_ != address(0) ? owner_ : attacker;
        any = true;
    }

    function _checkOwner(uint256 id, address caller, string memory what) internal {
        if (caller != _created[id].owner || cancelled[id]) {
            _violate(string.concat("M-5: someone other than the owner could ", what));
        }
    }

    function _fresh(MockFeed feed, uint256 maxAge) internal view returns (bool) {
        return feed.answer() > 0 && feed.updatedAt() <= block.timestamp && block.timestamp - feed.updatedAt() <= maxAge;
    }

    /// @dev The floor as M-3 states it: Chainlink-fair amount for `amount`, less the border, rounded up.
    function _floor(DCAOnchain.Strategy memory s, uint256 asset) internal view returns (uint256) {
        uint256 sellPrice = uint256(usdcFeed.answer());
        uint256 buyPrice = uint256(buyFeeds[asset].answer());
        return Math.mulDiv(
            (s.amount - uint256(s.amount) * s.feeBps / BPS) * sellPrice,
            10 ** (buyTokens[asset].decimals() + 8) * (BPS - s.maxSlippageBps),
            buyPrice * 10 ** (usdc.decimals() + 8) * BPS,
            Math.Rounding.Ceil
        );
    }

    function _fund(address account, uint256 amount) internal {
        usdc.mint(account, amount);
        minted[account] += amount;
    }

    function _violate(string memory why) internal {
        violations++;
        lastViolation = why;
    }
}

/// @dev The promises DCAOnchain keeps under any sequence of calls by anyone:
///      M-1 An owner's sell token leaves their wallet only through a buy of their own strategy, exactly its
///          `amount` per buy; approving without a strategy costs nothing.
///      M-2 One buy per slot: a buy runs at or after `nextExecution` and moves it to the first slot after the buy.
///      M-3 Every buy delivers at least the Chainlink-fair amount less the border, at fresh prices, and the owner
///          receives everything delivered.
///      M-4 The contract holds only unclaimed fees and tokens sent to it directly.
///      M-5 Only the owner controls a strategy, only its executor (or anyone, when none is named) buys, and a
///          paused or cancelled strategy never buys.
///      M-6 Owner, tokens, feeds and price ages never change; cancelling clears the record.
///      M-7 Nothing forbidden succeeds from inside the executor's callback.
contract DCAOnchainInvariantTest is Test {
    DCAOnchain internal dca;
    DCAOnchainHandler internal handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        dca = new DCAOnchain();
        handler = new DCAOnchainHandler(dca);
        targetContract(address(handler));
    }

    /// @dev M-2, M-3, M-5 and M-7, checked call by call in the handler.
    function invariant_everyCallKeptItsPromises() public view {
        assertEq(handler.violations(), 0, handler.lastViolation());
    }

    /// @dev M-1: an owner's sell token moves only by their own transfers and by their buys.
    function invariant_ownersLoseOnlyWhatTheirBuysTook() public view {
        for (uint256 i; i < 3; i++) {
            address owner = handler.owner(i);
            assertEq(
                handler.usdc().balanceOf(owner),
                handler.minted(owner) - handler.spent(owner) - handler.sentAway(owner),
                "M-1: an owner's balance moved other than by a buy"
            );
        }
    }

    /// @dev M-1: approving the contract without a strategy costs nothing.
    function invariant_aBystanderKeepsEverything() public view {
        address bystander = handler.bystander();
        assertEq(handler.usdc().balanceOf(bystander), handler.minted(bystander), "M-1: the bystander lost funds");
    }

    /// @dev M-4: the contract holds only unclaimed fees and what was sent to it directly.
    function invariant_theContractHoldsOnlyDonations() public view {
        MockERC20[3] memory tokens = [handler.usdc(), handler.buyToken(0), handler.buyToken(1)];
        for (uint256 i; i < 3; i++) {
            assertEq(
                tokens[i].balanceOf(address(dca)),
                handler.donated(address(tokens[i])) + (i == 0 ? handler.feesEarned() - handler.feesClaimed() : 0),
                "M-4: the contract kept tokens"
            );
        }
    }

    /// @dev M-6: fixed fields never change, and cancelling clears the record.
    function invariant_fixedFieldsStayFixed() public view {
        uint256 count = dca.strategyCount();
        for (uint256 id; id < count; id++) {
            DCAOnchain.Strategy memory s = dca.getStrategy(id);
            if (handler.cancelled(id)) {
                assertEq(s.owner, address(0), "M-6: a cancelled strategy kept its owner");
                assertEq(s.amount, 0, "M-6: a cancelled strategy kept its amount");
                assertEq(s.sellToken, address(0), "M-6: a cancelled strategy kept its tokens");
                continue;
            }
            DCAOnchain.Strategy memory c = handler.created(id);
            assertEq(s.feeBps, c.feeBps, "fee changed");
            assertEq(s.owner, c.owner, "M-6: owner changed");
            assertEq(s.sellToken, c.sellToken, "M-6: sell token changed");
            assertEq(s.buyToken, c.buyToken, "M-6: buy token changed");
            assertEq(s.sellFeed, c.sellFeed, "M-6: sell feed changed");
            assertEq(s.buyFeed, c.buyFeed, "M-6: buy feed changed");
            assertEq(s.sellMaxAge, c.sellMaxAge, "M-6: sell price age changed");
            assertEq(s.buyMaxAge, c.buyMaxAge, "M-6: buy price age changed");
        }
    }

    function afterInvariant() public view {
        console2.log("strategies", dca.strategyCount(), "buys", handler.buys());
    }
}
