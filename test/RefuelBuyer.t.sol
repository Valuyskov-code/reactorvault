// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {RefuelBuyer, IPoolManager} from "../src/RefuelBuyer.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockCallbackProxy} from "./mocks/MockCallbackProxy.sol";

/// @dev Mock StateView: the live slot0 of the REACT/USDC pool.
contract MockStateView {
    uint160 public sqrtP = 1881543911109891366254092364612842431;

    function getSlot0(bytes32) external view returns (uint160, int24, uint24) {
        return (sqrtP, 339677, 2048500);
    }
}

/// @dev Mock PoolManager: unlock() drives the caller's callback; swap
///      returns the packed BalanceDelta at the live-measured rate
///      (564 wREACT per USDC, the 04.12 probe's pool state); take()
///      pays the wREACT out.
contract MockPoolManager is IPoolManager {
    uint256 public rate = 564e12; // wREACT-wei per USDC-unit
    MockERC20 public wreact;
    uint256 public swapCount;
    uint256 public settledUsdc;

    constructor(MockERC20 wreact_) {
        wreact = wreact_;
    }

    function unlock(bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = msg.sender.call(abi.encodeWithSignature("unlockCallback(bytes)", data));
        require(ok, "callback failed");
        return ret;
    }

    function swap(IPoolManager.Key calldata, IPoolManager.Params calldata params, bytes calldata)
        external
        returns (int256 balanceDelta)
    {
        require(params.zeroForOne, "USDC -> wREACT direction");
        require(params.sqrtPriceLimitX96 == 4295128741, "the v4 price limit (MIN+1, not zero)");
        int256 amountSpecified = params.amountSpecified;
        require(amountSpecified < 0, "exact input");
        uint256 usdcIn = uint256(-amountSpecified);
        uint256 out = usdcIn * rate;
        swapCount += 1;
        // the v4 BalanceDelta layout (the live receipt lesson): the
        // input currency rides the HIGH half (negative: paid), the
        // output the LOW half (positive: received)
        uint256 low = out;
        uint256 high = (uint256(1) << 128) - usdcIn; // two's complement of -usdcIn
        return int256((high << 128) | low);
    }

    function sync(address) external {
        syncCount += 1;
    }

    uint256 public syncCount;

    function settle() external payable returns (uint256) {
        settledUsdc += msg.value;
        return msg.value;
    }

    function take(address, address to, uint256 amount) external {
        wreact.transfer(to, amount);
    }
}

/// @dev Mock Token Portal bridge: records the hop, demands the
///      basefee x gas_fee value (the live rule, tx-probed 04.12).
contract MockBridge {
    uint256 public gasFee = 2e6;
    uint256 public totalBridged;
    address public lastRecipient;
    uint256 public lastUniqueish;
    mapping(uint256 => uint256) public bridgedAmounts;

    function bridge(uint256 uniqueish, address recipient, uint256 amount) external payable {
        require(msg.value >= block.basefee * gasFee, "Insufficient fee paid for bridging");
        require(uniqueish != 0 && bridgedAmounts[uniqueish] == 0, "uniqueish must be unique");
        bridgedAmounts[uniqueish] = amount;
        totalBridged += amount;
        lastRecipient = recipient;
        lastUniqueish = uniqueish;
    }

    function gas_fee() external view returns (uint256) {
        return gasFee;
    }
}

