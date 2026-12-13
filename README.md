# Pika Mint mode contracts

[中文](README.zh-CN.md)

Pika's second launch mode, **Mint mode (铸造发射)**. It is separate from Pika's curve launches
(`pika-meme/pika-contracts`, on OpenFour): the two modes share no contracts, storage or roles.

Since `v2.0.0` Mint mode is **standalone**. Up to `v1.3.0` its tokens were created through OpenFour Core with a preset
that migrated at once; now `PikaMintFactory` creates them itself, and nothing here uses, or is registered with,
OpenFour. A launch has no inner market: its whole supply goes to a fixed-price seed sale, and after the sale the token
trades on its own PancakeSwap V2 pair against USDT, under the Mint market's rules.

## Lifecycle and fund flows

1. **Creation.** The creator calls `PikaMintFactory.createLaunch(name, symbol, params, salt, deadline, signature)`. In
   one transaction the factory clones the token with CREATE2 (EIP-1167), creates its empty PancakeSwap V2 pair, clones
   the launch's seed contract and mints the whole supply of 1,000,000,000 tokens to it. It costs the creator gas only:
   no fee, no approval, no first buy.
   - The call needs the platform server's EIP-712 signature:
     `Create(address creator,bytes32 salt,bytes32 launch,uint256 deadline)`, with
     `launch = keccak256(abi.encode(name, symbol, params))` and `creator` the caller. The factory checks every
     parameter range itself; the signature only decides who may create what.
   - The token's address depends only on the factory, its token implementation and the salt. Pika's addresses end in
     6666: the server searches such salts ahead of time and signs one into each creation. The contracts do not check
     the ending.

