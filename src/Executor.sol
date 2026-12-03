// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IAssetVault} from "./AssetVault.sol";
import {IGasVault} from "./GasVault.sol";
import {IPoolAdapter} from "./IPoolAdapter.sol";
import {IGuardVault, IGuardFactory, GuardItem} from "./IGuardVault.sol";
import {IAggregatorV3} from "./IAggregatorV3.sol";
import {AbstractCallback} from "reactive-lib-omni/base/AbstractCallback.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";

/// @title Executor v3 — carries out instructions from the brain
///        (ADR-GAS-ARCHITECTURE: pay-on-delivery)
/// @notice The single valid callback sender is the brain (RulesEngine):
///         rebalance. Service fees are billed to the safe the work was
///         done for (accrued on the safe, settled at its cash events)
///         and the tank self-sustains: everything above the tank target
///         is swept into the fund as margin. Capital work goes through
///         the AssetVault, fuel margins through the GasVault fund.
///         Per-chain instances on expansion (same code, new deploy).
/// @dev A vault slice for the multi-asset executor: both branches (ETH
///      AssetVault and Erc20AssetVault) satisfy this interface.
interface IExecutorVault {
    function rebalanceTarget() external view returns (uint256);
    function deployToPool(address adapter, uint256 amount) external;
    function recallFromPool(address adapter, uint256 amount) external;
    function inPoolOf(address adapter) external view returns (uint256);
    function poolAdapterCount() external view returns (uint256);
    function poolAdapters(uint256 i) external view returns (address);
}

/// @dev Minimal read side of the fee tokens (the guard vertical's
///      stable); transfers go through the checked low-level house
///      pattern.
interface IERC20Balance {
    function balanceOf(address) external view returns (uint256);
}

/// @dev ERC-8056 (Scaled UI Amount): the pending corporate-action
///      calendar of a stock token, readable on THIS chain — the
///      dividend accrual window probe (ADR-ENTRY §7).
interface IERC8056Pending {
    function uiMultiplier() external view returns (uint256);
    function newUIMultiplier() external view returns (uint256);
    function effectiveAt() external view returns (uint256);
}

