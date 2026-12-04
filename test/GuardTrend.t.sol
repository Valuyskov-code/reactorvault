// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {RulesEngine} from "../src/RulesEngine.sol";
import {GuardItem, IGuardVault} from "../src/IGuardVault.sol";
import {GuardVault} from "../src/GuardVault.sol";
import {Executor, IExecutorVault} from "../src/Executor.sol";
import {AssetVault} from "../src/AssetVault.sol";
import {GasVault} from "../src/GasVault.sol";
import {OmniMockSystem} from "./mocks/OmniMockSystem.sol";
import {MockGuardVault} from "./mocks/MockGuardVault.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";
import {IReactive} from "reactive-lib-omni/interfaces/IReactive.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";

/// @dev The Turtle/Donchian trend core (ADR-TREND-CORE, red-first).
///      The brain builds the daily tape from feed events, keeps strict
///      rolling windows (10/15/20/30/40/55/60/110 days: max and min),
///      enters on the N-day high breakout (2N after a profitable round
///      on level 1), pyramids the share ladder floor→target→ceiling on
///      new fast-window highs, exits in channel steps (fast min → trim,
///      N min → 50%, 2N min → 100%), and rotates waiting capital to the
///      first breakout among the client's admitted safes. The
///      percentage ladder stays as the floor net (bootstrap + crash
///      protection); recovery alone no longer rebuys — only breakouts
///      re-enter (the 01.12 registry decision).
///
///      Numbers (level 1 fixtures): entry ref 100e8, ladder 5/10/20%,
///      target 50% ± 10% → floor 40%, ceiling 60%; windows N=20,
///      fast=10, full=40. Level 2: N=30, fast=15, full=60.
contract GuardTrendBrainTest is Test {
    address internal constant OMNI_SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 internal constant REACTIVE_IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    uint256 constant SOURCE_CHAIN = 11155111;
    uint256 constant GUARD_CHAIN = 4663;
    uint256 constant DEST_CHAIN = 11155111;

    uint256 constant RATE_CHANGE_TOPIC = uint256(
        keccak256(
            "ReserveDataUpdated(uint256 indexed reserve,uint256 liquidityRate,uint256 stableBorrowRate,uint256 variableBorrowRate,uint256 liquidityIndex,uint256 variableBorrowIndex)"
        )
    );
    uint256 constant ANSWER_UPDATED = 0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f;
    uint64 constant COOLDOWN = 6 hours;

    uint256 constant ENTRY = 100e8;
    uint64 constant WARN = 500;
    uint64 constant MID = 1000;
    uint64 constant HARD = 2000;
    uint64 constant TARGET = 5000;
    uint64 constant BAND = 1000;
    uint64 constant FLOOR = TARGET - BAND; // entry share step
    uint64 constant CEILING = TARGET + BAND; // pyramid cap
    uint64 constant MAX_STALE = 900;
    uint64 constant GUARD_COOLDOWN = 1 hours;

    uint8 constant TRIM = 1;
    uint8 constant EXIT = 2;
    uint8 constant REBUY = 3;
    uint8 constant ROTATE = 6;

    OmniMockSystem sys;
    RulesEngine engine;
    address origin = makeAddr("origin");
    address executor = makeAddr("executor");
    address feed = makeAddr("tslaFeed");
    address asset = makeAddr("tsla");
    address vault = makeAddr("guardVault");
    address client = makeAddr("client");
    uint256 blockN = 1000;

    // brain events (mirror)
    event GuardFired(uint8 kind, address indexed feed, uint256 chainId, uint256 price, uint256 anchor, uint8 rung);
    event TrendFired(
        uint8 indexed kind, address indexed feed, uint256 chainId, uint256 price, uint256 bound, uint8 step, uint8 depth
    );

    function setUp() public {
        OmniMockSystem impl = new OmniMockSystem();
        vm.etch(OMNI_SYSTEM, address(impl).code);
        sys = OmniMockSystem(payable(OMNI_SYSTEM));

        engine = new RulesEngine();
        engine.initialize(origin, SOURCE_CHAIN, RATE_CHANGE_TOPIC, executor, DEST_CHAIN, COOLDOWN);
        engine.setExecutor(GUARD_CHAIN, executor);
        vm.warp(COOLDOWN);
    }

    // -------------------------------------------------------------
    // fixtures
    // -------------------------------------------------------------

    function _policy(address feed_, address asset_, address vault_, address client_, uint8 level_)
        internal
        view
        returns (RulesEngine.GuardPolicy memory)
    {
        RulesEngine.GuardPolicy memory p;
        p.chainId = GUARD_CHAIN;
        p.feed = feed_;
        p.asset = asset_;
        p.vault = vault_;
        p.client = client_;
        p.level = level_;
        p.destChainId = GUARD_CHAIN;
        p.entryRef = ENTRY;
        p.warnBps = WARN;
        p.midBps = MID;
        p.hardBps = HARD;
        p.targetBps = TARGET;
        p.bandBps = BAND;
        p.maxStaleSec = MAX_STALE;
        p.cooldown = GUARD_COOLDOWN;
        return p;
    }

    function _armDefault() internal {
        engine.setGuardRule(_policy(feed, asset, vault, client, 1));
    }

    /// @dev One feed event on the given day at the given price: the
    ///      day bucket comes from updatedAt (tape semantics), the
    ///      block advances for the idempotency key.
    function _day(address feed_, uint256 day, uint256 price) internal returns (uint256 blk) {
        vm.warp(day * 86400 + 43200);
        blk = ++blockN;
        vm.prank(OMNI_SYSTEM);
        engine.react(
            IReactive.LogRecord({
                chainId: GUARD_CHAIN,
                contractAddress: feed_,
                topic0: ANSWER_UPDATED,
                topic1: 0,
                topic2: 0,
                topic3: 0,
                data: abi.encode(int256(price), uint256(1), uint256(day * 86400 + 43200)),
                blockNumber: blk,
                opCode: 0,
                blockHash: 0,
                txHash: 0,
                logIndex: 0
            })
        );
    }

    /// @dev One feed event at an arbitrary timestamp (same-day
    ///      follow-ups, cooldown spacing).
    function _dayAt(address feed_, uint256 ts, uint256 price) internal returns (uint256 blk) {
        vm.warp(ts);
        blk = ++blockN;
        vm.prank(OMNI_SYSTEM);
        engine.react(
            IReactive.LogRecord({
                chainId: GUARD_CHAIN,
                contractAddress: feed_,
                topic0: ANSWER_UPDATED,
                topic1: 0,
                topic2: 0,
                topic3: 0,
                data: abi.encode(int256(price), uint256(1), uint256(ts)),
                blockNumber: blk,
                opCode: 0,
                blockHash: 0,
                txHash: 0,
                logIndex: 0
            })
        );
    }

    function _days(address feed_, uint256 from, uint256 to, uint256 price) internal {
        for (uint256 d = from; d <= to; d++) {
            _day(feed_, d, price);
        }
    }

    function _item(address vault_, uint8 kind, uint256 param, uint256 param2, uint256 bound)
        internal
        pure
        returns (GuardItem memory)
    {
        return GuardItem({vault: vault_, kind: kind, param: param, param2: param2, bound: bound});
    }

    function _batch(address feed_, address asset_, uint256 originBlock, GuardItem[] memory items)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSignature(
            "guardAction(address,address,address,uint256,(address,uint8,uint256,uint256,uint256)[])",
            address(0), // the sender placeholder, substituted at delivery
            feed_,
            asset_,
            originBlock,
            items
        );
    }

    function _hasRequest(bytes memory payload) internal view returns (bool) {
        uint256 n = sys.callbackCount();
        for (uint256 i = 0; i < n; i++) {
            (,, uint64 gasLimit, bytes memory p, address requester) = sys.callbackRequests(i);
            if (
                keccak256(p) == keccak256(payload) && gasLimit == engine.CALLBACK_GAS_LIMIT()
                    && requester == address(engine)
            ) {
                return true;
            }
        }
        return false;
    }

    function _items1(GuardItem memory a) internal pure returns (GuardItem[] memory r) {
        r = new GuardItem[](1);
        r[0] = a;
    }

    function _items2(GuardItem memory a, GuardItem memory b) internal pure returns (GuardItem[] memory r) {
        r = new GuardItem[](2);
        r[0] = a;
        r[1] = b;
    }

    function _items3(GuardItem memory a, GuardItem memory b, GuardItem memory c)
        internal
        pure
        returns (GuardItem[] memory r)
    {
        r = new GuardItem[](3);
        r[0] = a;
        r[1] = b;
        r[2] = c;
    }

    // -------------------------------------------------------------
    // the daily tape and the strict windows
    // -------------------------------------------------------------

    function testTape_BuildsDailyBars() public {
        _armDefault();
        _day(feed, 0, 100e8); // bar 0 opens
        _day(feed, 1, 110e8); // bar 0 closes, bar 1 opens
        _day(feed, 1, 120e8); // intraday high of bar 1
        _day(feed, 1, 105e8); // intraday low of bar 1
        _day(feed, 2, 100e8); // bar 1 closes, bar 2 opens

        assertEq(engine.tapeBarsOf(GUARD_CHAIN, feed), 2, "two closed bars");
        assertEq(engine.windowMaxOf(GUARD_CHAIN, feed, 1), 120e8, "last closed bar high");
        assertEq(engine.windowMinOf(GUARD_CHAIN, feed, 1), 105e8, "last closed bar low");
        assertEq(engine.windowMaxOf(GUARD_CHAIN, feed, 10), 0, "strict windows: not enough bars yet");
    }

    function testSetBandFeeds_BuildsTapeWithoutClients() public {
        address[] memory feeds = new address[](1);
        feeds[0] = feed;
        address[] memory assets = new address[](1);
        assets[0] = asset;
        engine.setBandFeeds(GUARD_CHAIN, feeds, assets);

        assertEq(sys.subscriptionCount(), 2, "init rule + the band feed subscription");
        assertTrue(engine.guardActiveOf(GUARD_CHAIN, feed));
        assertEq(engine.guardClientCountOf(GUARD_CHAIN, feed), 0, "no clients, no fires");

        _days(feed, 0, 2, 100e8);
        assertEq(engine.tapeBarsOf(GUARD_CHAIN, feed), 2, "tape builds without clients");
        assertEq(sys.callbackCount(), 0, "band feed alone never fires");
    }

    // -------------------------------------------------------------
    // the tape seeding (ADR-ENTRY §2): history on demand
    // -------------------------------------------------------------

    function _bar(uint256 day1_, uint256 high_, uint256 low_) internal pure returns (uint256) {
        return (day1_ << 192) | (high_ << 96) | low_;
    }

    function _seedBars(uint256 closed_, uint256 price_) internal pure returns (uint256[] memory out) {
        out = new uint256[](closed_ + 1);
        for (uint256 i = 1; i <= closed_; i++) {
            out[i - 1] = _bar(i, price_, price_);
        }
        out[closed_] = _bar(closed_ + 1, price_, price_); // the OPEN bar (today)
    }

    function testSeedTape_PlantsHistory_StrictWindowsLive() public {
        _armDefault();
        vm.warp(20 * 86400 + 43200); // today1 = 21: the open bar is TODAY
        engine.seedTape(GUARD_CHAIN, feed, _seedBars(20, 100e8));

        assertEq(engine.tapeBarsOf(GUARD_CHAIN, feed), 20, "20 closed bars planted");
        assertEq(engine.windowMaxOf(GUARD_CHAIN, feed, 20), 100e8, "the 20-day window is live from the seed");
        assertEq(engine.windowMaxOf(GUARD_CHAIN, feed, 30), 0, "strict N: the 30-day window still gated");

        // the live event folds into the OPEN bar and the entry fires on seeded history
        uint256 blk = _day(feed, 20, 121e8); // day1 = 21 == the open bar's day
        assertTrue(
            _hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, FLOOR, BAND, 100e8)))),
            "entry fires on the seeded tape without 20 live days"
        );
        assertEq(engine.tapeBarsOf(GUARD_CHAIN, feed), 20, "the fold does not close the bar");
    }

    function testSeedTape_LiveContinuation() public {
        _armDefault();
        vm.warp(20 * 86400 + 43200);
        engine.seedTape(GUARD_CHAIN, feed, _seedBars(20, 100e8));

        _day(feed, 21, 110e8); // day1 = 22: closes the open bar, opens bar 22
        assertEq(engine.tapeBarsOf(GUARD_CHAIN, feed), 21, "the live flow continues the seeded tape");
        assertEq(engine.windowMaxOf(GUARD_CHAIN, feed, 21), 100e8, "windows advance over the seed boundary");
    }

    function testSeedTape_RefusesReSeed() public {
        vm.warp(20 * 86400 + 43200);
        engine.seedTape(GUARD_CHAIN, feed, _seedBars(5, 100e8));
        vm.expectRevert(RulesEngine.BadGuardParams.selector);
        engine.seedTape(GUARD_CHAIN, feed, _seedBars(5, 100e8));
    }

    function testSeedTape_RefusesLiveTape() public {
        _day(feed, 0, 100e8); // a live bar exists
        vm.expectRevert(RulesEngine.BadGuardParams.selector);
        engine.seedTape(GUARD_CHAIN, feed, _seedBars(5, 100e8));
    }

    function testSeedTape_SanityRefusals() public {
        vm.warp(20 * 86400 + 43200);
        // empty
        uint256[] memory empty = new uint256[](0);
        vm.expectRevert(RulesEngine.BadGuardParams.selector);
        engine.seedTape(GUARD_CHAIN, feed, empty);
        // non-monotonic days
        uint256[] memory bad = new uint256[](2);
        bad[0] = _bar(5, 100e8, 100e8);
        bad[1] = _bar(5, 101e8, 101e8);
        vm.expectRevert(RulesEngine.BadGuardParams.selector);
        engine.seedTape(GUARD_CHAIN, feed, bad);
        // high < low
        uint256[] memory inv = new uint256[](2);
        inv[0] = _bar(5, 90e8, 100e8);
        inv[1] = _bar(6, 100e8, 100e8);
        vm.expectRevert(RulesEngine.BadGuardParams.selector);
        engine.seedTape(GUARD_CHAIN, feed, inv);
        // future day
        uint256[] memory fut = new uint256[](1);
        fut[0] = _bar(22, 100e8, 100e8); // today1 = 21
        vm.expectRevert(RulesEngine.BadGuardParams.selector);
        engine.seedTape(GUARD_CHAIN, feed, fut);
        // zero feed
        vm.expectRevert(RulesEngine.ZeroAddress.selector);
        engine.seedTape(GUARD_CHAIN, address(0), _seedBars(3, 100e8));
    }

    function testSeedTape_OnlyOwner() public {
        vm.warp(20 * 86400 + 43200);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(RulesEngine.NotOwner.selector);
        engine.seedTape(GUARD_CHAIN, feed, _seedBars(3, 100e8));
    }

    function testEntry_StrictN_BootstrapNoFire() public {
        _armDefault();
        _days(feed, 0, 4, 100e8); // only 5 days of tape
        uint256 before = sys.callbackCount();
        _day(feed, 5, 121e8); // far above the 5-day high
        assertEq(sys.callbackCount(), before, "strict N: no entry before N closed bars");
    }

    // -------------------------------------------------------------
    // entry: the N-day breakout
    // -------------------------------------------------------------

    function testEntry_FiresOnNBreakout() public {
        _armDefault();
        _days(feed, 0, 19, 100e8); // 20 bars, all highs 100e8
        uint256 blk = _day(feed, 20, 121e8); // 121e8 > the 20-day max

        assertTrue(
            _hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, FLOOR, BAND, 100e8)))),
            "entry: REBUY to the floor share with the breakout bound"
        );
        (bool waiting, uint8 step, uint8 depth, uint256 roundEntry, bool lastWinner) =
            engine.guardRoundOf(GUARD_CHAIN, feed, vault);
        assertFalse(waiting, "capital deployed");
        assertEq(step, 1, "at the floor step");
        assertEq(depth, 0);
        assertEq(roundEntry, 121e8, "round entry = the breakout price");
        assertFalse(lastWinner);
        assertEq(engine.guardHwmOf(GUARD_CHAIN, feed, vault), 121e8, "round reset: anchor from the entry");
    }

    function testEntry_CooldownGatesFlap() public {
        _armDefault();
        _days(feed, 0, 19, 100e8);
        uint256 blk = _day(feed, 20, 121e8); // entry fires
        assertTrue(_hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, FLOOR, BAND, 100e8)))));

        // same timestamp, higher price: strength within the 1h cooldown — suppressed
        uint256 before = sys.callbackCount();
        _day(feed, 20, 122e8);
        assertEq(sys.callbackCount(), before, "flap suppressed inside cooldown");

        // 2h later (same day): the pyramid step 2 fires
        blk = _dayAt(feed, 20 * 86400 + 43200 + 7200, 122e8);
        assertTrue(
            _hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, TARGET, 0, 0)))),
            "after cooldown the strength step fires"
        );
    }

    // -------------------------------------------------------------
    // skip-after-winner: level 1 requires the 2N window after a win
    // -------------------------------------------------------------

    function testEntry_SkipAfterWinner_Level1() public {
        _armDefault();
        _days(feed, 0, 19, 100e8);
        uint256 blk = _day(feed, 20, 121e8); // entry
        assertTrue(_hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, FLOOR, BAND, 100e8)))));

        _day(feed, 21, 200e8); // strength: pyramid step 2
        _days(feed, 22, 80, 200e8); // the trend runs flat at the top

        // 2N min (40 closed bars of 200s) breaks at 195: full channel exit, the round WON
        blk = _day(feed, 81, 195e8);
        assertTrue(
            _hasRequest(_batch(feed, asset, blk, _items1(_item(vault, EXIT, 10_000, 0, 200e8)))),
            "2N-min break: exit 100% at the window min bound"
        );
        (bool waiting,, uint8 depth, uint256 roundEntry, bool lastWinner) =
            engine.guardRoundOf(GUARD_CHAIN, feed, vault);
        assertTrue(waiting, "round over: back to stable");
        assertEq(depth, 3);
        assertEq(roundEntry, 121e8);
        assertTrue(lastWinner, "exit 195 > entry 121: the round was profitable");

        // 20 quiet days at 190: the N-window max drops to 190, the 2N max stays 200
        _days(feed, 82, 101, 190e8);
        // 195 breaks the N-window max but NOT the 2N max: the skip must hold
        uint256 before = sys.callbackCount();
        _day(feed, 102, 195e8);
        assertEq(sys.callbackCount(), before, "level 1 after a winner: N-breakout alone does not enter");

        // 205 breaks the 2N max: entry fires, the skip is consumed
        blk = _day(feed, 103, 205e8);
        assertTrue(
            _hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, FLOOR, BAND, 200e8)))),
            "2N-breakout enters after a profitable round"
        );
        (,,,, bool winnerAfter) = engine.guardRoundOf(GUARD_CHAIN, feed, vault);
        assertFalse(winnerAfter, "the skip flag reset with the new round");
    }

    function testEntry_NoSkip_Level2() public {
        engine.setGuardRule(_policy(feed, asset, vault, client, 2));
        _days(feed, 0, 29, 100e8); // 30 bars (level 2: N=30)
        uint256 blk = _day(feed, 30, 121e8); // entry
        assertTrue(_hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, FLOOR, BAND, 100e8)))));

        _day(feed, 31, 200e8); // pyramid step 2
        _days(feed, 32, 90, 200e8);
        blk = _day(feed, 91, 195e8); // 2N (60) min breaks: won round
        assertTrue(_hasRequest(_batch(feed, asset, blk, _items1(_item(vault, EXIT, 10_000, 0, 200e8)))));
        (,,,, bool lastWinner) = engine.guardRoundOf(GUARD_CHAIN, feed, vault);
        assertTrue(lastWinner);

        _days(feed, 92, 121, 190e8); // N-window max falls to 190, 2N max stays 200
        blk = _day(feed, 122, 195e8); // breaks N only — level 2 takes every signal
        assertTrue(
            _hasRequest(_batch(feed, asset, blk, _items1(_item(vault, REBUY, FLOOR, BAND, 190e8)))),
            "level 2: the N-breakout enters even after a winner"
        );
    }

    // -------------------------------------------------------------
    // channel exits: fast min → trim, N min → 50%, monotone depth
    // -------------------------------------------------------------

    function testChannel_FastMinTrims_NMinExitsHalf() public {
        _armDefault();
        _days(feed, 0, 9, 100e8);
        _days(feed, 10, 19, 97e8); // an old dip keeps the N-window min lower
        _day(feed, 20, 103e8); // entry above the 20-day max (100)
        _days(feed, 21, 30, 99e8); // a fresh decline, inside warn of the anchor

        // 98 breaks the 10-day min (99) but not the 20-day min (97): depth 1, trim alone
        uint256 blk = _day(feed, 31, 98e8);
        assertTrue(
            _hasRequest(_batch(feed, asset, blk, _items1(_item(vault, TRIM, TARGET, BAND, 99e8)))),
            "fast-min break: trim to target with the window-min bound"
        );

        // the depth never refires on the same window
        uint256 before = sys.callbackCount();
        _days(feed, 32, 41, 98e8);
        assertEq(sys.callbackCount(), before, "monotone depth: no refire");

        // 97.5 breaks the 20-day min (98 by now) but stays above the
        // 40-day min (97, the old dip): depth 2 — and the percentage
        // floor fires its rung in the same batch
        blk = _day(feed, 42, 97.5e8);
        assertTrue(
            _hasRequest(
                _batch(
                    feed,
                    asset,
                    blk,
                    _items2(
                        _item(vault, TRIM, TARGET, BAND, 9_785_000_000), // ladder warn line 103e8*0.95
                        _item(vault, EXIT, 5_000, 0, 98e8) // channel N-min bound
                    )
                )
            ),
            "N-min break: ladder rung + channel exit ride one batch"
        );

        // depth 2 is terminal for the round: no refires, no pyramid
        before = sys.callbackCount();
        _days(feed, 43, 52, 97.5e8);
        assertEq(sys.callbackCount(), before, "after a channel exit: silence until the next breakout");
    }

    // -------------------------------------------------------------
    // pyramiding: floor → target → ceiling, then trim at the ceiling
    // -------------------------------------------------------------

    function testPyramid_FiresSequence() public {
        _armDefault();
        _days(feed, 0, 19, 100e8);

        uint256 blk20 = _day(feed, 20, 105e8);
        uint256 blk21 = _day(feed, 21, 106e8);
        _days(feed, 22, 31, 106e8);
        uint256 blk32 = _day(feed, 32, 107e8);
        _days(feed, 33, 42, 107e8);
        uint256 blk43 = _day(feed, 43, 108e8);
        _days(feed, 44, 53, 108e8);
        uint256 blk54 = _day(feed, 54, 109e8);

        assertTrue(_hasRequest(_batch(feed, asset, blk20, _items1(_item(vault, REBUY, FLOOR, BAND, 100e8)))));
        assertTrue(_hasRequest(_batch(feed, asset, blk21, _items1(_item(vault, REBUY, TARGET, 0, 0)))));
        assertTrue(_hasRequest(_batch(feed, asset, blk32, _items1(_item(vault, REBUY, CEILING, 0, 0)))));
        assertTrue(_hasRequest(_batch(feed, asset, blk43, _items1(_item(vault, TRIM, CEILING, 0, 0)))));
        assertTrue(
            _hasRequest(_batch(feed, asset, blk54, _items1(_item(vault, TRIM, CEILING, 0, 0)))),
            "the ceiling trim repeats on further strength, cooldown-bounded"
        );
    }

    // -------------------------------------------------------------
    // the basket (ADR-ENTRY §5): seats enter on their OWN breakouts
    // -------------------------------------------------------------

    function testBasket_SecondSeatEntersOnOwnBreakout() public {
        address feedB = makeAddr("nvdaFeed");
        address assetB = makeAddr("nvda");
        address vaultB = makeAddr("nvdaVault");
        engine.setGuardRule(_policy(feed, asset, vault, client, 1));
        engine.setGuardRule(_policy(feedB, assetB, vaultB, client, 1));

        (bool wA,,,,) = engine.guardRoundOf(GUARD_CHAIN, feed, vault);
        assertTrue(wA, "seat A starts waiting (its stable buys on ITS feed's breakout)");

        _days(feedB, 0, 19, 100e8);
        uint256 blk = _day(feedB, 20, 121e8); // the OTHER asset breaks out

        // per-seat: no cross-vault carry — the B seat buys from ITS own stable
        assertTrue(
            _hasRequest(_batch(feedB, assetB, blk, _items1(_item(vaultB, REBUY, FLOOR, BAND, 100e8)))),
            "basket: the B seat enters on its own breakout, no ROTATE"
        );
        (bool wB,, uint8 depth, uint256 roundEntry,) = engine.guardRoundOf(GUARD_CHAIN, feedB, vaultB);
        assertFalse(wB, "seat B is in a round");
        assertEq(depth, 0);
        assertEq(roundEntry, 121e8, "the B round anchors at the breakout");
        (bool wA2,,,,) = engine.guardRoundOf(GUARD_CHAIN, feed, vault);
        assertTrue(wA2, "seat A keeps waiting: its feed has not broken out");
    }

    function testBasket_SeatsAreIndependent() public {
        address feedB = makeAddr("nvdaFeed");
        address assetB = makeAddr("nvda");
        address vaultB = makeAddr("nvdaVault");
        engine.setGuardRule(_policy(feed, asset, vault, client, 1));
        engine.setGuardRule(_policy(feedB, assetB, vaultB, client, 1));

        _days(feed, 0, 19, 100e8);
        _day(feed, 20, 121e8); // seat A enters

        _days(feedB, 21, 40, 100e8);
        uint256 blk = _day(feedB, 41, 121e8); // seat B breaks out too — A being positioned does NOT gate B
        assertTrue(
            _hasRequest(_batch(feedB, assetB, blk, _items1(_item(vaultB, REBUY, FLOOR, BAND, 100e8)))),
            "the basket: each seat enters on its own signal"
        );
    }

    function testBasket_TwoClients_Chunked() public {
        address feedB = makeAddr("nvdaFeed");
        address assetB = makeAddr("nvda");
        address vaultB1 = makeAddr("b1");
        address vaultB2 = makeAddr("b2");
        address client2 = makeAddr("client2");
        engine.setGuardRule(_policy(feedB, assetB, vaultB1, client, 1));
        engine.setGuardRule(_policy(feedB, assetB, vaultB2, client2, 1));

        _days(feedB, 0, 19, 100e8);
        uint256 before = sys.callbackCount();
        uint256 blk = _day(feedB, 20, 121e8);
        assertEq(sys.callbackCount() - before, 1, "2 items = 1 order (max 3 per order)");
        assertTrue(
            _hasRequest(
                _batch(
                    feedB,
                    assetB,
                    blk,
                    _items2(_item(vaultB1, REBUY, FLOOR, BAND, 100e8), _item(vaultB2, REBUY, FLOOR, BAND, 100e8))
                )
            ),
            "both clients' B seats ride one chunk"
        );
    }

    function testEntry_CooldownIsPerClient() public {
        // two clients, different cooldowns (1h vs 3h), same feed
        RulesEngine.GuardPolicy memory pA = _policy(feed, asset, vault, client, 1);
        RulesEngine.GuardPolicy memory pB = _policy(feed, asset, makeAddr("vaultB"), makeAddr("clientB"), 1);
        pB.cooldown = 3 hours;
        engine.setGuardRule(pA);
        engine.setGuardRule(pB);

        _days(feed, 0, 19, 100e8);
        _day(feed, 20, 121e8); // the breakout: both entries fire
        _day(feed, 21, 122e8); // the strength step: both cooldowns (24h) passed

        // +2h into day 21: A's 1h cooldown passed, B's 3h has not
        uint256 before = sys.callbackCount();
        uint256 blk = _dayAt(feed, 21 * 86400 + 43200 + 7200, 123e8);
        GuardItem[] memory items = new GuardItem[](1);
        items[0] = _item(vault, REBUY, CEILING, 0, 0);
        assertTrue(_hasRequest(_batch(feed, asset, blk, items)), "A's step 3 fires; B's is suppressed by ITS cooldown");
        assertEq(sys.callbackCount(), before + 1, "one order: the per-client cooldown gates the flap");
    }

    // -------------------------------------------------------------
    // the behavior change: recovery alone never re-enters
    // -------------------------------------------------------------

    function testRecovery_NoRebuyWithoutBreakout() public {
        _armDefault();
        uint256 blk = _day(feed, 0, 79e8); // hard rung straight from entry: exit 100%
        assertTrue(_hasRequest(_batch(feed, asset, blk, _items1(_item(vault, EXIT, 10_000, 0, 80e8)))));

        (bool waiting,,,,) = engine.guardRoundOf(GUARD_CHAIN, feed, vault);
        assertTrue(waiting, "the ladder's full exit also ends the round");

        // full recovery above the warn line — the OLD system rebought here
        uint256 before = sys.callbackCount();
        _day(feed, 1, 96e8);
        vm.warp(block.timestamp + GUARD_COOLDOWN + 60);
        _day(feed, 1, 96e8);
        assertEq(sys.callbackCount(), before, "recovery is not an entry: only breakouts re-enter");
    }

    function testTrendFired_EventCarriesRoundContext() public {
        _armDefault();
        _days(feed, 0, 19, 100e8);
        vm.expectEmit(true, false, false, true);
        emit TrendFired(REBUY, feed, GUARD_CHAIN, 121e8, 100e8, 1, 0);
        _day(feed, 20, 121e8);
    }
}

