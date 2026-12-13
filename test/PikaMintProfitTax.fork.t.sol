// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MintCreate } from "./helpers/MintCreate.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintConfig } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintReclaim } from "../src/PikaMintReclaim.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { PikaMintRouter } from "../src/PikaMintRouter.sol";
import { PikaMintLiquidity } from "../src/PikaMintLiquidity.sol";
import { PikaMintOrderBook } from "../src/PikaMintOrderBook.sol";
import { PikaMintV2, IMintV2Factory } from "../src/libraries/PikaMintV2.sol";
import { LaunchParams, TaxSplit } from "../src/interfaces/IPikaMintLaunch.sol";
import { IV2Pair, IV2Router } from "./PikaMintMarket.fork.t.sol";

/// @dev An aggregator's executor: buys on the pair to itself and forwards to the trader; sells what it was sent.
contract Executor {
    function buyFor(IV2Pair pair, address usdt, address token, uint256 quoteIn, address to) external {
        bool is0 = token < usdt;
        IERC20(usdt).transferFrom(msg.sender, address(pair), quoteIn);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, is0);
        uint256 out = PikaMintV2.amountOut(quoteIn, q, t);
        pair.swap(is0 ? out : 0, is0 ? 0 : out, address(this), "");
        IERC20(token).transfer(to, IERC20(token).balanceOf(address(this)));
    }

    function sellFor(IV2Pair pair, address usdt, address token, uint256 amount, address to) external {
        IERC20(token).transferFrom(msg.sender, address(this), amount);
        IERC20(token).transfer(address(pair), amount);
        PikaMintV2.sellPaid(pair, token, token < usdt, to);
    }
}

/// @dev Pays a swap in its callback.
contract FlashBuyer {
    function buy(IV2Pair pair, bool is0, uint256 out, bytes calldata data) external {
        pair.swap(is0 ? out : 0, is0 ? 0 : out, address(this), data);
    }

    function pancakeCall(address, uint256, uint256, bytes calldata data) external {
        (address usdt, uint256 amount) = abi.decode(data, (address, uint256));
        IERC20(usdt).transfer(msg.sender, amount);
    }
}

