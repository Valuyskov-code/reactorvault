// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {RulesEngine} from "../src/RulesEngine.sol";
import {GuardItem, IDutySource} from "../src/IGuardVault.sol";
import {GuardVault} from "../src/GuardVault.sol";
import {Executor, IExecutorVault} from "../src/Executor.sol";
import {AssetVault} from "../src/AssetVault.sol";
import {GasVault} from "../src/GasVault.sol";
import {OmniMockSystem} from "./mocks/OmniMockSystem.sol";
import {MockGuardVault} from "./mocks/MockGuardVault.sol";
import {MockDutyExecutor} from "./mocks/MockDutyExecutor.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";
import {IReactive} from "reactive-lib-omni/interfaces/IReactive.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";

/// @dev The duty economics (ADR-DUTY, red-first): the client's safe
///      carries its own service reserve (the pocket floor), the duty
///      debt ticks linearly off the executor's LIVE tariff, every cash
///      event settles the obligations before anything leaves, and the
///      monthly invoice is BINARY - a full month or a stop with a cry.
///
///      Fixtures: tariff D = $0.15/month (150_000 USDG-wei), month = 30
///      days = 2_592_000 s, price $100, pocket = $1.
contract GuardDutyVaultTest is Test {
    MockERC20 stock;
    MockERC20 usdg;
    MockFeed feed;
    MockSwapAdapter adapter;
    MockDutyExecutor dutyExec;
    GuardVault vault;

    address alice = makeAddr("alice"); // the client
    address stranger = makeAddr("stranger");

    uint256 constant PRICE = 100e8;
    uint256 constant D = 150_000; // $0.15 in USDG-wei
    uint256 constant MONTH = 2_592_000;
    uint256 constant POCKET = 1_000_000; // $1

    event GuardSwap(
        uint8 indexed kind, address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut
    );
    event DutyCollected(uint256 amount);

    function setUp() public {
        stock = new MockERC20("TSLA", 18);
        usdg = new MockERC20("USDG", 6);
        feed = new MockFeed();
        adapter = new MockSwapAdapter(address(stock), address(usdg), PRICE);
        feed.setRound(int256(PRICE), block.timestamp);
        dutyExec = new MockDutyExecutor();
        dutyExec.setTariff(D);

        vm.prank(alice);
        vault = new GuardVault(
            address(stock),
            address(usdg),
            address(feed),
            address(adapter),
            address(dutyExec),
            address(0),
            POCKET,
            address(0)
        );

        stock.mint(alice, 1000e18);
        usdg.mint(alice, 100_000e6);
        stock.mint(address(adapter), 1000e18);
        usdg.mint(address(adapter), 100_000e6);
    }

    function _fill(uint256 assetAmt, uint256 stableAmt) internal {
        vm.startPrank(alice);
        if (assetAmt > 0) {
            stock.approve(address(vault), assetAmt);
            vault.depositAsset(assetAmt);
        }
        if (stableAmt > 0) {
            usdg.approve(address(vault), stableAmt);
            vault.depositStable(stableAmt);
        }
        vm.stopPrank();
    }

    // -------------------------------------------------------------
    // the meter: linear, live tariff, one-month cap
    // -------------------------------------------------------------

    function testDeposit_SettlesAccruedDuty() public {
        vm.warp(block.timestamp + 15 days); // half a month
        _fill(0, 10e6); // a deposit is a cash event

        assertEq(usdg.balanceOf(address(dutyExec)), 75_000, "the meter was collected on the way in");
        assertEq(vault.dutyDebtOf(), 0, "the meter reset");
        assertEq(usdg.balanceOf(address(vault)), 10e6 - 75_000, "the rest stays in the safe");
    }

    function testWithdrawAll_SettlesBeforeExit() public {
        _fill(0, 10e6);
        vm.warp(block.timestamp + 15 days);

        vm.prank(alice);
        vault.withdrawAll();

        assertEq(usdg.balanceOf(address(dutyExec)), 75_000, "duty first");
        assertEq(usdg.balanceOf(alice), 10e6 - 75_000 + 100_000e6 - 10e6, "the client leaves with the rest");
        assertEq(usdg.balanceOf(address(vault)), 0);
    }

    function testMeter_LiveTariffRetroactive() public {
        _fill(0, 10e6);
        vm.warp(block.timestamp + 15 days);
        dutyExec.setTariff(2 * D); // the reconciliation turned the knob

        vm.prank(alice);
        vault.withdrawAll();
        assertEq(usdg.balanceOf(address(dutyExec)), 150_000, "the CURRENT tariff prices the elapsed time");
    }

    function testMeter_CappedAtOneMonth() public {
        _fill(0, 10e6);
        vm.warp(block.timestamp + 90 days); // way over a month

        vm.prank(alice);
        vault.withdrawAll();
        assertEq(usdg.balanceOf(address(dutyExec)), D, "the demand never exceeds one month - the monthly fix");
    }

    function testMeter_EOAExecutor_ZeroTariff_NoDuty() public {
        // the legacy-test compatibility pin: an EOA executor answers no
        // tariff - the meter stays silent, cash events work as before
        vm.startPrank(alice);
        GuardVault plain = new GuardVault(
            address(stock), address(usdg), address(feed), address(adapter), stranger, address(0), 0, address(0)
        );
        usdg.approve(address(plain), 10e6);
        vm.stopPrank();

        vm.warp(block.timestamp + 15 days);
        vm.prank(alice);
        plain.depositStable(10e6);
        assertEq(usdg.balanceOf(stranger), 0, "no tariff to settle");
    }

    // -------------------------------------------------------------
    // the margin sale: the minimum, penalty-free, never blocking
    // -------------------------------------------------------------

    function testMarginSale_CoversDeficit() public {
        _fill(5e18, 0); // asset only
        vm.warp(block.timestamp + 30 days); // a full month due

        vm.prank(alice);
        vault.withdrawAll();

        assertEq(usdg.balanceOf(address(dutyExec)), D, "the sale covered the deficit exactly");
        // sold: D stables-wei worth of asset = D x 1e20 / price = 0.0015 TSLA
        assertEq(stock.balanceOf(alice), 1000e18 - (D * 1e20 / PRICE), "the client keeps the asset");
        assertEq(stock.balanceOf(address(vault)), 0);
    }

    function testMarginSale_Failing_NeverBlocksExit() public {
        _fill(5e18, 0);
        vm.warp(block.timestamp + 30 days);
        adapter.setSpread(3000); // a thin moment: fills 30% below the quote

        vm.prank(alice);
        vault.withdrawAll(); // must NOT revert - the exit always works

        assertEq(usdg.balanceOf(address(dutyExec)), 0, "nothing could be collected");
        assertEq(stock.balanceOf(alice), 5e18 + (1000e18 - 5e18), "the client leaves with everything");
        assertEq(vault.dutyDebtOf(), 0, "the unpaid remainder is written off, not carried");
    }

    // -------------------------------------------------------------
    // the binary invoice (the executor's monthly call)
    // -------------------------------------------------------------

    function testGuardDuty_Stage0_FromStable() public {
        _fill(0, 10e6);
        vm.warp(block.timestamp + 40 days); // capped at one month

        vm.expectEmit(true, false, false, true);
        emit DutyCollected(D);
        vm.prank(address(dutyExec));
        (uint8 stage, uint256 collected) = vault.guardDuty();

        assertEq(stage, 0);
        assertEq(collected, D);
        assertEq(usdg.balanceOf(address(dutyExec)), D);
        assertEq(vault.dutyDebtOf(), 0, "settled in full - no remainder exists");
    }

    function testGuardDuty_Stage1_MarginSale() public {
        _fill(5e18, 0);
        vm.warp(block.timestamp + 30 days);

        vm.prank(address(dutyExec));
        (uint8 stage, uint256 collected) = vault.guardDuty();

        assertEq(uint8(stage), 1, "the minimum was sold to cover the month");
        assertEq(collected, D);
        assertEq(usdg.balanceOf(address(dutyExec)), D);
    }

    function testGuardDuty_Stage2_StopDebtStands() public {
        _fill(0, 0); // nothing to take
        vm.warp(block.timestamp + 30 days);
        uint256 settleBefore = vault.lastDutySettle();

        vm.prank(address(dutyExec));
        (uint8 stage, uint256 collected) = vault.guardDuty();

        assertEq(uint8(stage), 2, "binary: nothing partial");
        assertEq(collected, 0);
        assertEq(vault.lastDutySettle(), settleBefore, "the debt stands (capped) until the retry");
        assertEq(usdg.balanceOf(address(dutyExec)), 0);
    }

    function testGuardDuty_OnlyExecutor() public {
        vm.prank(stranger);
        vm.expectRevert(GuardVault.NotExecutor.selector);
        vault.guardDuty();
    }

    // -------------------------------------------------------------
    // the pocket: the floor trading never spends
    // -------------------------------------------------------------

    function testPocket_RebuyNeverSpendsReserve() public {
        _fill(0, 1_500_000); // $1.5: $1 pocket, $0.5 tradable

        vm.prank(address(dutyExec));
        (, uint256 out) = vault.guardRebuy(5000, 1000); // target 50% ± 10%

        // desired asset value = tradable(500_000) x 50% = 250_000
        assertApproxEqAbs(out, 250_000 * 1e20 / PRICE, 2, "bought with TRADABLE stable only, not the pocket");
        assertEq(usdg.balanceOf(address(vault)), 1_500_000 - 250_000, "the floor is intact");
    }

    function testPocket_TrimCountsTradableOnly() public {
        _fill(5e18, 2_000_000); // asset $500, stable $2, pocket $1

        vm.prank(address(dutyExec));
        (uint256 inAmt,) = vault.guardTrim(5000, 1000);

        // tradable total = 500e6 + 1e6; desired asset value = 50% of it
        // sell = 500e6 − 250.5e6 = 249.5e6 stables-wei of asset
        uint256 expectedIn = (500_000_000 - (501_000_000 * 5000 / 10_000)) * 1e20 / PRICE;
        assertApproxEqAbs(inAmt, expectedIn, 2, "the share ladder runs on tradable capital");
    }
}

