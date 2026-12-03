// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {Executor, IExecutorVault} from "../src/Executor.sol";
import {AssetVault} from "../src/AssetVault.sol";
import {GasVault} from "../src/GasVault.sol";
import {GuardVault} from "../src/GuardVault.sol";
import {GuardSafeFactory} from "../src/GuardSafeFactory.sol";
import {GuardItem} from "../src/IGuardVault.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";

/// @dev The full vertical slice: the client walks through the DOOR
///      (factory) → executor (guardAction: verify NOW) → GuardVault
///      (HOW MUCH: real share math) → swap adapter — the same wiring
///      the 4663 deploy will use, on mocks of the chain pieces only
///      (tokens/feed/AMM). The door IS the registry: the admission
///      the executor checks at action time comes from the factory,
///      not a push registration. The brain's WHEN is covered by
///      GuardBrainTest; this pins the money path.
contract GuardIntegrationTest is Test {
    MockERC20 stock; // 18 dec
    MockERC20 usdg; // 6 dec
    MockFeed feed; // 8 dec
    MockSwapAdapter adapter;
    GuardVault guardVault;
    GuardSafeFactory factory;
    AssetVault vault; // the pool-family safe (constructor's first)
    GasVault fund;
    Executor executor;

    address alice = makeAddr("alice"); // owner of the guard safe
    address bob = makeAddr("bob"); // deployer of the executor family
    address rulesEngine = makeAddr("rulesEngine");
    address proxy = makeAddr("proxy");
    address feedAddr; // the Chainlink emitter id in messages

    uint256 constant PRICE = 100e8;
    uint64 constant WARN = 500;
    uint64 constant MID = 1000;
    uint64 constant HARD = 2000;
    uint64 constant TARGET = 5000;
    uint64 constant BAND = 1000;

    uint8 constant TRIM = 1;
    uint8 constant EXIT = 2;
    uint8 constant PAUSE = 4;
    uint8 constant RESUME = 5;

    event GuardActed(uint8 indexed kind, address indexed asset, uint256 price, uint256 amountIn, uint256 amountOut);
    event GuardSkipped(uint8 indexed kind, address indexed feed, address indexed asset, uint8 reason);

    function setUp() public {
        stock = new MockERC20("TSLA", 18);
        usdg = new MockERC20("USDG", 6);
        feed = new MockFeed();
        adapter = new MockSwapAdapter(address(stock), address(usdg), PRICE);
        feedAddr = address(feed);

        vm.startPrank(bob);
        vault = new AssetVault();
        fund = new GasVault();
        executor = new Executor(rulesEngine, IPayable(payable(proxy)), IExecutorVault(address(vault)), fund);
        executor.setDutyTariff(150_000); // ADR-DUTY
        vault.setGasVault(fund);
        vault.authorizeExecutor(address(executor));
        fund.authorizeExecutor(address(executor));

        // the door (a real factory; its v4 adapter constructor is
        // call-free — the money path below swaps in the mock AMM)
        factory = new GuardSafeFactory(address(executor), address(usdg), makeAddr("pm"), makeAddr("quoter"));
        factory.setSpectrumAsset(address(stock), feedAddr, 3000, 60, true, 1);
        factory.setRiskLevel(1, WARN, MID, HARD, TARGET, BAND, 1 hours, 900, 48);
        // the door IS the registry: the executor asks it at action time
        executor.setGuardFactory(address(factory));
        executor.setGuardStaleness(900);
        // stable-denominated per-action fee for the guard vertical
        executor.setFeeTariff(500_000, 0.02 ether);
        vm.stopPrank();

        stock.mint(alice, 1000e18);
        usdg.mint(alice, 100_000e6);
        stock.mint(address(adapter), 1000e18);
        usdg.mint(address(adapter), 100_000e6);
        vm.warp(10_000); // timestamp sanity: local chains start at 1
        feed.setRound(int256(PRICE), block.timestamp); // fresh AFTER the warp

        // alice walks through the door like a real client
        vm.prank(alice);
        guardVault = GuardVault(factory.createGuardSafe(address(stock), 1));
        // unit-test AMM: the client rewires the door's v4 adapter to the mock
        vm.prank(alice);
        guardVault.setSwapAdapter(address(adapter));

        vm.startPrank(alice);
        stock.approve(address(guardVault), 10e18);
        usdg.approve(address(guardVault), 300e6);
        guardVault.depositAsset(10e18);
        guardVault.depositStable(300e6);
        vm.stopPrank();
        // share now ≈ 76.9%: outside the 40..60% band
    }

    function _guard(uint8 kind, uint256 param, uint256 param2, uint256 bound) internal {
        _guardOn(address(guardVault), kind, param, param2, bound);
    }

    function _guardOn(address vault, uint8 kind, uint256 param, uint256 param2, uint256 bound) internal {
        GuardItem[] memory items = new GuardItem[](1);
        items[0] = GuardItem({vault: vault, kind: kind, param: param, param2: param2, bound: bound});
        vm.prank(proxy);
        // the wire is flat: sender first (the network substitution slot)
        executor.guardAction(rulesEngine, feedAddr, address(stock), 77, items);
    }

    function testTrim_FullMoneyPath() public {
        vm.expectEmit(true, true, false, true);
        emit GuardActed(TRIM, address(stock), PRICE, 3_506_100_000_000_000_000, 350_610_000);
        _guard(TRIM, TARGET, BAND, 0);

        // the safe is back at the target share of TRADABLE capital
        // (the $1.22 pocket floor is prepaid service money, ADR-DUTY)
        assertEq(guardVault.assetBalance(), 6_493_900_000_000_000_000, "share restored");
        assertEq(guardVault.stableBalance(), 650_610_000);
        // pay-on-delivery (ADR-GAS): the served action ACCRUED the fee;
        // settlement rides the next cash event (the AssetVault pattern)
        assertEq(guardVault.accruedFees(), 500_000, "fee accrued at the served action");
        assertEq(executor.feesBilled(), 500_000);

        vm.startPrank(alice);
        usdg.approve(address(guardVault), 1e6);
        guardVault.depositStable(1e6); // any cash event settles
        vm.stopPrank();
        assertEq(usdg.balanceOf(address(executor)), 500_000, "settled at the next cash event");
    }

    /// The door is the ONLY admission: a perfectly functional vault
    /// the door never made is refused loudly — no swap, no fee, the
    /// rest of the batch unaffected (the brain's vault list is not
    /// a license to act).
    function testStrangerVault_DoorRefuses() public {
        vm.prank(alice);
        GuardVault stranger = new GuardVault(
            address(stock), address(usdg), feedAddr, address(adapter), address(executor), address(0), 0, address(0)
        );
        vm.startPrank(alice);
        stock.approve(address(stranger), 10e18);
        usdg.approve(address(stranger), 300e6);
        stranger.depositAsset(10e18);
        stranger.depositStable(300e6);
        vm.stopPrank();

        vm.expectEmit(true, true, false, true);
        emit GuardSkipped(TRIM, feedAddr, address(stock), 4); // GUARD_SKIP_VAULT
        _guardOn(address(stranger), TRIM, TARGET, BAND, 0);

        assertEq(stranger.assetBalance(), 10e18, "not the door's: untouched");
        assertEq(executor.feesBilled(), 0, "a refused item is not billed");
    }

    /// The unwired door (zero) is the guard kill-switch: every vault
    /// item skips; the batch itself never reverts.
    function testDoorUnwired_EverythingSkips() public {
        vm.prank(bob);
        executor.setGuardFactory(address(0));

        vm.expectEmit(true, true, false, true);
        emit GuardSkipped(TRIM, feedAddr, address(stock), 4); // GUARD_SKIP_VAULT
        _guard(TRIM, TARGET, BAND, 0);

        assertEq(guardVault.assetBalance(), 10e18, "unwired door: no action");
        assertEq(executor.feesBilled(), 0, "no served action");
    }

    /// The income path END to end: fees accrue on the safe, settle at
    /// a cash event to the executor, and leave for the treasury by
    /// the owner's withdrawal — user capital untouched.
    function testFees_AccrueSettleWithdraw() public {
        _guard(TRIM, TARGET, BAND, 0);
        assertEq(guardVault.accruedFees(), 500_000, "accrued at the served action");

        vm.startPrank(alice);
        usdg.approve(address(guardVault), 1e6);
        guardVault.depositStable(1e6); // any cash event settles
        vm.stopPrank();
        assertEq(usdg.balanceOf(address(executor)), 500_000, "settled onto the executor");

        vm.prank(bob);
        executor.withdrawGuardFees(address(usdg), bob, 500_000);
        assertEq(usdg.balanceOf(bob), 500_000, "the treasury received its income");
        assertEq(usdg.balanceOf(address(executor)), 0, "nothing lingers on the executor");

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Executor.InsufficientFees.selector, 1, 0));
        executor.withdrawGuardFees(address(usdg), bob, 1);

        vm.prank(alice);
        vm.expectRevert(Executor.NotOwner.selector);
        executor.withdrawGuardFees(address(usdg), alice, 0);
    }

    function testStale_SkipIsFree() public {
        feed.setRound(int256(PRICE), block.timestamp - 5000);
        _guard(TRIM, TARGET, BAND, 0);
        assertEq(guardVault.assetBalance(), 10e18, "no swap on a stale feed");
        assertEq(guardVault.accruedFees(), 0, "a skipped check is not billed");
    }

    function testPause_BlocksThenResumes() public {
        _guard(PAUSE, 0, 0, 0);
        assertTrue(executor.guardPaused(address(stock)));
        _guard(TRIM, TARGET, BAND, 0);
        assertEq(guardVault.assetBalance(), 10e18, "paused: no action");

        _guard(RESUME, 0, 0, 0);
        assertFalse(executor.guardPaused(address(stock)));
        _guard(TRIM, TARGET, BAND, 0);
        assertEq(guardVault.assetBalance(), 6_493_900_000_000_000_000, "resumed: the trim lands");
    }

    function testExit_VerifiedBound() public {
        feed.setRound(101e8, block.timestamp); // price above the trigger
        _guard(EXIT, 10_000, 0, 100e8); // bound 100e8 < price: recovered
        assertEq(guardVault.assetBalance(), 10e18, "recovered: no exit");

        feed.setRound(99e8, block.timestamp);
        _guard(EXIT, 10_000, 0, 100e8); // price below the bound: exits
        assertEq(guardVault.assetBalance(), 0, "full exit");
        assertGt(guardVault.stableBalance(), 990e6, "stable received");
    }
}
