// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @dev The Across Spoke Pool seam (ADR-ENTRY §9, pinned 03.12 by the
///      bridge research: the typed on-chain order — across-protocol/
///      contracts, V3SpokePoolInterface.depositV3Now; the live quote
///      Base→4663 targets this exact surface). The spoke PULLS the input
///      from the caller (an approve is needed) and emits FundsDeposited
///      — the origin anchor of the causal chain. `depositor` is the
///      attribution: the account that can "speed up" the deposit and
///      the refund-of-record on an unfilled order.
interface IAcrossSpoke {
    function depositV3Now(
        address depositor,
        address recipient,
        address inputToken,
        address outputToken,
        uint256 inputAmount,
        uint256 outputAmount,
        uint256 destinationChainId,
        address exclusiveRelayer,
        uint32 fillDeadlineOffset,
        uint32 exclusivityParameter,
        bytes calldata message
    ) external payable;
}

/// @dev USDC slice: permit (the one signature) + the three moves.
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
    function approve(address spender_, uint256 amount_) external returns (bool);
    function transferFrom(address from_, address to_, uint256 amount_) external returns (bool);
    function transfer(address to_, uint256 amount_) external returns (bool);
    function balanceOf(address who_) external view returns (uint256);
}

/// @title EntryBase — the client's ONE signature (ADR-ENTRY §1/§9).
///
///      The client signs a USDC permit off-chain and calls enter() with
///      {level, amount, minOut}: this contract pulls the USDC, takes the
///      entry fee (BEFORE conversion — the registry decision), and hands
///      the NET to the Across Spoke Pool in the SAME transaction — as a
///      typed, fully on-chain order (the ERC-7683-era deposit). The
///      principal never rests here: the only value that ever sits in
///      this contract is the collected fees (P5 — a privilege may never
///      hold client funds), and it never rests anywhere else ours either:
///      the spoke's audited escrow holds it while fillers race (~1s
///      measured), then the FINISHER's completion window (the modified
///      P5 of ADR-ENTRY amendment 03.12 — the principal rides there for
///      the minutes of the basket completion, with the client's escape
///      hatch; an unfilled order's recovery rights belong to the
///      depositor of record — the client, not us).
///
///      The KYC line (the registry): production-grade gating is out of
///      scope for the hackathon window; the contract enforces the
///      product constants only — the $10 minimum, the $1 flat-fee
///      ceiling and the 1% slippage floor.
contract EntryBase {
    /// @notice The flat entry-fee ceiling: $1 — an owner can never set
    ///         more, whatever the deposit size (the registry 24.11,
    ///         ADR-GAS §5: fixes only, zero percent of the contribution;
    ///         a percent breaks at scale — $1 000 on $100 000).
    uint256 public constant FEE_FLAT_CAP = 1e6;
    /// @notice The small-deposit clip: the fee can never exceed 2% of
    ///         the contribution — the $10 minimum stays meaningful
    ///         (the chassis formula "minimum deposit = fee/2%",
    ///         ADR-GAS §7).
    uint256 public constant FEE_SHARE_CAP = 2; // percent
    /// @notice The minimum contribution: $10 (the product constant).
    uint256 public constant ENTRY_MIN = 10e6;
    /// @notice The fill deadline offset: 2 hours (the live Across quote
    ///         03.12: fillDeadline − quoteTimestamp = 7 200 s exactly).
    uint32 public constant FILL_DEADLINE_OFFSET = 7200;
    /// @notice The slippage floor: minOut must be ≥ 99% of the net.
    ///         The measured stable-route cost is 0.12% on $10 (the live
    ///         quote 03.12) — 8× headroom, while a robbed quote (a
    ///         near-zero floor) can never strip the client.
    uint256 public constant MIN_OUT_FLOOR_BPS = 9900;

    address public owner;
    IERC20PermitUsdc public immutable usdc;
    IAcrossSpoke public immutable spoke;
    /// @notice The destination-chain stable the client receives (USDG
    ///         on 4663) — pinned, a quote cannot substitute it.
    address public immutable usdg;
    /// @notice The destination chain id (4663) — pinned.
    uint256 public immutable destinationChainId;
    /// @notice v2 (ADR-ENTRY amendment 03.12 — the on-chain completion):
    ///         the order's recipient is the FINISHER, so the spoke's
    ///         composable fill delivers (client, level) to it in the
    ///         same transaction and the reactive loop completes the
    ///         basket. The modified P5 (approved in the ADR): the
    ///         principal rests in the finisher's window for the
    ///         minutes of the completion, with the client's escape
    ///         hatch; the recovery rights of an unfilled order stay
    ///         with the CLIENT (the depositor of record).
    address public immutable finisher;

    /// @notice The flat entry fee, in USDC units (0 = the door is free,
    ///         the registry default), taken before conversion. Registry:
    ///         "the fee is taken before conversion"; "a change is one line".
    uint256 public feeFlat;
    /// @notice Fees collected, not yet withdrawn — the P5 invariant:
    ///         usdc.balanceOf(this) == feesCollected, always.
    uint256 public feesCollected;

    event EntryOrdered(address indexed client, uint8 indexed level, uint256 amountNet, uint256 fee, uint256 minOut);
    event FeeFlatSet(uint256 oldFee, uint256 newFee);
    event FeesWithdrawn(address indexed to, uint256 amount);

    error NotOwner();
    error TooSmall();
    error BadFee();
    error BadMinOut();
    error ZeroAddress();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(
        address usdc_,
        address spoke_,
        address usdg_,
        uint256 destinationChainId_,
        address finisher_,
        uint256 feeFlat_
    ) {
        if (usdc_ == address(0) || spoke_ == address(0) || usdg_ == address(0) || finisher_ == address(0)) {
            revert ZeroAddress();
        }
        if (destinationChainId_ == 0) revert ZeroAddress();
        if (feeFlat_ > FEE_FLAT_CAP) revert BadFee();
        owner = msg.sender;
        usdc = IERC20PermitUsdc(usdc_);
        spoke = IAcrossSpoke(spoke_);
        usdg = usdg_;
        destinationChainId = destinationChainId_;
        finisher = finisher_;
        feeFlat = feeFlat_;
    }

    function setFeeFlat(uint256 feeFlat_) external onlyOwner {
        if (feeFlat_ > FEE_FLAT_CAP) revert BadFee();
        emit FeeFlatSet(feeFlat, feeFlat_);
        feeFlat = feeFlat_;
    }

    /// @notice The one-signature entry: the client's signed permit
    ///         travels as (v, r, s); the calldata itself carries the
    ///         {level, amount, minOut} choices. The fee is carved first,
    ///         the net is deposited with Across in the same tx, and the
    ///         causal event (P9) precedes the external calls. The
    ///         recipient is always the signer — the money can only
    ///         travel to the client's own address on the destination
    ///         chain.
    function enter(uint8 level_, uint256 amount_, uint256 minOut_, uint256 deadline_, uint8 v_, bytes32 r_, bytes32 s_)
        external
    {
        if (amount_ < ENTRY_MIN) revert TooSmall();
        address client = msg.sender;
        usdc.permit(client, address(this), amount_, deadline_, v_, r_, s_);
        usdc.transferFrom(client, address(this), amount_);
        // the flat fee, clipped by the small-deposit guard: never more
        // than $1, never more than 2% of the contribution
        uint256 fee = feeFlat;
        if (fee * 100 > amount_ * FEE_SHARE_CAP) fee = amount_ * FEE_SHARE_CAP / 100;
        feesCollected += fee;
        uint256 net = amount_ - fee;
        if (minOut_ * 10_000 < net * MIN_OUT_FLOOR_BPS) revert BadMinOut();
        // P9: the causal event precedes the external spoke calls.
        emit EntryOrdered(client, level_, net, fee, minOut_);
        // The typed on-chain order: everything binding — who, to whom,
        // what, how much at the floor, which chain, until when — is a
        // plain word in this calldata, public on Base. v2: the
        // recipient is the pinned finisher (the completion window,
        // modified P5 per ADR-ENTRY) and the message carries
        // (client, level) — the composable delivery the finisher's
        // handleV3AcrossMessage consumes; an empty message would
        // REVERT the fill of a contract recipient, so it never is.
        usdc.approve(address(spoke), net);
        spoke.depositV3Now(
            client, // depositor of record: the client's speedUp/refund rights
            finisher, // recipient: the completion window (the escape hatch is the client's)
            address(usdc),
            usdg,
            net,
            minOut_,
            destinationChainId,
            address(0), // no exclusive relayer
            FILL_DEADLINE_OFFSET,
            0, // no exclusivity period: every filler races from block one
            abi.encode(client, level_) // the composable pair: who, at which risk level
        );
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
