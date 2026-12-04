// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

interface IProbePair {
    function token0() external view returns (address);
    function getReserves() external view returns (uint112, uint112, uint32);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function price0CumulativeLast() external view returns (uint256);
    function price1CumulativeLast() external view returns (uint256);
    function mint(address to) external returns (uint256);
    function burn(address to) external returns (uint256, uint256);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function skim(address to) external;
    function sync() external;
    function transfer(address to, uint256 value) external returns (bool);
}

interface IProbeFactory {
    function createPair(address a, address b) external returns (address);
    function feeTo() external view returns (address);
}

/// @dev A token that records what its pair looked like at each transfer out of the pair: the LP supply, the pair's
///      quote balance against its reserve, and whether the constant-product check already holds with what was paid.
contract ProbeToken is ERC20 {
    address public pair;
    address public quote;
    uint256 public lpSupplySeen;

    struct Out {
        uint256 lpSupply;
        uint256 lpSupplyBefore;
        uint256 quoteBalance;
        uint256 quoteReserve;
        uint256 tokenBalance;
        uint256 tokenReserve;
        uint256 amount;
    }

    Out[] public outs;

    constructor() ERC20("Probe", "PRB") {
        _mint(msg.sender, 1_000_000_000e18);
    }

    function setPair(address pair_, address quote_) external {
        pair = pair_;
        quote = quote_;
    }

    function outsLength() external view returns (uint256) {
        return outs.length;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (pair != address(0) && (from == pair || to == pair)) {
            IProbePair p = IProbePair(pair);
            uint256 supply = p.totalSupply();
            if (from == pair) {
                (uint112 r0, uint112 r1,) = p.getReserves();
                bool tokenIs0 = p.token0() == address(this);
                outs.push(
                    Out({
                        lpSupply: supply,
                        lpSupplyBefore: lpSupplySeen,
                        quoteBalance: IERC20(quote).balanceOf(pair),
                        quoteReserve: tokenIs0 ? r1 : r0,
                        tokenBalance: balanceOf(pair),
                        tokenReserve: tokenIs0 ? r0 : r1,
                        amount: value
                    })
                );
            }
            lpSupplySeen = supply;
        }
        super._update(from, to, value);
    }
}

contract FlashBuyer {
    IERC20 quote;

    constructor(IERC20 quote_) {
        quote = quote_;
    }

    function flash(IProbePair pair, uint256 out0, uint256 out1, uint256 repay) external {
        pair.swap(out0, out1, address(this), abi.encode(repay));
    }

    function pancakeCall(address, uint256, uint256, bytes calldata data) external {
        quote.transfer(msg.sender, abi.decode(data, (uint256)));
    }
}

