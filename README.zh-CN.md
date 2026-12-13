# Pika 铸造发射合约

[English](README.md)

这是 Pika 的第二种发射模式「铸造发射」（Mint 模式）的合约。它和 Pika 的曲线发射（`pika-meme/pika-contracts`，跑在 OpenFour 上）是分开的：两者不共用合约、存储或角色。

从 `v2.0.0` 起铸造发射**独立运行**。`v1.3.0` 及之前，代币经 OpenFour Core 创建并在创建那一笔迁移；现在由 `PikaMintFactory` 直接创建，这里的合约不使用 OpenFour，也不在 OpenFour 登记。铸造项目没有内盘：全部供应进入定价认购（种子期），之后代币在自己和 USDT 的 PancakeSwap V2 交易对上交易，受铸造市场合约的规则约束。

## 生命周期和资金流

1. **创建。** 创建者调用 `PikaMintFactory.createLaunch(name, symbol, params, salt, deadline, signature)`。工厂在一笔交易里用 CREATE2 克隆代币（EIP-1167）、建好空的 PancakeSwap V2 交易对、克隆这个项目的种子期合约，并把全部 10 亿枚铸给它。创建者只付 Gas：没有费用、不用授权、没有首购。
   - 调用要带平台服务端的 EIP-712 签名：`Create(address creator,bytes32 salt,bytes32 launch,uint256 deadline)`，其中 `launch = keccak256(abi.encode(name, symbol, params))`，`creator` 是调用者。全部参数范围由工厂自己检查，签名只决定谁可以创建什么。
   - 代币地址只取决于工厂、代币实现和盐值。Pika 的地址以 6666 结尾：服务端提前算好这样的盐值，每次创建签进去一个。合约不检查尾号。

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

8. **盈利税回收（`PikaMintReclaim`）。** 项目可选的应用，和登阶门票互斥。定价和开池与普通铸造相同；创建时用 `FloorParams {enabled, profitTaxBps, injectBps}` 选定（盈利税率 0～95%，开盘注入为铸造资金的 0～10%、从国库份额划出，不能两个都是 0）。
   - **成本账本。** 代币记着每个地址的累计 USDT 成本（`costOf`）：种子期按认购价，买入按付进交易对的 USDT（不超过这些代币按储备需要的数），转账按比例带走。撤池、分红和其他平台账户转出的代币成本为 0。
   - **盈利税。** 在官方交易对卖出时，按（扣卖出税后的成交额 − 成本）× `profitTaxBps` 收，亏损不收。相当于税额的那部分代币在同一笔转账里换成 USDT，直接进项目的回收池。以其他方式进入交易对的代币（加池、误转）按卖出处理；这类项目不能经 `PikaMintLiquidity` 免税加池。
   - **回收池。** 每个项目一个克隆，只存 USDT：没有 owner、不能提取、没有可改的设置。回收价 = 池里的 USDT ÷（总量 − `0xdead` − 回收池自己的代币）。USDT 只有两条路出去，都在回收池内部保证「付出的不超过回收价 × 销毁的数量」，所以回收价不会下降：`support()`（任何人可调，在交易对上低于回收价时买入并销毁；卖出会先触发它，它失败不影响卖出）和 `redeem()`（只有 `PikaMintRouter` 能调，它把一笔卖出分给交易对和回收池）。
   - `PikaMintRouter.quoteSell(token, account, tokensIn)` 在卖出前给出完整明细。

## 角色和信任

- **没有任何合约留有管理员动用户资金的入口。**
  - 种子期：退款和领取都不需要签名，也不需要 owner。
  - 门票、税款分配、挂单、回收池合约：没有 owner。
  - 市场合约：一次性绑定（加池合约、工厂）由部署钱包在部署时完成，不能重做。工厂没有 owner，代币实现由它的构造函数部署。
- **`PikaMintConfig` 归平台金库 Safe**（2/3 多签，`0xcc9C0956fF06efE7CA9F6B44fF68B2161C0Aa877`）。它可以：
  - 设置签名人和平台收款地址；
  - 收窄（不能放宽）参数范围，只影响之后新建的项目；
  - 暂停新建。

  Safe 碰不到任何项目的资金。
- **签名人**（主网 `0x5A04d41369262e75bCbdEC11B33A00762533cc32`，服务端持有的 EOA）。它决定能创建哪些项目、谁能认购、每个钱包每天能 Mint 几张，都在链上规则以内；拿不到资金，Safe 可以替换。
- **Keeper。** 平台 keeper 负责推送种子期代币和退款、结算税款、成交限价单。这些调用任何人都能做，合约会检查结果，keeper 没有特殊权限。

## 仓库结构

| 路径 | 内容 |
| --- | --- |
| `src/` | 全部铸造合约：`src/libraries/` 是克隆参数、V2 计算和费用计算，`src/interfaces/` 是发行参数类型。 |
| `script/` | `DeployPikaMintMainnet.s.sol`（主网部署脚本，还没广播）。 |
| `test/` | 单元测试和 BNB Chain 主网分叉测试（见下）。 |
| `lib/` | 固定提交的 git 子模块：forge-std v1.12.0、OpenZeppelin Contracts v5.4.0。 |