/// @dev RefuelBuyer: the PoolManager swap + bridge path, the guards,
///      the exits. The numbers are the live 04.12 probe's (pool 564
///      wREACT/USDC, bridge fee = basefee x gas_fee, same-block).
contract RefuelBuyerTest is Test {
    MockERC20 usdc;
    MockERC20 wreact;
    MockPoolManager pool;
    MockStateView stateView;
    MockBridge bridge;
    MockCallbackProxy proxy;
    RefuelBuyer buyer;
    address converter = makeAddr("converter");
    address depot = makeAddr("depot");
    address stranger = makeAddr("stranger");
    address owner = makeAddr("owner");

    uint256 constant CAP = 2e6; // $2 per run

    function setUp() public {
        usdc = new MockERC20("USDC", 6);
        wreact = new MockERC20("REACT", 18);
        pool = new MockPoolManager(wreact);
        stateView = new MockStateView();
        bridge = new MockBridge();
        proxy = new MockCallbackProxy();
        vm.prank(owner);
        buyer = new RefuelBuyer(
            proxy,
            converter,
            address(usdc),
            address(wreact),
            address(pool),
            address(stateView),
            address(bridge),
            depot,
            CAP
        );
        // the operator's float: USDC reserve, wREACT liquidity in the
        // "pool" (the mock's stack), ETH for the bridge fees
        usdc.mint(address(buyer), 5e6);
        wreact.mint(address(pool), 1e24);
        vm.deal(address(buyer), 0.01 ether);
        vm.warp(20_500 days); // a real-world clock (Dec 2026)
        vm.fee(1e9); // a determinate basefee
    }

    function test_Constructor_WiresTheApprovals() public view {
        assertEq(usdc.allowance(address(buyer), address(pool)), type(uint256).max, "USDC->PoolManager");
        assertEq(wreact.allowance(address(buyer), address(bridge)), type(uint256).max, "wREACT->bridge");
        assertEq(buyer.depot(), depot);
        assertEq(buyer.refuelCap(), CAP);
    }

    function test_OnRefuel_WrongRvmSlotRejected() public {
        // the rvm slot is injected by the network delivery: a forged
        // caller cannot present the converter's address in it
        vm.prank(stranger);
        vm.expectRevert();
        buyer.onRefuel(stranger);
    }

    function test_OnRefuel_SwapsAndBridges() public {
        vm.prank(stranger); // the sender is the proxy in prod; the guard is the rvm slot
        buyer.onRefuel(converter);
        assertEq(pool.swapCount(), 1, "one swap");
        // the run: $2 of the $5 reserve, at the live rate ~1128 wREACT
        assertEq(bridge.lastRecipient(), depot, "native REACT lands at the depot");
        assertGt(bridge.totalBridged(), 1100e18, "~1128 wREACT at the live rate");
        assertLt(bridge.totalBridged(), 1130e18, "the live-rate ceiling");
        assertGt(buyer.totalBridged(), 1100e18);
        // the mock router pays wREACT only (the real one pulls USDC via Permit2)
        assertEq(usdc.balanceOf(address(buyer)), 3e6, "the float above the cap stays");
        assertEq(pool.settledUsdc(), 0, "the mock settle is value-free");
    }

    function test_RefuelNow_OwnerOnly() public {
        vm.prank(stranger);
        vm.expectRevert();
        buyer.refuelNow();
    }

    function test_RefuelCooldown_BlocksDuplicates() public {
        vm.prank(owner);
        buyer.refuelNow();
        vm.prank(owner);
        vm.expectRevert();
        buyer.refuelNow();
        vm.warp(block.timestamp + 2 hours);
        vm.prank(owner);
        buyer.refuelNow(); // the cooldown window passed
        assertEq(pool.swapCount(), 2);
        assertEq(bridge.lastUniqueish(), 2, "uniqueish increments per run");
    }

    function test_NothingToBuy_WhenReserveEmpty() public {
        uint256 reserve = usdc.balanceOf(address(buyer));
        vm.prank(owner);
        buyer.sweep(address(usdc), owner, reserve);
        vm.prank(owner);
        vm.expectRevert();
        buyer.refuelNow();
    }

    function test_Pause_StopsTheTap() public {
        vm.prank(owner);
        buyer.setPaused(true);
        vm.prank(stranger);
        vm.expectRevert();
        buyer.onRefuel(converter);
    }

    function test_Sweep_TheExitIsAlwaysOpen() public {
        vm.prank(owner);
        buyer.refuelNow();
        uint256 wBefore = wreact.balanceOf(owner);
        uint256 wInBuyer = wreact.balanceOf(address(buyer));
        vm.prank(owner);
        buyer.sweep(address(wreact), owner, wInBuyer);
        assertGt(wreact.balanceOf(owner), wBefore, "the leftover wREACT sweeps out");
        uint256 ethBefore = owner.balance;
        uint256 ethInBuyer = address(buyer).balance;
        vm.prank(owner);
        buyer.sweep(address(0), owner, ethInBuyer);
        assertGt(owner.balance, ethBefore, "the ETH sweeps out");
    }

    function test_UnlockCallback_OnlyPoolManager() public {
        vm.prank(stranger);
        vm.expectRevert();
        buyer.unlockCallback(abi.encode(RefuelBuyer.UnlockPayload({usdcIn: 1e6, minOut: 5e20})));
    }
}
