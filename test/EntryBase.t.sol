// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {EntryBase, IRelayBridge, IERC20PermitUsdc} from "../src/EntryBase.sol";

/// @dev USDC stand-in with a real-permit-shaped surface: permit()
///      records the allowance (any sig accepted — the crypto is
///      USDC's business, here we test OUR flow), transferFrom moves
///      and burns allowance, transfer moves.
contract MockPermitUsdc {
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function permit(address owner_, address spender_, uint256 value_, uint256, uint8, bytes32, bytes32) external {
        allowance[owner_][spender_] = value_;
    }

    function transferFrom(address from_, address to_, uint256 amount_) external returns (bool) {
        require(allowance[from_][msg.sender] >= amount_, "allowance");
        allowance[from_][msg.sender] -= amount_;
        balanceOf[from_] -= amount_;
        balanceOf[to_] += amount_;
        return true;
    }

    function transfer(address to_, uint256 amount_) external returns (bool) {
        require(balanceOf[msg.sender] >= amount_, "balance");
        balanceOf[msg.sender] -= amount_;
        balanceOf[to_] += amount_;
        return true;
    }
}

/// @dev The bridge seam mock: records the relay, returns a fake ref.
contract MockRelayBridge {
    address public lastToken;
    address public lastRecipient;
    uint256 public lastAmount;
    bytes public lastData;
    uint256 public calls;

    function relay(address token_, uint256 amount_, address recipient_, bytes calldata data_)
        external
        returns (bytes32)
    {
        lastToken = token_;
        lastAmount = amount_;
        lastRecipient = recipient_;
        lastData = data_;
        calls += 1;
        return bytes32(uint256(++calls));
    }
}

/// @dev The one-signature entry (ADR-ENTRY): the fee before
///      conversion, the net to the bridge in the same tx, the P5
///      invariant (balance == fees, never principal), the $10 floor
///      and the 5% fee ceiling.
contract EntryBaseTest is Test {
    MockPermitUsdc usdc;
    MockRelayBridge bridge_;
    EntryBase entry;

    address client = makeAddr("client");
    address owner = makeAddr("owner");

    function setUp() public {
        usdc = new MockPermitUsdc();
        bridge_ = new MockRelayBridge();
        vm.prank(owner);
        entry = new EntryBase(address(usdc), address(bridge_), 100); // 1% entry fee
    }

    function _enter(address who, uint8 level, uint256 amount, address recipient) internal returns (bytes32) {
        vm.prank(who);
        return entry.enter(level, amount, recipient, block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
    }

    function test_Enter_FeeBeforeConversion_NetToBridge() public {
        usdc.mint(client, 100e6);
        vm.expectEmit(true, true, false, true);
        emit EntryBase.EntryOrdered(client, 2, 99e6, 1e6, client);
        bytes32 ref = _enter(client, 2, 100e6, client);

        assertNotEq(ref, 0, "the bridge returned a reference");
        address relayedToken = bridge_.lastToken();
        assertEq(relayedToken, address(usdc));
        uint256 relayedAmount = bridge_.lastAmount();
        assertEq(relayedAmount, 99e6, "the NET amount is relayed");
        address relayedTo = bridge_.lastRecipient();
        assertEq(relayedTo, client, "the money goes to the client's own address");
        bytes memory relayedData = bridge_.lastData();
        assertEq(relayedData, hex"02", "the level rides the relay");
        assertEq(usdc.balanceOf(client), 0, "the client spent exactly the amount");
        assertEq(entry.feesCollected(), 1e6, "the fee is collected");
        assertEq(usdc.balanceOf(address(entry)), entry.feesCollected(), "P5: the balance IS the fees, never principal");
    }

    function test_Enter_RecipientCanBeACompletionContract() public {
        usdc.mint(client, 50e6);
        address completion = makeAddr("completion");
        _enter(client, 3, 50e6, completion);
        address to2 = bridge_.lastRecipient();
        assertEq(to2, completion, "the client may route to the completion contract");
    }

    function test_Enter_MinimumTenDollars() public {
        usdc.mint(client, 9e6);
        vm.prank(client);
        vm.expectRevert(EntryBase.TooSmall.selector);
        entry.enter(1, 9e6, client, block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
    }

    function test_Enter_TheBridgeRefuses_WholeTxReverts() public {
        usdc.mint(client, 100e6);
        // a reverting bridge: the client's USDC never leaves their wallet
        RevertingBridge bad = new RevertingBridge();
        vm.prank(owner);
        EntryBase e2 = new EntryBase(address(usdc), address(bad), 100);
        usdc.mint(client, 100e6);
        vm.prank(client);
        vm.expectRevert("bridge down");
        e2.enter(1, 100e6, client, block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
        assertEq(usdc.balanceOf(client), 200e6, "the pull rolled back with the tx");
    }

    function test_FeeCeiling_FivePercent() public {
        vm.prank(owner);
        vm.expectRevert(EntryBase.BadFee.selector);
        entry.setFeeBps(501);
        vm.prank(owner);
        entry.setFeeBps(500); // the ceiling itself is allowed
        assertEq(entry.feeBps(), 500);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(EntryBase.BadFee.selector); // constructor cap too
        new EntryBase(address(usdc), address(bridge_), 501);
    }

    function test_WithdrawFees_OwnerOnly() public {
        usdc.mint(client, 100e6);
        _enter(client, 1, 100e6, client);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(EntryBase.NotOwner.selector);
        entry.withdrawFees(owner);

        vm.prank(owner);
        entry.withdrawFees(owner);
        assertEq(usdc.balanceOf(owner), 1e6, "the fees reached the treasury");
        assertEq(entry.feesCollected(), 0);
        assertEq(usdc.balanceOf(address(entry)), 0, "P5 holds after the sweep");
    }

    function test_ZeroFeePath() public {
        vm.prank(owner);
        entry.setFeeBps(0);
        usdc.mint(client, 100e6);
        _enter(client, 1, 100e6, client);
        uint256 amt2 = bridge_.lastAmount();
        assertEq(amt2, 100e6, "the whole amount rides when the fee is zero");
        assertEq(entry.feesCollected(), 0);
    }
}

contract RevertingBridge is IRelayBridge {
    function relay(address, uint256, address, bytes calldata) external pure returns (bytes32) {
        revert("bridge down");
    }
}
