# DCA Onchain contracts

Smart contracts for DCA Onchain, a non-custodial protocol for recurring token purchases. A user
approves a token allowance once, and each scheduled buy takes a fixed amount from their own wallet
and delivers the purchased token back to it. A user's funds stay in their wallet until each buy.

## How it works

**A strategy.** The owner sets the sell token, the buy token, a USD price feed for each, the amount
per buy, the period between buys and a border: how far below the amount at the price feeds' prices a
delivery may fall, at most 3%. The strategy can name one executor or leave execution open to anyone.

**One allowance per strategy.** Creating a strategy deploys a spender contract for it alone. The
owner approves that spender, never the core contract. Its address can be predicted before creation
with `ownerNonce` and `predictSpender`, so the approval and the creation can be sent together.
Only the core can pull through a spender, and only for its own strategy's buys.

**A buy.** When a slot is due, the executor calls `execute`. The core pulls the amount from the
owner's wallet: the fee to itself and the rest to the executor. The executor then has to deliver
the buy token to the core, which checks it against the floor computed from the price feeds and
forwards all of it to the owner. A short delivery reverts the whole buy. Each buy moves the schedule
to the next slot after it, so missed slots are skipped rather than made up.

**Owner control.** Only the owner can change the amount, period, border and executor, pause, resume
or cancel. Tokens, feeds, price ages and the fee are fixed at creation. Revoking the allowance at
the token stops that strategy's buys, with or without cancelling.

## Fees

Each strategy fixes a fee at creation, from 0.15% to 1%, taken in the sell token from every buy.
The floor is computed on the amount after the fee. Fees stay in the core until the fee recipient
claims them.

Separately from the fee, the executor keeps any sell token it does not spend delivering the floor
or more. The border caps that at the feeds' prices; a feed that lags the market can add to it.

The fee recipient can claim the core's balance of a token and hand the role to a new address, which
must accept before it takes effect. Tokens sent to the core directly, by mistake or otherwise, are
part of that balance and are claimed with the fees. The fee recipient has no other power: it cannot
change a strategy or pull from a user's wallet. The core has no owner, no pause and no upgrade path.

## Contracts

| Path | Role |
|---|---|
| `contracts/src/DCAOnchain.sol` | The core: strategy records, the schedule, the price-feed floor on every buy, and fees |
| `contracts/src/StrategySpender.sol` | One minimal clone per strategy; the only address an owner approves |
| `contracts/src/KeeperExecutor.sol` | Code an executor account can run through EIP-7702: buys each delivery along a Uniswap V3 route and keeps the sell token it did not need |
| `contracts/src/CompositeFeed.sol` | A Chainlink-shaped feed that multiplies two feeds, for a token without a direct USD feed |
| `contracts/src/interfaces/` | The executor callback and the price-feed interface |
| `contracts/test/` | Unit, invariant and Ethereum mainnet fork tests |

The NatSpec in each file documents its access control, events and revert conditions.

## Risks the design accepts

- **The floor follows the feeds.** A feed can trail the market by its deviation threshold, and an
  executor that buys at such a moment keeps that lag on top of the border.
- **Feeds are the owner's choice.** Nothing binds a feed to its token. Check `minAmountOut` before
  approving.
- **A phished update.** An owner tricked into signing an update can be made to name a new executor,
  a larger amount, a period as short as 15 minutes and the maximum 3% border. Tokens, feeds and the
  fee stay fixed, and buys stay within the remaining allowance.
- **Buy tokens that charge on transfer.** The floor is measured at the core, so such a token gives
  the owner less than the floor.

## Build

Requires [Foundry](https://getfoundry.sh).

```sh
git clone https://github.com/dcaonchain/contracts.git
cd contracts
git submodule update --init
cd contracts
forge build
```

Compiler settings and remappings are in `contracts/foundry.toml`.

## Test

From `contracts/`, the unit and invariant tests run offline:

```sh
forge test --no-match-path 'test/fork/*'
```

`test/fork` runs against a fork of Ethereum mainnet at a fixed past block, so it needs an RPC that
serves historical state. Without `MAINNET_RPC_URL` those tests skip.

```sh
FOUNDRY_PROFILE=fork MAINNET_RPC_URL=<rpc url> forge test --match-path 'test/fork/*'
```

## Security

See [SECURITY.md](SECURITY.md). Please do not report vulnerabilities in public issues.

## License

[MIT](LICENSE).