2. **Seed sale (`PikaMintSeed`).** A fixed-price sale with the launch's target (1,000 to 1,000,000 USDT) and base cap
   per address (10 USDT to 5% of the target). Each contribution needs the platform server's EIP-712 signature for the
   contributor, which also carries a cap and a weight; the contract clamps both (cap between the base and
   min(base × (1 + bonusCapX), 10% of the target), weight between 1× and the launch's maximum, in 1% steps) and applies
   them only to a launch with a warm-up. The sale is first come, first served, with the last contribution partly filled.
   Optionally it is oversubscribed: contributions are accepted until the deadline and everyone is filled by weight
   (water-filling: `allocation()`; pro rata when everyone weighs 1×). If the threshold (at least 30%) is missed by the
   deadline, or the pool is not opened within the grace period, every contributor gets their USDT back in full.
   - **Warm-up (optional, 1 to 90 days).** The seed starts on the hour after it (`seedStart()`); nobody can
     contribute before. During it the server collects registrations and invitations; the points become each
     account's signed cap and weight. The creator may `cancel()` before the start: the supply is burned and the
     creator cannot start another warm-up for 7 days. One warm-up per creator at a time.
3. **Opening.** Anyone can open once the sale is due. Of the filled USDT, the treasury share is paid out: 80% to the
   launch's wallet and 20% to the platform. The rest goes into the PancakeSwap V2 pair with tokens at the open price,
   and the LP tokens go to `0xdead`. The pair must be empty, and before the opening the token moves only to or from
   the launch's own accounts, so nobody can front-run the pool. Contributors' tokens are pushed in batches or claimed. The rest of the supply:
   - **Plain Mint:** goes to `0xdead`. The price is fixed by the treasury share,
     target × (2 − share) ÷ 1,000,000,000 USDT, so a full raise hands out the whole supply.
   - **登阶门票 (stair Mint):** is burned and recorded as the Mint contract's minting allowance on the token
     (`mintable()`).
4. **登阶门票 (`PikaStairMint`), days 1–360.**
   - **Tickets and allowance.** Tickets in USDT. Each Mint needs the server's signature for the wallet's daily quota and
     is checked against the lifetime cap, the day's global quota and a TWAP pause rule. Tokens are minted on demand
     within the allowance; total supply + allowance ≤ 1B at all times.
   - **Where the payment goes.** The treasury share goes out at once (80% / 20%). Of the pool share, α buys on the pair
     up to the day's price limit, and the rest is added as liquidity with its LP tokens to `0xdead`.
   - **Price steps and the end.** Ticket price and floor step up by rounds. A round has at least 100 tickets, and a
     Mint that would deliver no token reverts. From day 361 (UTC+8) the allowance is void for good, and `finish` sends
     the leftover dust on.
5. **Trading (`PikaMintMarket`).** The token asks the market on every transfer to or from its pair:
   - **Which transfers out of the pair pass.** Only paid buys (the pair's constant-product check already holds) and
     liquidity removals pass. Flash swaps and skims are refused.
   - **Price limit.** While the guard lasts (登阶门票, days 1–360), a buy may not take the price above the day's limit
     (涨停).
   - **Tax and fee.** The trade tax (0–5% each way) and the platform's 0.3% fee are taken in the token and sent to the
     launch's tax splitter. Every router, aggregator and wallet trades the PancakeSwap pair directly; the Pika router
     (`PikaMintRouter`) only adds "buy up to the limit and stop".
   - **Other venues.** Before the opening, and for a 登阶门票 during days 1–360, transfers to or from any other
     recognisable trading venue are refused. That covers V2 / V3 pools and forks, Trader Joe, iZiSwap, Maverick, DODO,
     Curve-style pools and PancakeSwap StableSwap, Uniswap v4 / Pancake Infinity vaults, Balancer-style vaults and
     BentoBox. A plain Mint trades anywhere once open.
6. **Tax splitter (`PikaMintTaxSplitter`).** `settle()` burns the burn share and sells the rest in limited amounts near
   the average price for USDT. It then splits the USDT: holder dividends, liquidity and the project wallet by the
   launch's fixed split, and the fee to the platform. Dividends are paid in USDT or, if chosen at creation, in the
   token. `claim` cannot send to the pair.
7. **Limit orders and liquidity.**
   - **Limit orders (`PikaMintOrderBook`).** Buy orders escrow USDT; sell orders only take an allowance. The platform
     keeper fills orders at or better than their limit (by average price), and the owner of an order can cancel it at
     any time.
   - **Liquidity (`PikaMintLiquidity`).** Adds and removes liquidity on a launch's pair without the sale charge; the
     market recognises it through a one-time bind.

8. **盈利税回收 (profit tax reclaim, `PikaMintReclaim`).** An optional app of a launch, exclusive with 登阶门票. Priced and
   opened as a plain Mint; chosen at creation with `FloorParams {enabled, profitTaxBps, injectBps}` (0–95% and 0–10% of
   the raise out of the treasury share, not both zero).
   - **Cost ledger.** The token keeps every account's total USDT cost (`costOf`): the seed price, what a buy paid into
     the pair (at most what its tokens need by the reserves), moved pro rata by transfers. Tokens from liquidity
     removals, dividends and other platform accounts cost 0.
   - **Profit tax.** A sale on the official pair pays `profitTaxBps` of (proceeds after the sell tax − cost), none on a
     loss. The part of the tokens that covers it is swapped in the same transfer and its USDT goes straight to the
     launch's reclaim pool. Tokens entering the pair any other way (adding liquidity, mistaken transfers) count as a
     sale; untaxed liquidity through `PikaMintLiquidity` is refused for these launches.
   - **Reclaim pool.** One clone per launch, holding USDT only: no owner, no withdrawal, no setting. Reclaim price =
     its USDT ÷ (total supply − `0xdead` − its own tokens). USDT leaves in two ways, and both check inside the pool
     that it pays at most the reclaim price for every token burned, so the price never falls: `support()` (anyone;
     buys on the pair below the reclaim price and burns; a sale triggers it first, and its failure never blocks the
     sale) and `redeem()` (only `PikaMintRouter`, which splits one sale between the pair and the pool).
   - `PikaMintRouter.quoteSell(token, account, tokensIn)` gives a sale's full breakdown ahead of it.

## Roles and trust

- **No contract has an admin path to user funds.**
  - Seed sale: refunds and claims never need a signature or an owner.
  - Mint, splitter, order book and reclaim pool: no owner.
  - Market: its one-time binds (liquidity contract, factory) are made by the deployer in the deployment run and cannot
    be repeated. The factory has no owner, and the token implementation is deployed by its constructor.
- **`PikaMintConfig` is owned by the platform treasury Safe** (2-of-3, `0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877`).
  The Safe can:
  - set the signer and the platform fee recipient;
  - narrow (never widen) the parameter bounds, for launches created afterwards;
  - pause new creations.

  The Safe reaches no launch's funds.
- **Signer** (`0x5A04d41369262e75bCbdEC11B33A00762533cc32` for mainnet, an EOA held by the server). It decides which
  launches are created, who may contribute to a seed sale and how many tickets a wallet may mint per day, within the
  on-chain rules.
  It reaches no funds. The Safe can replace it.
- **Keeper.** The platform's keeper pushes seed tokens and refunds, settles splitters and fills limit orders. Every
  one of these calls is open to anyone, and the contracts check the outcome, so the keeper holds no special role.

## Repository layout

| Path | Content |
| --- | --- |
| `src/` | All Mint contracts. `src/libraries/` holds the clone arguments, V2 arithmetic and fee math; `src/interfaces/` the launch parameter types. |
| `script/` | `DeployPikaMintMainnet.s.sol` (the mainnet deployment, not broadcast yet). |
| `test/` | Unit tests and BNB Chain mainnet fork tests (below). |
| `lib/` | Git submodules at fixed commits: forge-std v1.12.0, OpenZeppelin Contracts v5.4.0. |

Source comments sometimes cite Pika's internal design documents ("design §n", `docs/…`) and requirement numbers
(需求 / R…). Those documents are not part of this repository; the comments state the rule they refer to.

## Build and test

Requires Foundry and a BNB Chain mainnet RPC endpoint (any full node; the fork tests read current state):

```bash
git clone --recurse-submodules https://github.com/pika-meme/pika-contracts-mint.git
cd pika-contracts-mint
forge build
RPC_URL=<bsc mainnet rpc> forge test
```

Without `RPC_URL` the fork tests are skipped. `PIKA_FORK_BLOCK` pins the fork block. 131 tests, all passing at the
tagged commit:

| Test | What it covers |
| --- | --- |
| `PikaMintArgs.t.sol` | Clone immutable-argument encoding. |
| `PikaMintCreation.fork.t.sol` | Creation: the address of a salt searched ahead (ending 6666), what is set up, every way a signature is refused (another creator, other parameters, expired, replayed, another signer), the pause, parameter refusals. |
| `PikaMintLaunch.fork.t.sol` | Seed sale (signatures, caps, first come first served, oversubscription, refunds), opening, 登阶门票 Mint rules, rounds, expiry, tax settlement and dividends. |
| `PikaMintMarket.fork.t.sol` | Market rules against the real PancakeSwap V2: buys, sales, liquidity, price limit, refused flash swaps and foreign venues, tax and fee. |
| `PikaMintWarmup.fork.t.sol` | The launch's target and base cap, the warm-up (start on the hour, signed cap, one at a time, cancel and cooldown) and the weighted oversubscribed fill (examples and a fuzz test of its sum). |
| `PikaMintOrdersLiquidity.fork.t.sol` | Limit orders (fill at or better than the limit, cancel, expiry refunds) and untaxed liquidity. |
| `PikaMintProfitTax.fork.t.sol` | 盈利税回收: parameter ranges, the opening injection, the cost ledger (oversubscription, aggregators, burns, dividends, removals, overpaying), the tax at 0% / 95% / cost 0 / a loss, liquidity taxed as a sale, buybacks never above the reclaim price, the router's split against its quote to the wei, direct redemptions from the router only, everyone selling out, and fuzzed operation sequences (the reclaim price never falls; the costs never exceed the USDT paid). |
| `DeployPikaMintMainnet.fork.t.sol` | The mainnet deployment script: pre-flight refusals, deployment checks, then a 登阶门票 and a plain Mint created, opened and traded. |
| `probe/V2Mechanics.fork.t.sol` | PancakeSwap V2 mechanics the market relies on. |

## Versions

- **`v2.1.0`** (2026-12-13), the app 盈利税回收 (profit tax reclaim):
  - `LaunchParams` gains `FloorParams floor` at the end (`abi.encode` is 38 words), so `createLaunch` and the signed
    launch hash change. New refusals: with 登阶门票, rates out of range, an injection above the treasury share, both zero.
  - New: `PikaMintReclaim`, `libraries/PikaMintFloor.sol`. The factory takes the reclaim implementation as its seventh
    constructor address and has `reclaimOf(token)`.
  - `PikaMintToken`: `costOf`, `basisOf`. `PikaMintMarket`: `onFloorTransfer`, event `ProfitTaxed`. `PikaMintRouter`:
    `quoteSell`, and `sell` splits a sale between the pair and the reclaim pool. `PikaMintOrderBook`: a sell order's
    fillable amount counts the profit tax, so a limit stays net of everything. `PikaMintLiquidity`: refuses adds.
  - Plain Mints and 登阶门票 launches keep their rules and code paths.
- **`v2.0.0`** (2026-12-12), standalone, no OpenFour:
  - `PikaMintFactory.createLaunch(name, symbol, params, salt, deadline, signature)` replaces the creation through
    OpenFour Core, its preset validator, the migrate module and the technical first buy. `LaunchCreated` carries
    `creator`, `name` and `symbol`; `predictToken(salt)` is new; `coreRecord`, `validate`, `bindTokenImplementation`,
    `isLaunchToken` and `CreationDust` are gone. The constructor takes six addresses and deploys the token
    implementation itself.
  - `PikaMintToken` no longer inherits `OpenFourToken`: a plain ERC20 with the same transfer rules, dividend ledger and
    on-demand supply, initialized once by the factory.
  - `PikaMintConfig` loses the preset list (`setPreset`, `presetAllowed`).
  - `src/openfour/`, `openfour/`, `pika/` and `script/build_openfour.sh` are removed; one compiler setting for all
    contracts (solc 0.8.26, cancun, 200 runs).
  - The market, seed sale, ticket Mint, tax splitter, router, order book and liquidity contract keep their rules.
- **`v1.3.0`** (2026-12-11), a configurable seed sale with an optional warm-up:
  - `LaunchParams` gains `seedTarget`, `capPerAddress` and `WarmupParams warmup` at the end (`abi.encode` is 35 words;
    the token module's schema lists 14 fields). The factory checks the target (1,000–1,000,000 USDT), the base cap
    (10 USDT–5% of the target), a plain Mint's price `plainPriceE18(seedTarget, treasuryBps)`, a 登阶门票 open price
    of at least target ÷ 20,000,000, the ticket defaults scaled by target ÷ 10,000, and the warm-up's ranges.
  - `PikaMintSeed.contribute(amount, cap, weightBps, deadline, signature)` signs
    `Contribute(address account,uint256 cap,uint256 weightBps,uint256 deadline)`. An oversubscribed raise is filled by
    weight (`allocation()`, stored at the opening with `Allocated(fillNum, fillDen)`). `cancel()` during the warm-up
    (`Status.Cancelled`). `Contributed` carries the weight. `LaunchCreated` carries `seedStart` and `deadline`;
    the factory has `warmingUntil`, `warmBlockedUntil` and `WarmupCancelled`.
  - Of the three contracts registered with OpenFour, `PikaMintTokenModule` changes (the schema);
    `PikaMintToken` and `PikaMintMigrateModule` build to the same bytecode as `v1.2.0`.
- **`v1.2.0`** (2026-12-05), after a further review of the Mint contracts:
  - `PikaStairMint.mint` takes `maxCost`, after `signature`:
    `mint(tickets, maxTickets, inviter, signature, maxCost, minTokensOut, deadline)`. A payment above it reverts with
    `CostExceeded(cost, maxCost)`. Before, a round filled by others while a Mint waited raised its payment, up to the
    caller's allowance: `minTokensOut` did not bound it, because at an unchanged delivery price the larger payment
    also delivers more tokens.
  - `PikaMintTokenModule.moduleEncodeSchema()` lists `oversubscribe`, the eleventh field of `LaunchParams`: the flat
    encoding of the published fields is now `abi.encode(LaunchParams)`. The ten fields published before were a word
    short of what the factory decodes.
  - Of the three contracts registered with OpenFour, `PikaMintTokenModule` changes (the schema only);
    `PikaMintToken` and `PikaMintMigrateModule` build to the same bytecode as `v1.1.0`.
- **`v1.1.0`** (2026-12-05), after an external review of `v1.0.0` found that one ticket per round with a rising
  floor could take the floor to the edge of `uint256` and halt a launch's ticket Mint (no funds at risk):
  - `PikaMintConfig`: `Bounds.minTicketsPerRound`, hard limit 100 (`HARD_MIN_TICKETS_PER_ROUND`). The `Bounds` struct
    has one more field, so `bounds()`, `hardLimits()`, `setBounds()` and `BoundsSet` change shape.
  - `PikaMintFactory`: refuses a launch with fewer tickets per round than the bound.
  - `PikaStairMint`: a Mint whose delivery rounds to zero reverts (`InvalidAmount`), whatever `minTokensOut` is.
  - The three contracts registered with OpenFour (`PikaMintToken`, `PikaMintTokenModule`, `PikaMintMigrateModule`)
    are unchanged.
- **`v1.0.0`** (2026-12-04): first version for review.

## Deployments

- **BNB Chain mainnet:** not deployed.
- **BNB Chain testnet:** quote a test USDT. Deployed from `v2.1.0`.

  | Contract | Address |
  | --- | --- |
  | Factory | `0xc57f24C6459cA1B76872283721692ce480404b06` |
  | Market | `0xCfB9bF89AedC8a1bb81A579bE5C916F78875F1d5` |
  | Token implementation | `0x5794Adb232249620c8c9172ea74C3ec050fce339` |
  | Reclaim pool implementation | `0x56a07166084EFc23a9C1f5CecC4073A122cD681B` |
