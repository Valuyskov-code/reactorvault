// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "reactive-lib-omni/base/AbstractReactive.sol";
import {ISystemContract} from "reactive-lib-omni/interfaces/ISystemContract.sol";

/// @title EntryBrain — the reactive ear of the on-chain entry completion
///        (ADR-ENTRY, amendment 03.12: "the brain subscribes to the
///        'capital arrived' event, computes the rank on 1597 where the
///        tapes live, and orders the callback to the finisher")
/// @notice A SEPARATE reactive contract by design: family #5's brain
///         and executor are an immutable pair with live client seats —
///         touching them means a family migration with real money. This
///         brain is the additive lane: it carries its own seeded day
///         tapes (the same 9 assets, the same seeder), listens to the
///         FINISHER's two events (fixed emitter, our traffic only —
///         zero noise; a raw FilledRelay subscription would burn
///         ~35 fills/hour ≈ 14 REACT/day, measured 03.12) and drives
///         the completion back through the callback proxy:
///         CapitalArrived -> onEntryPlan (the window maxima payload),
///         EntryPlanned   -> onSeat × N (the chunk canon: one seat per
///         callback; a seat deploys a vault, it is too heavy for a
///         mega-callback).
/// @dev The tapes are FROZEN at seeding by design (folding all 9
///      candidate feeds live = the rejected band-9 burn, ADR-ENTRY §8);
///      the rank's price input is the LIVE feed read at the finisher —
///      the honest boundary, documented. Idempotency: the
///      (chain, block, topic) processed set — the duplicate-delivery
///      lesson paid for on 03.12 (the keep-alive dog's double ticks).
contract EntryBrain is AbstractReactive {
    uint64 private constant _CALLBACK_GAS_PLAN = 1_500_000;
    uint64 private constant _CALLBACK_GAS_SEAT = 4_500_000; // measured 3.26M on the live fork x1.3 + 200k

    /// @notice The finisher (4663) — the ONLY emitter we listen to.
    address public immutable finisher;
    uint256 public immutable destChainId;

    uint256 internal constant CAPITAL_ARRIVED_TOPIC = uint256(keccak256("CapitalArrived(address,uint8,uint256)"));
    uint256 internal constant ENTRY_PLANNED_TOPIC = uint256(keccak256("EntryPlanned(address,uint8,uint8)"));

    address public owner;
    bool public initialized;

    // -------------------------------------------------------------- tapes
    /// @dev The ported RulesEngine tape, frozen-by-design: packed daily
    ///      bars (day+1) << 192 | high << 96 | low, a 128-slot ring;
    ///      count = CLOSED bars (the last seeded bar stays open).
    struct Tape {
        uint64 count;
        uint64 lastDay;
        uint256[128] bars;
    }
    mapping(bytes32 => Tape) internal tapes;
    address[] public tapedFeeds;
    mapping(address => bool) public feedKnown;

    mapping(bytes32 => bool) public processed;

    event Seeded(uint256 indexed chainId, address indexed feed, uint64 bars);
    event PlanOrdered(address indexed client, uint8 level, uint256 amount);
    event SeatsOrdered(address indexed client, uint8 seats);

    error NotOwner();
    error AlreadyInitialized();
    error ZeroAddress();
    error BadBars();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address finisher_, uint256 destChainId_) {
        owner = msg.sender;
        finisher = finisher_;
        destChainId = destChainId_;
    }

    // ------------------------------------------------------ subscriptions
    /// @notice Two ears, both on the finisher (our contract, our
    ///         traffic): the arrival and the plan-ready echo. A tx
    ///         after deploy (the vendor canon: no 0x64 precompile).
    function init() external onlyOwner {
        if (initialized) revert AlreadyInitialized();
        initialized = true;
        SYSTEM.subscribe(
            destChainId, finisher, CAPITAL_ARRIVED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
        SYSTEM.subscribe(destChainId, finisher, ENTRY_PLANNED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice The kill switch: unsubscribe both ears (the vendor's
    ///         unsubscribe; the completion lane goes silent, the
    ///         finisher's escape hatch keeps the money reachable).
    function decommission() external onlyOwner {
        SYSTEM.unsubscribe(
            destChainId, finisher, CAPITAL_ARRIVED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
        SYSTEM.unsubscribe(
            destChainId, finisher, ENTRY_PLANNED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    // ------------------------------------------------------------- seeding
    /// @notice The port of the brain's seedTape: validated day bars,
    ///         monotone days, real prices, no future; the LAST bar
    ///         stays OPEN (the live convention). Owner-only, once.
    function seedTape(uint256 chainId_, address feed_, uint256[] calldata bars_) external onlyOwner {
        if (feed_ == address(0)) revert ZeroAddress();
        uint256 n = bars_.length;
        if (n == 0 || n > 127) revert BadBars();
        Tape storage t = tapes[tapeKey(chainId_, feed_)];
        if (t.count != 0 || t.lastDay != 0) revert BadBars(); // live or seeded already
        uint256 prevDay1;
        uint256 today1 = block.timestamp / 86400 + 1;
        for (uint256 i = 0; i < n; i++) {
            uint256 w = bars_[i];
            uint256 day1 = w >> 192;
            uint256 high = (w >> 96) & SLOT_MASK96;
            uint256 low = w & SLOT_MASK96;
            if (day1 == 0 || day1 > today1 || (i > 0 && day1 <= prevDay1)) revert BadBars();
            if (low == 0 || high < low) revert BadBars();
            prevDay1 = day1;
            t.bars[t.count % 128] = w;
            t.lastDay = uint64(day1);
            if (i < n - 1) {
                t.count += 1; // the closed bars; the last word stays open
            }
        }
        if (!feedKnown[feed_]) {
            feedKnown[feed_] = true;
            tapedFeeds.push(feed_);
        }
        emit Seeded(chainId_, feed_, uint64(n));
    }

    uint256 private constant SLOT_MASK96 = (1 << 96) - 1;

    // ------------------------------------------------------------ the react
    function react(LogRecord calldata log_) external override onlySystem {
        bytes32 key = keccak256(abi.encodePacked(log_.chainId, log_.blockNumber, log_.topic0));
        if (processed[key]) {
            return; // a duplicate delivery: paid once, ignored after
        }
        processed[key] = true;

        if (log_.topic0 == CAPITAL_ARRIVED_TOPIC) {
            // CapitalArrived(client indexed, level indexed, amount data)
            address client = address(uint160(log_.topic1));
            uint8 level = uint8(log_.topic2);
            uint256 amount = abi.decode(log_.data, (uint256));
            uint256 fastDays = level == 1 ? 10 : level == 2 ? 15 : 20;
            // the maxima payload: every taped feed's strict-window max
            uint256 len = tapedFeeds.length;
            address[] memory feeds = new address[](len);
            uint256[] memory wmax = new uint256[](len);
            uint256[] memory bars = new uint256[](len);
            for (uint256 i = 0; i < len; i++) {
                address feed = tapedFeeds[i];
                feeds[i] = feed;
                Tape storage t = tapes[tapeKey(destChainId, feed)];
                bars[i] = t.count;
                wmax[i] = _windowMax(t, fastDays);
            }
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: destChainId,
                    recipient: finisher,
                    gasLimit: _CALLBACK_GAS_PLAN,
                    payload: abi.encodeWithSignature(
                        "onEntryPlan(address,address,uint8,uint256,address[],uint256[],uint256[])",
                        address(0), // the rvm slot: the network injects the sender
                        client,
                        level,
                        amount,
                        feeds,
                        wmax,
                        bars
                    )
                })
            );
            emit PlanOrdered(client, level, amount);
            return;
        }
        if (log_.topic0 == ENTRY_PLANNED_TOPIC) {
            // EntryPlanned(address indexed client, uint8 indexed level,
            // uint8 seats) — seats is NOT indexed: it rides in the DATA
            // (the seam lesson paid live 03.12: the first brain read
            // topic3 - empty for a 2-indexed event - and ordered ZERO
            // seat callbacks; parse by the DECLARED shape, never memory)
            address client = address(uint160(log_.topic1));
            uint8 seats = abi.decode(log_.data, (uint8));
            for (uint8 i = 0; i < seats; i++) {
                SYSTEM.requestCallbackV_1_0(
                    ISystemContract.CallbackConfiguration_V_1_0({
                        chainId: destChainId,
                        recipient: finisher,
                        gasLimit: _CALLBACK_GAS_SEAT,
                        payload: abi.encodeWithSignature(
                            "onSeat(address,address,uint8)",
                            address(0),
                            client,
                            i // the rvm slot: injected
                        )
                    })
                );
            }
            emit SeatsOrdered(client, seats);
            return;
        }
    }

    /// @notice Delivery payments / debt covering (an incident lesson:
    ///         canon — debt > 0 silently holds deliveries).
    function coverDebt() external {
        _coverDebt();
    }

    // ---------------------------------------------------------------- views
    /// @notice Closed bars in the feed's tape (the strict-window gate).
    function tapeBarsOf(uint256 chainId_, address feed_) external view returns (uint256) {
        return tapes[tapeKey(chainId_, feed_)].count;
    }

    /// @notice Max high of the last `days_` CLOSED bars; 0 when the
    ///         tape is shorter (the strict-window gate, ported 1:1).
    function windowMaxOf(uint256 chainId_, address feed_, uint256 days_) external view returns (uint256) {
        return _windowMax(tapes[tapeKey(chainId_, feed_)], days_);
    }

    function tapedFeedCount() external view returns (uint256) {
        return tapedFeeds.length;
    }

    // -------------------------------------------------------------- helpers
    function tapeKey(uint256 chainId_, address feed_) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(chainId_, feed_));
    }

    function _windowMax(Tape storage t, uint256 days_) internal view returns (uint256) {
        if (days_ == 0 || t.count < days_) return 0;
        uint256 from = t.count - days_;
        uint256 bestV;
        for (uint256 j = t.count - 1;; j--) {
            uint256 slot = t.bars[j % 128];
            if ((slot >> 192) == 0) break; // a never-written slot: safety
            uint256 high = (slot >> 96) & SLOT_MASK96;
            if (high > bestV) bestV = high;
            if (j == from) break;
        }
        return bestV;
    }
}
