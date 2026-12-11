# Pika 铸造发射合约

[English](README.md)

这是 Pika 在 OpenFour 上的第二种发射模式「铸造发射」（Mint 模式）的合约，提交 OpenFour 审核。它和 Pika 的曲线发射（在 `pika-meme/pika-contracts` 审核）是分开的：两者不共用合约、存储或角色，这里的东西也不改动曲线发射已经登记或部署的任何合约。

铸造代币和别的 OpenFour 代币一样由 OpenFour Core 创建：登记过的代币实现的 EIP-1167 克隆，地址尾号 6666。不同的是它**没有内盘**：

1. 平台服务端在创建交易里带一笔 0.000000001 USDT 的技术性首购，铸造组合的迁移模块在这第一笔买入时就迁移。
2. 全部供应交给铸造工厂，开始定价认购（种子期）。
3. 之后代币在自己和 USDT 的 PancakeSwap V2 交易对上交易，受铸造市场合约的规则约束。

## 给 OpenFour：需要登记的内容

在 OpenFour 登记的是下面三个合约。它们用 OpenFour 的编译环境构建：solc 0.8.24、`paris`、via-IR、optimizer 200、不用 transient 存储。`script/build_openfour.sh` 负责构建，部署脚本从这份产物部署它们。

| 合约 | Registry 条目 | 标签（`descriptor()`） |
| --- | --- | --- |
| `src/PikaMintToken.sol` | 代币实现 | `token.pika.mint` |
| `src/openfour/PikaMintTokenModule.sol` | 模块，kind 0（Token） | `module.token.pika_mint` |
| `src/openfour/PikaMintMigrateModule.sol` | 模块，kind 4（Migrate） | `module.migrate.pika_mint` |

铸造组合用上面两个模块。vault、curve、trade 三个槽位用 OpenFour 的标准模块 `VAULT_BASIC`、`CURVE_BONDING`、`TRADE_SIMPLE`，和 Pika 线上的曲线组合 `1778027615737` 一样。组合的 validator 是铸造工厂 `PikaMintFactory`，它只接受：

- `saleAmount` 8 亿、`raiseAmount` 10,000 USDT；
- vault / curve / trade / migrate / custom-data 参数为空；
- `tokenParams` = `abi.encode(LaunchParams)`，并且在平台参数范围内；
- 代币是部署时绑定的实现的克隆。

迁移模块和工厂都会拒绝首购买走超过 1,000 枚代币的创建；工厂还要求这些代币按开池价折算不超过 1 USDT。

`script/DeployPikaMintMainnet.s.sol` 会打印需要登记的地址（"FOR FOUR.MEME" 开头的几行）。平台 Safe 允许组合 id（`PikaMintConfig.setPreset`）之前，工厂拒绝一切创建。

## 生命周期和资金流

1. **创建。** OpenFour Core 创建并初始化代币，代币模块保存发行参数。技术性首购在同一笔交易里触发迁移：迁移模块把全部 10 亿枚交给工厂，工厂克隆出这个项目的种子期合约。

2. **种子期（`PikaMintSeed`）。**
   - 定价认购，目标由项目设定（1,000～1,000,000 USDT），每个地址的基础上限 10 USDT～目标的 5%。
   - 每笔认购都要平台服务端给认购人的 EIP-712 签名，签名里还带上限和权重；合约把上限夹在基础和 min(基础 × (1 + 加成倍数), 目标的 10%) 之间、权重夹在 1× 和项目的最大权重之间（1% 一档），只对有预热期的项目生效。
   - 先到先得，最后一笔部分成交。项目也可以选择允许超募：截止前一直接受认购，按权重成交（注水分配 `allocation()`；所有人 1× 时就是按比例），多的退回。
   - 截止时没达到门槛（至少 30%），或截止后宽限期内没开池，每个认购人全额退回 USDT。
   - **预热期（可选，1～90 天）：** 种子期从之后的整点开始（`seedStart()`），之前不能认购；预热期里服务端收报名和邀请，积分换成每个地址签名的上限和权重。发起人可以在开始前 `cancel()`：销毁全部供应，7 天内不能再开预热；同一个发起人同时只能有一个预热中的项目。

