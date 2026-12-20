# Orelyx contracts

The Solidity contracts behind [Orelyx](https://orelyx.vercel.app), a memecoin launchpad on Robinhood Chain: the Launcher
that creates every coin and the token it deploys. Both can be rebuilt from the sources in this repository byte for byte,
and the Launcher that runs on chain can be compared with the build (see [Reproduce the build](#reproduce-the-build)).

## Deployed on Robinhood Chain

The Launcher and the treasury are on Robinhood Chain mainnet (chain ID 4663). Each coin has its own `OrelyxToken`.

| Contract | Chain | Address | Role |
| :--- | :--- | :--- | :--- |
| `OrelyxLauncher` | Robinhood Chain (4663) | [`0xc443BE67e2DAfCf19b9Cdbbf41B65e9C5930A080`](https://robinhoodchain.blockscout.com/address/0xc443BE67e2DAfCf19b9Cdbbf41B65e9C5930A080) | Launches coins, is the hook of every Orelyx pool, holds every locked position and shares the fees |
| `OrelyxToken` | Robinhood Chain (4663) | One per coin, deployed by the Launcher | The ERC-20 of a coin |
| Treasury | Robinhood Chain (4663) | [`0x979B295977ee405b58870b401a47EF66C5e79F29`](https://robinhoodchain.blockscout.com/address/0x979B295977ee405b58870b401a47EF66C5e79F29) | Receives the 15% share of the fees. Fixed in the Launcher at deployment |

The Launcher address comes from the deployment script in the Orelyx app. No deployment of the Launcher on the development
network (46630) is listed here.

## OrelyxLauncher

One contract that launches coins, guards their first seconds against snipers, holds their liquidity and shares the trading
fees with the creator. It has no owner and no admin function.

| Property | Value |
| :--- | :--- |
| Supply of every coin | `SUPPLY` = 1,000,000,000 tokens with 18 decimals |
| Trading fee | `TRADE_FEE` = 9000 (0.9%, in hundredths of a basis point) |
| Launch window fee | `SNIPE_FEE` = 990000 (99%) for `SNIPE_SECONDS` = 6 seconds after a launch |
| Creator share of the fees | `CREATOR_BPS` = 8500 (85%). The other 15% goes to `treasury` |
| First buy | At most `MAX_FIRST_BUY` = 1 ETH, sent with the `launch` call |
| Pool | ETH (`currency0`) and the coin (`currency1`), tick spacing `160`, dynamic fee, this contract as the hook |
| Position | `TICK_LOWER` -887200 to `TICK_UPPER` 200160, opened at `TICK_START` 200480 so it holds coins only |

### Functions

| Function | What it does |
| :--- | :--- |
| `launch(name, symbol)` payable | Deploys the token, creates the pool, adds the whole supply as one position owned by the Launcher and, when ETH is sent, makes the creator's first buy. All in one transaction |
| `collect(coin)` | Collects the fees of a coin's position and pays them out: 85% to the creator, 15% to the treasury. Anyone can call it, the payout never goes to the caller |
| `withdraw()` | Pays out ETH that could not be sent to a recipient earlier (`owedEth`) |
| `keyFor(coin)` | The Uniswap v4 pool key of a coin |
| `coins(coin)` | `creator`, `positionId` and `launchTime` of a coin. The creator is `address(0)` for a token the Launcher did not launch |
| `beforeInitialize`, `beforeSwap` | Uniswap v4 hook callbacks. Only this contract can create pools that use it, and `beforeSwap` sets the fee of every swap: 99% inside the launch window, 0.9% after it. The creator's own first buy is made by the Launcher and pays 0.9% |
| `unlockCallback` | The PoolManager callback for the first buy |

| Event | When |
| :--- | :--- |
| `Launched(coin, creator, positionId, name, symbol, firstBuyEth, firstBuyCoins)` | A coin was launched |
| `FeesCollected(coin, creator, ethToCreator, coinToCreator, ethToTreasury, coinToTreasury)` | Fees were paid out |

### Why the liquidity cannot be removed

The Launcher owns the position NFT of every coin and has no code path that decreases its liquidity (it only calls a
decrease of zero to settle fees), transfers or approves the position, or changes the fee, the fee split or the treasury.
There is no owner who could add one. The window is measured in seconds, not blocks, because `block.number` on Arbitrum
Orbit chains such as Robinhood Chain reports the block of the parent chain.

As a v4 hook, the Launcher was deployed with CREATE2 to an address whose lowest 14 bits are `0x2080`
(`BEFORE_INITIALIZE | BEFORE_SWAP`).

## OrelyxToken

A plain ERC-20 with a fixed supply, built on OpenZeppelin `ERC20` 5.6.1.

| Property | Value |
| :--- | :--- |
| Supply | Minted once, in the constructor, to the Launcher |
| Owner | None. There is no owner, no admin and no upgrade path |
| Minting, burning, tax, blacklist, pause | None |
| Permit2 | The constructor gives the deployer (the Launcher) the maximum Permit2 allowance (`0x000000000022D473030F116dDEE9F6B43aC78BA3`) so it can add liquidity without an approve transaction |
| Immutables | None. Every coin has the same runtime code, so its keccak256 hash identifies the code |

The runtime hash of the token is `0xc13e2614ccd75fa31743325673fa6673fdcaadbb282e367876dc295875fc6111`. The Orelyx app and
[Orelyx-apps/verify](https://github.com/Orelyx-apps/verify) use it to recognise a coin.

## Layout

| Path | Contents |
| :--- | :--- |
| `src/OrelyxLauncher.sol`, `src/OrelyxToken.sol` | The sources |
| `artifacts/OrelyxLauncher.json` | Compiler, ABI, creation bytecode, runtime length, immutable slots, masked runtime SHA-256 |
| `artifacts/OrelyxToken.json` | Compiler, ABI, creation bytecode, runtime length, runtime keccak256 |
| `scripts/reproduce.mjs` | Rebuilds the sources and compares them with the artifacts and with the chain |

## Build and test

Needs Node 20 or newer. No Foundry: the script uses `solc-js`.

```bash
npm ci
npm test      # 11 tests: rebuild, ABI surface, fee constants
```

## Reproduce the build

Compiler `solc 0.8.26`, optimizer on with 200 runs, EVM version `paris`, `@openzeppelin/contracts` 5.6.1. No Foundry is
needed: the script uses `solc-js`.

```bash
npm ci
npm run reproduce
npm run reproduce:onchain
```

```
compiler  0.8.26+commit.8a97fa7a.Emscripten.clang
launcher  sha256 357c097bb51e568a4921ffb9250e30b529597252685014c61dc5481bdd4660d9
token     keccak256 0xc13e2614ccd75fa31743325673fa6673fdcaadbb282e367876dc295875fc6111
match    launcher.bytecode
...
match    onchain 0xc443BE67e2DAfCf19b9Cdbbf41B65e9C5930A080 on 4663 (11934 bytes)
Reproduced: the sources build to the artifacts.
```

`reproduce:onchain` reads the code of the deployed Launcher from the Robinhood Chain RPC, zeroes the 19 immutable slots
(the PoolManager, PositionManager, Permit2 and treasury addresses, which are fixed at deployment) and compares the SHA-256
with the build. The script exits with `0` when everything matches, `1` when something differs and `2` when the chain
cannot be read. `npm test` runs the comparison with the artifacts and checks the ABI surface.

## Related

- [interfaces](https://github.com/Orelyx-apps/interfaces): ABIs and addresses
- [docs](https://github.com/Orelyx-apps/docs): how Orelyx works
- [verify](https://github.com/Orelyx-apps/verify): checks that an address is the Launcher or a coin it launched

## License

MIT
