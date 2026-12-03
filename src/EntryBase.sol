// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @dev The bridge seam (ADR-ENTRY §9): the real relay (Relay / CCIP /
///      Across — pinned by the bridge research step) sits behind this
///      one call, fork-tested before any live wiring. EntryBase PUSHES
///      the net tokens to the bridge first; relay() initiates the
///      cross-chain order with the funds already in hand.
interface IRelayBridge {
    function relay(address token_, uint256 amount_, address recipient_, bytes calldata data_) external returns (bytes32);
}

/// @dev USDC slice: permit (the one signature) + the two moves.
interface IERC20PermitUsdc {
    function permit(
        address owner_,
        address spender_,
        uint256 value_,
        uint256 deadline_,
        uint8 v_,
        bytes32 r_,
        bytes32 s_
    ) external;
    function transferFrom(address from_, address to_, uint256 amount_) external returns (bool);
    function transfer(address to_, uint256 amount_) external returns (bool);
    function balanceOf(address who_) external view returns (uint256);
}

/// @title EntryBase — the client's ONE signature (ADR-ENTRY §1/§9).
///
///      The client signs a USDC permit off-chain and calls enter() with
///      {amount, level, recipient}: this contract pulls the USDC, takes
///      the entry fee (BEFORE conversion — the registry decision), and
///      hands the net to the bridge in the SAME transaction. The
///      principal never rests here: the only value that ever sits in
///      this contract is the collected fees (P5 — a privilege may never
///      hold client funds). The relay's recipient is chosen by the
///      client: their own destination-chain address, or a completion
///      contract that finishes the entry (the basket creation).
///
///      The KYC line (the registry): production-grade gating is out of
///      scope for the hackathon window; the contract enforces the
///      product constants only — the $10 minimum and the 5% fee cap.
contract EntryBase {
    /// @notice The entry fee ceiling: 5% — an owner can never set more.
    uint256 public constant FEE_CAP_BPS = 500;
    /// @notice The minimum contribution: $10 (the product constant).
    uint256 public constant ENTRY_MIN = 10e6;

    address public owner;
    IERC20PermitUsdc public immutable usdc;
    IRelayBridge public immutable bridge;

    /// @notice The entry fee, in bps of the contribution, taken before
    ///         conversion. Registry: "плата до конвертации".
    uint256 public feeBps;
    /// @notice Fees collected, not yet withdrawn — the P5 invariant:
    ///         usdc.balanceOf(this) == feesCollected, always.
    uint256 public feesCollected;

    event EntryOrdered(address indexed client, uint8 indexed level, uint256 amountNet, uint256 fee, address recipient);
    event FeeBpsSet(uint256 oldBps, uint256 newBps);
    event FeesWithdrawn(address indexed to, uint256 amount);

    error NotOwner();
    error TooSmall();
    error BadFee();
    error ZeroAddress();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address usdc_, address bridge_, uint256 feeBps_) {
        if (usdc_ == address(0) || bridge_ == address(0)) revert ZeroAddress();
        if (feeBps_ > FEE_CAP_BPS) revert BadFee();
        owner = msg.sender;
        usdc = IERC20PermitUsdc(usdc_);
        bridge = IRelayBridge(bridge_);
        feeBps = feeBps_;
    }

    function setFeeBps(uint256 feeBps_) external onlyOwner {
        if (feeBps_ > FEE_CAP_BPS) revert BadFee();
        emit FeeBpsSet(feeBps, feeBps_);
        feeBps = feeBps_;
    }

    /// @notice The one-signature entry: the client's signed permit
    ///         travels as (v, r, s); the calldata itself carries the
    ///         {amount, level, recipient} choices. The fee is carved
    ///         first, the net goes to the bridge, the causal event
    ///         (P9) precedes the external call.
    function enter(
        uint8 level_,
        uint256 amount_,
        address recipient_,
        uint256 deadline_,
        uint8 v_,
        bytes32 r_,
        bytes32 s_
    ) external returns (bytes32 bridgeRef) {
        if (amount_ < ENTRY_MIN) revert TooSmall();
        if (recipient_ == address(0)) revert ZeroAddress();
        address client = msg.sender;
        usdc.permit(client, address(this), amount_, deadline_, v_, r_, s_);
        usdc.transferFrom(client, address(this), amount_);
        uint256 fee = amount_ * feeBps / 10_000;
        feesCollected += fee;
        uint256 net = amount_ - fee;
        // P9: the causal event precedes the external bridge calls.
        emit EntryOrdered(client, level_, net, fee, recipient_);
        usdc.transfer(address(bridge), net);
        bridgeRef = bridge.relay(address(usdc), net, recipient_, abi.encodePacked(level_));
        return bridgeRef;
    }

    /// @notice The owner's only money path: the collected fees.
    function withdrawFees(address to_) external onlyOwner {
        if (to_ == address(0)) revert ZeroAddress();
        uint256 amount = feesCollected;
        feesCollected = 0;
        usdc.transfer(to_, amount);
        emit FeesWithdrawn(to_, amount);
    }
}
