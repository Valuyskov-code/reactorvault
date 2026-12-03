// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice One item of the brain → executor guard batch (D-2611-3:
///         multi-client). One price event → ONE callback → a batch of
///         every client whose ladder fired (REACT burn stays
///         independent of the client count).
/// @dev The wire format is FLAT on purpose: guardAction(sender, feed,
///      asset, originBlockNumber, items) — the sender is the FIRST
///      32-byte slot of the encoded args, exactly where the delivery
///      network's first-payload-slot substitution (W2.2 canon) writes
///      the callback sender. A wrapper-tuple argument would prepend an
///      offset word and the substitution would corrupt the encoding
///      (caught by the first-slot red test, 26.11).
struct GuardItem {
    address vault; // the client's guard safe on the destination chain
    uint8 kind; // 1 trim, 2 exit, 3 rebuy, 4 pause, 5 resume, 6 rotate, 7 duty invoice
    uint256 param; // kind-specific (targetBps / fractionBps / the TO vault for rotate)
    uint256 param2; // bandBps for trim/rebuy
    uint256 bound; // the trigger price for the EXIT/REBUY re-verification
}

/// @notice The tariff source (ADR-DUTY §1): the duty tariff lives on the
///         executor — the single place the reconciliation knob turns;
///         safes PULL it at every settlement (Compound-style: markets
///         consult their comptroller on every action).
interface IDutySource {
    function dutyTariffWei() external view returns (uint256);
}

/// @notice The door's side of the pull (ADR-GUARD-RULES §8): the
///         factory is the single source of truth for which safes it
///         deployed; the executor asks at action time.
interface IGuardFactory {
    function vaultKnown(address vault) external view returns (bool);
}

/// @title IGuardVault — the two-sided safe of the guard vertical
///        (ADR-GUARD-RULES §2)
/// @notice A guard safe holds exactly two assets on the destination
///         chain: the risky one (a tokenized stock) and the stable one
///         (USDG). The brain computes WHEN (price history: anchor,
///         rungs), the executor verifies NOW (feed freshness, bound),
///         this vault computes HOW MUCH (share math with real token
///         and feed decimals) and swaps through its swap adapter.
///         Capital transits through the safe — the executor never
///         holds it (canon).
interface IGuardVault {
    function assetToken() external view returns (address);
    function stableToken() external view returns (address);

    /// @notice v2 (ADR-ENTRY amendment 03.12): the minting factory
    ///         deposits on behalf of a SOURCE (the completion lane).
    ///         Only the factory may call; the pull is from the source;
    ///         deposits only ADD to the owner's balances.
    function depositStableFor(address source, uint256 amount) external;
    function depositAssetFor(address source, uint256 amount) external;

    /// @dev Raw balances (asset decimals / stable decimals).
    function assetBalance() external view returns (uint256);
    function stableBalance() external view returns (uint256);

    /// @notice Trim back toward the target share: sell asset when the
    ///         share is above target+band. No-op inside the band.
    ///         Returns (amountIn, amountOut) — zeros when no swap.
    function guardTrim(uint256 targetBps, uint256 bandBps) external returns (uint256 amountIn, uint256 amountOut);

    /// @notice Sell `fractionBps` of the current asset balance.
    ///         10_000 = full exit. Returns (amountIn, amountOut).
    function guardExit(uint256 fractionBps) external returns (uint256 amountIn, uint256 amountOut);

    /// @notice Buy the asset back up to the target share when the
    ///         share is below target-band. No-op inside/above band.
    ///         Returns (amountIn, amountOut) — zeros when no swap.
    function guardRebuy(uint256 targetBps, uint256 bandBps) external returns (uint256 amountIn, uint256 amountOut);

    /// @notice The rotation carry (ADR-TREND-CORE §5): move the WHOLE
    ///         stable side to the client's other admitted safe after
    ///         settling this safe's accrued fees. Executor-only;
    ///         same-owner enforced here, admission (vaultKnown) at the
    ///         executor. The asset side is never carried. Returns the
    ///         amount moved.
    function rotateStableTo(address newVault) external returns (uint256 amountMoved);

    /// @notice The binary monthly invoice (ADR-DUTY §4): settle the full
    ///         duty demand (capped at one month at the CURRENT tariff)
    ///         plus any accrued action fees — stage 0 from the stable
    ///         side, stage 1 via the penalty-free margin sale of the
    ///         minimum, stage 2 = nothing partial, the debt stands for
    ///         the retry. Executor-only.
    function guardDuty() external returns (uint8 stage, uint256 collected);

    /// @notice Pay-on-delivery (ADR-GAS): the executor bills a served
    ///         safe. Same selector family as the pool safes.
    function chargeFee(uint256 weiAmount) external;
}
