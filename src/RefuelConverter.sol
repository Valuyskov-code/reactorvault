// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "reactive-lib-omni/base/AbstractReactive.sol";
import {ISystemContract} from "reactive-lib-omni/interfaces/ISystemContract.sol";

/// @title RefuelConverter — the auto-faucet's brain on 1597 (mainnet).
///        One ear: the depot's HorizonAlert (the fuel horizon crossing).
///        One act: order the buyer on Base to convert the USDC float
///        into native REACT and land it back at the depot. Together
///        with the depot's own ward feeding (the inner loop) this
///        closes the outer fuel loop of "set it and forget it":
///        the family refills itself before the burn cap bites.
///
///        The ear repeats while the level holds (the 11.11 deadlock
///        lesson: a silent depot kills the faucet) — the cooldown
///        here kills the duplicates, not the signal.
contract RefuelConverter is AbstractReactive {
    /// @notice keccak(HorizonAlert(uint256,uint256,uint256,uint8)) —
    ///         the depot's horizon crossing (days, balance, burn/day, level).
    uint256 public constant HORIZON_ALERT_TOPIC = uint256(keccak256("HorizonAlert(uint256,uint256,uint256,uint8)"));

    /// @notice keccak(RefuelOrdered(uint256,uint8)) — this brain's order.
    uint256 private constant _REFUEL_ORDERED_TOPIC = uint256(keccak256("RefuelOrdered(uint256,uint8)"));

    address public immutable owner;
    /// @notice The RefuelBuyer on Base (the callback destination).
    address public immutable buyer;
    uint256 public immutable destChainId;
    /// @notice The depot (ReliefFund) whose horizon is watched.
    address public immutable depot;
    /// @notice The horizon level that fires an order (1..4; the live
    ///         scale: 1 = <30d, 2 = <15d, 3 = <7d, 4 = <3d).
    uint8 public triggerLevel = 3;
    /// @notice One order per cooldown window (duplicate ticks guard).
    uint256 public orderCooldown = 12 hours;
    uint256 public lastOrderedAt;
    bool public initialized;

    /// @notice The gas limit of the buyer callback (the live probe:
    ///         the swap + bridge path measured at ~350k; headroom x2).
    uint256 private constant _CALLBACK_GAS = 700_000;

    /// @notice The duplicate-delivery cut: (chain, block, topic) paid once.
    mapping(bytes32 => bool) public processed;

    event RefuelOrdered(uint256 depotBalance, uint8 level);

    error AlreadyInitialized();

    constructor(address buyer_, uint256 destChainId_, address depot_) {
        owner = msg.sender;
        buyer = buyer_;
        destChainId = destChainId_;
        depot = depot_;
    }

    /// @notice The ear (the vendor canon: no subscriptions in the
    ///         constructor — a tx after deploy). Owner-only, once.
    function init() external {
        require(msg.sender == owner, "owner only");
        if (initialized) revert AlreadyInitialized();
        initialized = true;
        SYSTEM.subscribe(1597, depot, HORIZON_ALERT_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function react(LogRecord calldata log_) external override onlySystem {
        bytes32 key = keccak256(abi.encodePacked(log_.chainId, log_.blockNumber, log_.topic0));
        if (processed[key]) {
            return; // a duplicate delivery: paid once, ignored after
        }
        processed[key] = true;

        if (uint256(log_.topic0) == HORIZON_ALERT_TOPIC) {
            (uint256 days_, uint256 balance, uint256 burnPerDay, uint8 level) =
                abi.decode(log_.data, (uint256, uint256, uint256, uint8));
            if (level >= triggerLevel && block.timestamp >= lastOrderedAt + orderCooldown) {
                lastOrderedAt = block.timestamp;
                SYSTEM.requestCallbackV_1_0(
                    ISystemContract.CallbackConfiguration_V_1_0({
                        chainId: destChainId,
                        recipient: buyer,
                        gasLimit: uint64(_CALLBACK_GAS),
                        payload: abi.encodeWithSignature("onRefuel(address)", address(0))
                    })
                );
                emit RefuelOrdered(balance, level);
            }
            // below the trigger: the depot is fine, no order, no burn
            days_;
            burnPerDay;
        }
    }

    /// @notice Delivery payments / debt covering (the incident-#15 canon:
    ///         debt > 0 silently holds deliveries).
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice The kill switch: unsubscribe the ear; the buyer keeps its
    ///         escape hatches, the depot keeps its ward machinery.
    function decommission() external {
        require(msg.sender == owner, "owner only");
        SYSTEM.unsubscribe(1597, depot, HORIZON_ALERT_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function setTriggerLevel(uint8 level_) external {
        require(msg.sender == owner, "owner only");
        triggerLevel = level_;
    }

    function setOrderCooldown(uint256 cooldown_) external {
        require(msg.sender == owner, "owner only");
        orderCooldown = cooldown_;
    }
}
