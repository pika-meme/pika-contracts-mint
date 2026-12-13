// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice 登阶门票 parameters, fixed at creation (需求 3.11.1 参数总表; ranges checked by the factory against the
///         platform config's bounds, themselves inside the requirement's hard limits).
struct StairParams {
    /// @notice 基础票量: tickets per day on top of the pool share (0–1,000, step 10).
    uint32 baseTickets;
    /// @notice 底池额度比例: the day's pool quote × this ÷ ticket price is added to the day's tickets (1%–50%).
    uint16 poolQuotaBps;
    /// @notice 起始票价 in quote (5–50 USDT).
    uint256 startTicketPrice;
    /// @notice 每轮张数 (1,500 by default).
    uint32 ticketsPerRound;
    /// @notice 票价每轮涨幅 (≤ 20%).
    uint16 ticketPriceStepBps;
    /// @notice 底价每轮涨幅 (≤ 10%).
    uint16 floorStepBps;
    /// @notice 涨停 (15%–30%).
    uint16 limitUpBps;
    /// @notice α: the part of each ticket's pool share bought on the pool, up to the day's limit (0–50%).
    uint16 alphaBps;
    /// @notice 每钱包累计上限 over the 360 days (10–1,000, step 10).
    uint32 walletCap;
}

/// @notice 资金分配 (需求 0.4: 持有者分红、销毁、增加流动性、项目资金钱包, 合计 100%; default 销毁 50% / 项目资金钱包
///         50%): the shares of the trade tax, fixed at creation. The tax arrives in quote (USDT); the project share is
///         paid to the launch's treasury wallet (项目资金钱包 = 国库钱包).
struct TaxSplit {
    uint16 dividendBps;
    uint16 burnBps;
    uint16 liquidityBps;
    uint16 projectBps;
    /// @notice 分红最低持仓 in whole tokens (0: every holder; at most 10% of the 1B supply).
    uint64 minHoldingTokens;
    /// @notice 分红代币: false pays the holders in quote (报价币, USDT), true in the launch token (本币): the dividend
    ///         share of the tax, already in the token, is booked as it is instead of being sold (ui-design R28-20).
    bool dividendInToken;
}

/// @notice 预热期 (需求 3.14 第二节, V3.0.11 R3): an optional phase before the seed in which nobody can contribute;
///         people register, invite and earn 募集积分 off-chain (the platform server), and their points become a higher
///         personal cap (and, with 允许超募, a heavier weight at the fill) in the seed. Every field but `warmDays` is the
///         launch's rule for the server, fixed here at creation; the seed contract itself only bounds what the
///         server may sign with them (the cap by `bonusCapX`, the weight by `maxWeightBps`). All zero without a
///         warm-up.
struct WarmupParams {
    /// @notice 预热天数 (1～90; 0: no warm-up). The seed starts at creation + this many days, rounded up to the hour.
    uint16 warmDays;
    /// @notice 邀请层级: 1 or 2.
    uint8 levels;
    /// @notice 直接邀请积分 per verified invitee (100～10,000) and 间接邀请积分 (0～direct; 0 with one level).
    uint32 directPoints;
    uint32 indirectPoints;
    /// @notice 随机浮动 of each invite's points (0～20%).
    uint16 jitterBps;
    /// @notice 积分换算: quote (wei) of extra cap per point, target ÷ 10,000 × 0.001～0.2 USDT.
    uint128 pointValue;
    /// @notice 加成上限: the extra cap is at most the base cap × this (1～10).
    uint8 bonusCapX;
    /// @notice 受邀积分: an invitee's one-time share of its inviter's points for it (0～100%).
    uint16 inviteeBps;
    /// @notice 超募最大权重 (1～2×, in bps of 1×): a full bonus's weight at an oversubscribed fill.
    uint16 maxWeightBps;
}

/// @notice 盈利税回收 (需求 3.11.4, V3.0.11 R4; docs/PIKA_PROFIT_TAX_DESIGN.md): an app of the plain Mint, exclusive with
///         登阶门票. Sales on the launch's pair pay a tax on their profit into the launch's own reclaim pool
///         (`PikaMintReclaim`), which takes tokens back at its USDT ÷ the circulating supply.
struct FloorParams {
    bool enabled;
    /// @notice 盈利税率 (0%～95%).
    uint16 profitTaxBps;
    /// @notice 开盘注入 (0%～10% of what the seed raised), taken out of the treasury share at the opening.
    uint16 injectBps;
}

/// @notice A Mint launch's parameters, fixed at creation.
struct LaunchParams {
    /// @notice 发起人指定钱包: receives the treasury share's 80% in quote, at the opening and with every ticket.
    address treasuryWallet;
    /// @notice 开池价: quote per whole token, scaled by 1e18. Every seed contributor buys at it.
    uint256 openPriceE18;
    /// @notice 截止天数: 3, 5, 7 or 14.
    uint32 durationDays;
    /// @notice 起始门槛 of the 10,000 USDT target (30%–100%, step 5%).
    uint16 thresholdBps;
    /// @notice 国库份额 (阶梯式门票 5%–30%, plain Mint 0%–30%); the rest goes into the pool.
    uint16 treasuryBps;
    /// @notice Trade tax (0%–5% each way), taken in quote by the Mint hook.
    uint16 buyTaxBps;
    uint16 sellTaxBps;
    /// @notice 资金分配: where the trade tax goes (the launch's tax splitter, created at the opening).
    TaxSplit taxSplit;
    /// @notice 登阶门票 (true) or plain Mint (false).
    bool stair;
    StairParams stairParams;
    /// @notice 募集方式 (需求 3.11.1 规则 8, 2026-11-27): false = 先到先得 (the target's last contribution is filled
    ///         partly, the seed can open as soon as it is full); true = 允许超募 (contributions until the deadline
    ///         with no total cap, each filled at target ÷ total when oversubscribed, the rest refunded; with a warm-up
    ///         the fill is weighted by each contributor's points: 需求 3.14 第三节 4).
    bool oversubscribe;
    /// @notice 种子期目标 (需求 3.14 第一节: 1,000～1,000,000 USDT; 10,000 before V3.0.11 R3).
    uint128 seedTarget;
    /// @notice 每地址基础认购上限: 10 USDT ～ target × 5% (the target's 1% before).
    uint128 capPerAddress;
    WarmupParams warmup;
    /// @notice 盈利税回收; all zero without it.
    FloorParams floor;
}
