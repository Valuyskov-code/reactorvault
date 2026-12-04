// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "reactive-lib-omni/base/AbstractCallback.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";

/// @dev The minimal ERC20 the buyer touches (USDC, wREACT).
interface IERC20Minimal {
    function approve(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// @dev The Reactive Token Portal bridge on Base: wREACT in (approved),
///      native REACT out on 1597 at the recipient. The call fee is
///      block.basefee x gas_fee() — evaluated in the SAME BLOCK both
///      sides read (the same-block invariant), so the exact fee passes
///      the bridge's own check with zero overpay.
interface IBridge {
    function bridge(uint256 uniqueish, address recipient, uint256 amount) external payable;
    function gas_fee() external view returns (uint256);
}

/// @dev The Uniswap v4 PoolManager (Base, the verified ABI):
///      unlock(data) -> our unlockCallback; swap returns the packed
///      BalanceDelta (amount0 in the low 128 bits, amount1 in the high).
interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(
        address currency0,
        address currency1,
        uint24 fee,
        int24 tickSpacing,
        address hooks,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata hookData
    ) external returns (int256 balanceDelta);
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// @title RefuelBuyer — the auto-faucet's hand on Base (mainnet).
///        The outer loop of "set it and forget it": the family's REACT
///        burn is refilled before the horizon bites. Holds a small USDC
///        reserve (the service fees' operational float plus the
///        operator's seed); on the converter's callback — or the
///        owner's hand — buys wREACT in the Uniswap v4 REACT/USDC pool
///        DIRECTLY through the PoolManager (no router, no Permit2 hop:
///        one less seam between the float and the fuel) and bridges it
///        through the Reactive Token Portal: native REACT lands on
///        1597 straight at the depot. The path is proven live by the
///        04.12 probe run: $1.56 in, 842.85 REACT (a year of burn) out.
///
///        The seam is deliberately dumb: the buyer knows no horizons —
///        it converts and forwards. The converter (1597) decides WHEN;
///        the depot's own ward machinery decides who eats what. Nothing
///        here can touch a client's funds: the reserve is the
///        operator's float only, and every asset sweeps out (P5).
contract RefuelBuyer is AbstractCallback {
    /// @notice The callback arrived while the faucet is paused.
    error FaucetPaused();
    /// @notice Nothing to buy: the reserve is empty below the run cap.
    error NothingToBuy(uint256 have, uint256 cap);
    /// @notice The swap returned below the minimum (the pool moved).
    error TooLittleOut(uint256 out, uint256 min);
    /// @notice The refuel cooldown (a duplicate delivery guard).
    error RefuelCooldown(uint256 wait);

    struct UnlockPayload {
        uint256 usdcIn;
        uint256 minOut;
    }

    address public immutable owner;
    IERC20Minimal public immutable usdc;
    IERC20Minimal public immutable wreact;
    IPoolManager public immutable poolManager;
    IBridge public immutable bridge;
    /// @notice The ReliefFund on 1597: where native REACT lands.
    address public immutable depot;
    /// @notice The v4 REACT/USDC pool key (fee 3000, tick spacing 60,
    ///         hookless — the pool the 04.12 probe measured live).
    address public immutable currency0; // USDC 0x8335… < wREACT 0xeDAc… (sorted)
    address public immutable currency1; // wREACT
    uint24 public immutable poolFee;
    int24 public immutable poolTickSpacing;
    /// @notice USDC-units per run (the "refill <= the accumulated
    ///         float" spirit: never more than the reserve holds).
    uint256 public immutable refuelCap;

    bool public paused;
    uint48 public refuelCooldown = 1 hours;
    uint256 public lastRefuelAt;
    uint256 public uniqueCounter;
    /// @notice The total wREACT this buyer ever bridged (the audit trail).
    uint256 public totalBridged;

    /// @dev The 04.12-measured live pool price: ~564 wREACT per USDC;
    ///      the 3% demo-scale slippage floor on the minOut.
    uint256 private constant _PRICE_RAW = 564e12; // wREACT-wei per USDC-unit
    uint256 private constant _SLIPPAGE_BPS = 300;

    event Refueled(uint256 usdcIn, uint256 wreactOut, uint256 uniqueish, uint256 feePaid);
    event PauseFlipped(bool);

    constructor(
        IPayable callbackProxy_,
        address converter_,
        address usdc_,
        address wreact_,
        address poolManager_,
        address bridge_,
        address depot_,
        uint256 refuelCap_
    ) AbstractCallback(callbackProxy_, converter_) {
        owner = msg.sender;
        usdc = IERC20Minimal(usdc_);
        wreact = IERC20Minimal(wreact_);
        poolManager = IPoolManager(poolManager_);
        bridge = IBridge(bridge_);
        depot = depot_;
        refuelCap = refuelCap_;
        currency0 = usdc_;
        currency1 = wreact_;
        poolFee = 3000;
        poolTickSpacing = 60;
        // the one-time plumbing: settle pays the PoolManager in USDC
        usdc.approve(poolManager_, type(uint256).max);
        wreact.approve(bridge_, type(uint256).max);
    }

    // ------------------------------------------------------------- the tap
    /// @notice The converter's order (delivered by the Reactive Network
    ///         callback proxy; the sender is pinned at deploy).
    function onRefuel(address rvm) external onlyCallbackSender(rvm) {
        _refuel();
    }

    /// @notice The owner's hand: the same path, called directly (the
    ///         live-probe / demo / bootstrap entry). No price inputs:
    ///         the chain is the source of truth.
    function refuelNow() external {
        require(msg.sender == owner, "owner only");
        _refuel();
    }

    function _refuel() internal {
        if (paused) revert FaucetPaused();
        if (block.timestamp < lastRefuelAt + refuelCooldown) {
            revert RefuelCooldown(lastRefuelAt + refuelCooldown - block.timestamp);
        }
        uint256 usdcIn = usdc.balanceOf(address(this));
        if (usdcIn > refuelCap) usdcIn = refuelCap;
        if (usdcIn == 0) revert NothingToBuy(0, refuelCap);

        // the swap, the settle and the take all happen inside the
        // unlock frame; the exact-input semantics bound the outflow
        UnlockPayload memory p =
            UnlockPayload({usdcIn: usdcIn, minOut: (usdcIn * _PRICE_RAW * (10_000 - _SLIPPAGE_BPS)) / 10_000});
        poolManager.unlock(abi.encode(p));

        // The Token Portal hop: native REACT to the depot on 1597.
        // The fee is EXACTLY the bridge's own formula evaluated in the
        // SAME BLOCK: the bridge's check (msg.value >= block.basefee x
        // gas_fee()) reads the identical block.basefee this contract
        // just read — the same-block invariant makes the multiplier 1
        // sufficient (EIP-1559 growth between signature and inclusion
        // cannot bite: both reads are the inclusion block's value). No
        // tip is overpaid to the bridge.
        uint256 fee = uint256(block.basefee) * bridge.gas_fee();
        uniqueCounter += 1; // starts at 1: the bridge treats 0 as empty
        uint256 bought = wreact.balanceOf(address(this));
        bridge.bridge{value: fee}(uniqueCounter, depot, bought);

        lastRefuelAt = block.timestamp;
        totalBridged += bought;
        emit Refueled(usdcIn, bought, uniqueCounter, fee);
    }

    /// @dev The v4 unlock callback: swap (USDC in, wREACT out), settle
    ///      (pay the owed USDC), take (pull the earned wREACT). Only
    ///      the PoolManager may call it.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "only the PoolManager");
        UnlockPayload memory p = abi.decode(data, (UnlockPayload));
        // exact input: amountSpecified negative; no price limit
        int256 delta = poolManager.swap(
            currency0, currency1, poolFee, poolTickSpacing, address(0), true, -int256(p.usdcIn), 0, ""
        );
        int128 amount0 = int128(delta); // negative: USDC we owe
        int128 amount1 = int128(delta >> 128); // positive: wREACT ours
        uint256 out = uint256(int256(amount1));
        if (out < p.minOut) revert TooLittleOut(out, p.minOut);
        usdc.transfer(address(poolManager), uint256(-int256(amount0)));
        poolManager.settle();
        poolManager.take(currency1, address(this), out);
        return "";
    }

    // ------------------------------------------------------------- owner
    function setPaused(bool paused_) external {
        require(msg.sender == owner, "owner only");
        paused = paused_;
        emit PauseFlipped(paused_);
    }

    function setCooldown(uint48 cooldown_) external {
        require(msg.sender == owner, "owner only");
        refuelCooldown = cooldown_;
    }

    /// @notice The exit is always open (P5): every asset sweeps out.
    function sweep(address token_, address to_, uint256 amount_) external {
        require(msg.sender == owner, "owner only");
        if (token_ == address(0)) {
            (bool ok,) = to_.call{value: amount_}("");
            require(ok, "eth sweep failed");
        } else {
            (bool ok, bytes memory ret) =
                token_.call(abi.encodeWithSignature("transfer(address,uint256)", to_, amount_));
            require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "sweep failed");
        }
    }

    receive() external payable override {}
}
