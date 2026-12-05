// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {EntryBase, IAcrossSpoke, IERC20PermitUsdc} from "../src/EntryBase.sol";

/// @dev USDC stand-in with a real-permit-shaped surface: permit()
///      records the allowance (any sig accepted — the crypto is
///      USDC's business, here we test OUR flow), approve/transferFrom
///      move and burn allowance, transfer moves.
contract MockPermitUsdc {
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function permit(address owner_, address spender_, uint256 value_, uint256, uint8, bytes32, bytes32) external {
        allowance[owner_][spender_] = value_;
    }

    function approve(address spender_, uint256 amount_) external returns (bool) {
        allowance[msg.sender][spender_] = amount_;
        return true;
    }

    function transferFrom(address from_, address to_, uint256 amount_) external returns (bool) {
        require(allowance[from_][msg.sender] >= amount_, "allowance");
        allowance[from_][msg.sender] -= amount_;
        balanceOf[from_] -= amount_;
        balanceOf[to_] += amount_;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev The spoke mock with the REAL pull semantics: depositV3Now
///      pulls the input from the caller (an approve is required),
///      exactly like the Across SpokePool does, and records the whole
///      typed order for assertions.
contract MockSpokePool {
    MockPermitUsdc public usdc;
    address public lastDepositor;
    address public lastRecipient;
    address public lastInputToken;
    address public lastOutputToken;
    uint256 public lastInputAmount;
    uint256 public lastOutputAmount;
    uint256 public lastDestinationChainId;
    bytes public lastMessage;
    uint256 public calls;

    constructor(MockPermitUsdc usdc_) {
        usdc = usdc_;
    }

    function depositV3Now(
        address depositor_,
        address recipient_,
        address inputToken_,
        address outputToken_,
        uint256 inputAmount_,
        uint256 outputAmount_,
        uint256 destinationChainId_,
        address,
        uint32,
        uint32,
        bytes calldata message_
    ) external {
        usdc.transferFrom(msg.sender, address(this), inputAmount_); // the real pull
        lastMessage = message_;
        lastDepositor = depositor_;
        lastRecipient = recipient_;
        lastInputToken = inputToken_;
        lastOutputToken = outputToken_;
        lastInputAmount = inputAmount_;
        lastOutputAmount = outputAmount_;
        lastDestinationChainId = destinationChainId_;
        calls += 1;
    }
}

/// @dev The one-signature entry (ADR-ENTRY, the Across seam): the FLAT
///      fee (the registry 24.11: fixes only, zero percent — a percent
///      breaks at scale) before conversion, the net deposited with the
///      typed on-chain order in the same tx, the recipient the pinned
///      FINISHER with the composable (client, level) message (the
///      modified P5 of ADR-ENTRY amendment 03.12), the P5 invariant
///      (balance == fees, never principal),
///      the $10 floor, the $1 fee ceiling, the 2% small-deposit clip
///      and the 1% slippage floor.
contract EntryBaseTest is Test {
    MockPermitUsdc usdc;
    MockSpokePool spoke;
    EntryBase entry;

    address client = makeAddr("client");
    address owner = makeAddr("owner");
    address finisher = makeAddr("finisher");
    uint256 constant DEST_CHAIN = 4663;
    address constant USDG = address(0x5fc5);

    function setUp() public {
        usdc = new MockPermitUsdc();
        spoke = new MockSpokePool(usdc);
        vm.prank(owner);
        entry = new EntryBase(address(usdc), address(spoke), USDG, DEST_CHAIN, finisher, 0); // the door is FREE (registry default)
    }

    /// @dev a valid floor (≥ 99% of the net)
    function _minOut(uint256 amount) internal pure returns (uint256) {
        return amount * 9900 / 10_000;
    }

    function _enter(address who, uint8 level, uint256 amount) internal {
        vm.prank(who);
        entry.enter(level, amount, _minOut(amount), block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
    }

    function test_Enter_ZeroFeeDefault_TheWholeAmountRides() public {
        usdc.mint(client, 100e6);
        vm.expectEmit(true, true, false, true);
        emit EntryBase.EntryOrdered(client, 2, 100e6, 0, _minOut(100e6));
        _enter(client, 2, 100e6);

        assertEq(spoke.calls(), 1, "one typed order");
        assertEq(spoke.lastInputAmount(), 100e6, "the WHOLE amount rides - the door is free");
        assertEq(entry.feesCollected(), 0);
        assertEq(usdc.balanceOf(address(entry)), 0, "P5: nothing ever rests here");
    }

    function test_Enter_FlatFeeBeforeConversion_NetDepositedAsTypedOrder() public {
        vm.prank(owner);
        entry.setFeeFlat(5e5); // $0.50 — "one action's worth"
        usdc.mint(client, 100e6);
        _enter(client, 2, 100e6);

        assertEq(spoke.calls(), 1, "one typed order");
        assertEq(spoke.lastDepositor(), client, "depositor of record = the client (their speedUp rights)");
        assertEq(spoke.lastRecipient(), finisher, "recipient = the pinned finisher (the completion window)");
        (address msgClient, uint8 msgLevel) = abi.decode(spoke.lastMessage(), (address, uint8));
        assertEq(msgClient, client, "the composable message names the client");
        assertEq(msgLevel, 2, "the composable message carries the level");
        assertGt(
            spoke.lastMessage().length,
            0,
            "never empty: a contract recipient with an empty message would revert the fill"
        );
        assertEq(spoke.lastInputToken(), address(usdc));
        assertEq(spoke.lastOutputToken(), USDG, "the output token is pinned");
        assertEq(spoke.lastInputAmount(), 995e5, "the NET amount is deposited (the $0.50 flat fee carved)");
        assertEq(spoke.lastOutputAmount(), _minOut(100e6), "the client's floor rides the order");
        assertEq(spoke.lastDestinationChainId(), DEST_CHAIN, "the destination chain is pinned");
        assertEq(usdc.balanceOf(client), 0, "the client spent exactly the amount");
        assertEq(usdc.balanceOf(address(spoke)), 995e5, "the spoke escrow holds the net");
        assertEq(entry.feesCollected(), 5e5, "the fee is collected");
        assertEq(usdc.balanceOf(address(entry)), entry.feesCollected(), "P5: the balance IS the fees, never principal");
    }

    function test_Enter_SmallDeposit_TheFeeClipsToTwoPercent() public {
        vm.prank(owner);
        entry.setFeeFlat(1e6); // $1 — the ceiling itself
        usdc.mint(client, 10e6); // the $10 minimum
        _enter(client, 1, 10e6);
        // 2% of $10 = $0.20 — the flat $1 is clipped, the minimum stays meaningful
        assertEq(entry.feesCollected(), 2e5, "the fee is clipped to 2% of the contribution");
        assertEq(spoke.lastInputAmount(), 98e5, "the net rides after the clipped fee");
    }

    function test_Enter_MinOutFloor_BlocksARobbedQuote() public {
        usdc.mint(client, 100e6);
        vm.prank(client);
        vm.expectRevert(EntryBase.BadMinOut.selector);
        entry.enter(1, 100e6, 50e6, block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
        assertEq(usdc.balanceOf(client), 100e6, "nothing moved on the refused floor");
        assertEq(spoke.calls(), 0);
    }

    function test_Enter_MinimumTenDollars() public {
        usdc.mint(client, 9e6);
        vm.prank(client);
        vm.expectRevert(EntryBase.TooSmall.selector);
        entry.enter(1, 9e6, _minOut(9e6), block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
    }

    function test_Enter_TheSpokeRefuses_WholeTxReverts() public {
        RevertingSpoke bad = new RevertingSpoke();
        vm.prank(owner);
        EntryBase e2 = new EntryBase(address(usdc), address(bad), USDG, DEST_CHAIN, finisher, 0);
        usdc.mint(client, 100e6);
        vm.prank(client);
        vm.expectRevert("spoke down");
        e2.enter(1, 100e6, _minOut(100e6), block.timestamp + 1 hours, 27, bytes32(0), bytes32(0));
        assertEq(usdc.balanceOf(client), 100e6, "the pull rolled back with the tx");
    }

    function test_FeeFlatCeiling_OneDollar() public {
        vm.prank(owner);
        vm.expectRevert(EntryBase.BadFee.selector);
        entry.setFeeFlat(1e6 + 1);
        vm.prank(owner);
        entry.setFeeFlat(1e6); // the ceiling itself is allowed
        assertEq(entry.feeFlat(), 1e6);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(EntryBase.BadFee.selector); // constructor cap too
        new EntryBase(address(usdc), address(spoke), USDG, DEST_CHAIN, finisher, 1e6 + 1);
    }

    function test_Constructor_ZeroGuards() public {
        vm.prank(owner);
        vm.expectRevert(EntryBase.ZeroAddress.selector);
        new EntryBase(address(usdc), address(spoke), address(0), DEST_CHAIN, finisher, 0);
        vm.prank(owner);
        vm.expectRevert(EntryBase.ZeroAddress.selector);
        new EntryBase(address(usdc), address(spoke), USDG, 0, finisher, 0);
    }

    function test_WithdrawFees_OwnerOnly() public {
        vm.prank(owner);
        entry.setFeeFlat(5e5);
        usdc.mint(client, 100e6);
        _enter(client, 1, 100e6);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(EntryBase.NotOwner.selector);
        entry.withdrawFees(owner);

        vm.prank(owner);
        entry.withdrawFees(owner);
        assertEq(usdc.balanceOf(owner), 5e5, "the fees reached the treasury");
        assertEq(entry.feesCollected(), 0);
        assertEq(usdc.balanceOf(address(entry)), 0, "P5 holds after the sweep");
    }
}

contract RevertingSpoke is IAcrossSpoke {
    function depositV3Now(
        address,
        address,
        address,
        address,
        uint256,
        uint256,
        uint256,
        address,
        uint32,
        uint32,
        bytes calldata
    ) external payable {
        revert("spoke down");
    }
}