/// @dev The executor side of rotation + the entry bound direction:
///      ROTATE carries the stable to the admitted target vault (the
///      move itself is not billed — the following REBUY bills on its
///      swap), REBUY with a bound skips when the breakout faded before
///      delivery.
contract GuardRotateExecutorTest is Test {
    address asset = makeAddr("tsla");
    address usdg = makeAddr("usdg");
    address rulesEngine = makeAddr("rulesEngine");
    address proxy = makeAddr("proxy");
    address feedAddr = makeAddr("feed");

    AssetVault vault;
    GasVault fund;
    Executor executor;
    DoorStub door;
    MockGuardVault from;
    MockGuardVault to;
    MockFeed feed;

    uint8 constant TRIM = 1;
    uint8 constant EXIT = 2;
    uint8 constant REBUY = 3;
    uint8 constant ROTATE = 6;

    event GuardActed(uint8 indexed kind, address indexed asset, uint256 price, uint256 amountIn, uint256 amountOut);
    event GuardSkipped(uint8 indexed kind, address indexed feed, address indexed asset, uint8 reason);

    function setUp() public {
        address alice = makeAddr("alice");
        vm.startPrank(alice);
        vault = new AssetVault();
        fund = new GasVault();
        executor = new Executor(rulesEngine, IPayable(payable(proxy)), IExecutorVault(address(vault)), fund);
        vault.setGasVault(fund);
        vault.authorizeExecutor(address(executor));
        fund.authorizeExecutor(address(executor));
        from = new MockGuardVault(asset, usdg);
        to = new MockGuardVault(asset, usdg);
        feed = new MockFeed();
        door = new DoorStub();
        door.admit(address(from));
        door.admit(address(to));
        executor.setGuardFactory(address(door));
        executor.setGuardStaleness(900);
        vm.stopPrank();
        vm.deal(alice, 10 ether);
        vm.warp(10_000);
    }

    function _items(GuardItem[] memory items) internal {
        vm.prank(proxy);
        executor.guardAction(rulesEngine, address(feed), asset, 77, items);
    }

    function testRotate_MovesStableAndRebuys() public {
        feed.setRound(100e8, block.timestamp);
        from.setBalances(0, 1e6);
        from.setRotateBehavior(false, 1e6); // the move report
        to.setSwapResults(0, 0, 0, 0, 500e6, 9e17); // the entry swap

        GuardItem[] memory items = new GuardItem[](2);
        items[0] =
            GuardItem({vault: address(from), kind: ROTATE, param: uint256(uint160(address(to))), param2: 0, bound: 0});
        items[1] = GuardItem({vault: address(to), kind: REBUY, param: 4000, param2: 1000, bound: 100e8});

        vm.expectEmit(true, true, false, true);
        emit GuardActed(ROTATE, asset, 100e8, 1e6, 0);
        _items(items);

        assertEq(from.lastRotateTo(), address(to), "the from-vault was told the target");
        assertEq(to.lastRebuyTargetBps(), 4000, "the entry rebuy reached the target vault");
        assertEq(to.lastRebuyBandBps(), 1000);
        assertEq(to.billedTotal(), executor.feePerActionWei(), "only the swap is billed");
        assertEq(from.billedTotal(), 0, "the move itself is not a served action");
    }

    function testRotate_SkipsUnknownTarget() public {
        feed.setRound(100e8, block.timestamp);
        MockGuardVault stranger = new MockGuardVault(asset, usdg); // not admitted
        from.setRotateBehavior(false, 1e6);

        GuardItem[] memory items = new GuardItem[](1);
        items[0] = GuardItem({
            vault: address(from), kind: ROTATE, param: uint256(uint160(address(stranger))), param2: 0, bound: 0
        });

        vm.expectEmit(true, true, true, true);
        emit GuardSkipped(ROTATE, address(feed), asset, 4); // GUARD_SKIP_VAULT
        _items(items);
        assertEq(from.lastRotateTo(), address(0), "no move to an unknown vault");
    }

    function testRotate_VaultFailureSkipsLoudly() public {
        feed.setRound(100e8, block.timestamp);
        from.setRotateBehavior(true, 0); // the vault reverts (e.g. owner mismatch)

        GuardItem[] memory items = new GuardItem[](1);
        items[0] =
            GuardItem({vault: address(from), kind: ROTATE, param: uint256(uint160(address(to))), param2: 0, bound: 0});

        vm.expectEmit(true, true, true, true);
        emit GuardSkipped(ROTATE, address(feed), asset, 5); // GUARD_SKIP_VAULT_FAILED
        _items(items);
    }

    function testRebuy_FadedBreakout_Skips() public {
        feed.setRound(95e8, block.timestamp);
        to.setSwapResults(0, 0, 0, 0, 500e6, 9e17);

        GuardItem[] memory items = new GuardItem[](1);
        items[0] = GuardItem({vault: address(to), kind: REBUY, param: 4000, param2: 1000, bound: 100e8});

        vm.expectEmit(true, true, true, true);
        emit GuardSkipped(REBUY, address(feed), asset, 6); // GUARD_SKIP_FADED
        _items(items);
        assertEq(to.lastRebuyTargetBps(), 0, "no buy when the breakout faded");

        // the same price with the bound already below it: acts
        items[0] = GuardItem({vault: address(to), kind: REBUY, param: 4000, param2: 1000, bound: 90e8});
        _items(items);
        assertEq(to.lastRebuyTargetBps(), 4000, "price at/above the bound: the entry proceeds");
    }
}

