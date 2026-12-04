// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test, Vm } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { OpenFourToken } from "openfour/token/OpenFourToken.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintRouter } from "../src/PikaMintRouter.sol";
import { PikaMintLiquidity } from "../src/PikaMintLiquidity.sol";
import { PikaMintOrderBook } from "../src/PikaMintOrderBook.sol";
import { PikaMintV2, IMintV2Pair, IMintV2Factory } from "../src/libraries/PikaMintV2.sol";

interface IV2LpPair is IMintV2Pair {
    function balanceOf(address) external view returns (uint256);
    function approve(address spender, uint256 value) external returns (bool);
}

interface IV2LpRouter {
    function addLiquidity(address a, address b, uint256 aDesired, uint256 bDesired, uint256, uint256, address to, uint256 dl)
        external
        returns (uint256, uint256, uint256);
    function removeLiquidity(address a, address b, uint256 liquidity, uint256, uint256, address to, uint256 dl)
        external
        returns (uint256, uint256);
}

/// @notice R28-19 on a BNB Chain mainnet fork against the real PancakeSwap V2: the Mint liquidity contract (adds
///         that pay no sale charge) and the Mint limit order book. The test contract stands in for OpenFour's vault,
///         the Mint factory and the seed contract, as in PikaMintMarketForkTest.
/// @dev Pairs open at 0.001 USDT with 8,000 USDT; buy tax 1%, sell tax 2%, platform fee 0.3% each way.
///      Skipped without RPC_URL; PIKA_FORK_BLOCK pins a block.
contract PikaMintOrdersLiquidityForkTest is Test {
    IMintV2Factory constant V2_FACTORY = IMintV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    IV2LpRouter constant V2_ROUTER = IV2LpRouter(0x10ED43C718714eb63d5aA57B78B54704E256024E);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 constant SUPPLY = 1_000_000_000e18;
    bytes32 constant LEVIED = keccak256("Levied(address,address,bool,uint256,uint256,uint256)");

    PikaMintMarket market;
    PikaMintToken impl;
    PikaMintRouter router;
    PikaMintLiquidity liquidity;
    PikaMintOrderBook book;
    PikaMintToken token; // 登阶门票-like: 涨停 15%
    IV2LpPair pair;
    bool tokenIs0;
    uint64 guardUntil;
    address sink = makeAddr("taxSink");
    address minter = makeAddr("mintContract");
    address user = makeAddr("user");
    address user2 = makeAddr("user2");
    address keeper = makeAddr("keeper");

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 8 hours + 6 hours);

        market = new PikaMintMarket(V2_FACTORY);
        liquidity = new PikaMintLiquidity(market);
        market.bindLiquidity(address(liquidity));
        market.bindFactory(address(this));
        impl = new PikaMintToken(address(market), address(this));
        router = new PikaMintRouter(market);
        book = new PikaMintOrderBook(market);
        token = _newToken("Mint Test", "MINT");
        guardUntil = uint64(market.dayStart(market.today() + 360));
        pair = _open(token, 1500, guardUntil);
        tokenIs0 = pair.token0() == address(token);
        token.transfer(user, 10_000_000e18);
        token.transfer(user2, 10_000_000e18);
        deal(USDT, user, 100_000e18);
        deal(USDT, user2, 100_000e18);
        deal(USDT, keeper, 100_000e18);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Binding
    // -----------------------------------------------------------------------------------------------------------

    function test_bindLiquidity_onceByDeployerBeforeFactory() public {
        assertEq(market.liquidity(), address(liquidity));
        PikaMintMarket m = new PikaMintMarket(V2_FACTORY);
        PikaMintLiquidity mine = new PikaMintLiquidity(m);
        vm.prank(user);
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        m.bindLiquidity(address(mine));
        // A liquidity contract of another market is refused.
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        m.bindLiquidity(address(liquidity));
        m.bindLiquidity(address(mine));
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        m.bindLiquidity(address(mine));
        // Once the factory is bound, nothing changes.
        PikaMintMarket late = new PikaMintMarket(V2_FACTORY);
        late.bindFactory(address(this));
        PikaMintLiquidity lateLiquidity = new PikaMintLiquidity(late);
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        late.bindLiquidity(address(lateLiquidity));
    }

    // -----------------------------------------------------------------------------------------------------------
    // Liquidity
    // -----------------------------------------------------------------------------------------------------------

    function test_add_chargesNothing_movesNoPrice_pullsOnlyWhatFits() public {
        uint256 price = market.spotPriceE18(address(token));
        uint256 sinkBefore = token.balanceOf(sink);
        (uint256 t0, uint256 q0) = PikaMintV2.reserves(pair, tokenIs0);
        uint256 tokenBefore = token.balanceOf(user);
        uint256 usdtBefore = IERC20(USDT).balanceOf(user);
        (uint256 expT, uint256 expQ, uint256 expLp) = liquidity.quoteAdd(address(token), 1_000_000e18, 5_000e18);
        assertEq(expT, 1_000_000e18, "1M tokens pair with 1,000 USDT at 0.001");
        assertEq(expQ, 1_000e18);

        vm.recordLogs();
        (uint256 tA, uint256 qA, uint256 lp) = _add(user, 1_000_000e18, 5_000e18);
        _assertNoLevy();
        assertEq(tA, expT);
        assertEq(qA, expQ);
        assertEq(lp, expLp);
        assertEq(token.balanceOf(sink), sinkBefore, "no tax, no platform fee");
        assertEq(tokenBefore - token.balanceOf(user), tA);
        assertEq(usdtBefore - IERC20(USDT).balanceOf(user), qA, "only the quote that pairs is pulled");
        assertEq(pair.balanceOf(user), lp, "LP to the provider");
        assertEq(token.balanceOf(address(liquidity)), 0);
        assertEq(IERC20(USDT).balanceOf(address(liquidity)), 0);
        (uint256 t1, uint256 q1) = PikaMintV2.reserves(pair, tokenIs0);
        assertEq(t1 - t0, tA);
        assertEq(q1 - q0, qA);
        assertEq(token.balanceOf(address(pair)), t1, "nothing left over in the pair for a swap to take");
        assertEq(IERC20(USDT).balanceOf(address(pair)), q1);
        assertApproxEqRel(market.spotPriceE18(address(token)), price, 1e12, "no price move");

        // Quote-bound: the token side is fitted down.
        (tA, qA,) = _add(user, 5_000_000e18, 100e18);
        assertEq(qA, 100e18);
        assertApproxEqRel(tA, 100_000e18, 1e12);
    }

    function test_addThroughPancakeRouter_isChargedAsASale() public {
        uint256 sinkBefore = token.balanceOf(sink);
        vm.startPrank(user);
        token.approve(address(V2_ROUTER), 1_000_000e18);
        IERC20(USDT).approve(address(V2_ROUTER), 5_000e18);
        V2_ROUTER.addLiquidity(address(token), USDT, 1_000_000e18, 5_000e18, 0, 0, user, block.timestamp);
        vm.stopPrank();
        // 2% sell tax + 0.3% platform fee on the token side.
        assertEq(token.balanceOf(sink) - sinkBefore, 1_000_000e18 * 230 / 10_000);
    }

    function test_remove_afterAdd_taxFree_andByPancakeRouterToo() public {
        (uint256 tA, uint256 qA, uint256 lp) = _add(user, 1_000_000e18, 1_000e18);
        uint256 sinkBefore = token.balanceOf(sink);
        uint256 tokenBefore = token.balanceOf(user);
        uint256 usdtBefore = IERC20(USDT).balanceOf(user);
        vm.startPrank(user);
        pair.approve(address(liquidity), lp / 2);
        vm.recordLogs();
        (uint256 tR, uint256 qR) =
            liquidity.removeLiquidity(address(token), lp / 2, 0, 0, user, block.timestamp);
        _assertNoLevy();
        assertEq(token.balanceOf(user) - tokenBefore, tR);
        assertEq(IERC20(USDT).balanceOf(user) - usdtBefore, qR);
        assertApproxEqRel(tR, tA / 2, 1e15);
        assertApproxEqRel(qR, qA / 2, 1e15);
        // The rest through PancakeSwap's own router: the market already knows the supply after the add.
        uint256 rest = pair.balanceOf(user);
        pair.approve(address(V2_ROUTER), rest);
        V2_ROUTER.removeLiquidity(address(token), USDT, rest, 0, 0, user, block.timestamp);
        vm.stopPrank();
        assertEq(token.balanceOf(sink), sinkBefore, "removals pay nothing");
        assertEq(pair.balanceOf(user), 0);
    }

    function test_add_slippageExpiryAndRecipients() public {
        vm.startPrank(user);
        token.approve(address(liquidity), type(uint256).max);
        IERC20(USDT).approve(address(liquidity), type(uint256).max);
        vm.expectRevert(PikaMintLiquidity.Slippage.selector);
        liquidity.addLiquidity(address(token), 1_000_000e18, 500e18, 1_000_000e18, 0, user, block.timestamp);
        vm.expectRevert(PikaMintLiquidity.Expired.selector);
        liquidity.addLiquidity(address(token), 1e18, 1e18, 0, 0, user, block.timestamp - 1);
        vm.expectRevert(PikaMintLiquidity.InvalidRecipient.selector);
        liquidity.addLiquidity(address(token), 1e18, 1e18, 0, 0, address(pair), block.timestamp);
        vm.expectRevert(PikaMintLiquidity.InvalidAmount.selector);
        liquidity.addLiquidity(address(token), 0, 1e18, 0, 0, user, block.timestamp);
        vm.stopPrank();
        // A token without an open pool.
        PikaMintToken fresh = _newToken("Fresh", "FRSH");
        vm.expectRevert(PikaMintLiquidity.NotOpen.selector);
        liquidity.quoteAdd(address(fresh), 1e18, 1e18);
    }

    function test_add_atThePriceLimit_stillWorks() public {
        vm.startPrank(user2);
        IERC20(USDT).approve(address(router), type(uint256).max);
        router.buy(address(token), 10_000e18, 0, user2, block.timestamp);
        vm.stopPrank();
        assertEq(market.quoteToLimit(address(token)), 0, "at the limit");
        (,, uint256 lp) = _add(user, 100_000e18, 1_000e18);
        assertGt(lp, 0);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Limit orders: buys
    // -----------------------------------------------------------------------------------------------------------

    function test_buyOrder_escrows_waits_thenFillsAtItsLimit() public {
        // Limit 0.0009 net: below the price now (0.001 + charges), so nothing fills.
        uint256 id = _placeBuy(user, 500e18, 0.0009e18);
        assertEq(IERC20(USDT).balanceOf(address(book)), 500e18);
        assertEq(book.escrowed(USDT), 500e18);
        assertEq(book.fillable(id), 0);
        vm.prank(keeper);
        vm.expectRevert(PikaMintOrderBook.NothingToFill.selector);
        book.fill(id, type(uint256).max);

        // Sellers push the price down: the order fills, the owner gets at least 500 / 0.0009 tokens.
        _sell(user2, 2_000_000e18);
        assertGt(book.fillable(id), 0);
        uint256 before = token.balanceOf(user);
        uint256 sinkBefore = token.balanceOf(sink);
        vm.recordLogs();
        vm.prank(keeper);
        (uint256 amountIn, uint256 amountOut) = book.fill(id, type(uint256).max);
        _assertLevyOn(user, true);
        assertEq(token.balanceOf(user) - before, amountOut, "tokens to the owner, after the levy");
        assertGt(token.balanceOf(sink), sinkBefore, "1% buy tax + 0.3% fee paid as on any buy");
        assertGe(amountOut * 0.0009e18, amountIn * 1e18, "no worse than the limit, net");
        PikaMintOrderBook.Order memory o = book.order(id);
        assertEq(o.remaining, 500e18 - amountIn);
        assertEq(book.escrowed(USDT), o.remaining);
        assertEq(IERC20(USDT).balanceOf(address(book)), o.remaining);
    }

    function test_buyOrder_partialFill_onlyAsFarAsTheLimitAllows() public {
        // Price falls to about 0.0008; the order at 0.00085 can buy only until the net price reaches it.
        _sell(user2, 2_000_000e18);
        _sell(user, 2_000_000e18);
        uint256 id = _placeBuy(user, 50_000e18, 0.00085e18);
        vm.prank(keeper);
        (uint256 amountIn, uint256 amountOut) = book.fill(id, type(uint256).max);
        assertLt(amountIn, 50_000e18, "partial");
        assertGt(amountIn, 0);
        assertGe(amountOut * 0.00085e18, amountIn * 1e18);
        // What is left cannot fill at the limit now, and filling noticeably more would have missed it.
        assertEq(book.fillable(id), 0);
        assertFalse(book.order(id).closed);
    }

    function test_buyOrder_stopsAtTheDaysPriceLimit_thenResumesTomorrow() public {
        // A limit far above: only the 涨停 stops it.
        uint256 id = _placeBuy(user, 5_000e18, 1e18);
        vm.prank(keeper);
        (uint256 amountIn,) = book.fill(id, type(uint256).max);
        assertLt(amountIn, 5_000e18, "stopped at the 15% limit");
        assertEq(market.quoteToLimit(address(token)), 0);
        assertApproxEqRel(market.spotPriceE18(address(token)), market.limitPriceE18(address(token)), 1e14);
        vm.prank(keeper);
        vm.expectRevert(PikaMintOrderBook.NothingToFill.selector);
        book.fill(id, type(uint256).max);
        // A new day, a new base (yesterday's last 30 minutes, at the limit): more fills.
        vm.warp(block.timestamp + 1 days);
        vm.prank(keeper);
        (uint256 more,) = book.fill(id, type(uint256).max);
        assertGt(more, 0);
    }

    function test_buyOrder_cancelAndRefund() public {
        uint256 id = _placeBuy(user, 500e18, 0.0005e18);
        uint256 before = IERC20(USDT).balanceOf(user);
        vm.prank(user2);
        vm.expectRevert(PikaMintOrderBook.Unauthorized.selector);
        book.cancel(id);
        vm.prank(user);
        book.cancel(id);
        assertEq(IERC20(USDT).balanceOf(user) - before, 500e18);
        assertEq(book.escrowed(USDT), 0);
        vm.prank(user);
        vm.expectRevert(PikaMintOrderBook.Closed.selector);
        book.cancel(id);

        // With an expiry: nobody fills it after, anyone returns its quote to its owner.
        vm.startPrank(user);
        IERC20(USDT).approve(address(book), 500e18);
        uint256 id2 = book.placeBuy(address(token), 500e18, 1e18, uint64(block.timestamp + 1 hours));
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert(PikaMintOrderBook.NotExpired.selector);
        book.refund(id2);
        vm.warp(block.timestamp + 2 hours);
        assertEq(book.fillable(id2), 0);
        vm.prank(keeper);
        vm.expectRevert(PikaMintOrderBook.OrderExpired.selector);
        book.fill(id2, type(uint256).max);
        before = IERC20(USDT).balanceOf(user);
        vm.prank(keeper);
        book.refund(id2);
        assertEq(IERC20(USDT).balanceOf(user) - before, 500e18, "to the owner, not the caller");
        assertEq(IERC20(USDT).balanceOf(address(book)), 0);
    }

    function test_place_validation() public {
        vm.startPrank(user);
        IERC20(USDT).approve(address(book), type(uint256).max);
        vm.expectRevert(PikaMintOrderBook.InvalidOrder.selector);
        book.placeBuy(address(token), 0.5e18, 1e15, 0); // under 1 USDT
        vm.expectRevert(PikaMintOrderBook.InvalidOrder.selector);
        book.placeBuy(address(token), 10e18, 0, 0);
        vm.expectRevert(PikaMintOrderBook.InvalidOrder.selector);
        book.placeBuy(address(token), 10e18, 1e15, uint64(block.timestamp + 400 days));
        vm.expectRevert(PikaMintOrderBook.InvalidOrder.selector);
        book.placeSell(address(token), 100e18, 1e15, 0); // worth 0.1 USDT
        PikaMintToken fresh = _newToken("Fresh", "FRSH");
        vm.expectRevert(PikaMintOrderBook.NotOpen.selector);
        book.placeBuy(address(fresh), 10e18, 1e15, 0);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------------------------------------------
    // Limit orders: sells
    // -----------------------------------------------------------------------------------------------------------

    function test_sellOrder_noEscrow_fillsWhenThePriceRises() public {
        uint256 id = _placeSell(user, 1_000_000e18, 0.00105e18);
        assertEq(token.balanceOf(address(book)), 0, "the tokens stay with the owner");
        assertEq(book.fillable(id), 0);
        // Buyers lift the price ~13% (under the limit).
        vm.startPrank(user2);
        IERC20(USDT).approve(address(router), type(uint256).max);
        router.buy(address(token), 500e18, 0, user2, block.timestamp);
        vm.stopPrank();
        assertGt(book.fillable(id), 0);
        uint256 tokensBefore = token.balanceOf(user);
        uint256 usdtBefore = IERC20(USDT).balanceOf(user);
        vm.recordLogs();
        vm.prank(keeper);
        (uint256 amountIn, uint256 amountOut) = book.fill(id, type(uint256).max);
        _assertLevyOn(user, false);
        assertEq(tokensBefore - token.balanceOf(user), amountIn, "straight from the owner's wallet");
        assertEq(IERC20(USDT).balanceOf(user) - usdtBefore, amountOut);
        assertGe(amountOut * 1e18, amountIn * 0.00105e18, "no worse than the limit, net");
        assertEq(IERC20(USDT).balanceOf(address(book)), 0);
    }

    function test_sellOrder_boundedByBalanceAndAllowance_andCancel() public {
        uint256 id = _placeSell(user, 1_000_000e18, 0.0005e18); // below the price: fills now
        vm.prank(user);
        token.approve(address(book), 300_000e18);
        assertEq(book.fillable(id), 300_000e18);
        vm.prank(keeper);
        (uint256 amountIn,) = book.fill(id, type(uint256).max);
        assertEq(amountIn, 300_000e18);
        assertEq(book.order(id).remaining, 700_000e18);
        assertEq(book.fillable(id), 0, "allowance used up");
        // The owner moves the tokens away: still nothing to fill.
        vm.startPrank(user);
        token.approve(address(book), type(uint256).max);
        token.transfer(user2, token.balanceOf(user));
        vm.stopPrank();
        assertEq(book.fillable(id), 0);
        vm.prank(user);
        book.cancel(id);
        assertTrue(book.order(id).closed);
    }

    /// @dev Whatever the pair's price, a fill is at the limit or better.
    function testFuzz_fill_neverWorseThanTheLimit(uint256 sellSeed, uint256 priceSeed, bool sell) public {
        _sell(user2, bound(sellSeed, 0, 5_000_000e18) + 1e18);
        uint256 price = bound(priceSeed, 0.0002e18, 0.002e18);
        uint256 id = sell ? _placeSell(user, 5_000_000e18, price) : _placeBuy(user, 20_000e18, price);
        if (book.fillable(id) == 0) return;
        vm.prank(keeper);
        (uint256 amountIn, uint256 amountOut) = book.fill(id, type(uint256).max);
        if (sell) assertGe(amountOut * 1e18, amountIn * price);
        else assertGe(amountOut * price, amountIn * 1e18);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------

    function _add(address who, uint256 tokenDesired, uint256 quoteDesired)
        private
        returns (uint256 tA, uint256 qA, uint256 lp)
    {
        vm.startPrank(who);
        token.approve(address(liquidity), tokenDesired);
        IERC20(USDT).approve(address(liquidity), quoteDesired);
        (tA, qA, lp) = liquidity.addLiquidity(address(token), tokenDesired, quoteDesired, 0, 0, who, block.timestamp);
        vm.stopPrank();
    }

    function _placeBuy(address who, uint256 quoteAmount, uint256 priceE18) private returns (uint256 id) {
        vm.startPrank(who);
        IERC20(USDT).approve(address(book), quoteAmount);
        id = book.placeBuy(address(token), quoteAmount, priceE18, 0);
        vm.stopPrank();
    }

    function _placeSell(address who, uint256 tokenAmount, uint256 priceE18) private returns (uint256 id) {
        vm.startPrank(who);
        token.approve(address(book), tokenAmount);
        id = book.placeSell(address(token), tokenAmount, priceE18, 0);
        vm.stopPrank();
    }

    function _sell(address who, uint256 tokensIn) private {
        vm.startPrank(who);
        token.approve(address(router), tokensIn);
        router.sell(address(token), tokensIn, 0, who, block.timestamp);
        vm.stopPrank();
    }

    function _assertNoLevy() private view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertFalse(logs[i].emitter == address(market) && logs[i].topics[0] == LEVIED, "no Levied");
        }
    }

    /// @dev The fill was charged to the owner, in the market's own record.
    function _assertLevyOn(address account, bool buy) private view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(market) || logs[i].topics[0] != LEVIED) continue;
            assertEq(address(uint160(uint256(logs[i].topics[2]))), account, "charged to the order's owner");
            (bool isBuy,,,) = abi.decode(logs[i].data, (bool, uint256, uint256, uint256));
            assertEq(isBuy, buy);
            found++;
        }
        assertEq(found, 1);
    }

    function _newToken(string memory name, string memory symbol) private returns (PikaMintToken t) {
        t = PikaMintToken(Clones.clone(address(impl)));
        t.initialize(
            OpenFourToken.InitArgs({
                requestId: 1,
                name: name,
                symbol: symbol,
                vault: address(this),
                maxSupply: SUPPLY,
                tokenUri: "",
                curveModule: makeAddr("curve"),
                tradeModule: makeAddr("trade"),
                migrateModule: makeAddr("migrate"),
                tokenModule: makeAddr("tokenModule"),
                customDataModule: address(0),
                creator: makeAddr("creator"),
                quoteAsset: USDT,
                tokenParams: "",
                tokenImplVersion: "test"
            })
        );
    }

    function _open(PikaMintToken t, uint16 limitUp, uint64 until) private returns (IV2LpPair p) {
        p = IV2LpPair(
            market.registerPool(
                address(t),
                PikaMintMarket.PoolConfig({
                    quote: USDT,
                    taxSink: sink,
                    opener: address(this),
                    minter: minter,
                    buyTaxBps: 100,
                    sellTaxBps: 200,
                    limitUpBps: limitUp,
                    guardUntil: until
                })
            )
        );
        t.openMarket(address(this), minter, sink, address(p), until, address(0));
        deal(USDT, address(this), 8_000e18);
        t.transfer(address(p), 8_000_000e18);
        IERC20(USDT).transfer(address(p), 8_000e18);
        p.mint(DEAD);
        market.open(address(t));
    }
}