/// @dev The executor side of the invoice: the brain's GUARD_INVOICE
///      item lands as guardDuty(); stage 2 stops the safe with a cry,
///      any later delivery retries first - a topped-up safe heals
///      itself and the paused item proceeds.
contract GuardDutyExecutorTest is Test {
    address asset = makeAddr("tsla");
    address usdg = makeAddr("usdg");
    address rulesEngine = makeAddr("rulesEngine");
    address proxy = makeAddr("proxy");
    address feedAddr = makeAddr("feed");

    AssetVault vault;
    GasVault fund;
    Executor executor;
    DoorStub door;
    MockGuardVault guardVault;
    MockFeed feed;

    uint8 constant TRIM = 1;
    uint8 constant INVOICE = 7;

    event GuardActed(uint8 indexed kind, address indexed asset, uint256 price, uint256 amountIn, uint256 amountOut);
    event GuardSkipped(uint8 indexed kind, address indexed feed, address indexed asset, uint8 reason);
    event DutyPaid(address indexed vault, uint256 collected);
    event DutyStopped(address indexed vault);

    function setUp() public {
        address alice = makeAddr("alice");
        vm.startPrank(alice);
        vault = new AssetVault();
        fund = new GasVault();
        executor = new Executor(rulesEngine, IPayable(payable(proxy)), IExecutorVault(address(vault)), fund);
        vault.setGasVault(fund);
        vault.authorizeExecutor(address(executor));
        fund.authorizeExecutor(address(executor));
        guardVault = new MockGuardVault(asset, usdg);
        feed = new MockFeed();
        door = new DoorStub();
        door.admit(address(guardVault));
        executor.setGuardFactory(address(door));
        executor.setGuardStaleness(900);
        executor.setDutyTariff(150_000);
        vm.stopPrank();
        vm.deal(alice, 10 ether);
        vm.warp(10_000);
    }

    function _items(GuardItem[] memory items) internal {
        vm.prank(proxy);
        executor.guardAction(rulesEngine, address(feed), asset, 77, items);
    }

    function testInvoice_Stage0_PaidNotBilled() public {
        feed.setRound(100e8, block.timestamp);
        guardVault.setDutyResult(0, 150_000);

        GuardItem[] memory items = new GuardItem[](1);
        items[0] = GuardItem({vault: address(guardVault), kind: INVOICE, param: 0, param2: 0, bound: 0});

        vm.expectEmit(true, false, false, true);
        emit DutyPaid(address(guardVault), 150_000);
        _items(items);

        assertEq(executor.paidUntil(address(guardVault)), block.timestamp + 30 days, "the vitrine's paid-until");
        assertFalse(executor.dutyStopped(address(guardVault)));
        assertEq(guardVault.billedTotal(), 0, "the invoice itself is never billed");
    }

    function testInvoice_Stage2_StopsWithCry() public {
        feed.setRound(100e8, block.timestamp);
        guardVault.setDutyResult(2, 0);

        GuardItem[] memory items = new GuardItem[](1);
        items[0] = GuardItem({vault: address(guardVault), kind: INVOICE, param: 0, param2: 0, bound: 0});

        vm.expectEmit(true, false, false, true);
        emit DutyStopped(address(guardVault));
        _items(items);

        assertTrue(executor.dutyStopped(address(guardVault)), "the service stopped");
    }

    function testStopped_ItemsSkip_ThenHealOnRetry() public {
        feed.setRound(100e8, block.timestamp);
        guardVault.setDutyResult(2, 0);
        GuardItem[] memory items = new GuardItem[](1);
        items[0] = GuardItem({vault: address(guardVault), kind: INVOICE, param: 0, param2: 0, bound: 0});
        _items(items); // stopped

        // while stopped: items skip loudly with the DUTY reason
        items[0] = GuardItem({vault: address(guardVault), kind: TRIM, param: 5000, param2: 1000, bound: 0});
        vm.expectEmit(true, true, true, true);
        emit GuardSkipped(TRIM, address(feed), asset, 7); // GUARD_SKIP_DUTY
        _items(items);
        assertEq(guardVault.lastTrimTargetBps(), 0, "no action while stopped");

        // the client topped up: the NEXT delivery retries the duty first
        guardVault.setDutyResult(0, 150_000);
        guardVault.setSwapResults(1e18, 900e6, 0, 0, 0, 0);
        vm.expectEmit(true, false, false, true);
        emit DutyPaid(address(guardVault), 150_000);
        _items(items);
        assertEq(guardVault.lastTrimTargetBps(), 5000, "healed: the paused item proceeded");
        assertFalse(executor.dutyStopped(address(guardVault)));
    }
}