3. **开池。** 到期后任何人都能开池。成交的 USDT 先付国库份额，项目钱包 80%、平台 20%；其余按开池价配上代币加进 PancakeSwap V2 交易对，LP 给 `0xdead`。开池只接受空的交易对，开池前代币只能在项目自己的账户之间转，所以没人能抢先建池。认购人的代币分批推送，也可以自己领取。剩下的供应：
   - **普通铸造：** 进 `0xdead`。价格由目标和国库份额唯一确定，目标 ×（2 − 份额）÷ 10 亿 USDT / 枚，收满时 10 亿全部分出。
   - **登阶门票：** 销毁，记成门票合约在代币上的铸币额度（`mintable()`）。

4. **登阶门票（`PikaStairMint`），第 1～360 天。**
   - **门票和额度。** 用 USDT 买门票。每次 Mint 都要服务端为这个钱包签当天额度，还要核对终身上限、当天全局额度和 TWAP 暂停规则。代币在额度内按需铸出，任何时候总量 + 额度 ≤ 10 亿。
   - **付款去向。** 国库份额当场付出（80% / 20%）。底池份额里先由 α 在交易对上买到当天涨停价为止，其余加池，LP 给 `0xdead`。
   - **涨价和结束。** 票价和底价按轮上涨。每轮至少 100 张票；交付不出代币的 Mint 会回滚。第 361 天（UTC+8）起额度永久作废，`finish` 把剩下的零头转走。

5. **交易（`PikaMintMarket`）。** 代币每次和自己的交易对之间转账都问市场合约：
   - **放行哪些转出。** 从交易对转出时，只放行已付清的买入（交易对的恒定乘积检查已成立）和撤流动性，闪电兑换和 skim 一律拒绝。
   - **涨停。** 保护期内（登阶门票第 1～360 天），买入不得把价格推过当天的涨停价。
   - **税和平台费。** 交易税（每个方向 0～5%）和 0.3% 平台费都以代币收取，交给项目的税款分配合约。任何路由、聚合器、钱包都直接在 PancakeSwap 交易对上交易；Pika 路由（`PikaMintRouter`）只多一个「买到涨停为止」。
   - **其他交易场所。** 开池前，以及登阶门票的第 1～360 天，和其他认得出的交易场所之间的转账都拒绝：V2 / V3 池子及分叉、Trader Joe、iZiSwap、Maverick、DODO、Curve 式池子和 PancakeSwap StableSwap、Uniswap v4 / Pancake Infinity 金库、Balancer 式金库、BentoBox。普通铸造开池后可以在任何地方交易。

6. **税款分配（`PikaMintTaxSplitter`）。** `settle()` 把销毁份额直接销毁，其余在均价附近限量卖成 USDT，按项目固定的比例分给持有者分红、加池、项目钱包，平台费给平台。分红发 USDT，创建时也可以选择发本币。`claim` 不能发到交易对。

7. **限价单和加池。**
   - **限价单（`PikaMintOrderBook`）。** 买单托管 USDT，卖单只要授权；平台 keeper 按不差于限价（按均价）成交，下单人随时可以撤单。
   - **加池（`PikaMintLiquidity`）。** 在项目的交易对上加池、撤池不收卖出税和平台费，市场合约通过一次性绑定认得它。

## 角色和信任

- **没有任何合约留有管理员动用户资金的入口。**
  - 种子期：退款和领取都不需要签名，也不需要 owner。
  - 门票、税款分配、挂单合约：没有 owner。
  - 市场合约和工厂：一次性绑定由部署钱包在部署时完成，不能重做。
- **`PikaMintConfig` 归平台金库 Safe**（2/3 多签，`0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877`）。它可以：
  - 设置额度签名人和平台收款地址；
  - 允许组合 id；
  - 收窄（不能放宽）参数范围，只影响之后新建的项目；
  - 暂停新建。

  Safe 碰不到任何项目的资金。
