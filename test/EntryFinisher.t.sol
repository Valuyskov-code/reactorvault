// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {EntryFinisher} from "../src/EntryFinisher.sol";
import {GuardVault} from "../src/GuardVault.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";
import {MockDutyExecutor} from "./mocks/MockDutyExecutor.sol";

/// @dev The mock door: the real factory's read/act surface for the
///      finisher's flow. Deploys REAL v2 GuardVaults (itself as the
///      minting factory — the depositFor seam), maps per-asset mock
///      adapters, carries a configurable spectrum + risk presets.
contract MockDoor {
    struct Spec {
        bool active;
        address feed;
        address adapter;
        uint8 band;
        uint16 scale;
        uint16 yld;
    }
    mapping(address => Spec) internal _spectrum;
    address[] public spectrumList;

    function spectrumOf(address asset)
        external
        view
        returns (bool active, address feed, uint24 fee, int24 tickSpacing, uint8 band, uint16 scale, uint16 yld)
    {
        Spec storage s = _spectrum[asset];
        return (s.active, s.feed, 3000, 60, s.band, s.scale, s.yld);
    }
    address public immutable usdg;
    address public immutable executor;

    // (the preset struct shape, re-declared locally)
    struct Level {
        bool active;
        uint64 warnBps;
        uint64 midBps;
        uint64 hardBps;
        uint64 targetBps;
        uint64 bandBps;
        uint64 cooldown;
        uint64 maxStaleSec;
        uint64 gapMonths10;
    }
    mapping(uint8 => Level) public riskLevelOf;

    constructor(address usdg_, address executor_) {
        usdg = usdg_;
        executor = executor_;
        riskLevelOf[1] = Level(true, 500, 900, 1500, 3000, 1000, 3600, 900, 48);
        riskLevelOf[2] = Level(true, 800, 1500, 2500, 5000, 1000, 3600, 900, 63);
        riskLevelOf[3] = Level(true, 2000, 3000, 4000, 7500, 1000, 3600, 900, 113);
    }

    function addAsset(address asset, address feed, address adapter, uint8 band, uint16 scale, uint16 yld) external {
        _spectrum[asset] = Spec(true, feed, adapter, band, scale, yld);
        spectrumList.push(asset);
    }

    function spectrumCount() external view returns (uint256) {
        return spectrumList.length;
    }

    function createGuardSafeFor(address client, address asset, uint8 level) external returns (address) {
        Spec storage s = _spectrum[asset];
        require(s.active, "not offerable");
        Level storage r = riskLevelOf[level];
        require(r.active, "level");
        require(s.band == level, "band");
        uint256 pocket = MockDutyExecutor(executor).dutyTariffWei() * r.gapMonths10 / 10 + 500_000;
        address vault = address(new GuardVault(asset, usdg, s.feed, s.adapter, executor, client, pocket, address(this)));
        return vault;
    }

    function adapterOf(address asset) external view returns (address) {
        return _spectrum[asset].adapter;
    }

    function provisionGuardSafe(address vault, uint256 stable, uint256 assetAmount) external {
        if (stable > 0) GuardVault(vault).depositStableFor(msg.sender, stable);
        if (assetAmount > 0) GuardVault(vault).depositAssetFor(msg.sender, assetAmount);
    }
}

