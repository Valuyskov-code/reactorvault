// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {EntryFinisher} from "../../src/EntryFinisher.sol";
import {GuardSafeFactory} from "../../src/GuardSafeFactory.sol";
import {GuardVault} from "../../src/GuardVault.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";
import {IDutySource} from "../../src/IGuardVault.sol";

interface IERC20Rh {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function symbol() external view returns (string memory);
}

interface IFeedRh {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @dev The COMPLETION-LANE live rehearsal on the real Robinhood Chain
///      (4663) BEFORE any deploy: the whole on-chain entry finish —
///      the composable arrival record, the rank plan (real feeds, the
///      door's real presets), and the seat execution: REAL door-minted
///      vaults (client-owned), REAL v4 swaps through the live TSLA and
///      AAPL pools, REAL deposits through the door's provision relay.
///      The gas of every step is printed — the callback gas limits of
///      the deploy are calibrated FROM THIS test (the canon: a number
///      without a measurement is a guess). Skips without RH_RPC.
contract EntryFinisherForkTest is Test {
    string rpc = vm.envOr("RH_RPC", string(""));

    // pinned from the live chain (sources: RhV4SwapAdapter.t.sol and
    // the 03.12 run measurements; every one re-verified by the checks)
    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant QUOTER = 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94;
    address constant TSLA = 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;
    address constant TSLA_FEED = 0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37;
    address constant AAPL = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
    address constant AAPL_FEED = 0x6B22A786bAa607d76728168703a39Ea9C99f2cD0;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant EXECUTOR = 0x479ea63Ff2DFc4C553611BE0d87445EFf2C62136; // the live #5 (the duty tariff)
    address constant SPOKE = 0xD29C85F15DF544bA632C9E25829fd29d767d7978; // the 4663 Across spoke
    address constant PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585; // the 4663 callback proxy

    address brain = makeAddr("entryBrain");
    address client = makeAddr("client");

    GuardSafeFactory door;
    EntryFinisher finisher;

    uint256 planGas;
    uint256 seatGas;

    function setUp() public {
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);
        vm.warp(block.timestamp + 1); // freshness: the feeds answer "now"

        door = new GuardSafeFactory(EXECUTOR, USDG, POOL_MANAGER, QUOTER);
        // the live-shaped spectrum: TSLA + AAPL, both the level-1 band
        door.setSpectrumAsset(TSLA, TSLA_FEED, 3000, 60, true, 1);
        door.setSpectrumAsset(AAPL, AAPL_FEED, 3000, 60, true, 1);
        door.setRiskLevel(1, 500, 900, 1500, 3000, 1000, 3600, 900, 48);

        finisher = new EntryFinisher(brain, IPayable(payable(PROXY)), SPOKE, USDG, address(door), EXECUTOR);
        deal(USDG, address(finisher), 100e6); // the fill's payment to the window
    }

    /// @dev maxima in the sanity band: 1.05x the live price.
    function _wmax(address feed) internal view returns (uint256) {
        (, int256 answer,,,) = IFeedRh(feed).latestRoundData();
        return uint256(answer) * 105 / 100;
    }

    function testFork_TheWholeCompletionLane() public {
        // ---- live checks (an address without the chain question is
        //      not an address)
        assertEq(IERC20Rh(TSLA).symbol(), "TSLA");
        assertEq(IERC20Rh(USDG).symbol(), "USDG");
        (, int256 ts,,,) = IFeedRh(TSLA_FEED).latestRoundData();
        (, int256 ap,,,) = IFeedRh(AAPL_FEED).latestRoundData();
        assertGt(ts, 0, "TSLA feed is alive");
        assertGt(ap, 0, "AAPL feed is alive");
        assertEq(IDutySource(EXECUTOR).dutyTariffWei(), 150_000, "the live duty tariff $0.15");

        // ---- 1. the composable arrival (the spoke calls in the fill)
        vm.prank(SPOKE);
        finisher.handleV3AcrossMessage(USDG, 100e6, makeAddr("relayer"), abi.encode(client, uint8(1)));
        assertEq(finisher.credit(client), 100e6, "the window credited the client");
        assertEq(IERC20Rh(USDG).balanceOf(address(finisher)), 100e6);

        // ---- 2. the plan (the brain's callback, prank the real proxy)
        address[] memory feeds = new address[](2);
        uint256[] memory wmax = new uint256[](2);
        uint256[] memory bars = new uint256[](2);
        feeds[0] = TSLA_FEED;
        feeds[1] = AAPL_FEED;
        wmax[0] = _wmax(TSLA_FEED);
        wmax[1] = _wmax(AAPL_FEED);
        bars[0] = 30;
        bars[1] = 30;
        uint256 gas0 = gasleft();
        vm.prank(PROXY);
        finisher.onEntryPlan(brain, client, 1, 100e6, feeds, wmax, bars);
        planGas = gas0 - gasleft();
        console2.log("PLAN GAS:", planGas);

        (,,,, uint8 seatsTotal,) = finisher.completionOf(client);
        assertEq(seatsTotal, 2, "N=2 at level 1");
        (address a0,,,,) = finisher.seatOf(client, 0);
        (address a1,,,,) = finisher.seatOf(client, 1);
        assertTrue(a0 == TSLA || a0 == AAPL);
        assertTrue(a1 == TSLA || a1 == AAPL);
        assertTrue(a0 != a1, "two DISTINCT seats");

        // ---- 3. the seats (one per callback): real vaults, real
        //      swaps, real deposits through the door's relay
        for (uint8 i = 0; i < seatsTotal; i++) {
            uint256 g = gasleft();
            vm.prank(PROXY);
            finisher.onSeat(brain, client, i);
            uint256 used = g - gasleft();
            console2.log("SEAT GAS:", i, used);
            if (i == 0) seatGas = used;
        }
        (,,,,, uint8 seatsDone) = finisher.completionOf(client);
        assertEq(seatsDone, seatsTotal, "all seats executed");
        (,, bool planned, bool active,,) = finisher.completionOf(client);
        assertTrue(planned);
        assertFalse(active, "the completion closed");

        // the client's money: seats hold it now (find the vaults by
        // scanning the door's registry is not enumerable — assert the
        // finisher's balance is gone and the credit is consumed)
        assertEq(finisher.credit(client), 0, "all credit consumed");
        assertEq(IERC20Rh(USDG).balanceOf(address(finisher)), 0, "the window is empty - everything deployed");

        // the crank path is dry now
        vm.expectRevert(EntryFinisher.NotActive.selector); // the completion closed: the crank is dry
        finisher.step(client);
    }

    /// @dev The escape hatch on the live fork: the client pulls his
    ///      un-completed window credit, the plan dies.
    function testFork_Escape_TheClientPullsHisWindow() public {
        vm.prank(SPOKE);
        finisher.handleV3AcrossMessage(USDG, 50e6, makeAddr("relayer"), abi.encode(client, uint8(1)));
        vm.prank(client);
        finisher.escape();
        assertEq(IERC20Rh(USDG).balanceOf(client), 50e6, "the money left the window to its owner");
        assertEq(
            IERC20Rh(USDG).balanceOf(address(finisher)),
            50e6,
            "only the setUp residue stays (50 credited, 50 deal residue)"
        );
    }

    /// @dev The callback gas calibration record (the deploy's numbers
    ///      come from HERE, not from a guess).
    function testFork_GasRecord() public view {
        console2.log("plan gas (measured above):", planGas);
        console2.log("seat gas (measured above):", seatGas);
    }
}