contract Executor is AbstractCallback {
    /// @notice Partners are replaceable by the owner; the sender guards
    ///         (brain/cashier) are immutable on purpose.
    ///         v3: a REGISTRY of safes — the constructor's safe is first
    ///         in the list, addVault/removeVault manage the rest (multi-asset).
    IExecutorVault[] public vaults;
    mapping(address => bool) public isVault;
    IGasVault public gasVault;

    /// @notice ETH tank: below the threshold → ExecutorLowEth event —
    ///         a loud alarm (pay-on-delivery: the tank self-sustains on
    ///         billed fees + deploy-time seed; a cry means tariffs need
    ///         recalibration, not a manual refill path).
    uint256 public ethLowThreshold = 0.005 ether;

    /// @notice Pay-on-delivery (ADR-GAS): the service fee billed to a
    ///         safe per served action (gas-unit based, owner-calibrated
    ///         from live measurements; every change announced).
    uint256 public feePerActionWei = 0.002 ether;

    /// @notice The tank target: everything above it is swept into the
    ///         fund (GasVault) as margin at the end of each action.
    uint256 public tankTargetWei = 0.02 ether;

    /// @notice Minimum APY gap (WAD/yr) to move capital between pools;
    ///         below it the placement stays (gate against rate flapping).
    uint256 public minSpreadWad = 0.01e18;

    uint256 public rebalanceCount;
    uint256 public feesBilled;

    // ------------------------------------------------------------------
    // Guard vertical (ADR-GUARD-RULES, 25.11): the brain computes WHEN
    // (price history), THIS contract verifies NOW — freshness and the
    // exit bound against the live feed — then acts through the guard
    // safe. Pay-on-delivery: only a real swap is billed.
    // ------------------------------------------------------------------

    uint8 public constant GUARD_TRIM = 1;
    uint8 public constant GUARD_EXIT = 2;
    uint8 public constant GUARD_REBUY = 3;
    uint8 public constant GUARD_PAUSE = 4;
    uint8 public constant GUARD_RESUME = 5;
    uint8 public constant GUARD_ROTATE = 6;
    /// @dev ADR-DUTY §4: the binary monthly invoice. No amount on the
    ///      wire — the safe reads the executor's own LIVE tariff.
    uint8 public constant GUARD_INVOICE = 7;

    /// @notice The monthly duty tariff in stable-wei (ADR-DUTY §1):
    ///         LIVE owner knob — the monthly reconciliation sets it to
    ///         the actual burn × 1.10; the safes PULL it at every
    ///         settlement (the single source of truth).
    uint256 public dutyTariffWei;

    /// @notice Duty service state per safe: stopped safes skip guard
    ///         items until a delivery retry collects the standing
    ///         demand and heals them (ADR-DUTY §5).
    mapping(address => bool) public dutyStopped;

    /// @notice The service is paid until (the vitrine's date).
    mapping(address => uint256) public paidUntil;

    /// @dev Skip reasons: 1 stale/sane answer, 2 paused, 3 recovered,
    ///      4 unknown vault, 5 the vault call failed (isolated: one
    ///      failing client never blocks the rest of the batch).
    uint8 public constant GUARD_SKIP_STALE = 1;
    uint8 public constant GUARD_SKIP_PAUSED = 2;
    uint8 public constant GUARD_SKIP_RECOVERED = 3;
    uint8 public constant GUARD_SKIP_VAULT = 4;
    uint8 public constant GUARD_SKIP_VAULT_FAILED = 5;
    /// @dev ADR-TREND-CORE §8: an ENTRY (REBUY with a bound) whose
    ///      breakout faded before delivery — the live price fell back
    ///      below the trigger level.
    uint8 public constant GUARD_SKIP_FADED = 6;
    /// @dev ADR-ENTRY §7(б): a soft sell (TRIM or the 50% exit) inside
    ///      the dividend accrual window — holding through the payout
    ///      beats selling hours before it. The hard exit (100%) never
    ///      waits: capital protection outranks the accrual.
    uint8 public constant GUARD_SKIP_DIVIDEND = 8;
    /// @dev ADR-DUTY §5: the safe's duty service is stopped (the
    ///      binary invoice failed twice — stage 2); items skip until
    ///      a topped-up safe heals on the delivery retry.
    uint8 public constant GUARD_SKIP_DUTY = 7;

    /// @notice Feed freshness bound at execution time (the brain has
    ///         its own per-rule bound; this is the second echelon).
    uint64 public guardMaxStalenessSec = 900;

    /// @dev Multi-client (D-2611-3): the batch carries the vaults;
    ///      admission is PULLED from the door at action time (ADR-GUARD-
    ///      RULES §8: the factory is the registry — "the factory
    ///      registers every created safe", without the executor keeping
    ///      a copy or a second admission role). Defense in depth on top
    ///      of the brain's own client list: a brain that invents a
    ///      vault the door never made is refused here. Zero (or a
    ///      failing factory) = every vault item skips — the batch
    ///      itself never reverts.
    address public guardFactory;
    mapping(address => bool) public guardPaused; // asset → pause flag

    event GuardFactorySet(address indexed factory);
    event GuardFeesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event GuardPolicySet(uint64 maxStalenessSec);
    event GuardActed(uint8 indexed kind, address indexed asset, uint256 price, uint256 amountIn, uint256 amountOut);
    event GuardSkipped(uint8 indexed kind, address indexed feed, address indexed asset, uint8 reason);
    /// @dev ADR-DUTY §4/§5: the binary invoice outcomes — paid (the
    ///      collected amount) or the stop cry (the safe owes a month).
    event DutyPaid(address indexed vault, uint256 collected);
    event DutyStopped(address indexed vault);
    event DutyTariffSet(uint256 tariffWei);
    event GuardPaused(address indexed asset, address indexed feed);
    event GuardResumed(address indexed asset, address indexed feed);

    error BadGuardKind();
    error InsufficientFees(uint256 asked, uint256 available);
    error InsufficientEth(uint256 asked, uint256 available);

    event Rebalanced(address indexed sender, uint256 originBlockNumber, uint256 amount);
    event VaultAdded(address indexed vault);
    event VaultRemoved(address indexed vault);
    event ExecutorLowEth(uint256 balance, uint256 threshold);
    event VaultsRewired(address indexed assetVault, address indexed gasVault);
    event VaultUnpaid(address indexed vault);
    event MarginSwept(uint256 weiAmount);
    event EthTankSwept(address indexed to, uint256 weiAmount);
    event FeeTariffSet(uint256 feePerActionWei, uint256 tankTargetWei);

    error NotOwner();
    error ZeroAddress();
    error BadMargin();

    address private owner;

    /// @dev P10: immutable address against delegatecall.
    address private immutable _original;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier noDelegateCall() {
        if (address(this) != _original) revert DelegateCallNotAllowed();
        _;
    }

    error DelegateCallNotAllowed();

    constructor(address rulesEngine_, IPayable callbackProxy_, IExecutorVault assetVault_, IGasVault gasVault_)
        AbstractCallback(callbackProxy_, rulesEngine_)
    {
        owner = msg.sender;
        vaults.push(assetVault_);
        isVault[address(assetVault_)] = true;
        emit VaultAdded(address(assetVault_));
        gasVault = gasVault_;
        _original = address(this);
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }

    /// @notice Multi-asset: add a safe (with its own pool adapters).
    function addVault(IExecutorVault vault_) external onlyOwner noDelegateCall {
        if (address(vault_) == address(0)) revert ZeroAddress();
        if (isVault[address(vault_)]) revert ZeroAddress(); // already present
        isVault[address(vault_)] = true;
        vaults.push(vault_);
        emit VaultAdded(address(vault_));
    }

    function removeVault(IExecutorVault vault_) external onlyOwner noDelegateCall {
        if (!isVault[address(vault_)]) revert ZeroAddress();
        isVault[address(vault_)] = false;
        uint256 len = vaults.length;
        for (uint256 i = 0; i < len; i++) {
            if (address(vaults[i]) == address(vault_)) {
                vaults[i] = vaults[len - 1];
                vaults.pop();
                break;
            }
        }
        emit VaultRemoved(address(vault_));
    }

    /// @notice Battery replacement (gas is shared per chain).
    function setGasVault(IGasVault gasVault_) external onlyOwner noDelegateCall {
        if (address(gasVault_) == address(0)) revert ZeroAddress();
        gasVault = gasVault_;
        emit VaultsRewired(address(0), address(gasVault_));
    }

    /// @notice Tariffs are money: every retune is announced on-chain.
    event EthLowThresholdSet(uint256 threshold);
    event MinSpreadSet(uint256 minSpreadWad);

    function setEthLowThreshold(uint256 threshold_) external onlyOwner noDelegateCall {
        ethLowThreshold = threshold_;
        emit EthLowThresholdSet(threshold_);
    }

    function setMinSpread(uint256 minSpreadWad_) external onlyOwner noDelegateCall {
        minSpreadWad = minSpreadWad_;
        emit MinSpreadSet(minSpreadWad_);
    }

    /// @notice Pay-on-delivery tariff (ADR-GAS): fee per served action
    ///         and the tank target above which margins are swept.
    function setFeeTariff(uint256 feePerActionWei_, uint256 tankTargetWei_) external noDelegateCall onlyOwner {
        feePerActionWei = feePerActionWei_;
        tankTargetWei = tankTargetWei_;
        emit FeeTariffSet(feePerActionWei_, tankTargetWei_);
    }

    /// @notice The duty tariff (ADR-DUTY §1): the LIVE reconciliation
    ///         knob — the monthly actual burn × 1.10. Zero refuses new
    ///         onboarding at the door (the factory checks).
    function setDutyTariff(uint256 tariffWei_) external noDelegateCall onlyOwner {
        dutyTariffWei = tariffWei_;
        emit DutyTariffSet(tariffWei_);
    }

    /// @notice Wire the door (the guard safe factory): its registry is
    ///         the admission, asked at action time. Zero unwires the
    ///         guard surface entirely (the kill-switch: every vault
    ///         item skips loudly; pause/resume items still land).
    function setGuardFactory(address factory_) external onlyOwner noDelegateCall {
        guardFactory = factory_;
        emit GuardFactorySet(factory_);
    }

    /// @dev The admission pull, isolated: a factory that is unset,
    ///      absent or reverting yields "not admitted" — one door's bad
    ///      day never reverts the batch (the chargeFee isolation
    ///      pattern).
    function _admitted(address vault_) private view returns (bool) {
        if (guardFactory == address(0)) {
            return false;
        }
        try IGuardFactory(guardFactory).vaultKnown(vault_) returns (bool known) {
            return known;
        } catch {
            return false;
        }
    }

    function setGuardStaleness(uint64 maxStalenessSec_) external onlyOwner noDelegateCall {
        guardMaxStalenessSec = maxStalenessSec_;
        emit GuardPolicySet(maxStalenessSec_);
    }

    /// @notice Withdraw settled guard fees: the stable-denominated
    ///         system income of the guard vertical (the pay-on-delivery
    ///         path: accrue on the safe → settle at its cash events →
    ///         here to the treasury). User capital transits the safes —
    ///         the executor's token balance is fees only (P5: this
    ///         touches system income, never a client's funds).
    function withdrawGuardFees(address token_, address to_, uint256 amount_) external onlyOwner noDelegateCall {
        if (token_ == address(0) || to_ == address(0)) revert ZeroAddress();
        uint256 bal = IERC20Balance(token_).balanceOf(address(this));
        if (amount_ > bal) revert InsufficientFees(amount_, bal);
        (bool ok,) = token_.call(abi.encodeWithSignature("transfer(address,uint256)", to_, amount_));
        if (!ok) revert TransferFailed(); // the AbstractPayer error, reused
        emit GuardFeesWithdrawn(token_, to_, amount_);
    }

    /// @notice Owner exit for the ETH tank (the ethereum.org withdrawal
    ///         pattern / the Yearn sweep convention: no value stays
    ///         locked in a contract forever). The tank is operator gas
    ///         money — sweeping it parks the guard vertical
    ///         (ExecutorLowEth cries, deliveries stop), never traps it.
    function sweepEthTank(address to_, uint256 amount_) external onlyOwner noDelegateCall {
        if (to_ == address(0)) revert ZeroAddress();
        uint256 bal = address(this).balance;
        if (amount_ > bal) revert InsufficientEth(amount_, bal);
        (bool ok,) = to_.call{value: amount_}("");
        if (!ok) revert TransferFailed();
        emit EthTankSwept(to_, amount_);
    }

    /// @notice The guard entry point (multi-client, D-2611-3): ONE
    ///         batched callback per price event, one item per client
    ///         whose ladder fired. The brain computed WHEN from each
    ///         client's own history; THIS re-verifies NOW: the feed
    ///         answer is positive and fresh (staleness), the pause
    ///         flag is down, and for EXIT the live price is still
    ///         at/below the trigger bound (between the reaction and
    ///         the delivery the price may have recovered — then a
    ///         quiet skip, the "rates re-checked locally" canon).
    ///         PAUSE/RESUME are about the feed itself: no freshness
    ///         check, no bill.
    /// @dev Item isolation: a failing or unknown vault is SKIPPED with
    ///      an event — one client's bad day never blocks the rest of
    ///      the batch (a revert here would block EVERYONE).
    /// @dev The wire format is FLAT: sender FIRST (the network's
    ///      first-payload-slot substitution), then the shared event
    ///      context, then the items.
    function guardAction(
        address sender_,
        address feed_,
        address asset_,
        uint256 originBlockNumber_,
        GuardItem[] calldata items_
    ) external noDelegateCall onlyServiceProvider onlyCallbackSender(sender_) {
        originBlockNumber_; // causal-feed bookkeeping: the events carry it
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(feed_).latestRoundData();
        bool sane = answer > 0;
        bool fresh = sane && block.timestamp <= updatedAt + guardMaxStalenessSec;
        uint256 price = sane ? uint256(answer) : 0;

        for (uint256 i = 0; i < items_.length; i++) {
            GuardItem calldata it = items_[i];

            if (it.kind == GUARD_PAUSE) {
                guardPaused[asset_] = true;
                emit GuardPaused(asset_, feed_);
                continue;
            }
            if (it.kind == GUARD_RESUME) {
                guardPaused[asset_] = false;
                emit GuardResumed(asset_, feed_);
                continue;
            }
            if (
                it.kind != GUARD_TRIM && it.kind != GUARD_EXIT && it.kind != GUARD_REBUY && it.kind != GUARD_ROTATE
                    && it.kind != GUARD_INVOICE
            ) {
                revert BadGuardKind();
            }

            if (guardPaused[asset_]) {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_PAUSED);
                continue;
            }
            if (!fresh) {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_STALE);
                continue;
            }
            if (it.kind == GUARD_EXIT && price > it.bound) {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_RECOVERED);
                continue;
            }
            // ADR-TREND-CORE §8: the entry direction — the breakout must
            // still hold at delivery; a faded breakout is a quiet skip.
            if (it.kind == GUARD_REBUY && it.bound != 0 && price < it.bound) {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_FADED);
                continue;
            }
            // ADR-ENTRY §7(б): a soft sell inside the accrual window
            // waits out the payout; the hard exit never waits.
            if (_dividendWindowSoon(asset_) && (it.kind == GUARD_TRIM || (it.kind == GUARD_EXIT && it.param != 10_000)))
            {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_DIVIDEND);
                continue;
            }
            if (!_admitted(it.vault)) {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_VAULT);
                continue;
            }
            if (it.kind == GUARD_INVOICE) {
                // the binary monthly call (ADR-DUTY §4) — no billing: the
                // collection IS the payment
                _invoiceItem(it, feed_, asset_);
                continue;
            }
            // ADR-DUTY §5: a stopped safe heals first — a topped-up vault
            // collects on this very delivery and the item proceeds
            if (dutyStopped[it.vault] && !_dutyHeal(it.vault)) {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_DUTY);
                continue;
            }
            if (it.kind == GUARD_ROTATE) {
                // the stable carry (ADR-TREND-CORE §5): same-owner is the
                // vault's check, admission of the TARGET is ours
                _rotateItem(it, feed_, asset_, price);
                continue;
            }

            (bool ok, bytes memory ret) = it.kind == GUARD_EXIT
                ? it.vault.call(abi.encodeWithSelector(IGuardVault.guardExit.selector, it.param))
                : ((it.kind == GUARD_TRIM)
                        ? it.vault.call(abi.encodeWithSelector(IGuardVault.guardTrim.selector, it.param, it.param2))
                        : it.vault.call(abi.encodeWithSelector(IGuardVault.guardRebuy.selector, it.param, it.param2)));
            if (!ok) {
                emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_VAULT_FAILED);
                continue;
            }
            (uint256 inAmt, uint256 outAmt) = abi.decode(ret, (uint256, uint256));
            if (inAmt == 0 && outAmt == 0) {
                continue; // inside the band: a no-op is not a served action
            }

            // P9: the causal-feed event precedes the external billing call.
            emit GuardActed(it.kind, asset_, price, inAmt, outAmt);

            // Pay-on-delivery (ADR-GAS): bill the served safe only.
            (bool okFee,) = it.vault.call(abi.encodeWithSignature("chargeFee(uint256)", feePerActionWei));
            if (okFee) {
                feesBilled += feePerActionWei;
            } else {
                emit VaultUnpaid(it.vault);
            }
        }
        _sweepMargin();
        _checkEth();
    }

    /// @dev The binary invoice (ADR-DUTY §4): guardDuty() on the safe —
    ///      stage 0/1 pays (DutyPaid, paidUntil +30d, the stop clears),
    ///      stage 2 stops the service with the cry. Isolated frame: the
    ///      guardAction loop stays stack-thin. No billing: the
    ///      collection IS the payment.
    function _invoiceItem(GuardItem calldata it, address feed_, address asset_) private {
        (bool ok, bytes memory ret) = it.vault.call(abi.encodeWithSelector(IGuardVault.guardDuty.selector));
        if (!ok) {
            emit GuardSkipped(GUARD_INVOICE, feed_, asset_, GUARD_SKIP_VAULT_FAILED);
            return;
        }
        (uint8 stage, uint256 collected) = abi.decode(ret, (uint8, uint256));
        if (stage == 2) {
            dutyStopped[it.vault] = true;
            emit DutyStopped(it.vault);
            return;
        }
        if (collected > 0) {
            dutyStopped[it.vault] = false;
            paidUntil[it.vault] = block.timestamp + 30 days;
            emit DutyPaid(it.vault, collected);
        }
    }

    /// @dev The stopped-safe heal (ADR-DUTY §5): retry the collection —
    ///      success clears the stop (the paused item proceeds), stage 2
    ///      keeps it stopped. Returns true when the service is live.
    function _dutyHeal(address vault_) private returns (bool) {
        (bool ok, bytes memory ret) = vault_.call(abi.encodeWithSelector(IGuardVault.guardDuty.selector));
        if (!ok) {
            return false;
        }
        (uint8 stage, uint256 collected) = abi.decode(ret, (uint8, uint256));
        if (stage == 2) {
            return false;
        }
        if (collected > 0) {
            dutyStopped[vault_] = false;
            paidUntil[vault_] = block.timestamp + 30 days;
            emit DutyPaid(vault_, collected);
        }
        return true;
    }

    /// @dev The rotation carry (ADR-TREND-CORE §5): the FROM safe is
    ///      `it.vault`, the TO safe is `it.param`; same-owner is the
    ///      vault's own check, admission of the TARGET is ours. The
    ///      move is not billed — the following REBUY bills on its
    ///      swap; an empty carry is a quiet no-op. Isolated frame: the
    ///      guardAction loop stays thin (stack).
    function _rotateItem(GuardItem calldata it, address feed_, address asset_, uint256 price) private {
        address to = address(uint160(it.param));
        if (to == address(0) || to == it.vault) {
            emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_VAULT);
            return;
        }
        if (!_admitted(to)) {
            emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_VAULT);
            return;
        }
        (bool ok, bytes memory ret) = it.vault.call(abi.encodeWithSelector(IGuardVault.rotateStableTo.selector, to));
        if (!ok) {
            emit GuardSkipped(it.kind, feed_, asset_, GUARD_SKIP_VAULT_FAILED);
            return;
        }
        uint256 moved = abi.decode(ret, (uint256));
        if (moved == 0) {
            return; // nothing to carry: not a served action
        }
        // P9: the causal-feed event, before any external call.
        emit GuardActed(GUARD_ROTATE, asset_, price, moved, 0);
    }

    /// @dev The feed re-verification, isolated: the 5-value
    ///      latestRoundData destructure lives in a small frame.
    ///      Returns (price, 0) when the action may proceed, else
    ///      (0, skipReason).
    function _verifyFeed(address feed_, uint8 kind_, uint256 bound_)
        private
        view
        returns (uint256 price, uint8 skipReason)
    {
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(feed_).latestRoundData();
        if (answer <= 0) {
            return (0, GUARD_SKIP_STALE);
        }
        if (block.timestamp > updatedAt + guardMaxStalenessSec) {
            return (0, GUARD_SKIP_STALE);
        }
        if (kind_ == GUARD_EXIT && uint256(answer) > bound_) {
            return (0, GUARD_SKIP_RECOVERED);
        }
        return (uint256(answer), 0);
    }

    /// @notice Rebalance: local decision at execution time. Rates are
    ///         compared via adapter views on THIS chain (fresher than
    ///         any event-carried data); idle free capital is placed
    ///         unconditionally, a move between pools only above
    ///         minSpreadWad. Capital transits THROUGH the safe
    ///         (recall → deploy); the executor never holds it.
    function rebalance(address sender_, uint256 originBlockNumber_)
        external
        noDelegateCall
        onlyServiceProvider
        onlyCallbackSender(sender_)
    {
        uint256 moved = _placeCapital();
        rebalanceCount += 1;
        emit Rebalanced(sender_, originBlockNumber_, moved);
        // Pay-on-delivery (ADR-GAS): the work is done — bill the served
        // safes, keep the tank at target, sweep the margin into the fund.
        _billVaults();
        _sweepMargin();
        _checkEth(); // a loud alarm when the tank is low (recalibrate)
    }

    /// @dev Multi-asset: every safe is rebalanced independently — the
    ///      best/worst pool is computed by ITS own adapters.
    function _placeCapital() private returns (uint256 moved) {
        uint256 len = vaults.length;
        for (uint256 v = 0; v < len; v++) {
            IExecutorVault vault = vaults[v];
            uint256 n = vault.poolAdapterCount();
            if (n < 2) {
                if (n == 1) {
                    // a single pool: simply place the free capital
                    uint256 freeSolo = vault.rebalanceTarget();
                    if (freeSolo > 0) {
                        vault.deployToPool(vault.poolAdapters(0), freeSolo);
                        moved += freeSolo;
                    }
                }
                continue;
            }
            uint256 bestRate;
            address best;
            {
                address first = vault.poolAdapters(0);
                best = first;
                bestRate = IPoolAdapter(first).supplyRatePerYear();
            }
            address worst = best;
            uint256 worstRate = bestRate;
            for (uint256 i = 1; i < n; i++) {
                address a = vault.poolAdapters(i);
                uint256 r = IPoolAdapter(a).supplyRatePerYear();
                if (r > bestRate) {
                    // a tie — the early pool stays (tie→poolA)
                    bestRate = r;
                    best = a;
                }
                if (r < worstRate) {
                    worstRate = r;
                    worst = a;
                }
            }
            uint256 spread = bestRate - worstRate;
            uint256 inWorst = vault.inPoolOf(worst);
            if (inWorst > 0 && spread >= minSpreadWad) {
                vault.recallFromPool(worst, inWorst);
                moved = inWorst;
            }
            uint256 free = vault.rebalanceTarget();
            if (free > 0) {
                vault.deployToPool(best, free);
                moved += free;
            }
        }
    }

    /// @notice Pay-on-delivery billing: every served safe is charged
    ///         the action fee (accrued on the safe — never a transfer
    ///         here, a fully staked safe cannot fail to pay). A vault
    ///         that refuses (cap, unknown selector) is skipped loudly
    ///         and never blocks the others.
    function _billVaults() private {
        if (feePerActionWei == 0) {
            return;
        }
        uint256 len = vaults.length;
        for (uint256 v = 0; v < len; v++) {
            (bool ok,) = address(vaults[v]).call(abi.encodeWithSignature("chargeFee(uint256)", feePerActionWei));
            if (ok) {
                feesBilled += feePerActionWei;
            } else {
                emit VaultUnpaid(address(vaults[v]));
            }
        }
    }

    /// @dev The tank self-sustains: everything above the target is
    ///      margin — it leaves for the fund (the REACT half is fed from
    ///      there by the auto-faucet chain).
    function _sweepMargin() private {
        uint256 bal = address(this).balance;
        if (bal > tankTargetWei) {
            uint256 sweep = bal - tankTargetWei;
            emit MarginSwept(sweep); // P9: the event precedes the external call
            gasVault.treasuryIn{value: sweep}();
        }
    }

    /// @notice Pay off the callback-proxy debt from the balance and lift
    ///         the delivery pause. Incident #15 (12.11): a delivery
    ///         attempt at an empty tank leaves a debt; debt > 0 = the
    ///         proxy holds all deliveries (InDebt) and plain top-ups do
    ///         NOT clear it — only this payment does. Anyone may call:
    ///         the funds only ever go to the proxy for our own debt.
    function coverDebt() external {
        _coverDebt();
    }

    function _checkEth() private {
        uint256 bal = address(this).balance;
        if (bal < ethLowThreshold) {
            emit ExecutorLowEth(bal, ethLowThreshold);
        }
    }

    /// @dev ERC-8056 pending-action probe: a scheduled multiplier
    ///      change landing within 24h = an imminent accrual. A token
    ///      without the interface (or an address without code at all),
    ///      a non-scheduled state or a far deadline reads as "no
    ///      window" — never blocks the guard. Low-level calls on
    ///      purpose: the probe must be total for any asset address.
    function _dividendWindowSoon(address asset_) private view returns (bool) {
        (bool ok, bytes memory ret) = asset_.staticcall(abi.encodeWithSelector(IERC8056Pending.effectiveAt.selector));
        if (!ok || ret.length < 32) return false;
        uint256 eff = abi.decode(ret, (uint256));
        if (eff <= block.timestamp || eff > block.timestamp + 24 hours) return false;
        (ok, ret) = asset_.staticcall(abi.encodeWithSelector(IERC8056Pending.newUIMultiplier.selector));
        if (!ok || ret.length < 32) return false;
        uint256 next = abi.decode(ret, (uint256));
        (ok, ret) = asset_.staticcall(abi.encodeWithSelector(IERC8056Pending.uiMultiplier.selector));
        if (!ok || ret.length < 32) return false;
        return next != abi.decode(ret, (uint256));
    }

    /// @dev Callback payments and automatic debt covering — AbstractPayer
    ///      mechanics: the proxy calls pay() on delivery, ETH is charged
    ///      to the balance.
    receive() external payable override {}
}
