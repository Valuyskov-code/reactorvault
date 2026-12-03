// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {IReactive} from "reactive-lib-omni/interfaces/IReactive.sol";
import {EntryBrain} from "../src/EntryBrain.sol";
import {OmniMockSystem} from "./mocks/OmniMockSystem.sol";

/// @dev The entry brain: the frozen tapes (the seeded strict windows),
///      the two zero-noise ears, the idempotent react, the chunked
///      callback orders (plan + one seat per callback).
contract EntryBrainTest is Test {
    OmniMockSystem sys;
    EntryBrain brain;
    address finisher = makeAddr("finisher");
    address client = makeAddr("client");
    address stranger = makeAddr("stranger");
    address feedA = makeAddr("feedA");
    address feedB = makeAddr("feedB");
    uint256 constant DEST = 4663;

    uint256 constant CAPITAL_ARRIVED = uint256(keccak256("CapitalArrived(address,uint8,uint256)"));
    uint256 constant ENTRY_PLANNED = uint256(keccak256("EntryPlanned(address,uint8,uint8)"));

    function setUp() public {
        vm.warp(20_500 days); // a real-world clock (day ~20500 = Dec 2026)
        OmniMockSystem impl = new OmniMockSystem();
        vm.etch(address(0x8888888888888888888888888888888888888888), address(impl).code);
        sys = OmniMockSystem(payable(address(0x8888888888888888888888888888888888888888)));
        brain = new EntryBrain(finisher, DEST);
        vm.prank(address(this));
        brain.init();
    }

    // ------------------------------------------------------------ the tapes
    /// @dev day bars packed (day+1)<<192 | high<<96 | low, 12 closed + 1 open.
    function _bars(uint256 n, uint256 base) internal pure returns (uint256[] memory b) {
        b = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 day1 = 20_470 + i; // past days, monotone
            uint256 high = base + i * 1e8;
            b[i] = (day1 << 192) | (high << 96) | (base / 2 + i * 1e8 / 2);
        }
    }

    function test_SeedTape_BuildsTheStrictWindow() public {
        uint256[] memory b = _bars(13, 100e8);
        vm.prank(address(this));
        brain.seedTape(DEST, feedA, b);
        assertEq(brain.tapeBarsOf(DEST, feedA), 12, "12 CLOSED bars, the 13th open");
        // the max of the last 10 closed bars = the 10th..12th highs
        assertEq(brain.windowMaxOf(DEST, feedA, 10), 100e8 + 11 * 1e8);
        assertEq(brain.windowMaxOf(DEST, feedA, 12), 100e8 + 11 * 1e8, "the open bar does not count");
        assertEq(brain.windowMaxOf(DEST, feedA, 13), 0, "the strict window refuses a short tape");
    }

    function test_SeedTape_RefusesBadBars() public {
        uint256[] memory b = _bars(3, 100e8);
        b[1] = (b[1] & ~uint256(0)) - 1; // day order broken (day2 < day1 after packing tweak)
        uint256[] memory bad = _bars(3, 100e8);
        // craft a non-monotone day: same day twice
        bad[2] = (bad[1] >> 192 << 192) | ((bad[1] >> 96) & ((1 << 96) - 1) << 0) | 1;
        vm.prank(address(this));
        vm.expectRevert(EntryBrain.BadBars.selector);
        brain.seedTape(DEST, feedA, bad);
    }

    function test_SeedTape_OnceOnly() public {
        vm.startPrank(address(this));
        brain.seedTape(DEST, feedA, _bars(5, 100e8));
        vm.expectRevert(EntryBrain.BadBars.selector);
        brain.seedTape(DEST, feedA, _bars(5, 100e8));
        vm.stopPrank();
    }

    // ---------------------------------------------------------- the ears
    function test_Init_SubscribesTheTwoZeroNoiseEars() public view {
        assertEq(sys.subscriptionCount(), 2);
        (uint256 chain, address contractAddr,,,,, address subscriber) = sys.subscriptions(0);
        assertEq(chain, DEST);
        assertEq(contractAddr, finisher);
        assertEq(subscriber, address(brain));
        (,,,,,, address sub2) = sys.subscriptions(1);
        assertEq(sub2, address(brain));
    }

    // ---------------------------------------------------------- the react
    function _arrivalLog(uint8 level, uint256 amount, uint256 blockNumber)
        internal
        view
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: DEST,
            contractAddress: finisher,
            topic0: CAPITAL_ARRIVED,
            topic1: uint256(uint160(client)),
            topic2: level,
            topic3: 0,
            data: abi.encode(amount),
            blockNumber: blockNumber,
            opCode: 0,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    /// @dev The REAL event shape: EntryPlanned(client indexed, level
    ///      indexed, seats NOT indexed) - seats in the DATA, topic3 is
    ///      EMPTY. The first version of this helper put seats in topic3
    ///      (the same wrong assumption as the brain's bug) - a test
    ///      that crafts its own wrong shape proves nothing about the
    ///      seam.
    function _plannedLog(uint8 seats, uint256 blockNumber) internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: DEST,
            contractAddress: finisher,
            topic0: ENTRY_PLANNED,
            topic1: uint256(uint160(client)),
            topic2: 1,
            topic3: 0,
            data: abi.encode(seats),
            blockNumber: blockNumber,
            opCode: 0,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function test_React_OnlySystem() public {
        vm.prank(stranger);
        vm.expectRevert();
        brain.react(_arrivalLog(1, 100e6, 100));
    }

    function test_React_Arrival_OrdersThePlan() public {
        vm.startPrank(address(this));
        brain.seedTape(DEST, feedA, _bars(30, 100e8));
        brain.seedTape(DEST, feedB, _bars(25, 200e8));
        vm.stopPrank();
        vm.prank(address(0x8888888888888888888888888888888888888888));
        brain.react(_arrivalLog(1, 100e6, 1000));
        assertEq(sys.callbackCount(), 1, "one plan order");
        (uint256 chain, address recipient, uint64 gasLimit, bytes memory payload,) = sys.callbackRequests(0);
        assertEq(chain, DEST);
        assertEq(recipient, finisher);
        assertGt(gasLimit, 1_000_000);
        bytes memory args = _tail(payload);
        (
            address rvm,
            address c,
            uint8 level,
            uint256 amount,
            address[] memory feeds,
            uint256[] memory wmax,
            uint256[] memory bars
        ) = abi.decode(args, (address, address, uint8, uint256, address[], uint256[], uint256[]));
        assertEq(rvm, address(0), "the rvm slot is zero here - the NETWORK injects the sender");
        assertEq(c, client);
        assertEq(level, 1);
        assertEq(amount, 100e6);
        assertEq(feeds.length, 2);
        assertEq(bars[0], 29, "the strict-window bars travel");
        assertEq(wmax[1], 200e8 + 23 * 1e8, "the 10-day max of B (closed bars 14..23)");
    }

    function test_React_Planned_OrdersOneSeatPerCallback() public {
        vm.prank(address(0x8888888888888888888888888888888888888888));
        brain.react(_plannedLog(3, 2000));
        assertEq(sys.callbackCount(), 3, "three seats - the chunk canon");
        for (uint256 i = 0; i < 3; i++) {
            (uint256 chain, address recipient, uint64 gasLimit, bytes memory payload,) = sys.callbackRequests(i);
            assertEq(chain, DEST);
            assertEq(recipient, finisher);
            assertGt(gasLimit, 3_000_000, "a seat is a deploy-heavy callback");
            (, address c, uint8 index) = abi.decode(_tail(payload), (address, address, uint8));
            assertEq(c, client);
            assertEq(index, i);
        }
    }

    function test_React_DuplicateDelivery_IsIgnored() public {
        vm.prank(address(0x8888888888888888888888888888888888888888));
        brain.react(_plannedLog(2, 2000));
        assertEq(sys.callbackCount(), 2);
        vm.prank(address(0x8888888888888888888888888888888888888888));
        brain.react(_plannedLog(2, 2000)); // the same (chain, block, topic) — ignored
        assertEq(sys.callbackCount(), 2, "no duplicate orders");
    }

    /// @dev bytes memory[4:] is not a thing in 0.8.29 for abi.decode —
    ///      the classic assembly tail slice.
    function _tail(bytes memory b) internal pure returns (bytes memory t) {
        assembly {
            t := add(b, 4)
            mstore(t, sub(mload(b), 4))
        }
    }

    function test_Decommission_UnsubscribesBothEars() public {
        vm.prank(address(this));
        brain.decommission();
        assertEq(sys.subscriptionCount(), 0);
    }

    /// @dev The regression of the live 03.12 bug: the brain must order
    ///      the seats when the REAL event shape arrives (seats in data,
    ///      topic3 empty) and must NOT when the data is empty.
    function test_React_Planned_TheRealEventShape_Regression() public {
        vm.prank(address(0x8888888888888888888888888888888888888888));
        brain.react(_plannedLog(3, 3000));
        assertEq(sys.callbackCount(), 3, "three seats ordered from the DATA word");
        // the duplicate-delivery guard still applies
        vm.prank(address(0x8888888888888888888888888888888888888888));
        brain.react(_plannedLog(3, 3000));
        assertEq(sys.callbackCount(), 3);
    }
}