- **额度签名人**（主网 `0x5A04d41369262e75bCbdEC11B33A00762533cc32`，服务端持有的 EOA）。它决定谁能认购、每个钱包每天能 Mint 几张，都在项目的链上规则以内；拿不到资金，Safe 可以替换。
- **Keeper。** 平台 keeper 负责推送种子期代币和退款、结算税款、成交限价单。这些调用任何人都能做，合约会检查结果，keeper 没有特殊权限。
- **OpenFour Registry 的 owner（Four.meme）。** 即使换掉铸造组合的代币实现，也影响不到已有项目；工厂只接受部署时绑定的那个实现的克隆。

## 仓库结构

| 路径 | 内容 |
| --- | --- |
| `src/` | 全部铸造合约：`src/openfour/` 是两个 OpenFour 模块，`src/libraries/` 是克隆参数、V2 计算和费用计算，`src/interfaces/` 是发行参数类型。 |
| `openfour/` | OpenFour 的公开接口、`OpenFourTypes`、`OpenFourToken` 及其依赖的 OpenZeppelin 4.9.6 文件，原样拷贝自 `four-meme-community/openfour-docs`（MIT，见 `openfour/README.md`）。 |
| `pika/` | `PikaCodeBlob`：代币模块和 Pika 曲线合约共用的一个库。 |
| `script/` | `DeployPikaMintMainnet.s.sol`（主网部署脚本，还没广播）和 `build_openfour.sh`。 |
| `test/` | 单元测试和 BNB Chain 主网分叉测试（见下）。 |
| `lib/` | 固定提交的 git 子模块：forge-std v1.12.0、OpenZeppelin Contracts v5.4.0。 |

源码注释里有时引用 Pika 内部的设计文档（「design §n」、`docs/…`）和需求编号（需求 / R…），这些文档不在本仓库，注释本身写明了对应的规则。

## 编译和测试

需要 Foundry 和一个 BNB Chain 主网 RPC（普通全节点即可，分叉测试读当前状态）：

```bash
git clone --recurse-submodules https://github.com/pika-meme/pika-contracts-mint.git
cd pika-contracts-mint
./script/build_openfour.sh          # 用 OpenFour 的编译环境构建三个登记合约（out-openfour/）
forge build
RPC_URL=<bsc mainnet rpc> forge test
```

没有 `RPC_URL` 时分叉测试会跳过，`PIKA_FORK_BLOCK` 可以固定分叉块。一共 108 项，在打 tag 的提交上全部通过：

| 测试 | 覆盖 |
| --- | --- |
| `PikaMintArgs.t.sol` | 克隆不可变参数的编码；代币模块公布的参数描述和 `abi.encode(LaunchParams)` 一致。 |
| `PikaMintOpenFour.fork.t.sol` | 在主网分叉上经真实的 OpenFour Core 创建：尾号 6666、创建那一笔迁移、validator 的拒绝、首购过大或没有首购、只有登记的迁移模块能建项目。 |
| `PikaMintLaunch.fork.t.sol` | 种子期（签名、上限、先到先得、超募、退款）、开池、登阶门票规则、轮次、到期、税款结算和分红。 |
| `PikaMintMarket.fork.t.sol` | 对着真实 PancakeSwap V2 的市场规则：买、卖、流动性、涨停、拒绝闪电兑换和其他交易场所、税和平台费。 |
| `PikaMintWarmup.fork.t.sol` | 项目自己的目标和基础上限、预热期（整点开始、签名上限、同时一个、取消和冷却）、超募按权重成交（例子和合计的模糊测试）。 |
| `PikaMintOrdersLiquidity.fork.t.sol` | 限价单（不差于限价成交、撤单、过期退款）和免税加池。 |
| `DeployPikaMintMainnet.fork.t.sol` | 主网部署脚本：部署前的拒绝、部署后的核对、按 Four.meme 的做法登记、Safe 允许组合，再经真实 Core 创建一个登阶门票和一个普通铸造，开池并交易。 |
| `probe/V2Mechanics.fork.t.sol` | 市场合约依赖的 PancakeSwap V2 机制。 |

## 版本

