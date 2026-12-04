// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {RefuelConverter} from "../src/RefuelConverter.sol";
import {OmniMockSystem} from "./mocks/OmniMockSystem.sol";
import {IReactive} from "reactive-lib-omni/interfaces/IReactive.sol";

/// @dev The refuel converter: the horizon ear, the level gate, the
///      duplicate-tick cooldown, the buyer order shape.
contract RefuelConverterTest is Test {
    address internal constant OMNI_SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant T_HORIZON = uint256(keccak256("HorizonAlert(uint256,uint256,uint256,uint8)"));

    OmniMockSystem sys;
    RefuelConverter converter;
    address buyer = makeAddr("buyer"); // a plain address: the converter only orders it
    address depot = makeAddr("depot");
    address stranger = makeAddr("stranger");
    uint256 constant DEST = 8453;

    function setUp() public {
        vm.warp(20_500 days); // a real-world clock (Dec 2026)
        OmniMockSystem impl = new OmniMockSystem();
        vm.etch(OMNI_SYSTEM, address(impl).code);
        sys = OmniMockSystem(payable(OMNI_SYSTEM));
        converter = new RefuelConverter(buyer, DEST, depot);
        vm.prank(address(this));
        converter.init();
    }

    /// @dev A HorizonAlert log record (all four fields ride the data).
    function _horizon(uint256 blockNumber, uint8 level) internal view returns (IReactive.LogRecord memory) {
        return IReactive.LogRecord({
            chainId: 1597,
            contractAddress: depot,
            topic0: T_HORIZON,
            topic1: 0,
            topic2: 0,
            topic3: 0,
            data: abi.encode(uint256(10), uint256(7), uint256(3), level), // days, balance, burn, level
            blockNumber: blockNumber,
            opCode: 0,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function test_Init_SubscribesTheHorizonEarOnce() public {
        assertEq(sys.subscriptionCount(), 1, "one ear");
        vm.prank(address(this));
        vm.expectRevert();
        converter.init();
    }

    function test_React_OnlySystem() public {
        vm.prank(stranger);
        vm.expectRevert();
        converter.react(_horizon(1, 3));
    }

    function test_React_HighLevel_OrdersTheBuyer() public {
        vm.prank(OMNI_SYSTEM);
        vm.expectEmit(true, true, true, true);
        emit RefuelOrdered(7, 3);
        converter.react(_horizon(1, 3));
        assertEq(sys.callbackCount(), 1, "one order");
        (uint256 chain, address recipient, uint64 gasLimit, bytes memory payload,) = sys.callbackRequests(0);
        assertEq(chain, DEST, "the callback goes to Base");
        assertEq(recipient, buyer);
        assertEq(gasLimit, 700_000);
        // onRefuel(address) with the rvm slot at address(0)
        assertEq(payload, abi.encodeWithSignature("onRefuel(address)", address(0)));
    }

    function test_React_BelowTrigger_NoOrder() public {
        vm.prank(OMNI_SYSTEM);
        converter.react(_horizon(1, 2)); // the default trigger is level 3
        assertEq(sys.callbackCount(), 0, "level 2 = <15 days: the depot is fine");
    }

    function test_React_DuplicateBlock_PaidOnceIgnoredAfter() public {
        vm.prank(OMNI_SYSTEM);
        converter.react(_horizon(7, 3));
        vm.prank(OMNI_SYSTEM);
        converter.react(_horizon(7, 3));
        assertEq(sys.callbackCount(), 1);
    }

    function test_React_CooldownKillsRepeatsWhileLevelHolds() public {
        vm.prank(OMNI_SYSTEM);
        converter.react(_horizon(7, 3));
        vm.warp(block.timestamp + 3 hours); // the depot repeats every patrol tick
        vm.prank(OMNI_SYSTEM);
        converter.react(_horizon(9, 3));
        assertEq(sys.callbackCount(), 1, "still inside the 12h window");
        vm.warp(block.timestamp + 12 hours);
        vm.prank(OMNI_SYSTEM);
        converter.react(_horizon(11, 3));
        assertEq(sys.callbackCount(), 2, "the window passed: order again");
    }

    function test_SetTriggerLevel_OwnerOnly() public {
        vm.prank(stranger);
        vm.expectRevert();
        converter.setTriggerLevel(2);
        vm.prank(address(this));
        converter.setTriggerLevel(1);
        vm.prank(OMNI_SYSTEM);
        converter.react(_horizon(13, 1));
        assertEq(sys.callbackCount(), 1, "level 1 now fires");
    }

    function test_Decommission_Unsubscribes() public {
        vm.prank(address(this));
        converter.decommission();
        assertEq(sys.subscriptionCount(), 0);
    }

    event RefuelOrdered(uint256 depotBalance, uint8 level);
}

contract AnswerUpdatedTopicSeamTest is Test {
    /// @dev The seam lesson, applied to the price ear: the brain's
    ///      ANSWER_UPDATED_TOPIC must equal the CANONICAL keccak of the
    ///      declared 3-arg signature — one lost hex character in a
    ///      hand-copied constant silently muted the whole feed ear
    ///      (found live 04.12: lastUpdateTs==0 forever).
    function test_Seam_AnswerUpdatedTopicIsCanonical() public pure {
        bytes32 k = keccak256(bytes("AnswerUpdated(int256,uint256,uint256)"));
        assertEq(
            uint256(k),
            0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f,
            "the canonical AnswerUpdated topic0 (the live 04.12 logs)"
        );
    }
}