/// @notice What a token can tell, at a transfer out of its PancakeSwap V2 pair, about what the pair is doing — the
///         facts the V2 version of the Mint market relies on (docs/PIKA_MINT_DESIGN.md, V2). BNB Chain mainnet fork.
contract V2MechanicsForkTest is Test {
    /// @dev BNB Chain mainnet's PancakeSwap V2 factory and USDT; PROBE_V2_FACTORY / PROBE_QUOTE (with RPC_URL on
    ///      another chain) run the same probes there.
    IProbeFactory FACTORY = IProbeFactory(vm.envOr("PROBE_V2_FACTORY", 0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73));
    address USDT = vm.envOr("PROBE_QUOTE", 0x55d398326f99059fF775485246999027B3197955);
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;

    ProbeToken token;
    IProbePair pair;
    bool tokenIs0;

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        vm.createSelectFork(rpc);
        token = new ProbeToken();
        pair = IProbePair(FACTORY.createPair(address(token), USDT));
        token.setPair(address(pair), USDT);
        tokenIs0 = pair.token0() == address(token);
        deal(USDT, address(this), 1_000_000e18);
        token.transfer(address(pair), 8_000_000e18);
        IERC20(USDT).transfer(address(pair), 8_000e18);
        pair.mint(DEAD);
        token.transfer(address(pair), 0); // brings the token's view of the LP supply up to date
    }

    function _last() private view returns (ProbeToken.Out memory o) {
        (o.lpSupply, o.lpSupplyBefore, o.quoteBalance, o.quoteReserve, o.tokenBalance, o.tokenReserve, o.amount) =
            token.outs(token.outsLength() - 1);
    }

    function _out(uint256 quoteIn) private view returns (uint256) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (uint256 rt, uint256 ru) = tokenIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        return quoteIn * 9975 * rt / (ru * 10_000 + quoteIn * 9975);
    }

    function _swapOut(uint256 tokensOut, address to) private {
        pair.swap(tokenIs0 ? tokensOut : 0, tokenIs0 ? 0 : tokensOut, to, "");
    }

    /// @dev A paid buy: the quote is in the pair before the token leaves, the LP supply is unchanged, and the pair's
    ///      own constant-product check (0.25% fee) already holds on the balances the token sees.
    function test_probe_paidBuy() public {
        IERC20(USDT).transfer(address(pair), 100e18);
        uint256 out = _out(100e18);
        _swapOut(out, address(this));
        ProbeToken.Out memory o = _last();
        assertEq(o.lpSupply, o.lpSupplyBefore, "no LP change");
        assertEq(o.quoteBalance - o.quoteReserve, 100e18, "the payment is in");
        assertEq(o.tokenBalance, o.tokenReserve);
        uint256 paid = o.quoteBalance - o.quoteReserve;
        assertGe(
            (o.quoteBalance * 10_000 - paid * 25) * ((o.tokenBalance - o.amount) * 10_000),
            o.quoteReserve * o.tokenReserve * 1e8,
            "K holds at the transfer"
        );
        // One wei more out and the pair refuses: the formula is exact.
        IERC20(USDT).transfer(address(pair), 100e18);
        uint256 out2 = _out(100e18);
        vm.expectRevert(bytes("Pancake: K"));
        this.swapOutExternal(out2 + 1e9);
    }

    function swapOutExternal(uint256 tokensOut) external {
        _swapOut(tokensOut, address(this));
    }

    /// @dev A liquidity removal: the LP supply the token sees is already lower than at its last transfer, whichever
    ///      side of the pair it is on; nothing was paid in.
    function test_probe_liquidityRemoval() public {
        token.transfer(address(pair), 1_000_000e18);
        IERC20(USDT).transfer(address(pair), 1_000e18);
        uint256 lp = pair.mint(address(this));
        // A trade in between brings the token's view of the LP supply up to date.
        IERC20(USDT).transfer(address(pair), 1e18);
        _swapOut(_out(1e18), address(this));
        pair.transfer(address(pair), lp / 2);
        pair.burn(address(this));
        ProbeToken.Out memory o = _last();
        assertLt(o.lpSupply, o.lpSupplyBefore, "LP supply fell before the token moved");
        assertLe(o.quoteBalance, o.quoteReserve, "nothing was paid in");
        emit log_named_string("token side of the pair", tokenIs0 ? "token0 (leaves first)" : "token1 (leaves second)");
    }

    /// @dev Straight after a third party's own mint, with no transfer of the token in between, the token's view is
    ///      stale: a smaller burn does not look like a removal (the supply is still above what the token last saw).
    function test_probe_removalRightAfterOwnMint_looksLikeNoRemoval() public {
        token.transfer(address(pair), 1_000_000e18);
        IERC20(USDT).transfer(address(pair), 1_000e18);
        uint256 lp = pair.mint(address(this));
        pair.transfer(address(pair), lp / 2);
        pair.burn(address(this));
        ProbeToken.Out memory o = _last();
        assertGt(o.lpSupply, o.lpSupplyBefore, "stale: looks like growth");
    }

    /// @dev A flash swap (pay in the callback): at the transfer nothing is paid and the LP supply is unchanged.
    function test_probe_flashSwap_unpaidAtTheTransfer() public {
        FlashBuyer f = new FlashBuyer(IERC20(USDT));
        IERC20(USDT).transfer(address(f), 1_000e18);
        uint256 out = _out(100e18);
        f.flash(pair, tokenIs0 ? out : 0, tokenIs0 ? 0 : out, 100e18);
        ProbeToken.Out memory o = _last();
        assertEq(o.lpSupply, o.lpSupplyBefore);
        assertEq(o.quoteBalance, o.quoteReserve, "unpaid when the token leaves");
    }

    /// @dev Paying part before and the rest in the callback: the constant-product check does not hold at the
    ///      transfer, which is how a token tells it from a paid buy.
    function test_probe_partPaidThenCallback_KDoesNotHoldAtTheTransfer() public {
        FlashBuyer f = new FlashBuyer(IERC20(USDT));
        IERC20(USDT).transfer(address(f), 1_000e18);
        IERC20(USDT).transfer(address(pair), 10e18);
        uint256 out = _out(100e18);
        f.flash(pair, tokenIs0 ? out : 0, tokenIs0 ? 0 : out, 90e18);
        ProbeToken.Out memory o = _last();
        uint256 paid = o.quoteBalance - o.quoteReserve;
        assertEq(paid, 10e18);
        assertLt(
            (o.quoteBalance * 10_000 - paid * 25) * ((o.tokenBalance - o.amount) * 10_000),
            o.quoteReserve * o.tokenReserve * 1e8,
            "K does not hold yet"
        );
    }

    /// @dev The pair's cumulative price moves with time at the reserves' price, and a donation with sync changes the
    ///      reserves (the spot price) without any transfer of the token.
    function test_probe_cumulativePrice_andDonation() public {
        uint256 c0 = tokenIs0 ? pair.price0CumulativeLast() : pair.price1CumulativeLast();
        vm.warp(block.timestamp + 600);
        pair.sync();
        uint256 c1 = tokenIs0 ? pair.price0CumulativeLast() : pair.price1CumulativeLast();
        // 0.001 USDT per token for 600 seconds, as a UQ112x112.
        assertApproxEqRel((c1 - c0) / 600, uint256(1e15) * 2 ** 112 / 1e18, 1e12);
        uint256 outsBefore = token.outsLength();
        IERC20(USDT).transfer(address(pair), 8_000e18);
        pair.sync();
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (uint256 rt, uint256 ru) = tokenIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        assertApproxEqRel(ru * 1e18 / rt, 2e15, 1e12, "the spot price doubled");
        assertEq(token.outsLength(), outsBefore, "and the token saw nothing");
    }
}