/// @dev The vault side of the carry: rotateStableTo moves the WHOLE
///      stable side to the client's other safe after settling its own
///      accrued fees; same-owner enforced in the vault (the executor
///      owns admission). The asset side is never carried (rotation is
///      defined for stable-waiting capital; leftover asset keeps its
///      guard record).
contract GuardRotateVaultTest is Test {
    MockERC20 stock;
    MockERC20 usdg;
    MockFeed feed;
    MockSwapAdapter adapter;
    GuardVault home;
    GuardVault away;

    address alice = makeAddr("alice"); // the client, owns both safes
    address bob = makeAddr("bob"); // the executor
    address stranger = makeAddr("stranger");

    event GuardRotated(address indexed to, uint256 amount);
    event FeesCollected(address indexed to, uint256 weiAmount);

    function setUp() public {
        stock = new MockERC20("TSLA", 18);
        usdg = new MockERC20("USDG", 6);
        feed = new MockFeed();
        adapter = new MockSwapAdapter(address(stock), address(usdg), 100e8);
        feed.setRound(int256(100e8), block.timestamp);

        vm.startPrank(alice);
        home = new GuardVault(
            address(stock), address(usdg), address(feed), address(adapter), bob, address(0), 0, address(0)
        );
        away = new GuardVault(
            address(stock), address(usdg), address(feed), address(adapter), bob, address(0), 0, address(0)
        );
        vm.stopPrank();

        usdg.mint(alice, 100_000e6);
        stock.mint(alice, 1000e18);
        stock.mint(address(adapter), 1000e18);
        usdg.mint(address(adapter), 100_000e6);
    }

    function _fill(uint256 assetAmt, uint256 stableAmt) internal {
        vm.startPrank(alice);
        if (assetAmt > 0) {
            stock.approve(address(home), assetAmt);
            home.depositAsset(assetAmt);
        }
        if (stableAmt > 0) {
            usdg.approve(address(home), stableAmt);
            home.depositStable(stableAmt);
        }
        vm.stopPrank();
    }

    function testRotateStable_MovesAllAfterFees() public {
        _fill(5e18, 10e6);
        vm.prank(bob);
        home.chargeFee(500_000); // an accrued debt settles first

        vm.expectEmit(true, false, false, true);
        emit GuardRotated(address(away), 9_500_000);
        vm.prank(bob);
        uint256 moved = home.rotateStableTo(address(away));

        assertEq(moved, 9_500_000, "reported the moved amount");
        assertEq(usdg.balanceOf(address(away)), 9_500_000, "the whole stable side arrived");
        assertEq(usdg.balanceOf(address(home)), 0);
        assertEq(usdg.balanceOf(bob), 500_000, "the fee settled to the executor out of the stable");
        assertEq(home.accruedFees(), 0);
        assertEq(stock.balanceOf(address(home)), 5e18, "the asset side is never carried");
        assertEq(stock.balanceOf(address(away)), 0);
    }

    function testRotateStable_OnlyExecutor() public {
        _fill(0, 10e6);
        vm.prank(stranger);
        vm.expectRevert(GuardVault.NotExecutor.selector);
        home.rotateStableTo(address(away));
    }

    function testRotateStable_SameOwnerRequired() public {
        _fill(0, 10e6);
        GuardVault foreign = new GuardVault(
            address(stock), address(usdg), address(feed), address(adapter), bob, stranger, 0, address(0)
        );
        vm.prank(bob);
        vm.expectRevert(GuardVault.RotationOwnerMismatch.selector);
        home.rotateStableTo(address(foreign));
    }

    function testRotateStable_ZeroAndSelfRevert() public {
        _fill(0, 10e6);
        vm.startPrank(bob);
        vm.expectRevert(GuardVault.BadRotationTarget.selector);
        home.rotateStableTo(address(0));
        vm.expectRevert(GuardVault.BadRotationTarget.selector);
        home.rotateStableTo(address(home));
        vm.stopPrank();
    }
}

/// @dev The door boundary stub (same as GuardRules.t.sol).
contract DoorStub {
    mapping(address => bool) public vaultKnown;

    function admit(address vault) external {
        vaultKnown[vault] = true;
    }
}