- **`v1.3.0`**（2026-12-11）：种子期目标可配，加可选的预热期：
  - `LaunchParams` 末尾加 `seedTarget`、`capPerAddress` 和 `WarmupParams warmup`（`abi.encode` 35 个字，代币模块的参数描述 14 项）。工厂校验目标（1,000～1,000,000 USDT）、基础上限（10 USDT～目标的 5%）、普通铸造价格 `plainPriceE18(seedTarget, treasuryBps)`、登阶门票开池价不低于目标 ÷ 2,000 万、票量默认值按目标 ÷ 10,000 缩放，以及预热参数的范围。
  - `PikaMintSeed.contribute(amount, cap, weightBps, deadline, signature)`，签名类型 `Contribute(address account,uint256 cap,uint256 weightBps,uint256 deadline)`；超募按权重成交（`allocation()`，开池时记下并发 `Allocated(fillNum, fillDen)`）；预热期内 `cancel()`（`Status.Cancelled`）；`Contributed` 带权重。`LaunchCreated` 带 `seedStart`、`deadline`，工厂有 `warmingUntil`、`warmBlockedUntil` 和 `WarmupCancelled`。
  - 在 OpenFour 登记的三个合约里，`PikaMintTokenModule` 有改动（参数描述）；`PikaMintToken`、`PikaMintMigrateModule` 的字节码和 `v1.2.0` 一致。
- **`v1.2.0`**（2026-12-05）：对铸造合约再做了一次审查后的改动：
  - `PikaStairMint.mint` 加参数 `maxCost`，在 `signature` 后面：`mint(tickets, maxTickets, inviter, signature, maxCost, minTokensOut, deadline)`，付款超过它就以 `CostExceeded(cost, maxCost)` 回滚。之前，交易等待期间别人买完本轮会让这笔 Mint 按新票价付款（以调用者的授权为限）；成交价不变时多付的钱也多换代币，所以 `minTokensOut` 拦不住。
  - `PikaMintTokenModule.moduleEncodeSchema()` 补上 `LaunchParams` 的第 11 个字段 `oversubscribe`：按公布的字段依次编码就是 `abi.encode(LaunchParams)`。之前公布的 10 个字段比工厂解码需要的少一个字。
  - 在 OpenFour 登记的三个合约里，`PikaMintTokenModule` 有改动（只改参数描述）；`PikaMintToken`、`PikaMintMigrateModule` 的字节码和 `v1.1.0` 一致。
- **`v1.1.0`**（2026-12-05）：外部审计指出 `v1.0.0` 里每轮 1 张票加底价每轮上涨时，底价会涨到 `uint256` 的边上，让这个项目的门票 Mint 停住（不涉及资金安全）。改动：
  - `PikaMintConfig`：`Bounds.minTicketsPerRound`，硬下限 100（`HARD_MIN_TICKETS_PER_ROUND`）。`Bounds` 结构多一个字段，`bounds()`、`hardLimits()`、`setBounds()` 和 `BoundsSet` 的结构跟着变。
  - `PikaMintFactory`：每轮张数低于下限的项目不能创建。
  - `PikaStairMint`：交付量为 0 的 Mint 回滚（`InvalidAmount`），不管 `minTokensOut` 填多少。
  - 在 OpenFour 登记的三个合约（`PikaMintToken`、`PikaMintTokenModule`、`PikaMintMigrateModule`）没有改动。
- **`v1.0.0`**（2026-12-04）：第一个送审版本。

## 部署

- **BNB Chain 主网：** 未部署，等本次审核和登记完成后再部署。
- **BNB Chain 测试网：** 跑在 Pika 自己在测试网部署的 OpenFour 上（不是 Four.meme 的），组合 `1778000000111`，计价币是测试 USDT。按 `v1.2.0` 部署。

  | 合约 | 地址 |
  | --- | --- |
  | 工厂 | `0xb0904bc16e46862097ee897aA62219d31C89d3A3` |
  | 市场合约 | `0x5f8414F1E369F57ceBd8148f46B79902A0023789` |
  | 代币实现 | `0xF6BC550320DE638c9852300a7bCeF148df7BE297` |
  | 代币模块 | `0xE167FB6aaD0Cce29D4018817DBb097C7faB8c1D4` |
  | 迁移模块 | `0x8fBa1Af510989D76478C021Ea2ed56e0F7186a93` |