/// @dev The composable arrival + the rank + the sizes + the seats +
///      the escape — the completion lane's unit surface.
contract EntryFinisherTest is Test {
    MockERC20 usdg;
    MockERC20 aaa;
    MockERC20 bbb;
    MockERC20 ccc;
    MockFeed feedA;
    MockFeed feedB;
    MockFeed feedC;
    MockSwapAdapter adapterA;
    MockSwapAdapter adapterB;
    MockSwapAdapter adapterC;
    MockDutyExecutor duty;
    MockDoor door;
    EntryFinisher finisher;

    address spoke = makeAddr("spoke");
    address brain = makeAddr("brain");
    address proxy = makeAddr("proxy"); // the callback proxy (service provider)
    address client = makeAddr("client");
    address stranger = makeAddr("stranger");

    uint256 constant PRICE_A = 100e8;
    uint256 constant PRICE_B = 200e8;
    uint256 constant PRICE_C = 50e8;

    function setUp() public {
        vm.warp(1 days); // the canon: the chain starts at ts=1 — freshness math needs a real clock
        usdg = new MockERC20("USDG", 6);
        aaa = new MockERC20("AAA", 18);
        bbb = new MockERC20("BBB", 18);
        ccc = new MockERC20("CCC", 18);
        feedA = new MockFeed();
        feedB = new MockFeed();
        feedC = new MockFeed();
        adapterA = new MockSwapAdapter(address(aaa), address(usdg), PRICE_A);
        adapterB = new MockSwapAdapter(address(bbb), address(usdg), PRICE_B);
        adapterC = new MockSwapAdapter(address(ccc), address(usdg), PRICE_C);
        feedA.setRound(int256(PRICE_A), block.timestamp);
        feedB.setRound(int256(PRICE_B), block.timestamp);
        feedC.setRound(int256(PRICE_C), block.timestamp);

        duty = new MockDutyExecutor();
        duty.setTariff(150_000); // $0.15/month (the live 03.12 number)
        door = new MockDoor(address(usdg), address(duty));
        // band 1 (level 1): AAA + BBB; band 2: CCC (excluded at level 1)
        door.addAsset(address(aaa), address(feedA), address(adapterA), 1, 8506, 8);
        door.addAsset(address(bbb), address(feedB), address(adapterB), 1, 7900, 21);
        door.addAsset(address(ccc), address(feedC), address(adapterC), 2, 10000, 0);

        finisher =
            new EntryFinisher(brain, IPayable(payable(proxy)), spoke, address(usdg), address(door), address(duty));

        // the adapters are pools: both sides funded
        usdg.mint(address(adapterA), 1_000_000e6);
        aaa.mint(address(adapterA), 1_000_000e18);
        usdg.mint(address(adapterB), 1_000_000e6);
        bbb.mint(address(adapterB), 1_000_000e18);
    }

    // ------------------------------------------------------------ the arrival
    function _arrive(address who, uint8 level, uint256 amount) internal {
        usdg.mint(address(finisher), amount); // the fill's payment
        vm.prank(spoke);
        finisher.handleV3AcrossMessage(address(usdg), amount, makeAddr("relayer"), abi.encode(who, level));
    }

    function test_Arrival_RecordsCreditsAndEmits() public {
        usdg.mint(address(finisher), 100e6);
        vm.expectEmit(true, true, false, true);
        emit EntryFinisher.CapitalArrived(client, 1, 100e6);
        vm.prank(spoke);
        finisher.handleV3AcrossMessage(address(usdg), 100e6, makeAddr("relayer"), abi.encode(client, 1));
        assertEq(finisher.credit(client), 100e6, "the credit is recorded");
        (uint8 level, uint256 amount, bool used,) = finisher.arrivalOf(client, 0);
        assertEq(level, 1);
        assertEq(amount, 100e6);
        assertTrue(used);
    }

    function test_Arrival_OnlyTheSpokeCalls() public {
        vm.prank(stranger);
        vm.expectRevert(EntryFinisher.NotSpoke.selector);
        finisher.handleV3AcrossMessage(address(usdg), 1, makeAddr("r"), abi.encode(client, 1));
    }

    function test_Arrival_WrongTokenRefused() public {
        vm.prank(spoke);
        vm.expectRevert(EntryFinisher.WrongToken.selector);
        finisher.handleV3AcrossMessage(address(aaa), 1, makeAddr("r"), abi.encode(client, 1));
    }

    function test_Arrival_BadLevelRefused() public {
        vm.prank(spoke);
        vm.expectRevert(EntryFinisher.BadLevel.selector);
        finisher.handleV3AcrossMessage(address(usdg), 1, makeAddr("r"), abi.encode(client, 4));
    }

    function test_Arrival_QueueCapsAtTwo() public {
        _arrive(client, 1, 10e6);
        _arrive(client, 1, 11e6);
        vm.prank(spoke);
        vm.expectRevert(EntryFinisher.QueueFull.selector);
        finisher.handleV3AcrossMessage(address(usdg), 12e6, makeAddr("r"), abi.encode(client, 1));
    }

    /// @dev RED 05.12 (the live level-2 incident, tx 0xf08a3907): the queue
    ///      is a LIFETIME two-slot cap - `used` never frees after the plan
    ///      consumes the slot, so a client's THIRD entry can never arrive
    ///      (the composable fill reverts QueueFull; the fill dies with it).
    ///      The queue is a CONCURRENCY guard by design ("the honest limit is
    ///      the client's pacing") - consumed slots must free.
    function test_Arrival_SlotFreedAfterConsume_TheThirdEntryArrives() public {
        // cycle 1: arrive, plan (consumes), escape (the credit back out)
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.prank(client);
        finisher.escape();
        // cycle 2: same
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.prank(client);
        finisher.escape();
        // the third entry: must arrive (slots freed on consume)
        _arrive(client, 1, 100e6);
        (uint8 level, uint256 amount, bool used, bool consumed) = finisher.arrivalOf(client, 0);
        assertTrue(used, "the third arrival recorded");
        assertEq(level, 1);
        assertFalse(consumed);
        assertEq(amount, 100e6);
        assertEq(finisher.credit(client), 100e6, "the third credit recorded");
    }

    /// @dev The guard KEEPS its concurrency role: two UNCONSUMED arrivals
    ///      still fill the queue - the third concurrent one reverts.
    function test_Arrival_QueueCapsAtTwoConcurrent_Unconsumed() public {
        _arrive(client, 1, 100e6);
        _arrive(client, 1, 100e6);
        vm.prank(spoke);
        vm.expectRevert(EntryFinisher.QueueFull.selector);
        finisher.handleV3AcrossMessage(address(usdg), 12e6, makeAddr("r"), abi.encode(client, 1));
    }

    // ------------------------------------------------------------ the plan
    /// @dev wmax values: A strength 100% (price == max), B strength 80%
    ///      (price 200, max 250) — both within the leader band? 80% is
    ///      OUTSIDE the 10% band → the order is strength: A first, B
    ///      second; N=2 keeps both.
    address[] feeds;
    uint256[] wmax;
    uint256[] bars;

    function _payload() internal {
        delete feeds;
        delete wmax;
        delete bars;
        feeds.push(address(feedA));
        feeds.push(address(feedB));
        feeds.push(address(feedC));
        wmax.push(PRICE_A); // A at the max
        wmax.push(PRICE_B * 125 / 100); // B: 80% of max
        wmax.push(PRICE_C); // C: level 2 — irrelevant at level 1
        bars.push(30);
        bars.push(30);
        bars.push(30);
    }

    function _plan(uint8 level, uint256 amount) internal {
        _payload();
        vm.prank(proxy);
        finisher.onEntryPlan(brain, client, level, amount, feeds, wmax, bars);
    }

    function test_Plan_OnlyTheCallbackProxy() public {
        _arrive(client, 1, 100e6);
        _payload();
        vm.prank(stranger);
        vm.expectRevert(); // the service-provider guard
        finisher.onEntryPlan(brain, client, 1, 100e6, feeds, wmax, bars);
    }

    function test_Plan_OnlyOurBrain() public {
        _arrive(client, 1, 100e6);
        _payload();
        vm.prank(proxy);
        vm.expectRevert(); // CallbackNotAuthorized
        finisher.onEntryPlan(stranger, client, 1, 100e6, feeds, wmax, bars);
    }

    function test_Plan_NoArrivalRefused() public {
        _payload();
        vm.prank(proxy);
        vm.expectRevert(EntryFinisher.NoArrival.selector);
        finisher.onEntryPlan(brain, client, 1, 100e6, feeds, wmax, bars);
    }

    function test_Plan_RanksByStrength_CutsToN() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        (uint8 level, uint256 amount, bool planned, bool active, uint8 seatsTotal, uint8 seatsDone) =
            finisher.completionOf(client);
        assertEq(level, 1);
        assertEq(amount, 100e6);
        assertTrue(planned);
        assertTrue(active);
        assertEq(seatsTotal, 2, "N=2 at level 1");
        assertEq(seatsDone, 0);
        // the stronger first
        (address a0,,,,) = finisher.seatOf(client, 0);
        (address a1,,,,) = finisher.seatOf(client, 1);
        assertEq(a0, address(aaa), "A (strength 100%) ranks first");
        assertEq(a1, address(bbb), "B (strength 80%) second");
    }

    function test_Plan_TieBand_TheYieldDecides() public {
        // B's max at 1.05x its price → strength 9524 vs A's 10000 — the
        // 476 gap is within the 10% band → the yield decides: B (21 bps)
        // over A (8 bps)
        _arrive(client, 1, 100e6);
        _payload();
        wmax[1] = PRICE_B * 105 / 100;
        vm.prank(proxy);
        finisher.onEntryPlan(brain, client, 1, 100e6, feeds, wmax, bars);
        (address a0,,,,) = finisher.seatOf(client, 0);
        assertEq(a0, address(bbb), "in-band: the higher yield ranks first");
    }

    /// @dev The design caught live by the fork rehearsal: a STALE but
    ///      alive feed still ranks (weekends go quiet for hours — any
    ///      freshness gate would deadlock the entry; the minOut floor
    ///      and the sanity band carry the staleness risk). Only the
    ///      bootstrap (no strict window) and insane maxima skip.
    function test_Plan_BootstrapSkips_StaleStillRanks() public {
        _arrive(client, 1, 100e6);
        _payload();
        wmax[1] = 0; // B: tape too short — BOOTSTRAP skip
        feedA.setRound(int256(PRICE_A), block.timestamp - 2 hours); // A: quiet for 2h — still ranks
        vm.prank(proxy);
        finisher.onEntryPlan(brain, client, 1, 100e6, feeds, wmax, bars);
        (,,,, uint8 seatsTotal,) = finisher.completionOf(client);
        assertEq(seatsTotal, 1, "the stale-but-alive A is the only seat");
        (address a0,,,,) = finisher.seatOf(client, 0);
        assertEq(a0, address(aaa));
    }

    function test_Plan_SanityBandSkipsInsaneMaxima() public {
        _arrive(client, 1, 100e6);
        _payload();
        wmax[0] = PRICE_A * 5; // 5x the price — a rogue/brain-fart maximum
        wmax[1] = PRICE_B * 5;
        vm.prank(proxy);
        vm.expectRevert(EntryFinisher.NoArrival.selector);
        finisher.onEntryPlan(brain, client, 1, 100e6, feeds, wmax, bars);
    }

    function test_Plan_TheSizeMath() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        // split = 50e6; pocket = 150000*48/10 + 5e5 = 1.22e6; tradable = 48.78e6
        // seat A: buyUsd = 48.78e6 * 3000 * 8506 / 1e8
        (, uint256 buyUsd, uint256 minOut, uint256 split,) = finisher.seatOf(client, 0);
        assertEq(split, 50e6, "the split");
        uint256 tradable = 50e6 - 1_220_000;
        uint256 expectBuy = tradable * 3000 / 10_000 * 8506 / 10_000;
        assertEq(buyUsd, expectBuy, "the vol-scaled target carve");
        assertEq(minOut, expectBuy * 9500 * 1e20 / (PRICE_A * 10_000), "the 95% feed-priced floor");
    }

    // ------------------------------------------------------------ the seats
    function test_Seat_FullExecution() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.prank(proxy);
        finisher.onSeat(brain, client, 0);

        (,,,,, uint8 seatsDone) = finisher.completionOf(client);
        assertEq(seatsDone, 1);
        // the vault exists, owned by the CLIENT, funded on both sides
        // (find it via the door's spectrum — the mock door keeps no
        // list, so assert through balances: the finisher spent)
        assertEq(finisher.credit(client), 50e6, "the seat's split consumed");
        assertApproxEqRel(
            usdg.balanceOf(address(finisher)), 50e6, 1e16, "the remaining window credit ~ the second split"
        );
    }

    function test_Seat_ThenCompletion() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.startPrank(proxy);
        finisher.onSeat(brain, client, 0);
        vm.expectEmit(true, true, true, true);
        emit EntryFinisher.EntryCompleted(client, 1, 2);
        finisher.onSeat(brain, client, 1);
        vm.stopPrank();
        (,,,,, uint8 seatsDone) = finisher.completionOf(client);
        assertEq(seatsDone, 2);
        (,, bool planned, bool active,,) = finisher.completionOf(client);
        assertTrue(planned);
        assertFalse(active, "the completion is closed");
        assertEq(finisher.credit(client), 0, "all credit consumed");
    }

    function test_Seat_Idempotent() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.startPrank(proxy);
        finisher.onSeat(brain, client, 0);
        vm.expectRevert(EntryFinisher.SeatDone.selector);
        finisher.onSeat(brain, client, 0);
        vm.stopPrank();
    }

    function test_Step_ThePermissionlessCrank() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.prank(stranger); // anyone
        finisher.step(client);
        (,,,,, uint8 seatsDone) = finisher.completionOf(client);
        assertEq(seatsDone, 1);
    }

    // ------------------------------------------------------------ the escape
    function test_Escape_TheClientPullsTheWindow() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.prank(stranger);
        vm.expectRevert(EntryFinisher.NothingToEscape.selector); // not his window
        finisher.escape();
        vm.prank(client);
        vm.expectEmit(true, false, false, true);
        emit EntryFinisher.Escaped(client, 100e6);
        finisher.escape();
        assertEq(finisher.credit(client), 0);
        assertEq(usdg.balanceOf(client), 100e6, "the money left the window");
        (,, bool planned, bool active,,) = finisher.completionOf(client);
        assertTrue(planned);
        assertFalse(active, "the un-executed seats die with the escape");
    }

    function test_Plan_IdempotentRedelivery() public {
        _arrive(client, 1, 100e6);
        _plan(1, 100e6);
        vm.prank(proxy);
        finisher.onEntryPlan(brain, client, 1, 100e6, feeds, wmax, bars); // quiet no-op
        (, uint256 amount, bool planned,,,) = finisher.completionOf(client);
        assertEq(amount, 100e6);
        assertTrue(planned);
    }
}

