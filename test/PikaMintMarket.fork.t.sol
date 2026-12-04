// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { OpenFourToken } from "openfour/token/OpenFourToken.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintRouter } from "../src/PikaMintRouter.sol";
import { PikaMintV2, IMintV2Pair, IMintV2Factory } from "../src/libraries/PikaMintV2.sol";

interface IV2Pair is IMintV2Pair {
    function balanceOf(address) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function burn(address to) external returns (uint256, uint256);
    function skim(address to) external;
    function sync() external;
}

interface IV2Router {
    function addLiquidity(address a, address b, uint256 aDesired, uint256 bDesired, uint256, uint256, address to, uint256 dl)
        external
        returns (uint256, uint256, uint256);
    function removeLiquidity(address a, address b, uint256 liquidity, uint256, uint256, address to, uint256 dl)
        external
        returns (uint256, uint256);
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 minOut,
        address[] calldata path,
        address to,
        uint256 dl
    ) external;
}

/// @dev Pays for a swap inside the pair's callback (a flash swap), in whole or in part.
contract CallbackBuyer {
    IERC20 immutable quote;

    constructor(IERC20 quote_) {
        quote = quote_;
    }

    function buy(IV2Pair pair, bool tokenIs0, uint256 tokensOut, uint256 payInCallback) external {
        pair.swap(tokenIs0 ? tokensOut : 0, tokenIs0 ? 0 : tokensOut, address(this), abi.encode(payInCallback));
    }

    function pancakeCall(address, uint256, uint256, bytes calldata data) external {
        quote.transfer(msg.sender, abi.decode(data, (uint256)));
    }
}

contract MockBook {
    uint256 public calls;
    address public lastFrom;
    uint256 public lastFromBalance;
    address public lastTo;
    uint256 public lastToBalance;

    function setShares(address from, uint256 fromBalance, address to, uint256 toBalance) external {
        calls++;
        (lastFrom, lastFromBalance, lastTo, lastToBalance) = (from, fromBalance, to, toBalance);
    }
}