/// @dev The brain's duty calendar (ADR-DUTY §4): the cron patrol fires
///      the GUARD_INVOICE batch 30 days after each arming, only on a
///      LIVE feed (a blind tape never bills).
contract GuardDutyBrainTest is Test {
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
    uint64 constant MAX_STALE = 900;
    uint64 constant GUARD_COOLDOWN = 1 hours;

    uint8 constant INVOICE = 7;

    OmniMockSystem sys;
    RulesEngine engine;
    address origin = makeAddr("origin");
    address executor = makeAddr("executor");
    address feed = makeAddr("tslaFeed");
    address asset = makeAddr("tsla");
    address vault = makeAddr("guardVault");
    address client = makeAddr("client");
    uint256 blockN = 1000;

    function setUp() public {
        OmniMockSystem impl = new OmniMockSystem();
        vm.etch(OMNI_SYSTEM, address(impl).code);
        sys = OmniMockSystem(payable(OMNI_SYSTEM));

        engine = new RulesEngine();
        engine.initialize(origin, SOURCE_CHAIN, RATE_CHANGE_TOPIC, executor, DEST_CHAIN, COOLDOWN);
        engine.setExecutor(GUARD_CHAIN, executor);
        vm.warp(COOLDOWN);
    }

    function _arm() internal {
        RulesEngine.GuardPolicy memory p;
        p.chainId = GUARD_CHAIN;
        p.feed = feed;
        p.asset = asset;
        p.vault = vault;
        p.client = client;
        p.level = 1;
        p.destChainId = GUARD_CHAIN;
        p.entryRef = ENTRY;
        p.warnBps = WARN;
        p.midBps = MID;
        p.hardBps = HARD;
        p.targetBps = TARGET;
        p.bandBps = BAND;
        p.maxStaleSec = MAX_STALE;
        p.cooldown = GUARD_COOLDOWN;
        engine.setGuardRule(p);
    }

    function _feedEvent(uint256 price, uint256 updatedAt, uint256 blockNumber) internal {
        vm.prank(OMNI_SYSTEM);
        engine.react(
            IReactive.LogRecord({
                chainId: GUARD_CHAIN,
                contractAddress: feed,
                topic0: ANSWER_UPDATED,
                topic1: 0,
                topic2: 0,
                topic3: 0,
                data: abi.encode(int256(price), uint256(1), uint256(updatedAt)),
                blockNumber: blockNumber,
                opCode: 0,
                blockHash: 0,
                txHash: 0,
                logIndex: 0
            })
        );
    }

    function _cron(uint256 blockNumber) internal {
        vm.prank(OMNI_SYSTEM);
        engine.react(
            IReactive.LogRecord({
                chainId: SOURCE_CHAIN,
                contractAddress: origin,
                topic0: RATE_CHANGE_TOPIC,
                topic1: 0,
                topic2: 0,
                topic3: 0,
                data: "",
                blockNumber: blockNumber,
                opCode: 0,
                blockHash: 0,
                txHash: 0,
                logIndex: 0
            })
        );
    }

    function _invoiceBatch(uint256 blk, uint256 n) internal view returns (bytes memory) {
        GuardItem[] memory items = new GuardItem[](n);
        for (uint256 i = 0; i < n; i++) {
            items[i] = GuardItem({vault: vault, kind: INVOICE, param: 0, param2: 0, bound: 0});
        }
        return abi.encodeWithSignature(
            "guardAction(address,address,address,uint256,(address,uint8,uint256,uint256,uint256)[])",
            address(0),
            feed,
            asset,
            blk,
            items
        );
    }

    function _hasRequest(bytes memory payload) internal view returns (bool) {
        uint256 n = sys.callbackCount();
        for (uint256 i = 0; i < n; i++) {
            (,, uint64 gasLimit, bytes memory p, address requester) = sys.callbackRequests(i);
            if (
                keccak256(p) == keccak256(payload) && requester == address(engine)
                    && gasLimit == engine.CALLBACK_GAS_LIMIT()
            ) {
                return true;
            }
        }
        return false;
    }

    function testDuty_CalendarFiresAfter30Days() public {
        _arm();
        uint256 armedAt = block.timestamp;
        _feedEvent(100e8, block.timestamp, ++blockN);

        vm.warp(armedAt + 30 days + 1 hours); // a month has passed
        _feedEvent(100e8, block.timestamp, ++blockN); // the tape is live NOW
        uint256 blk = ++blockN;
        _cron(blk);

        assertTrue(_hasRequest(_invoiceBatch(block.number, 1)), "the cron fired the monthly invoice batch");
        assertEq(engine.guardLastDutyOf(GUARD_CHAIN, feed, vault), block.timestamp, "the calendar advanced");
    }

    function testDuty_NotBefore30Days() public {
        _arm();
        _feedEvent(100e8, block.timestamp, ++blockN);

        vm.warp(block.timestamp + 29 days);
        _feedEvent(100e8, block.timestamp, ++blockN); // live tape, short month
        uint256 blk = ++blockN;
        _cron(blk);
        assertFalse(_hasRequest(_invoiceBatch(block.number, 1)), "no invoice before the month is up");
        assertEq(engine.guardLastDutyOf(GUARD_CHAIN, feed, vault), COOLDOWN, "the calendar did not advance");
    }

    function testDuty_BlindFeed_NoInvoice() public {
        _arm();
        _feedEvent(100e8, block.timestamp, ++blockN); // live once...

        vm.warp(block.timestamp + 31 days); // ...then the tape went blind
        uint256 blk = ++blockN;
        _cron(blk); // the staleness PAUSE and the patrol still fire - fine
        assertFalse(_hasRequest(_invoiceBatch(block.number, 1)), "a blind tape never bills");
    }

    function testDuty_TwoClients_OneBatch() public {
        _arm();
        address vaultB = makeAddr("guardVaultB");
        address clientB = makeAddr("clientB");
        RulesEngine.GuardPolicy memory pB;
        pB.chainId = GUARD_CHAIN;
        pB.feed = feed;
        pB.asset = asset;
        pB.vault = vaultB;
        pB.client = clientB;
        pB.level = 1;
        pB.destChainId = GUARD_CHAIN;
        pB.entryRef = ENTRY;
        pB.warnBps = WARN;
        pB.midBps = MID;
        pB.hardBps = HARD;
        pB.targetBps = TARGET;
        pB.bandBps = BAND;
        pB.maxStaleSec = MAX_STALE;
        pB.cooldown = GUARD_COOLDOWN;
        engine.setGuardRule(pB);
        _feedEvent(100e8, block.timestamp, ++blockN);

        vm.warp(block.timestamp + 30 days + 1 hours);
        _feedEvent(100e8, block.timestamp, ++blockN); // the tape is live NOW
        uint256 blk = ++blockN;
        _cron(blk);

        // two clients on one feed: one batch, two items (chunked ≤3)
        GuardItem[] memory items = new GuardItem[](2);
        items[0] = GuardItem({vault: vault, kind: INVOICE, param: 0, param2: 0, bound: 0});
        items[1] = GuardItem({vault: vaultB, kind: INVOICE, param: 0, param2: 0, bound: 0});
        bytes memory payload = abi.encodeWithSignature(
            "guardAction(address,address,address,uint256,(address,uint8,uint256,uint256,uint256)[])",
            address(0),
            feed,
            asset,
            block.number,
            items
        );
        assertTrue(_hasRequest(payload), "both invoices ride one batch");
    }
}

/// @dev The door boundary stub (same as GuardRules.t.sol).
contract DoorStub {
    mapping(address => bool) public vaultKnown;

    function admit(address vault) external {
        vaultKnown[vault] = true;
    }
}