/// @notice 盈利税回收 (需求 3.11.4; docs/PIKA_PROFIT_TAX_DESIGN.md) against the real PancakeSwap V2 on a BNB Chain mainnet
///         fork: the cost ledger, the profit tax, the reclaim pool's purchases and redemptions.
/// @dev Skipped without RPC_URL; PIKA_FORK_BLOCK pins a block. Sell tax 1%, profit tax 15%, as the requirement's
///      examples; 10,000 USDT raised at 20% treasury share, so the pair opens with 8,000 USDT at 0.000018.
contract PikaMintProfitTaxForkTest is MintCreate {
    IMintV2Factory constant V2_FACTORY = IMintV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    IV2Router constant V2_ROUTER = IV2Router(0x10ED43C718714eb63d5aA57B78B54704E256024E);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 constant SUPPLY = 1_000_000_000e18;

    PikaMintMarket market;
    PikaMintFactory factory;
    PikaMintRouter router;
    PikaMintLiquidity liquidity;
    PikaMintOrderBook book;
    uint256 signerKey = 0xA11CE;
    address platform = makeAddr("platform");
    address treasury = makeAddr("treasuryWallet");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    PikaMintToken token;
    PikaMintSeed seed;
    PikaMintReclaim pool;
    IV2Pair pair;
    bool is0;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 8 hours + 6 hours);

        PikaMintConfig config = new PikaMintConfig(address(this), vm.addr(signerKey), platform);
        market = new PikaMintMarket(V2_FACTORY);
        liquidity = new PikaMintLiquidity(market);
        market.bindLiquidity(address(liquidity));
        router = new PikaMintRouter(market);
        book = new PikaMintOrderBook(market);
        factory = new PikaMintFactory(
            market,
            config,
            USDT,
            address(new PikaMintSeed()),
            address(new PikaStairMint(market)),
            address(new PikaMintTaxSplitter(market)),
            address(new PikaMintReclaim(address(router)))
        );
        market.bindFactory(address(factory));
    }

    // -----------------------------------------------------------------------------------------------------------
    // Creation and opening
    // -----------------------------------------------------------------------------------------------------------

    function test_creation_parameterRanges() public {
        LaunchParams memory p = _params(9500, 1000);
        factory.validateLaunch(p);
        p = _params(0, 500); // no profit tax, an injection: allowed
        factory.validateLaunch(p);
        _refused(_params(9501, 0));
        _refused(_params(1500, 1001));
        _refused(_params(0, 0)); // would do nothing
        p = _params(1500, 500);
        p.treasuryBps = 400; // the injection comes out of the treasury share
        p.openPriceE18 = factory.plainPriceE18(10_000e18, 400);
        _refused(p);
        p = _params(1500, 0);
        p.floor.enabled = false; // settings without the app
        _refused(p);
        p = _params(1500, 0);
        p.stair = true; // one app per launch
        p.openPriceE18 = 1e15;
        _refused(p);
    }

    function test_opening_injectionOutOfTheTreasuryShare() public {
        _open(1500, 500);
        // 2,000 of treasury share: 500 injected, the other 1,500 split 80 / 20.
        assertEq(IERC20(USDT).balanceOf(address(pool)), 500e18);
        assertEq(IERC20(USDT).balanceOf(platform), 300e18);
        assertApproxEqAbs(IERC20(USDT).balanceOf(treasury), 1_200e18, 1e9);
        assertEq(IERC20(USDT).balanceOf(address(pair)), 8_000e18, "the pool's own liquidity is untouched");
        assertApproxEqRel(pool.priceE18(), 5e11, 1e9, "0.0000005, the requirement's example");
        assertEq(pool.router(), address(router));
        assertEq(pool.token(), address(token));
        assertEq(pool.pair(), address(pair));
        assertEq(pool.profitTaxBps(), 1500);
        assertTrue(token.profitTaxed());
        assertTrue(token.isPlatformAccount(address(pool)), "no dividends for the reclaim pool");
    }

    function test_opening_contributorsCostIsWhatTheyPaid() public {
        _open(1500, 0);
        assertEq(pool.priceE18(), 0, "nothing injected: the pool starts empty");
        address c = seed.contributors(0);
        assertApproxEqAbs(token.costOf(c), 500e18, 1e6, "the whole payment, treasury share included");
        assertEq(token.costOf(address(seed)), 0);
        assertEq(token.costOf(address(pair)), 0);
    }

    function test_opening_oversubscribed_costIsTheFilledPart() public {
        LaunchParams memory p = _params(1500, 500);
        p.oversubscribe = true;
        (token, seed) = _createLaunch(factory, signerKey, p);
        for (uint256 i; i < 25; ++i) _contribute(seed, string.concat("o", vm.toString(i)), 500e18); // 12,500
        vm.warp(seed.deadline());
        seed.open();
        seed.distribute(25);
        address c = seed.contributors(3);
        assertApproxEqAbs(token.costOf(c), 400e18, 1e6, "after the refund");
        assertEq(IERC20(USDT).balanceOf(c), 100e18);
        pool = PikaMintReclaim(factory.reclaimOf(address(token)));
        assertApproxEqAbs(IERC20(USDT).balanceOf(address(pool)), 500e18, 100);
    }

    /// @dev A plain launch of the same factory keeps no costs and pays no profit tax.
    function test_plainLaunchUnchanged() public {
        LaunchParams memory p = _params(0, 0);
        p.floor.enabled = false;
        (PikaMintToken t, PikaMintSeed s) = _createLaunch(factory, signerKey, p);
        for (uint256 i; i < 20; ++i) _contribute(s, string.concat("p", vm.toString(i)), 500e18);
        s.open();
        s.distribute(20);
        assertFalse(t.profitTaxed());
        assertEq(factory.reclaimOf(address(t)), address(0));
        address c = s.contributors(0);
        assertEq(t.costOf(c), 0);
        uint256 amount = t.balanceOf(c);
        PikaMintRouter.SellQuote memory quoted = router.quoteSell(address(t), c, amount);
        vm.startPrank(c);
        t.approve(address(router), amount);
        uint256 got = router.sell(address(t), amount, 0, c, block.timestamp);
        vm.stopPrank();
        assertEq(got, quoted.quoteOut);
        assertEq(quoted.profitTax + quoted.profit + quoted.toReclaim, 0);
    }

    // -----------------------------------------------------------------------------------------------------------
    // The profit tax
    // -----------------------------------------------------------------------------------------------------------

    /// @dev 需求 3.11.4 第三节: 到手 = 成交 − 卖出税, 盈利 = 到手 − 本金, tax 15% of it, in USDT, in the same sale.
    function test_sale_pancakeRouter_taxedOnItsProfit() public {
        _open(1500, 0);
        _buy(alice, 100e18);
        assertEq(token.costOf(alice), 100e18, "what the buy paid, the buy tax included");
        _buy(bob, 3_000e18); // the price goes up
        uint256 amount = token.balanceOf(alice);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, is0);
        (uint256 tax, uint256 fee) = market.levyOn(address(token), amount, false);
        uint256 proceeds = q * (amount - tax) / (t + amount - tax);
        assertGt(proceeds, 150e18);
        uint256 due = (proceeds - 100e18) * 15 / 100;
        uint256 sinkBefore = token.balanceOf(factory.splitterOf(address(token)));
        uint256 got = _sell(alice, amount);
        assertApproxEqAbs(IERC20(USDT).balanceOf(address(pool)), due, 10, "the reclaim pool receives exactly the tax");
        assertEq(token.balanceOf(factory.splitterOf(address(token))) - sinkBefore, tax + fee, "the sell tax and fee as ever");
        // The seller is left the proceeds less the tax, the platform's 0.3% and the pair's 0.25%.
        assertLt(got, proceeds - due);
        assertApproxEqRel(got, proceeds - due, 0.008e18);
        assertEq(token.costOf(alice), 0);
        emit log_named_decimal_uint("sold for, before taxes", proceeds, 18);
        emit log_named_decimal_uint("profit tax", due, 18);
        emit log_named_decimal_uint("received", got, 18);
    }

    function test_sale_atALoss_paysNone() public {
        _open(1500, 0);
        _buy(alice, 100e18);
        address c = seed.contributors(0);
        _sell(c, token.balanceOf(c) / 2); // the price goes down
        uint256 before = IERC20(USDT).balanceOf(address(pool));
        uint256 got = _sell(alice, token.balanceOf(alice));
        assertLt(got, 100e18);
        assertEq(IERC20(USDT).balanceOf(address(pool)), before, "no profit, no tax");
    }

    function test_sale_rateZero_onlyTheInjection() public {
        _open(0, 500);
        _buy(alice, 100e18);
        _buy(bob, 3_000e18);
        _sell(alice, token.balanceOf(alice));
        assertEq(IERC20(USDT).balanceOf(address(pool)), 500e18);
    }

    function test_sale_rate95_stillGoesThrough() public {
        LaunchParams memory p = _params(9500, 0);
        p.sellTaxBps = 500;
        _open(p);
        _buy(bob, 5_000e18);
        _giveFree(alice, 500_000e18);
        uint256 got = _sell(alice, token.balanceOf(alice));
        assertGt(got, 0);
        assertGt(IERC20(USDT).balanceOf(address(pool)), 10 * got);
    }

    /// @dev No cost: the whole proceeds are profit (需求: 成本 0，成交 1,000 → 148.5).
    function test_sale_withoutCost_taxedWhole() public {
        _open(1500, 0);
        _giveFree(alice, 20_000_000e18);
        assertEq(token.costOf(alice), 0);
        PikaMintRouter.SellQuote memory s = router.quoteSell(address(token), alice, 20_000_000e18);
        assertEq(s.basis, 0);
        assertApproxEqAbs(s.profitTax, s.profit * 15 / 100, 10);
        _sell(alice, 20_000_000e18);
        assertEq(IERC20(USDT).balanceOf(address(pool)), s.profitTax);
    }

    /// @dev Sales through an aggregator's contract carry the trader's cost with the tokens, and its buys are the
    ///      trader's cost in the end.
    function test_aggregator_costFollowsTheTokens() public {
        _open(1500, 0);
        Executor ex = new Executor();
        deal(USDT, alice, 200e18);
        vm.startPrank(alice);
        IERC20(USDT).approve(address(ex), 200e18);
        ex.buyFor(pair, USDT, address(token), 200e18, alice);
        assertEq(token.costOf(alice), 200e18);
        assertEq(token.costOf(address(ex)), 0);
        uint256 amount = token.balanceOf(alice);
        uint256 snap = vm.snapshotState();
        vm.stopPrank();
        _buy(bob, 3_000e18);
        vm.startPrank(alice);
        uint256 expected = router.quoteSell(address(token), alice, amount).quoteOut;
        token.approve(address(ex), amount);
        uint256 before = IERC20(USDT).balanceOf(alice);
        ex.sellFor(pair, USDT, address(token), amount, alice);
        assertEq(IERC20(USDT).balanceOf(alice) - before, expected, "as if sold by the trader itself");
        vm.revertToState(snap);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------------------------------------------
    // The cost ledger
    // -----------------------------------------------------------------------------------------------------------

    function test_cost_movesInProportion() public {
        _open(1500, 0);
        _buy(alice, 100e18);
        uint256 bal = token.balanceOf(alice);
        vm.prank(alice);
        token.transfer(bob, bal / 4);
        assertApproxEqAbs(token.costOf(bob), 25e18, 2);
        assertEq(token.costOf(alice) + token.costOf(bob), 100e18, "nothing made or lost");
        vm.prank(alice);
        token.transfer(alice, bal / 2);
        assertEq(token.costOf(alice) + token.costOf(bob), 100e18, "to itself: unchanged");
        // Burned or sent to 0xdead: its cost goes with it.
        uint256 cost = token.costOf(alice);
        uint256 half = token.balanceOf(alice) / 2;
        vm.prank(alice);
        token.burn(half);
        assertApproxEqAbs(token.costOf(alice), cost / 2, 2);
        vm.prank(alice);
        token.transfer(DEAD, half);
        assertLt(token.costOf(alice), 1e3);
        assertEq(token.costOf(DEAD), 0);
        // A second buy adds up.
        _buy(bob, 50e18);
        assertApproxEqAbs(token.costOf(bob), 75e18, 2);
    }

    /// @dev Quote given to the pair with a buy beyond what its tokens need is no cost: somebody with liquidity of
    ///      their own could otherwise raise their cost and take the quote back.
    function test_cost_overpaidBuyCountsWhatItsTokensNeed() public {
        _open(1500, 0);
        deal(USDT, alice, 1_000e18);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, is0);
        uint256 out = PikaMintV2.amountOut(100e18, q, t);
        vm.startPrank(alice);
        IERC20(USDT).transfer(address(pair), 1_000e18);
        pair.swap(is0 ? out : 0, is0 ? 0 : out, alice, "");
        vm.stopPrank();
        assertApproxEqAbs(token.costOf(alice), 100e18, 1e6);
    }

    function test_flashSwapRefused() public {
        _open(1500, 0);
        FlashBuyer f = new FlashBuyer();
        deal(USDT, address(f), 1_000e18);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, is0);
        uint256 out = PikaMintV2.amountOut(100e18, q, t);
        vm.expectRevert();
        f.buy(pair, is0, out, abi.encode(USDT, 100e18));
    }

    /// @dev 分红以本币发放: a dividend's tokens cost nothing.
    function test_cost_dividendsInTheTokenAreFree() public {
        LaunchParams memory p = _params(1500, 0);
        p.taxSplit = TaxSplit({ dividendBps: 10_000, burnBps: 0, liquidityBps: 0, projectBps: 0, minHoldingTokens: 0, dividendInToken: true });
        _open(p);
        _buy(alice, 400e18);
        PikaMintTaxSplitter splitter = PikaMintTaxSplitter(factory.splitterOf(address(token)));
        splitter.settle();
        vm.warp(block.timestamp + 1 days);
        uint256 balance = token.balanceOf(alice);
        uint256 cost = token.costOf(alice);
        vm.prank(alice);
        uint256 got = splitter.claim(alice);
        assertGt(got, 0);
        assertEq(token.balanceOf(alice), balance + got);
        assertEq(token.costOf(alice), cost, "more tokens at the same cost");
    }

    // -----------------------------------------------------------------------------------------------------------
    // Liquidity
    // -----------------------------------------------------------------------------------------------------------

    /// @dev 需求 第五节: a third party's add is charged as a sale; what a removal brings back cost nothing; the
    ///      tax-free add is closed.
    function test_liquidity_addTaxedAsASale_removalFree() public {
        _open(1500, 0);
        _buy(alice, 100e18);
        _buy(bob, 3_000e18);
        uint256 amount = token.balanceOf(alice);
        deal(USDT, alice, 10_000e18);
        vm.startPrank(alice);
        token.approve(address(liquidity), amount);
        IERC20(USDT).approve(address(liquidity), type(uint256).max);
        vm.expectRevert(PikaMintLiquidity.Unavailable.selector);
        liquidity.addLiquidity(address(token), amount, 1_000e18, 0, 0, alice, block.timestamp);
        token.approve(address(V2_ROUTER), amount);
        IERC20(USDT).approve(address(V2_ROUTER), type(uint256).max);
        (,, uint256 lp) = V2_ROUTER.addLiquidity(address(token), USDT, amount, 10_000e18, 0, 0, alice, block.timestamp);
        assertGt(IERC20(USDT).balanceOf(address(pool)), 5e18, "the profit tax");
        assertEq(token.costOf(alice), 0);
        // Removing through the Mint liquidity contract still works.
        IERC20(address(pair)).approve(address(liquidity), lp);
        (uint256 tokens, uint256 usdt) = liquidity.removeLiquidity(address(token), lp, 0, 0, alice, block.timestamp);
        vm.stopPrank();
        assertGt(usdt, 0);
        assertEq(token.balanceOf(alice), tokens);
        assertEq(token.costOf(alice), 0, "tokens out of a removal cost nothing");
    }

    // -----------------------------------------------------------------------------------------------------------
    // 并轨承接
    // -----------------------------------------------------------------------------------------------------------

    /// @dev Below the pool's price, anyone's `support` buys the pair back up to it, at or below it, and burns.
    function test_support_buysUpToThePoolsPrice() public {
        _open(1500, 500);
        (uint256 spent,) = pool.support();
        assertEq(spent, 0, "the pair is far above: nothing to do");
        _fill(6_000e18);
        _dumpContributors(19);
        uint256 price = pool.priceE18();
        assertLt(market.spotPriceE18(address(token)), price);
        uint256 supply = token.totalSupply();
        uint256 burned;
        (spent, burned) = pool.support();
        assertGt(spent, 1e18);
        assertEq(supply - token.totalSupply(), burned);
        assertLe(spent * 1e18 / burned, price, "never paid more than the pool's price");
        assertGe(pool.priceE18(), price);
        uint256 spot = market.spotPriceE18(address(token));
        assertLe(spot, price);
        assertApproxEqRel(spot, price, 0.003e18, "back within the pair's fee of it");
        // Buying below its price raised that price a little: the next purchase is a fraction of this one.
        (uint256 again,) = pool.support();
        assertLt(again, spent / 50);
        emit log_named_decimal_uint("spent", spent, 18);
        emit log_named_decimal_uint("pool price", price, 18);
    }

    /// @dev Anybody's next sale on the pair starts from the pool's price: the pool buys first, in the same transfer.
    function test_support_beforeAnOutsideSale() public {
        _open(1500, 500);
        _fill(6_000e18);
        _dumpContributors(19);
        address c = seed.contributors(19);
        uint256 amount = 2_000_000e18;
        uint256 price = pool.priceE18();
        uint256 low = market.spotPriceE18(address(token));
        uint256 got = _sell(c, amount);
        uint256 average = got * 1e18 / amount;
        assertGt(average, low, "better than the price it found");
        assertGt(average, price * 97 / 100, "within its own impact, the 1.3% levy and the pair's fee of the pool's");
        assertGe(pool.priceE18(), price);
    }

    /// @dev Through Pika's router the part the pair would pay less for is taken back by the pool at its price.
    function test_router_redeemsAtThePoolsPrice() public {
        _open(1500, 500);
        _fill(6_000e18);
        address[4] memory sellers = [seed.contributors(0), seed.contributors(1), seed.contributors(2), seed.contributors(3)];
        for (uint256 i = 4; i < 16; ++i) _routerSell(seed.contributors(i), token.balanceOf(seed.contributors(i)));
        bool redeemed;
        for (uint256 i; i < 4; ++i) {
            uint256 amount = token.balanceOf(sellers[i]);
            PikaMintRouter.SellQuote memory s = router.quoteSell(address(token), sellers[i], amount);
            uint256 price = pool.priceE18();
            uint256 got = _routerSell(sellers[i], amount);
            assertEq(got, s.quoteOut, "as quoted");
            assertGe(pool.priceE18(), price, "never falls");
            assertEq(token.balanceOf(sellers[i]), 0);
            assertEq(token.balanceOf(address(pool)), 0, "burned at once");
            if (s.toPair == 0) {
                redeemed = true;
                // The whole sale at the pool's price: 98.7% of the tokens after the sell tax and the platform's fee.
                assertApproxEqRel(got, price * amount / 1e18 * 987 / 1000, 1e12);
            }
            emit log_named_decimal_uint("to the pair", s.toPair, 18);
            emit log_named_decimal_uint("to the pool", s.toReclaim, 18);
        }
        assertTrue(redeemed);
        assertGe(market.spotPriceE18(address(token)) * 9975 / 10_000, pool.priceE18() * 99 / 100);
    }

    /// @dev The split is the best one for the seller: moving tokens either way gets less.
    function test_router_splitIsTheBest() public {
        _open(1500, 500);
        _fill(6_500e18);
        for (uint256 i = 1; i < 8; ++i) _routerSell(seed.contributors(i), token.balanceOf(seed.contributors(i)));
        address c = seed.contributors(0);
        // One large sale that crosses the pool's price.
        for (uint256 i = 8; i < 20; ++i) {
            address x = seed.contributors(i);
            uint256 b = token.balanceOf(x);
            vm.prank(x);
            token.transfer(c, b);
        }
        uint256 amount = token.balanceOf(c);
        PikaMintRouter.SellQuote memory s = router.quoteSell(address(token), c, amount);
        assertGt(s.toPair, 0);
        assertGt(s.toReclaim, 0);
        uint256 snap = vm.snapshotState();
        uint256 whole = _sell(c, amount); // all on the pair
        vm.revertToState(snap);
        uint256 got = _routerSell(c, amount);
        assertEq(got, s.quoteOut);
        assertGt(got, whole, "better than the pair alone");
        assertApproxEqRel(market.spotPriceE18(address(token)) * 9975 / 10_000, pool.priceE18(), 0.01e18);
    }

    function test_redeem_onlyTheRouter_andStrayTokensAreBurned() public {
        _open(1500, 500);
        address c = seed.contributors(0);
        vm.prank(c);
        vm.expectRevert(PikaMintReclaim.Unauthorized.selector);
        pool.redeem(c, 1e18, 1e18, 0, c);
        uint256 price = pool.priceE18();
        uint256 cost = token.costOf(c);
        vm.prank(c);
        token.transfer(address(pool), 1_000_000e18); // sent by mistake
        assertLt(token.costOf(c), cost);
        assertGt(pool.priceE18(), price, "out of circulation at once");
        _fill(6_000e18);
        for (uint256 i = 1; i < 20; ++i) _routerSell(seed.contributors(i), token.balanceOf(seed.contributors(i)));
        assertEq(token.balanceOf(address(pool)), 0, "burned with the next redemption");
    }

    /// @dev Everybody leaves: the pool pays each the same price or better, whatever the order, and never runs out.
    function test_everybodyLeaves() public {
        _open(1500, 1000);
        _fill(7_000e18);
        uint256 price = pool.priceE18();
        for (uint256 i; i < 20; ++i) {
            address c = seed.contributors(i);
            if (i % 3 == 0) _sell(c, token.balanceOf(c));
            else _routerSell(c, token.balanceOf(c));
            assertGe(pool.priceE18(), price);
            price = pool.priceE18();
        }
        (uint256 backing, uint256 circulating) = pool.state();
        // Every token still out (the pair's and the splitter's) can be taken back at the price.
        assertGe(backing, circulating * price / 1e18);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Limit orders
    // -----------------------------------------------------------------------------------------------------------

    /// @dev A sell order's limit is what its owner gets after the profit tax too: it waits for the price that leaves it.
    function test_limitOrder_limitIsAfterTheProfitTax() public {
        _open(1500, 0);
        _buy(alice, 200e18);
        uint256 amount = token.balanceOf(alice);
        uint256 cost = token.costOf(alice) * 1e18 / amount;
        uint256 limit = cost * 13 / 10;
        vm.startPrank(alice);
        token.approve(address(book), amount);
        uint256 id = book.placeSell(address(token), amount, limit, 0);
        vm.stopPrank();
        uint256 filledAt;
        for (uint256 i; i < 40 && filledAt == 0; ++i) {
            _buy(makeAddr(string.concat("w", vm.toString(i))), 150e18);
            if (book.fillable(id) == 0) continue;
            (uint256 sold, uint256 got) = book.fill(id, type(uint256).max);
            assertGe(got * 1e18 / sold, limit, "the limit, after every charge");
            filledAt = market.spotPriceE18(address(token));
        }
        assertGt(filledAt, limit, "needs a price above the limit");
        assertGt(IERC20(USDT).balanceOf(address(pool)), 0);
        while (!book.order(id).closed) {
            _buy(makeAddr("last"), 300e18);
            if (book.fillable(id) == 0) continue;
            (uint256 sold, uint256 got) = book.fill(id, type(uint256).max);
            assertGe(got * 1e18 / sold, limit);
        }
    }

    function testFuzz_limitOrder_neverMissesItsLimit(uint256 rate, uint256 sellTax, uint256 up, uint256 markup) public {
        rate = bound(rate, 100, 9500);
        sellTax = bound(sellTax, 0, 500);
        LaunchParams memory p = _params(uint16(rate), 0);
        p.sellTaxBps = uint16(sellTax);
        _open(p);
        _buy(alice, 500e18);
        uint256 amount = token.balanceOf(alice);
        uint256 cost = token.costOf(alice) * 1e18 / amount;
        uint256 limit = cost * bound(markup, 80, 200) / 100;
        vm.startPrank(alice);
        token.approve(address(book), amount);
        uint256 id = book.placeSell(address(token), amount, limit, 0);
        vm.stopPrank();
        _buy(bob, bound(up, 1e18, 30_000e18));
        if (book.fillable(id) == 0) return;
        (uint256 sold, uint256 got) = book.fill(id, type(uint256).max); // reverts with LimitMissed if it falls short
        assertGe(got * 1e18 / sold + 1, limit);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Invariants
    // -----------------------------------------------------------------------------------------------------------

    /// @dev Whatever happens in whatever order: the pool's price never falls, the costs recorded never exceed the quote
    ///      really paid, and the router pays what it quoted.
    function testFuzz_anyOrder_priceNeverFalls(uint256 entropy) public {
        _open(uint16(entropy % 9501), uint16((entropy >> 16) % 1001));
        if ((entropy >> 32) % 2 == 0) _fill(bound(entropy >> 40, 1e18, 9_000e18));
        address[6] memory who;
        for (uint256 i; i < 6; ++i) who[i] = seed.contributors(i);
        _dumpContributors(6, uint256(6) + (entropy >> 64) % 14);
        uint256 paid = 10_000e18;
        uint256 price = pool.priceE18();
        for (uint256 i; i < 24; ++i) {
            uint256 r = uint256(keccak256(abi.encode(entropy, i)));
            address a = who[r % 6];
            uint256 bal = token.balanceOf(a);
            uint256 part = bal == 0 ? 0 : bound(r >> 32, 1, bal);
            uint256 action = (r >> 8) % 7;
            if (action == 0) {
                uint256 spend = bound(r >> 32, 1e15, 3_000e18);
                _buy(a, spend);
                paid += spend;
            } else if (action == 1 && part > 1e12) {
                _sell(a, part);
            } else if (action == 2 && part != 0) {
                uint256 quoted = router.quoteSell(address(token), a, part).quoteOut;
                if (quoted != 0) assertEq(_routerSell(a, part), quoted, "quoted");
            } else if (action == 3 && part != 0) {
                vm.prank(a);
                token.transfer(who[(r >> 16) % 6], part);
            } else if (action == 4) {
                pool.support();
            } else if (action == 5) {
                PikaMintTaxSplitter(factory.splitterOf(address(token))).settle();
            } else if (part != 0) {
                vm.prank(a);
                token.transfer(address(pool), part / 10);
            }
            (uint256 backing, uint256 circulating) = pool.state();
            uint256 now_ = backing * 1e18 / circulating;
            assertGe(now_, price, "the pool's price never falls");
            price = now_;
            uint256 costs;
            for (uint256 j; j < 6; ++j) costs += token.costOf(who[j]);
            assertLe(costs, paid, "costs come from quote really paid");
        }
    }

    // -----------------------------------------------------------------------------------------------------------
    // Gas
    // -----------------------------------------------------------------------------------------------------------

    function test_gas() public {
        _open(1500, 500);
        _buy(alice, 100e18);
        _buy(bob, 3_000e18);
        vm.startPrank(alice);
        token.approve(address(V2_ROUTER), type(uint256).max);
        token.approve(address(router), type(uint256).max);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (address(token), USDT);
        uint256 third = token.balanceOf(alice) / 3;
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(third, 0, path, alice, block.timestamp);
        emit log_named_uint("taxed sale through PancakeSwap", vm.lastCallGas().gasTotalUsed);
        router.sell(address(token), third, 0, alice, block.timestamp);
        emit log_named_uint("taxed sale through Pika", vm.lastCallGas().gasTotalUsed);
        token.transfer(bob, third / 2);
        emit log_named_uint("wallet to wallet", vm.lastCallGas().gasTotalUsed);
        vm.stopPrank();
        _fill(6_000e18);
        _dumpContributors(19);
        address c = seed.contributors(19);
        vm.startPrank(c);
        token.approve(address(V2_ROUTER), type(uint256).max);
        token.approve(address(router), type(uint256).max);
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(1_000_000e18, 0, path, c, block.timestamp);
        emit log_named_uint("sale with the pool buying first", vm.lastCallGas().gasTotalUsed);
        router.sell(address(token), 10_000_000e18, 0, c, block.timestamp);
        emit log_named_uint("sale redeemed by the pool", vm.lastCallGas().gasTotalUsed);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------

    function _params(uint16 profitTaxBps, uint16 injectBps) private view returns (LaunchParams memory p) {
        p.treasuryWallet = treasury;
        p.seedTarget = 10_000e18;
        p.capPerAddress = 500e18;
        p.treasuryBps = 2000;
        p.openPriceE18 = factory.plainPriceE18(10_000e18, 2000);
        p.durationDays = 7;
        p.thresholdBps = 3000;
        p.buyTaxBps = 100;
        p.sellTaxBps = 100;
        p.taxSplit = TaxSplit({ dividendBps: 0, burnBps: 5000, liquidityBps: 0, projectBps: 5000, minHoldingTokens: 0, dividendInToken: false });
        p.floor.enabled = true;
        p.floor.profitTaxBps = profitTaxBps;
        p.floor.injectBps = injectBps;
    }

    function _refused(LaunchParams memory p) private {
        vm.expectRevert(abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "floor"));
        factory.validateLaunch(p);
    }

    function _open(uint16 profitTaxBps, uint16 injectBps) private {
        LaunchParams memory p = _params(profitTaxBps, injectBps);
        if (profitTaxBps == 0 && injectBps == 0) p.floor.profitTaxBps = 1;
        _open(p);
    }

    /// @dev Creates the launch, fills it with 20 contributors of 500 USDT, opens it and hands out the tokens.
    function _open(LaunchParams memory p) private {
        (token, seed) = _createLaunch(factory, signerKey, p);
        for (uint256 i; i < 20; ++i) _contribute(seed, string.concat("c", vm.toString(i)), 500e18);
        seed.open();
        seed.distribute(20);
        pair = IV2Pair(token.pair());
        is0 = pair.token0() == address(token);
        pool = PikaMintReclaim(factory.reclaimOf(address(token)));
    }

    /// @dev Profit tax collected over a longer life than a test's.
    function _fill(uint256 amount) private {
        deal(USDT, address(this), amount);
        IERC20(USDT).transfer(address(pool), amount);
    }

    /// @dev The first `n` contributors sell everything on the pair, with no purchase by the pool in between.
    function _dumpContributors(uint256 n) private {
        _dumpContributors(0, n);
    }

    function _dumpContributors(uint256 from, uint256 to) private {
        for (uint256 i = from; i < to; ++i) _sell(seed.contributors(i), token.balanceOf(seed.contributors(i)));
    }

    /// @dev Tokens without a cost: out of a liquidity removal.
    function _giveFree(address to, uint256 amount) private {
        address w = makeAddr("free");
        for (uint256 i = 18; i < 20; ++i) {
            address c = seed.contributors(i);
            uint256 b = token.balanceOf(c);
            vm.prank(c);
            token.transfer(w, b);
        }
        uint256 all = token.balanceOf(w);
        deal(USDT, w, 100_000e18);
        vm.startPrank(w);
        token.approve(address(V2_ROUTER), type(uint256).max);
        IERC20(USDT).approve(address(V2_ROUTER), type(uint256).max);
        (,, uint256 lp) = V2_ROUTER.addLiquidity(address(token), USDT, all, 100_000e18, 0, 0, w, block.timestamp);
        token.transfer(makeAddr("leftover"), token.balanceOf(w));
        IERC20(address(pair)).approve(address(liquidity), lp);
        liquidity.removeLiquidity(address(token), lp, 0, 0, w, block.timestamp);
        token.transfer(to, amount);
        vm.stopPrank();
    }

    function _contribute(PikaMintSeed s, string memory name, uint256 amount) private returns (address a) {
        a = makeAddr(name);
        deal(USDT, a, amount);
        uint256 until = block.timestamp + 1 hours;
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("PikaMintSeed"),
                keccak256("1"),
                block.chainid,
                address(s)
            )
        );
        bytes32 structHash = keccak256(abi.encode(s.CONTRIBUTE_TYPEHASH(), a, uint256(0), uint256(10_000), until));
        (uint8 v, bytes32 r, bytes32 z) = vm.sign(signerKey, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        vm.startPrank(a);
        IERC20(USDT).approve(address(s), amount);
        s.contribute(amount, 0, 10_000, until, abi.encodePacked(r, z, v));
        vm.stopPrank();
    }

    /// @dev Through PancakeSwap's own router.
    function _buy(address who, uint256 usdtIn) private {
        deal(USDT, who, IERC20(USDT).balanceOf(who) + usdtIn);
        _swap(who, USDT, address(token), usdtIn);
    }

    function _sell(address who, uint256 amount) private returns (uint256 got) {
        uint256 before = IERC20(USDT).balanceOf(who);
        _swap(who, address(token), USDT, amount);
        got = IERC20(USDT).balanceOf(who) - before;
    }

    function _routerSell(address who, uint256 amount) private returns (uint256 got) {
        vm.startPrank(who);
        token.approve(address(router), amount);
        got = router.sell(address(token), amount, 0, who, block.timestamp);
        vm.stopPrank();
    }

    function _swap(address who, address tokenIn, address tokenOut, uint256 amountIn) private {
        address[] memory path = new address[](2);
        (path[0], path[1]) = (tokenIn, tokenOut);
        vm.startPrank(who);
        IERC20(tokenIn).approve(address(V2_ROUTER), amountIn);
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(amountIn, 0, path, who, block.timestamp);
        vm.stopPrank();
    }
}