源码注释里有时引用 Pika 内部的设计文档（「design §n」、`docs/…`）和需求编号（需求 / R…），这些文档不在本仓库，注释本身写明了对应的规则。

## 编译和测试

需要 Foundry 和一个 BNB Chain 主网 RPC（普通全节点即可，分叉测试读当前状态）：

```bash
git clone --recurse-submodules https://github.com/pika-meme/pika-contracts-mint.git
cd pika-contracts-mint
forge build
RPC_URL=<bsc mainnet rpc> forge test
```

没有 `RPC_URL` 时分叉测试会跳过，`PIKA_FORK_BLOCK` 可以固定分叉块。一共 131 项，在打 tag 的提交上全部通过：

| 测试 | 覆盖 |
| --- | --- |
| `PikaMintArgs.t.sol` | 克隆不可变参数的编码。 |
| `PikaMintCreation.fork.t.sol` | 创建：提前算好的盐值得到的地址（尾号 6666）、创建后的状态、各种签名被拒（换创建者、换参数、过期、重放、别的签名人）、暂停、参数校验。 |
| `PikaMintLaunch.fork.t.sol` | 种子期（签名、上限、先到先得、超募、退款）、开池、登阶门票规则、轮次、到期、税款结算和分红。 |
| `PikaMintMarket.fork.t.sol` | 对着真实 PancakeSwap V2 的市场规则：买、卖、流动性、涨停、拒绝闪电兑换和其他交易场所、税和平台费。 |
| `PikaMintWarmup.fork.t.sol` | 项目自己的目标和基础上限、预热期（整点开始、签名上限、同时一个、取消和冷却）、超募按权重成交（例子和合计的模糊测试）。 |
| `PikaMintOrdersLiquidity.fork.t.sol` | 限价单（不差于限价成交、撤单、过期退款）和免税加池。 |
| `PikaMintProfitTax.fork.t.sol` | 盈利税回收：参数范围、开盘注入、成本账本（超募、聚合器、销毁、分红、撤池、多付）、0% / 95% 税率、0 成本和亏损、加池按卖出收税、买回价不超过回收价、路由拆分和报价逐 wei 一致、只有路由能直接兑付、全部卖光，以及随机操作序列（回收价不降，成本总和不超过实付 USDT）。 |
| `DeployPikaMintMainnet.fork.t.sol` | 主网部署脚本：部署前的拒绝、部署后的核对，再创建一个登阶门票和一个普通铸造，开池并交易。 |
| `probe/V2Mechanics.fork.t.sol` | 市场合约依赖的 PancakeSwap V2 机制。 |

## 版本

- **`v2.1.0`**（2026-12-13）：新应用「盈利税回收」：
  - `LaunchParams` 末尾加 `FloorParams floor`（`abi.encode` 38 个字），`createLaunch` 和签名里的发行哈希跟着变。新增拒绝：和登阶门票同选、比例超范围、注入超过国库份额、两项都为 0。
  - 新增 `PikaMintReclaim`、`libraries/PikaMintFloor.sol`。工厂构造函数的第七个地址是回收池实现，新增 `reclaimOf(token)`。
  - `PikaMintToken`：`costOf`、`basisOf`。`PikaMintMarket`：`onFloorTransfer`、事件 `ProfitTaxed`。`PikaMintRouter`：`quoteSell`，`sell` 把一笔卖出分给交易对和回收池。`PikaMintOrderBook`：卖单的可成交数量算上盈利税，限价仍是扣完一切的到手价。`PikaMintLiquidity`：拒绝加池。
  - 普通铸造和登阶门票的规则和代码路径不变。
- **`v2.0.0`**（2026-12-12）：独立运行，不再依赖 OpenFour：
  - `PikaMintFactory.createLaunch(name, symbol, params, salt, deadline, signature)` 取代经 OpenFour Core 的创建、组合校验器、迁移模块和技术性首购。`LaunchCreated` 带 `creator`、`name`、`symbol`；新增 `predictToken(salt)`；去掉 `coreRecord`、`validate`、`bindTokenImplementation`、`isLaunchToken`、`CreationDust`。构造函数改成六个地址，并自己部署代币实现。
  - `PikaMintToken` 不再继承 `OpenFourToken`：普通 ERC20，转账规则、分红簿和按需铸币额度不变，由工厂初始化一次。
  - `PikaMintConfig` 去掉组合名单（`setPreset`、`presetAllowed`）。
  - 删除 `src/openfour/`、`openfour/`、`pika/` 和 `script/build_openfour.sh`；全部合约用同一套编译设置（solc 0.8.26、cancun、200 次优化）。
  - 市场、种子期、门票、税款分配、路由、挂单、加池合约的规则不变。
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

- **BNB Chain 主网：** 未部署。
- **BNB Chain 测试网：** 报价币是测试 USDT。从 `v2.1.0` 部署。

  | 合约 | 地址 |
  | --- | --- |
  | 工厂 | `0xc57f24C6459cA1B76872283721692ce480404b06` |
  | 市场合约 | `0xCfB9bF89AedC8a1bb81A579bE5C916F78875F1d5` |
  | 代币实现 | `0x5794Adb232249620c8c9172ea74C3ec050fce339` |
  | 回收池实现 | `0x56a07166084EFc23a9C1f5CecC4073A122cD681B` |
