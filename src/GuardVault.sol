// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IGuardVault, IDutySource} from "./IGuardVault.sol";
import {ISwapAdapter} from "./ISwapAdapter.sol";
import {IAggregatorV3} from "./IAggregatorV3.sol";

/// @title GuardVault — the two-sided safe of the guard vertical
///        (ADR-GUARD-RULES §2, ADR-EXPANSION §2)
/// @notice Holds exactly two tokens on the destination chain: the
///         risky one (a tokenized stock, 18 decimals) and the stable
///         one (USDG, 6 decimals). The executor is the ONLY guard
///         caller (immutable pair); the owner deposits, withdraws and
///         tunes policy. The brain computes WHEN, the executor
///         verifies NOW, THIS computes HOW MUCH — the share math with
///         real decimals (feed 8) — and swaps through the adapter
///         plugin (capital transits the safe; the executor never
///         holds it). Fees: pay-on-delivery — accrue as accounting
///         debt, settle at cash events out of the STABLE side, fee
///         cap = auto-refuse. The exit always works: fees settle
///         bounded, a failing settlement defers (never blocks).
/// @dev Custody invariant: token balances change only through
///      explicit channels — owner deposit/withdraw, fee settlement
///      (stable), and swap transits (executor-guarded). Price-free by
///      design: no value invariant depends on the feed. P10
///      noDelegateCall on every entry point; the swap event is
///      emitted after the fill (amountOut is only known then — the
///      reentrancy surface is closed by role guards, n.b. vs P9).
contract GuardVault is IGuardVault {
    address public owner;
    address public immutable executor; // the guard pair, fixed at deploy
    /// @notice The MINTING factory (v2, ADR-ENTRY amendment 03.12): the
    ///         only third party allowed to deposit INTO this safe on
    ///         behalf of a source — the completion lane's single seam.
    ///         Deposits only ADD to the owner's balances (a gift by
    ///         construction); every withdrawal path stays owner-only.
    ///         0 = no factory path (the direct-deploy semantics).
    address public immutable factory;
    address public immutable asset;
    address public immutable stable;
    IAggregatorV3 public feed; // owner-rewirable (a feed proxy swap)
    ISwapAdapter public swapAdapter; // owner-rewirable (router updates happen)

    /// @notice Slippage bound for every guard swap (bps off the quote).
    uint64 public slippageBps = 300;

    /// ------------------------------------------------ Pay-on-delivery (ADR-GAS)
    /// @notice Service fees owed to the system — stable-denominated
    ///         wei (the guard executor calibrates its per-action fee
    ///         in stable units). An ACCOUNTING entry, never a
    ///         transfer at action time.
    uint256 public accruedFees;
    uint256 public feesPaidOut;

    /// @notice Hard cap on a single charge — the safe auto-refuses an
    ///         anomalous charge (revert + event). Default 1 stable unit.
    uint256 public feeCap = 1 * 10 ** 6;

    /// ------------------------------------------------ Duty (ADR-DUTY)
    /// @notice The service reserve floor: the stable side below this
    ///         belongs to the watch (trades never spend it; invoices
    ///         pay from it). Set once at creation by the factory:
    ///         tariff × G + $0.5 (G = the level's dry-spell months).
    uint256 public immutable pocketWei;

    /// @notice The duty meter anchor: the last time the duty part of
    ///         the obligations was settled (or written off).
    uint64 public lastDutySettle;

    /// @dev The margin-sale re-entry guard: the duty settlement's own
    ///      swap must not settle again (the Erc20AssetVault's
    ///      notRecalling pattern).
    bool private _settling;

    /// @notice A month of duty, in seconds (the billing period).
    uint256 public constant DUTY_MONTH = 2_592_000;

    address private immutable _original;

    event Deposited(address indexed user, address indexed token, uint256 amount);
    event Withdrawn(address indexed user, uint256 assetAmount, uint256 stableAmount);
    event GuardSwap(
        uint8 indexed kind, address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut
    );
    event FeeAccrued(uint256 weiAmount);
    event FeesCollected(address indexed to, uint256 weiAmount);
    event GuardRotated(address indexed to, uint256 amount);
    event DutyCollected(uint256 amount);
    event FeeCapSet(uint256 cap);
    event SlippageSet(uint64 bps);
    event FeedSet(address feed);
    event SwapAdapterSet(address adapter);

    error NotOwner();
    error NotExecutor();
    error NotFactory();
    error ZeroAddress();
    error ZeroAmount();
    error BadParams();
    error TransferFailed();
    error DelegateCallNotAllowed();
    error BadRotationTarget();
    error RotationOwnerMismatch();
    error FeeAboveCap(uint256 asked, uint256 cap);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyExecutor() {
        if (msg.sender != executor) revert NotExecutor();
        _;
    }

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory();
        _;
    }

    modifier noDelegateCall() {
        if (address(this) != _original) revert DelegateCallNotAllowed();
        _;
    }

    /// @dev owner_ = address(0) keeps the direct-deploy semantics
    ///      (owner = msg.sender); the FACTORY passes its client
    ///      (D-2611-3: the vault belongs to the client, not the
    ///      deploying factory). pocketWei_ = the service reserve floor
    ///      (the factory's D×G+$0.5; 0 = no floor). Custody assignment
    ///      only — the money logic is untouched.
    constructor(
        address asset_,
        address stable_,
        address feed_,
        address swapAdapter_,
        address executor_,
        address owner_,
        uint256 pocketWei_,
        address factory_
    ) {
        if (
            asset_ == address(0) || stable_ == address(0) || feed_ == address(0) || swapAdapter_ == address(0)
                || executor_ == address(0) || asset_ == stable_
        ) {
            revert ZeroAddress();
        }
        owner = owner_ == address(0) ? msg.sender : owner_;
        executor = executor_;
        factory = factory_;
        asset = asset_;
        stable = stable_;
        feed = IAggregatorV3(feed_);
        swapAdapter = ISwapAdapter(swapAdapter_);
        pocketWei = pocketWei_;
        lastDutySettle = uint64(block.timestamp);
        _original = address(this);
    }

    // ------------------------------------------------------------- config

    function setFeeCap(uint256 cap_) external onlyOwner noDelegateCall {
        if (cap_ == 0) revert ZeroAmount();
        feeCap = cap_;
        emit FeeCapSet(cap_);
    }

    function setSlippage(uint64 bps_) external onlyOwner noDelegateCall {
        if (bps_ >= 10_000) revert BadParams();
        slippageBps = bps_;
        emit SlippageSet(bps_);
    }

    function setFeed(address feed_) external onlyOwner noDelegateCall {
        if (feed_ == address(0)) revert ZeroAddress();
        feed = IAggregatorV3(feed_);
        emit FeedSet(feed_);
    }

    function setSwapAdapter(address adapter_) external onlyOwner noDelegateCall {
        if (adapter_ == address(0)) revert ZeroAddress();
        swapAdapter = ISwapAdapter(adapter_);
        emit SwapAdapterSet(adapter_);
    }

    // ------------------------------------------------------------- custody

    function depositAsset(uint256 amount_) external onlyOwner noDelegateCall {
        if (amount_ == 0) revert ZeroAmount();
        emit Deposited(msg.sender, asset, amount_);
        if (!_pull(asset, msg.sender, amount_)) revert TransferFailed();
        _collectFees(); // a deposit is a cash event (ADR-GAS)
    }

    function depositStable(uint256 amount_) external onlyOwner noDelegateCall {
        if (amount_ == 0) revert ZeroAmount();
        emit Deposited(msg.sender, stable, amount_);
        if (!_pull(stable, msg.sender, amount_)) revert TransferFailed();
        _collectFees();
    }

    /// @notice v2 (ADR-ENTRY amendment 03.12): the minting factory
    ///         deposits on behalf of a SOURCE (the completion lane's
    ///         finisher — the vault pulls from it, the factory never
    ///         holds anything). Deposits only ADD to the owner's
    ///         balances; the cash-event fee settlement runs as for any
    ///         deposit. The known grief trade-off (disclosed): a third
    ///         party can gift into a safe, skewing the share math
    ///         toward a paid guard action — irrational at our fees.
    function depositStableFor(address source_, uint256 amount_) external onlyFactory noDelegateCall {
        if (amount_ == 0) revert ZeroAmount();
        emit Deposited(source_, stable, amount_);
        if (!_pull(stable, source_, amount_)) revert TransferFailed();
        _collectFees();
    }

    function depositAssetFor(address source_, uint256 amount_) external onlyFactory noDelegateCall {
        if (amount_ == 0) revert ZeroAmount();
        emit Deposited(source_, asset, amount_);
        if (!_pull(asset, source_, amount_)) revert TransferFailed();
        _collectFees();
    }

    /// @notice The exit that always works: fees settle bounded out of
    ///         the stable side first (a failing settlement DEFERS —
    ///         accrued debt stays, the exit never blocks), then both
    ///         balances leave in full.
    function withdrawAll() external onlyOwner noDelegateCall {
        _collectFees();
        uint256 assetAmt = assetBalance();
        uint256 stableAmt = stableBalance();
        emit Withdrawn(msg.sender, assetAmt, stableAmt);
        if (assetAmt > 0 && !_push(asset, msg.sender, assetAmt)) revert TransferFailed();
        if (stableAmt > 0 && !_push(stable, msg.sender, stableAmt)) revert TransferFailed();
    }

    // ------------------------------------------------------------- views

    function assetToken() external view override returns (address) {
        return asset;
    }

    function stableToken() external view override returns (address) {
        return stable;
    }

    function assetBalance() public view override returns (uint256) {
        return IERC20(asset).balanceOf(address(this));
    }

    function stableBalance() public view override returns (uint256) {
        return IERC20(stable).balanceOf(address(this));
    }

    /// @notice Current share of the risky asset (bps of total value).
    ///         0 when the feed is dead or the safe is empty.
    function shareBps() external view returns (uint256) {
        uint256 price = _price();
        if (price == 0) return 0;
        uint256 total = _totalValue(price);
        if (total == 0) return 0;
        return _assetValue(price) * 10_000 / total;
    }

    // ------------------------------------------------------------- guard actions

    /// @notice Trim back toward the target share: sells asset when the
    ///         share is above target+band; a no-op inside the band.
    ///         The share runs on TRADABLE capital — the stable below
    ///         the pocket floor is prepaid service money, not risk
    ///         capital (ADR-DUTY §2).
    function guardTrim(uint256 targetBps_, uint256 bandBps_)
        external
        override
        onlyExecutor
        noDelegateCall
        returns (uint256 amountIn, uint256 amountOut)
    {
        uint256 price = _price();
        if (price == 0) return (0, 0);
        uint256 total = _assetValue(price) + _tradableStable();
        if (total == 0) return (0, 0);
        uint256 share = _assetValue(price) * 10_000 / total;
        if (share <= targetBps_ + bandBps_) return (0, 0);
        uint256 desired = total * targetBps_ / 10_000;
        amountIn = (_assetValue(price) - desired) * 1e20 / price;
        if (amountIn == 0) return (0, 0);
        amountOut = _swap(1, asset, stable, amountIn);
    }

    /// @notice Sell `fractionBps` of the current asset balance
    ///         (10_000 = full exit).
    function guardExit(uint256 fractionBps_)
        external
        override
        onlyExecutor
        noDelegateCall
        returns (uint256 amountIn, uint256 amountOut)
    {
        if (fractionBps_ == 0 || fractionBps_ > 10_000) return (0, 0);
        amountIn = assetBalance() * fractionBps_ / 10_000;
        if (amountIn == 0) return (0, 0);
        amountOut = _swap(2, asset, stable, amountIn);
    }

    /// @notice Buy the asset back up to the target share when the
    ///         share is below target-band; a no-op at/above the band.
    ///         Trades only the stable ABOVE the pocket floor — the
    ///         reserve is never spent on the risky leg (ADR-DUTY §2).
    function guardRebuy(uint256 targetBps_, uint256 bandBps_)
        external
        override
        onlyExecutor
        noDelegateCall
        returns (uint256 amountIn, uint256 amountOut)
    {
        uint256 price = _price();
        if (price == 0) return (0, 0);
        uint256 tradable = _tradableStable();
        uint256 assetValue = _assetValue(price);
        uint256 total = assetValue + tradable;
        if (total == 0) return (0, 0);
        uint256 share = assetValue * 10_000 / total;
        if (share >= targetBps_ - bandBps_) return (0, 0);
        uint256 desired = total * targetBps_ / 10_000;
        amountIn = desired - assetValue; // affordable by construction (target < 100%)
        if (amountIn == 0 || amountIn > tradable) return (0, 0);
        amountOut = _swap(3, stable, asset, amountIn);
    }

    /// @notice The rotation carry (ADR-TREND-CORE §5): the WHOLE stable
    ///         side leaves to the client's other safe, after this
    ///         safe's accrued fees settle (a cash event, bounded out of
    ///         the stable side — a failing settlement defers, the
    ///         carry never blocks). The asset side stays: rotation is
    ///         defined for stable-waiting capital, and leftover asset
    ///         keeps its guard record on the old feed. Same-owner is
    ///         enforced HERE (both safes belong to one client);
    ///         admission (vaultKnown) is the executor's check.
    function rotateStableTo(address newVault_) external onlyExecutor noDelegateCall returns (uint256 amountMoved) {
        if (newVault_ == address(0) || newVault_ == address(this)) revert BadRotationTarget();
        if (GuardVault(newVault_).owner() != owner) revert RotationOwnerMismatch();
        _collectFees();
        amountMoved = stableBalance();
        if (amountMoved == 0) return 0;
        emit GuardRotated(newVault_, amountMoved);
        if (!_push(stable, newVault_, amountMoved)) revert TransferFailed();
    }

    // ------------------------------------------------------------- fees

    /// @notice Executor service fee: ACCRUED, never transferred here.
    ///         An anomalous charge reverts (cap = auto-refuse).
    function chargeFee(uint256 weiAmount_) external override onlyExecutor noDelegateCall {
        if (weiAmount_ == 0) revert ZeroAmount();
        if (weiAmount_ > feeCap) revert FeeAboveCap(weiAmount_, feeCap);
        accruedFees += weiAmount_;
        emit FeeAccrued(weiAmount_);
    }

    /// @dev Cash-event settlement: ACCRUED fees leave to the executor
    ///      out of the STABLE side, bounded by what is actually there;
    ///      a failing transfer defers (the debt stays accrued) — the
    ///      exit is never blocked by the fee circuit.
    ///      ADR-DUTY §3: this is now the MERGED obligations settlement
    ///      — ONE ledger, two sources (the duty meter + the action
    ///      fees), collected before anything leaves the safe. A
    ///      shortfall tries the penalty-free margin sale; whatever
    ///      remains uncollectible is written off (the meter resets —
    ///      "no remainder exists", the leak bounded by the month cap).
    function _collectFees() internal {
        if (_settling) {
            return; // the margin sale's own swap: no re-entry
        }
        uint256 duty = _dutyDebt();
        uint256 total = duty + accruedFees;
        if (total == 0) {
            return;
        }
        uint256 have = stableBalance();
        if (have < total) {
            // the penalty-free margin sale of the minimum (§4)
            _settling = true;
            _sellFor(total - have);
            _settling = false;
            have = stableBalance();
        }
        if (have == 0) {
            // nothing collectible: write the meter off, defer the fees
            lastDutySettle = uint64(block.timestamp);
            return;
        }
        _payObligations(duty, have < total ? have : total);
    }

    /// @dev The actual payment: duty first (service continuity), the
    ///      fee part second; ONE transfer to the executor. A failing
    ///      transfer defers the whole thing (non-standard token edge).
    function _payObligations(uint256 dutyDemand, uint256 payTotal) private {
        if (payTotal == 0) {
            return;
        }
        if (!_push(stable, executor, payTotal)) {
            return; // defer everything
        }
        uint256 payDuty = dutyDemand < payTotal ? dutyDemand : payTotal;
        uint256 payFees = payTotal - payDuty;
        accruedFees -= payFees;
        feesPaidOut += payFees;
        if (payFees > 0) {
            emit FeesCollected(executor, payFees);
        }
        lastDutySettle = uint64(block.timestamp); // no remainder exists
        if (payDuty > 0) {
            emit DutyCollected(payDuty);
        }
    }

    /// @dev The executor's LIVE tariff (the reconciliation knob), pulled
    ///      Compound-style from the immutable pair. A non-contract
    ///      executor answers 0 — no duty (the legacy-test pin).
    function _dutyRate() private view returns (uint256) {
        if (executor.code.length == 0) {
            return 0;
        }
        try IDutySource(executor).dutyTariffWei() returns (uint256 rate) {
            return rate;
        } catch {
            return 0;
        }
    }

    /// @dev The meter: elapsed × tariff / month, computed on demand
    ///      (sub-wei rounding), capped at one month — the monthly fix.
    function _dutyDebt() private view returns (uint256) {
        uint256 rate = _dutyRate();
        if (rate == 0) {
            return 0;
        }
        uint256 debt = (block.timestamp - lastDutySettle) * rate / DUTY_MONTH;
        return debt > rate ? rate : debt;
    }

    /// @notice The current duty debt (the meter, for tests and vitrine).
    function dutyDebtOf() external view returns (uint256) {
        return _dutyDebt();
    }

    /// @dev The penalty-free margin sale (ADR-DUTY §4): sell the MINIMUM
    ///      asset to cover `deficit` stables-wei. One quote-correction
    ///      step absorbs the spread; minOut = the deficit itself — a
    ///      fill below it reverts (caught: a thin moment defers or
    ///      stops, never a silent bad fill). GuardSwap kind 4.
    function _sellFor(uint256 deficit) private returns (bool) {
        uint256 price = _price();
        if (price == 0 || deficit == 0) {
            return false;
        }
        uint256 amountIn = deficit * 1e20 / price;
        if (amountIn == 0 || amountIn > assetBalance()) {
            return false;
        }
        ISwapAdapter ad = swapAdapter;
        try ad.getAmountOut(asset, stable, amountIn) returns (uint256 quoted) {
            if (quoted < deficit) {
                amountIn = amountIn * deficit / quoted + 1; // one correction step
                if (amountIn > assetBalance()) {
                    return false;
                }
            }
        } catch {
            return false;
        }
        if (!_approve(asset, address(ad), amountIn)) {
            return false;
        }
        try ad.swap(asset, stable, amountIn, deficit) returns (uint256 got) {
            emit GuardSwap(4, asset, stable, amountIn, got); // P9: after the fill
            return true;
        } catch {
            return false; // a thin moment: quiet defer
        }
    }

    /// @notice The binary monthly invoice (ADR-DUTY §4): the executor
    ///         collects the full demand — the duty meter (capped at
    ///         one month at the CURRENT tariff) plus accrued action
    ///         fees — stage 0 from the stable side, stage 1 via the
    ///         margin sale, stage 2 = NOTHING PARTIAL: no collection,
    ///         the meter stands for the retry, the service stops.
    function guardDuty() external override onlyExecutor noDelegateCall returns (uint8 stage, uint256 collected) {
        uint256 duty = _dutyDebt();
        uint256 total = duty + accruedFees;
        if (total == 0) {
            return (0, 0);
        }
        uint256 have = stableBalance();
        uint8 viaSale = 0;
        if (have < total) {
            _settling = true;
            if (_sellFor(total - have)) {
                viaSale = 1;
            }
            _settling = false;
            have = stableBalance();
        }
        if (have >= total) {
            _payObligations(duty, total);
            return (viaSale, total);
        }
        return (2, 0); // binary: the debt stands, nothing partial
    }

    /// @dev The tradable stable: the side above the pocket floor.
    function _tradableStable() private view returns (uint256) {
        uint256 s = stableBalance();
        return s > pocketWei ? s - pocketWei : 0;
    }

    // ------------------------------------------------------------- internals

    /// @dev The swap transit: exact per-swap allowance, minOut from
    ///      the live quote minus the slippage bound. A fill below the
    ///      bound reverts — a silent bad fill is worse than a paid
    ///      revert (the executor retries on the next event). The
    ///      event carries the real amounts, hence after the fill.
    function _swap(uint8 kind, address tokenIn, address tokenOut, uint256 amountIn)
        private
        returns (uint256 amountOut)
    {
        ISwapAdapter ad = swapAdapter;
        uint256 quoted = ad.getAmountOut(tokenIn, tokenOut, amountIn);
        uint256 minOut = quoted * (10_000 - slippageBps) / 10_000;
        if (!_approve(tokenIn, address(ad), amountIn)) revert TransferFailed();
        amountOut = ad.swap(tokenIn, tokenOut, amountIn, minOut);
        emit GuardSwap(kind, tokenIn, tokenOut, amountIn, amountOut);
        _collectFees(); // a swap is a capital transit — a cash event
    }

    function _price() private view returns (uint256) {
        (, int256 answer,,,) = feed.latestRoundData();
        return answer > 0 ? uint256(answer) : 0;
    }

    /// @dev Asset value in stable-wei: balance(1e18) × price(1e8) / 1e20.
    function _assetValue(uint256 price) private view returns (uint256) {
        return assetBalance() * price / 1e20;
    }

    function _totalValue(uint256 price) private view returns (uint256) {
        return _assetValue(price) + stableBalance();
    }

    function _pull(address token, address from, uint256 amount) private returns (bool) {
        (bool ok, bytes memory ret) =
            token.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", from, address(this), amount));
        return ok && (ret.length == 0 || abi.decode(ret, (bool)));
    }

    function _push(address token, address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        return ok && (ret.length == 0 || abi.decode(ret, (bool)));
    }

    function _approve(address token, address spender, uint256 amount) private returns (bool) {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSignature("approve(address,uint256)", spender, amount));
        return ok && (ret.length == 0 || abi.decode(ret, (bool)));
    }
}

interface IERC20 {
    function balanceOf(address) external view returns (uint256);
}