/// @notice The Mint market and token against the real PancakeSwap V2 on a BNB Chain mainnet fork. The test contract
///         stands in for OpenFour's vault (receives the supply), the Mint factory and the seed contract.
/// @dev The pair opens at 0.001 USDT with 8,000 USDT; buy tax 1%, sell tax 2%, platform fee 0.3% each way, 涨停 15%.
///      Skipped without RPC_URL; PIKA_FORK_BLOCK pins a block.
contract PikaMintMarketForkTest is Test {
    IMintV2Factory constant V2_FACTORY = IMintV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    IV2Router constant V2_ROUTER = IV2Router(0x10ED43C718714eb63d5aA57B78B54704E256024E);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 constant SUPPLY = 1_000_000_000e18;

    PikaMintMarket market;
    PikaMintToken impl;
    PikaMintToken token;
    PikaMintRouter router;
    IV2Pair pair;
    bool tokenIs0;
    uint64 guardUntil;
    MockBook book;
    address sink = makeAddr("taxSink");
    address minter = makeAddr("mintContract");
    address user = makeAddr("user");
    address user2 = makeAddr("user2");

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        // Away from the day boundary (UTC+8), so a test's few hours stay within one day unless it means otherwise.
        vm.warp((block.timestamp / 1 days + 1) * 1 days - 8 hours + 6 hours);

        market = new PikaMintMarket(V2_FACTORY);
        market.bindFactory(address(this));
        impl = new PikaMintToken(address(market), address(this));
        router = new PikaMintRouter(market);
        book = new MockBook();
        token = _newToken("Mint Test", "MINT");
        guardUntil = uint64(market.dayStart(market.today() + 360));
        pair = _open(token, 1500, guardUntil, minter, address(book));
        tokenIs0 = pair.token0() == address(token);
        token.transfer(user, 1_000_000e18);
        deal(USDT, user, 100_000e18);
        deal(USDT, user2, 100_000e18);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Opening
    // -----------------------------------------------------------------------------------------------------------

    function test_opening_pairLiquidityInDead_marketOpen() public view {
        assertEq(token.totalSupply(), SUPPLY, "1B minted at creation and never more");
        assertEq(V2_FACTORY.getPair(address(token), USDT), address(pair), "PancakeSwap's own pair");
        assertEq(token.pair(), address(pair));
        assertGt(pair.balanceOf(DEAD), 0, "the opening LP tokens are in 0xdead");
        assertEq(pair.balanceOf(address(this)), 0);
        assertTrue(token.opened());
        assertTrue(token.guarded());
        assertEq(uint8(market.poolState(address(token))), uint8(PikaMintMarket.PoolState.Open));
        assertEq(market.spotPriceE18(address(token)), 1e15);
        assertEq(market.basePriceE18(address(token)), 1e15, "day 1's base is the opening price");
        assertEq(market.limitPriceE18(address(token)), 1.15e15);
    }

    function test_opening_nothingReachesThePairBefore() public {
        PikaMintToken fresh = _newToken("Fresh", "FRSH");
        fresh.transfer(user, 1_000e18);
        // Before the opening an outside holder cannot move the token at all: not to another wallet, and above all
        // not to the pair's future address while it has no code (it could then mint the pair's first LP tokens).
        uint256 snap = vm.snapshotState();
        address future = V2_FACTORY.createPair(address(fresh), USDT);
        vm.revertToState(snap);
        assertEq(future.code.length, 0);
        vm.startPrank(user);
        vm.expectRevert(PikaMintToken.NotOpenYet.selector);
        fresh.transfer(future, 1e18);
        vm.expectRevert(PikaMintToken.NotOpenYet.selector);
        fresh.transfer(user2, 1e18);
        fresh.transfer(DEAD, 1e18); // to the launch's own accounts it may go
        vm.stopPrank();
        // Once the pair exists it is a venue like any other, for the launch's own accounts too.
        address early = V2_FACTORY.createPair(address(fresh), USDT);
        assertEq(early, future);
        vm.expectRevert(abi.encodeWithSelector(PikaMintToken.ForbiddenVenue.selector, early));
        fresh.transfer(early, 1e18);
        // Registered but not open: only the opener's liquidity goes in.
        market.registerPool(address(fresh), _config(1500, guardUntil, minter));
        fresh.openMarket(address(this), minter, sink, early, guardUntil, address(0));
        vm.prank(user);
        vm.expectRevert(PikaMintMarket.NotOpen.selector);
        fresh.transfer(early, 1e18);
        vm.prank(user);
        vm.expectRevert(PikaMintMarket.Unauthorized.selector);
        market.open(address(fresh));
    }

    // -----------------------------------------------------------------------------------------------------------
    // Tax and fee
    // -----------------------------------------------------------------------------------------------------------

    function test_trade_pancakeRouter_taxAndFeeInTheToken() public {
        uint256 out = PikaMintV2.amountOut(100e18, 8_000e18, 8_000_000e18);
        _buy(user2, 100e18);
        uint256 levy = out * 130 / 10_000;
        assertEq(token.balanceOf(user2), out - levy, "the buyer receives the pair's output less 1% tax and 0.3% fee");
        assertEq(token.balanceOf(sink), levy, "both go to the tax splitter, in the token");
        (uint256 tax, uint256 fee) = market.levied(address(token));
        assertEq(fee, levy * 30 / 130, "the platform's 0.3%");
        assertEq(tax, levy - fee, "the launch's 1%");

        uint256 sinkBefore = token.balanceOf(sink);
        uint256 pairBefore = token.balanceOf(address(pair));
        uint256 usdtBefore = IERC20(USDT).balanceOf(user);
        _sell(user, 50_000e18);
        uint256 sellLevy = 50_000e18 * 230 / 10_000;
        assertEq(token.balanceOf(sink) - sinkBefore, sellLevy, "2% tax and 0.3% fee out of what the seller sends");
        assertEq(token.balanceOf(address(pair)) - pairBefore, 50_000e18 - sellLevy, "the pair gets the rest");
        assertGt(IERC20(USDT).balanceOf(user) - usdtBefore, 45e18);
    }

    function test_trade_walletToWallet_free() public {
        vm.prank(user);
        token.transfer(user2, 10_000e18);
        assertEq(token.balanceOf(user2), 10_000e18);
        assertEq(token.balanceOf(sink), 0);
    }

    function test_trade_mintContractAndSplitterPayNothing() public {
        deal(USDT, minter, 1_000e18);
        uint256 out = PikaMintV2.amountOut(100e18, 8_000e18, 8_000_000e18);
        _buy(minter, 100e18);
        assertEq(token.balanceOf(minter), out, "the Mint contract trades tax-free");
        assertEq(token.balanceOf(sink), 0);
        // The tax splitter's own sale.
        vm.prank(minter);
        token.transfer(sink, 10_000e18);
        vm.prank(sink);
        token.transfer(address(pair), 10_000e18);
        assertEq(token.balanceOf(sink), 0, "nothing charged on the splitter's own tokens");
    }

    // -----------------------------------------------------------------------------------------------------------
    // The price limit
    // -----------------------------------------------------------------------------------------------------------

    function test_limit_pancakeRouterAboveLimitFails_pikaRouterStopsAtIt() public {
        // 2,000 USDT into a pool of 8,000 lifts the price about 56%: refused whole through PancakeSwap's router.
        vm.startPrank(user2);
        IERC20(USDT).approve(address(V2_ROUTER), type(uint256).max);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (USDT, address(token));
        vm.expectRevert();
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(2_000e18, 0, path, user2, block.timestamp);
        vm.stopPrank();

        uint256 room = market.quoteToLimit(address(token));
        emit log_named_decimal_uint("USDT to reach the 15% limit", room, 18);
        assertGt(room, 550e18);
        assertLt(room, 620e18, "about 8,000 x (sqrt(1.15) - 1), a little more for the pair's fee");
        vm.startPrank(user2);
        IERC20(USDT).approve(address(router), type(uint256).max);
        (uint256 spent, uint256 got) = router.buy(address(token), 2_000e18, 1, user2, block.timestamp);
        vm.stopPrank();
        assertEq(spent, room, "charged only what filled");
        assertEq(IERC20(USDT).balanceOf(user2), 100_000e18 - spent);
        assertEq(token.balanceOf(user2), got);
        uint256 spot = market.spotPriceE18(address(token));
        assertLe(spot, 1.15e15);
        assertApproxEqRel(spot, 1.15e15, 1e9, "filled to the limit");
        assertEq(IERC20(USDT).balanceOf(address(router)), 0);
        assertEq(token.balanceOf(address(router)), 0);
        vm.prank(user2);
        vm.expectRevert(PikaMintRouter.PriceAtLimit.selector);
        router.buy(address(token), 10e18, 0, user2, block.timestamp);
        // Selling is never limited.
        _sell(user, 500_000e18);
        assertLt(market.spotPriceE18(address(token)), 1.1e15);
    }

    /// @dev The closed form is exact against the market's own check: the whole room goes through, a hair more
    ///      does not.
    function test_limit_roomIsExact() public {
        uint256 room = market.quoteToLimit(address(token));
        uint256 snap = vm.snapshotState();
        this.buyDirect(user2, room);
        assertEq(market.quoteToLimit(address(token)), 0, "no room left");
        vm.revertToState(snap);
        vm.expectRevert();
        this.buyDirect(user2, room + room / 1e9);
    }

    function test_limit_sellsNeverLimited_noLowerLimit() public {
        _sell(user, 900_000e18);
        assertLt(market.spotPriceE18(address(token)), 0.85e15, "more than 15% down in one sale");
    }

    // -----------------------------------------------------------------------------------------------------------
    // What is not a paid buy
    // -----------------------------------------------------------------------------------------------------------

    function test_unpaid_flashSwapRefused() public {
        CallbackBuyer f = new CallbackBuyer(IERC20(USDT));
        deal(USDT, address(f), 10_000e18);
        uint256 out = PikaMintV2.amountOut(100e18, 8_000e18, 8_000_000e18);
        vm.expectRevert();
        f.buy(pair, tokenIs0, out, 100e18);
        assertEq(token.balanceOf(address(f)), 0);
    }

    /// @dev Part paid first, the rest in the callback: the price the token could check when it leaves would be below
    ///      the price the swap ends at. Here the whole would end 56% up, past the limit, while the part paid first
    ///      looks like a 2.5% move.
    function test_unpaid_partPaidThenCallbackRefused() public {
        CallbackBuyer f = new CallbackBuyer(IERC20(USDT));
        deal(USDT, address(f), 10_000e18);
        vm.prank(user2);
        IERC20(USDT).transfer(address(pair), 100e18);
        uint256 out = PikaMintV2.amountOut(2_000e18, 8_000e18, 8_000_000e18);
        vm.expectRevert();
        f.buy(pair, tokenIs0, out, 1_900e18);
    }

    function test_unpaid_skimRefused() public {
        vm.prank(minter); // tax-free, so the whole amount lands
        vm.expectRevert(); // (the Mint contract holds none; give it some first)
        token.transfer(address(pair), 1e18);
        token.transfer(minter, 10_000e18);
        vm.prank(minter);
        token.transfer(address(pair), 10_000e18);
        vm.expectRevert();
        pair.skim(user2);
        // A sync takes the gift into the pool instead.
        pair.sync();
        assertLt(market.spotPriceE18(address(token)), 1e15);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Liquidity by others
    // -----------------------------------------------------------------------------------------------------------

    function test_liquidity_othersAddAndRemoveTheirOwn() public {
        vm.startPrank(user);
        token.approve(address(V2_ROUTER), type(uint256).max);
        IERC20(USDT).approve(address(V2_ROUTER), type(uint256).max);
        (,, uint256 lp) = V2_ROUTER.addLiquidity(address(token), USDT, 100_000e18, 100e18, 0, 0, user, block.timestamp);
        vm.stopPrank();
        assertGt(lp, 0);
        assertEq(token.balanceOf(sink), 100_000e18 * 230 / 10_000, "an add is charged as a sale on the token side");
        market.sync(address(token));
        uint256 sinkBefore = token.balanceOf(sink);
        uint256 before = token.balanceOf(user);
        vm.startPrank(user);
        IERC20(address(pair)).approve(address(V2_ROUTER), lp);
        V2_ROUTER.removeLiquidity(address(token), USDT, lp, 0, 0, user, block.timestamp);
        vm.stopPrank();
        assertGt(token.balanceOf(user) - before, 95_000e18, "its tokens back");
        assertEq(token.balanceOf(sink), sinkBefore, "a removal pays nothing");
        assertGt(pair.balanceOf(DEAD), 0, "the launch's own liquidity stays in 0xdead");
    }

    /// @dev A removal goes through at the limit too (it moves no price), and right after one's own add only once the
    ///      market has seen the pair again (any trade, or `sync`).
    function test_liquidity_removalAtTheLimit_andStaleView() public {
        vm.startPrank(user);
        token.approve(address(V2_ROUTER), type(uint256).max);
        IERC20(USDT).approve(address(V2_ROUTER), type(uint256).max);
        (,, uint256 lp) = V2_ROUTER.addLiquidity(address(token), USDT, 100_000e18, 100e18, 0, 0, user, block.timestamp);
        IERC20(address(pair)).approve(address(V2_ROUTER), lp);
        vm.expectRevert(); // the market still remembers the LP supply from before the add
        V2_ROUTER.removeLiquidity(address(token), USDT, lp / 2, 0, 0, user, block.timestamp);
        vm.stopPrank();
        // Buy to the limit (a trade brings the market's view up to date).
        vm.startPrank(user2);
        IERC20(USDT).approve(address(router), type(uint256).max);
        router.buy(address(token), 5_000e18, 0, user2, block.timestamp);
        vm.stopPrank();
        assertEq(market.quoteToLimit(address(token)), 0);
        vm.prank(user);
        V2_ROUTER.removeLiquidity(address(token), USDT, lp, 0, 0, user, block.timestamp);
    }

    // -----------------------------------------------------------------------------------------------------------
    // Quote given to the pair
    // -----------------------------------------------------------------------------------------------------------

    /// @dev Quote sent to the pair and synced lifts its price past the limit; nobody can buy there, and the next
    ///      day's base rises by the limit rate at most.
    function test_gift_liftsThePriceButNobodyBuys_andTheBaseIsCapped() public {
        vm.prank(user2);
        IERC20(USDT).transfer(address(pair), 8_000e18);
        pair.sync();
        assertApproxEqRel(market.spotPriceE18(address(token)), 2e15, 1e12, "the price doubled");
        assertEq(market.quoteToLimit(address(token)), 0);
        vm.expectRevert();
        this.buyDirect(user2, 1e18);
        vm.startPrank(user2);
        IERC20(USDT).approve(address(router), type(uint256).max);
        vm.expectRevert(PikaMintRouter.PriceAtLimit.selector);
        router.buy(address(token), 10e18, 0, user2, block.timestamp);
        vm.stopPrank();
        // Held there through the day's last half hour: tomorrow's base is today's limit, not the doubled price.
        vm.warp(market.dayStart(market.today() + 1) + 1);
        assertApproxEqRel(market.basePriceE18(address(token)), 1.15e15, 1e12, "capped at one day's limit rate");
        assertApproxEqRel(market.limitPriceE18(address(token)), 1.15e15 * 115 / 100, 1e12);
        // And after days without a single transfer the cap is still one day's rate: nobody could have bought.
        vm.warp(market.dayStart(market.today() + 4) + 1);
        assertApproxEqRel(market.basePriceE18(address(token)), 1.15e15, 1e12, "not compounded over idle days");
    }

    // -----------------------------------------------------------------------------------------------------------
    // Base price and averages
    // -----------------------------------------------------------------------------------------------------------

    function test_base_previousDayLastHalfHour() public {
        // 10% up early in the day, then quiet: the last half hour averages the lifted price.
        this.buyDirect(user2, 380e18);
        uint256 lifted = market.spotPriceE18(address(token));
        assertGt(lifted, 1.08e15);
        vm.warp(market.dayStart(market.today() + 1) + 10 minutes);
        assertApproxEqRel(market.basePriceE18(address(token)), lifted, 1e12);
        // The day's first transfer stores it.
        _sell(user, 1_000e18);
        assertApproxEqRel(market.basePriceE18(address(token)), lifted, 1e12);
        assertApproxEqRel(market.limitPriceE18(address(token)), lifted * 115 / 100, 1e12);
    }

    function test_twap_tenMinutes() public {
        vm.warp(block.timestamp + 20 minutes);
        market.sync(address(token));
        assertApproxEqRel(market.twapPriceE18(address(token), 10 minutes), 1e15, 1e12);
        this.buyDirect(user2, 380e18);
        uint256 lifted = market.spotPriceE18(address(token));
        assertApproxEqRel(market.twapPriceE18(address(token), 10 minutes), 1e15, 1e12, "a move in this block has no weight");
        vm.warp(block.timestamp + 5 minutes);
        assertApproxEqRel(market.twapPriceE18(address(token), 10 minutes), (1e15 + lifted) / 2, 1e12, "half the window");
        vm.warp(block.timestamp + 10 minutes);
        assertApproxEqRel(market.twapPriceE18(address(token), 10 minutes), lifted, 1e12);
    }

    // -----------------------------------------------------------------------------------------------------------
    // The guard's end, plain Mint, the dividend book
    // -----------------------------------------------------------------------------------------------------------

    function test_guard_endsAfterDay360_taxStays() public {
        vm.warp(guardUntil);
        assertFalse(token.guarded());
        assertEq(market.limitPriceE18(address(token)), 0);
        assertEq(market.quoteToLimit(address(token)), type(uint256).max);
        // No limit any more: a 56% move through PancakeSwap's router goes through, and still pays the tax.
        _buy(user2, 2_000e18);
        assertGt(token.balanceOf(sink), 0);
        assertGt(market.spotPriceE18(address(token)), 1.5e15);
    }

    function test_plainMint_noLimit_taxOnThePair() public {
        PikaMintToken plain = _newToken("Plain", "PLN");
        IV2Pair p = _open(plain, 0, 0, address(0), address(0));
        assertFalse(plain.guarded());
        assertEq(market.limitPriceE18(address(plain)), 0);
        vm.startPrank(user2);
        IERC20(USDT).approve(address(V2_ROUTER), type(uint256).max);
        address[] memory path = new address[](2);
        (path[0], path[1]) = (USDT, address(plain));
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(2_000e18, 0, path, user2, block.timestamp);
        vm.stopPrank();
        assertGt(plain.balanceOf(sink), 0, "the pair still taxes");
        assertGt(market.spotPriceE18(address(plain)), 1.5e15);
        assertGt(p.balanceOf(DEAD), 0);
    }

    function test_holderBook_reportsBalances_ownAccountsZero() public {
        uint256 calls = book.calls();
        vm.prank(user);
        token.transfer(user2, 400e18);
        assertEq(book.calls(), calls + 1);
        assertEq(book.lastFromBalance(), 1_000_000e18 - 400e18);
        assertEq(book.lastToBalance(), 400e18);
        _sell(user, 1_000e18);
        assertEq(book.lastTo(), address(pair));
        assertEq(book.lastToBalance(), 0, "the pair holds no share");
        assertTrue(token.isPlatformAccount(address(pair)));
        assertTrue(token.isPlatformAccount(sink));
    }

    // -----------------------------------------------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------------------------------------------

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

    function _config(uint16 limitUp, uint64 until, address minter_) private view returns (PikaMintMarket.PoolConfig memory) {
        return PikaMintMarket.PoolConfig({
            quote: USDT,
            taxSink: sink,
            opener: address(this),
            minter: minter_,
            buyTaxBps: 100,
            sellTaxBps: 200,
            limitUpBps: limitUp,
            guardUntil: until
        });
    }

    /// @dev What the factory and the seed contract do at the opening, at 0.001 USDT per token with 8,000 USDT.
    function _open(PikaMintToken t, uint16 limitUp, uint64 until, address minter_, address book_) private returns (IV2Pair p) {
        p = IV2Pair(market.registerPool(address(t), _config(limitUp, until, minter_)));
        t.openMarket(address(this), minter_, sink, address(p), until, book_);
        deal(USDT, address(this), 8_000e18);
        t.transfer(address(p), 8_000_000e18);
        IERC20(USDT).transfer(address(p), 8_000e18);
        p.mint(DEAD);
        market.open(address(t));
    }

    function _buy(address who, uint256 usdtIn) private {
        address[] memory path = new address[](2);
        (path[0], path[1]) = (USDT, address(token));
        vm.startPrank(who);
        IERC20(USDT).approve(address(V2_ROUTER), usdtIn);
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(usdtIn, 0, path, who, block.timestamp);
        vm.stopPrank();
    }

    function _sell(address who, uint256 tokensIn) private {
        address[] memory path = new address[](2);
        (path[0], path[1]) = (address(token), USDT);
        vm.startPrank(who);
        token.approve(address(V2_ROUTER), tokensIn);
        V2_ROUTER.swapExactTokensForTokensSupportingFeeOnTransferTokens(tokensIn, 0, path, who, block.timestamp);
        vm.stopPrank();
    }

    /// @dev Pays the pair and swaps on it directly, as a router does.
    function buyDirect(address who, uint256 usdtIn) external {
        vm.prank(who);
        IERC20(USDT).transfer(address(pair), usdtIn);
        (uint256 t, uint256 q) = PikaMintV2.reserves(pair, tokenIs0);
        uint256 out = PikaMintV2.amountOut(IERC20(USDT).balanceOf(address(pair)) - q, q, t);
        pair.swap(tokenIs0 ? out : 0, tokenIs0 ? 0 : out, who, "");
    }
}
