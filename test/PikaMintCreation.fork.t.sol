// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { console2 } from "forge-std/console2.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { MintCreate } from "./helpers/MintCreate.sol";
import { PikaMintMarket } from "../src/PikaMintMarket.sol";
import { PikaMintToken } from "../src/PikaMintToken.sol";
import { PikaMintConfig } from "../src/PikaMintConfig.sol";
import { PikaMintFactory } from "../src/PikaMintFactory.sol";
import { PikaMintReclaim } from "../src/PikaMintReclaim.sol";
import { PikaMintSeed } from "../src/PikaMintSeed.sol";
import { PikaStairMint } from "../src/PikaStairMint.sol";
import { PikaMintTaxSplitter } from "../src/PikaMintTaxSplitter.sol";
import { IMintV2Pair, IMintV2Factory } from "../src/libraries/PikaMintV2.sol";
import { LaunchParams, TaxSplit } from "../src/interfaces/IPikaMintLaunch.sol";

/// @notice Creating a launch without OpenFour (2026-12-12): the factory's own CREATE2 token at a salt searched in
///         advance, the platform's signature, and what the creator and everyone else can and cannot do with it. The
///         real PancakeSwap V2 on a BNB Chain mainnet fork (skipped without RPC_URL; PIKA_FORK_BLOCK pins a block).
contract PikaMintCreationForkTest is MintCreate {
    IMintV2Factory constant V2_FACTORY = IMintV2Factory(0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73);
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    uint256 constant SUPPLY = 1_000_000_000e18;
    uint256 constant KEY = 0xA11CE;

    PikaMintConfig config;
    PikaMintMarket market;
    PikaMintFactory factory;
    address creator = makeAddr("creator");

    function setUp() public {
        string memory rpc = vm.envOr("RPC_URL", string(""));
        vm.skip(bytes(rpc).length == 0);
        uint256 forkBlock = vm.envOr("PIKA_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        config = new PikaMintConfig(address(this), vm.addr(KEY), makeAddr("platform"));
        market = new PikaMintMarket(V2_FACTORY);
        factory = new PikaMintFactory(
            market,
            config,
            USDT,
            address(new PikaMintSeed()),
            address(new PikaStairMint(market)),
            address(new PikaMintTaxSplitter(market)), address(new PikaMintReclaim(address(1))));
        market.bindFactory(address(factory));
    }

    /// @dev The salt is found from the factory and its token implementation alone (as the server does, long before
    ///      anyone creates), and gives whoever uses it exactly the 6666 address.
    function test_saltSearchedInAdvance_givesA6666Address() public {
        bytes32 salt = _mine6666();
        address predicted = factory.predictToken(salt);
        assertEq(uint160(predicted) & 0xffff, 0x6666);
        assertEq(predicted.code.length, 0);

        LaunchParams memory p = _params();
        bytes memory sig = _signCreate(factory, KEY, creator, salt, unicode"皮卡 Pika", "PK", p, block.timestamp);
        vm.expectEmit(address(factory));
        emit PikaMintFactory.LaunchCreated(
            predicted,
            vm.computeCreateAddress(address(factory), vm.getNonce(address(factory)) + 1),
            creator,
            unicode"皮卡 Pika",
            "PK",
            p,
            uint64(block.timestamp),
            uint64(block.timestamp + 7 days)
        );
        vm.prank(creator);
        uint256 gas = gasleft();
        (address t, address s) = factory.createLaunch(unicode"皮卡 Pika", "PK", p, salt, block.timestamp, sig);
        console2.log("creation gas (call only)", gas - gasleft());

        assertEq(t, predicted);
        PikaMintToken token = PikaMintToken(t);
        assertEq(token.name(), unicode"皮卡 Pika");
        assertEq(token.symbol(), "PK");
        assertEq(token.decimals(), 18);
        assertEq(token.totalSupply(), SUPPLY);
        assertEq(token.balanceOf(s), SUPPLY, "the seed contract holds every token");
        assertEq(token.balanceOf(creator), 0);
        assertEq(factory.seedOf(t), s);
        assertEq(PikaMintSeed(s).creator(), creator);
        assertEq(abi.encode(PikaMintSeed(s).launchParams()), abi.encode(p));
        address pair = V2_FACTORY.getPair(t, USDT);
        assertGt(pair.code.length, 0);
        assertEq(IMintV2Pair(pair).totalSupply(), 0);
    }

    /// @dev The signature covers the creator, the salt, the name, the symbol, the parameters and the deadline.
    function test_signatureBindsEverything() public {
        LaunchParams memory p = _params();
        bytes32 salt = _nextSalt();
        uint256 until = block.timestamp + 15 minutes;
        bytes memory sig = _signCreate(factory, KEY, creator, salt, "Name", "SYM", p, until);
        bytes4 bad = PikaMintFactory.InvalidSignature.selector;

        // Somebody who sees the pending creation cannot take its address (or its name) for itself.
        vm.prank(makeAddr("front-runner"));
        vm.expectRevert(bad);
        factory.createLaunch("Name", "SYM", p, salt, until, sig);

        vm.startPrank(creator);
        vm.expectRevert(bad);
        factory.createLaunch("Other", "SYM", p, salt, until, sig);
        vm.expectRevert(bad);
        factory.createLaunch("Name", "OTH", p, salt, until, sig);
        vm.expectRevert(bad);
        factory.createLaunch("Name", "SYM", p, keccak256("another salt"), until, sig);
        vm.expectRevert(bad);
        factory.createLaunch("Name", "SYM", p, salt, until + 1, sig);
        LaunchParams memory q = _params();
        q.treasuryWallet = makeAddr("another wallet");
        vm.expectRevert(bad);
        factory.createLaunch("Name", "SYM", q, salt, until, sig);
        vm.expectRevert(bad);
        factory.createLaunch("Name", "SYM", p, salt, until, "");
        bytes memory forged = _signCreate(factory, 0xB0B, creator, salt, "Name", "SYM", p, until);
        vm.expectRevert(bad);
        factory.createLaunch("Name", "SYM", p, salt, until, forged);

        uint256 snap = vm.snapshotState();
        vm.warp(until + 1);
        vm.expectRevert(PikaMintFactory.Expired.selector);
        factory.createLaunch("Name", "SYM", p, salt, until, sig);
        vm.revertToState(snap);
        factory.createLaunch("Name", "SYM", p, salt, until, sig);
        // Once only: neither the same signature nor a new one for the same salt creates a second launch.
        vm.expectRevert();
        factory.createLaunch("Name", "SYM", p, salt, until, sig);
        vm.stopPrank();
        sig = _signCreate(factory, KEY, makeAddr("next"), salt, "Name", "SYM", p, until);
        vm.prank(makeAddr("next"));
        vm.expectRevert();
        factory.createLaunch("Name", "SYM", p, salt, until, sig);
    }

    /// @dev Another factory's signature is of no use here (the EIP-712 domain names the factory).
    function test_signatureIsForThisFactory() public {
        PikaMintFactory other = new PikaMintFactory(
            market,
            config,
            USDT,
            factory.seedImplementation(),
            factory.stairImplementation(),
            factory.splitterImplementation(), address(new PikaMintReclaim(address(1))));
        LaunchParams memory p = _params();
        bytes32 salt = _nextSalt();
        bytes memory sig = _signCreate(other, KEY, creator, salt, "Name", "SYM", p, block.timestamp);
        vm.prank(creator);
        vm.expectRevert(PikaMintFactory.InvalidSignature.selector);
        factory.createLaunch("Name", "SYM", p, salt, block.timestamp, sig);
    }

    /// @dev Pausing stops creations whatever was signed; a signed creation still obeys the parameters' ranges, and a
    ///      failed one leaves nothing behind (the salt can be used again).
    function test_pausedOrInvalid_createsNothing() public {
        LaunchParams memory p = _params();
        config.setCreationPaused(true);
        _expectCreateReverts(factory, KEY, creator, p, abi.encodeWithSelector(PikaMintFactory.CreationPaused.selector));
        config.setCreationPaused(false);
        p.thresholdBps = 2500;
        _expectCreateReverts(
            factory, KEY, creator, p, abi.encodeWithSelector(PikaMintFactory.InvalidLaunch.selector, "threshold")
        );
        p = _params();
        bytes32 salt = _nextSalt();
        bytes memory sig = _signCreate(factory, KEY, creator, salt, "", "SYM", p, block.timestamp);
        vm.prank(creator);
        vm.expectRevert(PikaMintToken.InvalidConfiguration.selector);
        factory.createLaunch("", "SYM", p, salt, block.timestamp, sig);
        assertEq(factory.predictToken(salt).code.length, 0);
        sig = _signCreate(factory, KEY, creator, salt, "Name", "SYM", p, block.timestamp);
        vm.prank(creator);
        factory.createLaunch("Name", "SYM", p, salt, block.timestamp, sig);
    }

    /// @dev Somebody who knows the address in advance can create the pair and send it USDT, but no LP token exists
    ///      without tokens: the creation goes through, the launch opens at its price, and the gift is the pool's.
    function test_pairCreatedAheadOfTheLaunch_changesNothing() public {
        bytes32 salt = _nextSalt();
        address predicted = factory.predictToken(salt);
        address attacker = makeAddr("attacker");
        deal(USDT, attacker, 50e18);
        vm.startPrank(attacker);
        address pair = V2_FACTORY.createPair(predicted, USDT);
        IERC20(USDT).transfer(pair, 50e18);
        vm.expectRevert();
        IMintV2Pair(pair).mint(attacker);
        vm.stopPrank();

        LaunchParams memory p = _params();
        bytes memory sig = _signCreate(factory, KEY, creator, salt, "Name", "SYM", p, block.timestamp);
        vm.prank(creator);
        (address t, address s) = factory.createLaunch("Name", "SYM", p, salt, block.timestamp, sig);
        assertEq(t, predicted);
        vm.startPrank(attacker);
        vm.expectRevert();
        IMintV2Pair(pair).mint(attacker);
        vm.stopPrank();

        PikaMintSeed seed = PikaMintSeed(s);
        _fill(seed);
        seed.open();
        assertEq(seed.pair(), pair);
        assertEq(IERC20(pair).balanceOf(attacker), 0, "no share for the attacker");
        assertGe(market.spotPriceE18(t), p.openPriceE18);
        seed.distribute(100);
        assertEq(PikaMintToken(t).balanceOf(vm.addr(1)), seed.tokensFor(vm.addr(1)));
    }

    /// @dev Only the factory names and mints a token, once; a clone of the implementation made by anyone else is dead.
    function test_tokenOnlyTheFactoryInitializes() public {
        PikaMintToken impl = PikaMintToken(factory.tokenImplementation());
        PikaMintToken loose = PikaMintToken(Clones.clone(address(impl)));
        vm.expectRevert(PikaMintToken.Unauthorized.selector);
        loose.initialize("Name", "SYM", address(this));
        assertEq(loose.totalSupply(), 0);
        PikaMintSeed seedImpl = PikaMintSeed(factory.seedImplementation());
        vm.expectRevert(PikaMintSeed.InvalidState.selector);
        seedImpl.initialize();
    }

    function testFuzz_predictTokenIsTheCreate2Address(bytes32 salt) public view {
        bytes32 codeHash = keccak256(
            abi.encodePacked(
                hex"3d602d80600a3d3981f3363d3d373d3d3d363d73",
                factory.tokenImplementation(),
                hex"5af43d82803e903d91602b57fd5bf3"
            )
        );
        assertEq(factory.predictToken(salt), vm.computeCreate2Address(salt, codeHash, address(factory)));
    }

    function _params() private returns (LaunchParams memory p) {
        p.treasuryWallet = makeAddr("treasuryWallet");
        p.seedTarget = 10_000e18;
        p.capPerAddress = 100e18;
        p.treasuryBps = 2000;
        p.openPriceE18 = factory.plainPriceE18(10_000e18, 2000);
        p.durationDays = 7;
        p.thresholdBps = 3000;
        p.buyTaxBps = 100;
        p.sellTaxBps = 100;
        p.taxSplit = TaxSplit(10_000, 0, 0, 0, 0, false);
    }

    /// @dev 100 contributors of 100 USDT.
    function _fill(PikaMintSeed seed) private {
        uint256 until = block.timestamp + 1 hours;
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("PikaMintSeed"),
                keccak256("1"),
                block.chainid,
                address(seed)
            )
        );
        for (uint256 i = 1; i <= 100; ++i) {
            address a = vm.addr(i);
            bytes32 h = keccak256(abi.encode(seed.CONTRIBUTE_TYPEHASH(), a, uint256(0), uint256(10_000), until));
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, keccak256(abi.encodePacked("\x19\x01", domain, h)));
            deal(USDT, a, 100e18);
            vm.startPrank(a);
            IERC20(USDT).approve(address(seed), 100e18);
            seed.contribute(100e18, 0, 10_000, until, abi.encodePacked(r, s, v));
            vm.stopPrank();
        }
    }

    function _mine6666() private view returns (bytes32 salt) {
        bytes32 codeHash = keccak256(
            abi.encodePacked(
                hex"3d602d80600a3d3981f3363d3d373d3d3d363d73",
                factory.tokenImplementation(),
                hex"5af43d82803e903d91602b57fd5bf3"
            )
        );
        bytes memory preimage = abi.encodePacked(bytes1(0xff), address(factory), bytes32(0), codeHash);
        for (uint256 i = 1; i < 2_000_000; ++i) {
            bytes32 h;
            assembly ("memory-safe") {
                mstore(add(preimage, 53), i) // the salt: after 0xff and the factory
                h := keccak256(add(preimage, 32), 85)
            }
            if (uint256(h) & 0xffff == 0x6666) return bytes32(i);
        }
        revert("no 6666 salt found");
    }
}
