// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "reactive-lib-omni/base/AbstractCallback.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";
import {ISwapAdapter} from "./ISwapAdapter.sol";
import {IDutySource} from "./IGuardVault.sol";
import {IAggregatorV3} from "./IAggregatorV3.sol";

/// @dev The Across V3 composable handler: the spoke calls the recipient
///      contract inside the fill transaction when the order's message
///      is non-empty (an empty message + a contract recipient would
///      revert the fill — why EntryBase v2 always sends (client, level)).
interface IAcrossMessageHandler {
    function handleV3AcrossMessage(address tokenSent, uint256 amount, address relayer, bytes calldata message) external;
}

/// @dev The door's surface the finisher reads/acts on.
interface IFactoryDoor {
    function spectrumCount() external view returns (uint256);
    function spectrumList(uint256) external view returns (address);
    function spectrumOf(address)
        external
        view
        returns (bool active, address feed, uint24 fee, int24 tickSpacing, uint8 band, uint16 scale, uint16 yld);
    function riskLevelOf(uint8)
        external
        view
        returns (
            bool active,
            uint64 warnBps,
            uint64 midBps,
            uint64 hardBps,
            uint64 targetBps,
            uint64 bandBps,
            uint64 cooldown,
            uint64 maxStaleSec,
            uint64 gapMonths10
        );
    function adapterOf(address) external view returns (address);
    function createGuardSafeFor(address client, address asset, uint8 level) external returns (address);
    /// @dev v3: relay a deposit into a vault this door minted, on
    ///      behalf of the calling source (the vault pulls from us).
    function provisionGuardSafe(address vault, uint256 stable, uint256 asset) external;
}

/// @dev The move slice of the tokens.
interface IERC20Move {
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/// @title EntryFinisher — the on-chain completion of the one-signature
///        entry (ADR-ENTRY, amendment 03.12: "the native path is OUR
///        reactive loop, not a bridge hack")
/// @notice Chain 4663. The client's entry order (EntryBase v2, Base)
///         names THIS contract as the Across recipient, so the spoke's
///         fill pays the USDG here and — composable bridging — calls
///         handleV3AcrossMessage with the entry signature's message
///         (client, level) in the SAME fill transaction. The handler is
///         deliberately dumb (the Across MulticallHandler disclosure
///         lesson: no funds logic, no trusting early returns): it
///         records the arrival, credits the client, emits
///         CapitalArrived. The ENTRY BRAIN (1597) hears that event,
///         computes the rank inputs (the window maxima of its seeded
///         tapes) and drives the completion back through the callback
///         proxy: onEntryPlan (the rank, the sizes) then onSeat (one
///         seat per callback — the GUARD_BATCH chunk canon: a seat
///         deploys a vault + an adapter, it does not fit one
///         mega-callback). Every step is also cranked by anyone via
///         step() — the resilience path if a delivery is lost. The
///         client's escape hatch: pull the un-completed credit at any
///         time (the modified P5 approved in ADR-ENTRY: the principal
///         may rest HERE, for the minutes of the completion window,
///         and only here).
/// @dev Guards: the arrival entry is spoke-only; the plan/seat entries
///      are proxy + rvm (the AbstractCallback pair — the Coinstancy
///      canon: only the official callback proxy, only our own reactive
///      contract; the rvm slot travels as the FIRST callback word).
///      No owner, no admin money path: every parameter is read live
///      from the door (the spectrum, the presets, the scales) or the
///      executor (the duty tariff). The money leaves only to the
///      client (escape) or into the client's own vaults (a seat).
contract EntryFinisher is AbstractCallback, IAcrossMessageHandler {
    // ------------------------------------------------------------ constants
    /// @notice The fast window per level (ADR-TREND-CORE §1: the Turtle
    ///         System 1/2 exits; level 3's 20 = the 55-day system's
    ///         20-day exit — no invented windows).
    uint256 private constant _FAST1 = 10;
    uint256 private constant _FAST2 = 15;
    uint256 private constant _FAST3 = 20;
    /// @notice The basket size per level (ADR-ENTRY §5: N = 2/3/2).
    uint256 private constant _N1 = 2;
    uint256 private constant _N2 = 3;
    /// @notice The equality tie band, bps of the leader's strength
    ///         (ADR-ENTRY §3: within the band the accrued yield
    ///         decides — momentum first, income second).
    uint256 private constant _TIE_BPS = 1_000;
    /// @notice The buy slippage floor: minOut = 95% of the feed-priced
    ///         expectation (the demo-scale ADR tradeoff, disclosed).
    uint256 private constant _MIN_OUT_BPS = 9_500;
    /// @notice The maxima sanity band vs the live price: outside
    ///         0.5x..3x the maximum reads as stale — a skip, never a
    ///         fund move (the "a rogue brain" belt-and-suspenders).
    uint256 private constant _MAXIMA_LOW_BPS = 5_000;
    uint256 private constant _MAXIMA_HIGH_BPS = 30_000;
    uint256 private constant _MAX_SEATS = 3;

    // ------------------------------------------------------------- partners
    address public immutable spoke; // the 4663 spoke — the ONLY arrival caller
    IERC20Move public immutable usdg;
    IFactoryDoor public immutable door;
    IDutySource public immutable duty; // the guard executor (the live tariff)

    // -------------------------------------------------------------- window
    /// @notice The client's un-completed credit (the escape amount).
    mapping(address => uint256) public credit;

    /// @dev The arrival queue: 2 slots per client (the composable
    ///      handler appends; a third concurrent arrival reverts the
    ///      handler — so the honest limit is the client's pacing).
    struct Arrival {
        uint8 level;
        uint256 amount;
        bool used;
        bool consumed;
    }
    mapping(address => Arrival[2]) internal _arrivals;

    // ------------------------------------------------------------ the plan
    struct Seat {
        address asset;
        uint256 buyUsd; // the stable leg to swap
        uint256 minOut; // the slippage floor (feed-priced)
        uint256 split; // the seat's total carve (buy + stable deposit)
        bool done;
    }

    struct Completion {
        uint8 level;
        uint256 amount;
        bool planned;
        bool active;
        uint8 seatsTotal;
        uint8 seatsDone;
        Seat[_MAX_SEATS] seats;
    }
    mapping(address => Completion) internal _completions;

    // -------------------------------------------------------------- events
    /// @notice Capital arrived at the completion window — the entry
    ///         brain's trigger (client, level, amount).
    event CapitalArrived(address indexed client, uint8 indexed level, uint256 amount);
    event EntryPlanned(address indexed client, uint8 indexed level, uint8 seats);
    event SeatCompleted(address indexed client, uint8 indexed index, address vault, address asset, uint256 bought);
    event EntryCompleted(address indexed client, uint8 indexed level, uint8 seats);
    event Escaped(address indexed client, uint256 amount);

    error NotSpoke();
    error WrongToken();
    error ZeroAmount();
    error BadLevel();
    error QueueFull();
    error NotActive();
    error SeatDone();
    error BadIndex();
    error NoArrival();
    error DutyTariffUnset();
    error NothingToBuy();
    error NothingToEscape(); // TransferFailed: inherited (AbstractPayer)

    constructor(
        address entryBrain_,
        IPayable callbackProxy_,
        address spoke_,
        address usdg_,
        address door_,
        address duty_
    ) AbstractCallback(callbackProxy_, entryBrain_) {
        spoke = spoke_;
        usdg = IERC20Move(usdg_);
        door = IFactoryDoor(door_);
        duty = IDutySource(duty_);
    }

    // ------------------------------------------------- the composable arrival
    /// @notice The Across V3 fill calls this on the recipient when the
    ///         order's message is non-empty. Records + emits ONLY —
    ///         the dumb-handler rule (no funds logic here, ever).
    function handleV3AcrossMessage(address tokenSent_, uint256 amount_, address, bytes calldata message_) external {
        if (msg.sender != spoke) revert NotSpoke();
        if (tokenSent_ != address(usdg)) revert WrongToken();
        if (amount_ == 0) revert ZeroAmount();
        (address client, uint8 level) = abi.decode(message_, (address, uint8));
        if (level < 1 || level > 3) revert BadLevel();
        Arrival[2] storage q = _arrivals[client];
        if (!q[0].used) {
            q[0] = Arrival({level: level, amount: amount_, used: true, consumed: false});
        } else if (!q[1].used) {
            q[1] = Arrival({level: level, amount: amount_, used: true, consumed: false});
        } else {
            revert QueueFull();
        }
        credit[client] += amount_;
        emit CapitalArrived(client, level, amount_);
    }

    // ------------------------------------------------------- the brain's side
    /// @notice The plan: the rank (strength = live price / the window
    ///         maximum; the equality band — the accrued yield decides)
    ///         and the sizes (the pocket carve, the vol-scaled target).
    ///         The rvm slot (the entry brain) travels as the first
    ///         callback word — the network injects it.
    function onEntryPlan(
        address rvm_,
        address client_,
        uint8 level_,
        uint256 amount_,
        address[] calldata feeds_,
        uint256[] calldata wmax_,
        uint256[] calldata bars_
    ) external onlyServiceProvider onlyCallbackSender(rvm_) {
        Completion storage c = _completions[client_];
        if (c.planned && c.active) {
            return; // an idempotent re-delivery: the plan exists, the seats drive on
        }
        _consumeArrival(client_, level_, amount_);
        if (credit[client_] < amount_) revert NoArrival();

        uint256 fastDays = level_ == 1 ? _FAST1 : level_ == 2 ? _FAST2 : _FAST3;
        uint256 n = level_ == 2 ? _N2 : _N1;

        // ---- candidates: the door's spectrum, level-matched, with a
        //      brain-supplied strict window (wmax > 0), a live fresh
        //      price, and sane maxima.
        uint256 count = door.spectrumCount();
        address[9] memory assets;
        uint256[9] memory strengths;
        uint256[9] memory yields;
        uint256[9] memory prices;
        uint256 found = 0;
        (,,,, uint64 targetBps,,,,) = door.riskLevelOf(level_);
        for (uint256 i = 0; i < count; i++) {
            address asset = door.spectrumList(i);
            (bool active, address feed,,, uint8 band,, uint16 yld) = door.spectrumOf(asset);
            if (!active || band != level_) continue;
            uint256 j = _findFeed(feeds_, feed);
            if (j == type(uint256).max) continue; // no tape — BOOTSTRAP skip
            uint256 w = wmax_[j];
            if (w == 0 || bars_[j] < fastDays) continue; // the strict-window gate
            // NOTE: no freshness gate here BY DESIGN (the fork rehearsal
            // caught it): the feeds go quiet for hours on weekends (the
            // registry measurement 25.11: TSLA 0/h) — any freshness bound
            // would deadlock the entry. The agent-verified contract: the
            // price's staleness risk is bounded by the minOut slippage
            // floor + the 0.5x..3x sanity band; the freshness discipline
            // belongs to the GUARD (its actions depend on NOW).
            (, int256 answer,,,) = IAggregatorV3(feed).latestRoundData();
            if (answer <= 0) continue; // a dead feed skips, never blocks
            uint256 price = uint256(answer);
            if (w * 10_000 < price * _MAXIMA_LOW_BPS || w * 10_000 > price * _MAXIMA_HIGH_BPS) continue;
            assets[found] = asset;
            strengths[found] = price * 10_000 / w; // George-Hwang nearness
            yields[found] = yld;
            prices[found] = price;
            found++;
            if (found == 9) break;
        }
        if (found == 0) revert NoArrival(); // nothing rankable — the escape stays open
        if (found > 1) {
            _rankAndCut(assets, strengths, yields, prices, found);
        }
        if (found > n) {
            found = n; // the cut
        }

        // ---- the sizes: the pocket carve + the vol-scaled target
        uint256 tariff = duty.dutyTariffWei();
        if (tariff == 0) revert DutyTariffUnset();
        (,,,,,,,, uint64 gapMonths10) = door.riskLevelOf(level_);
        uint256 pocket = tariff * gapMonths10 / 10 + 500_000;
        uint256 split = amount_ / found;
        uint256 tradable = split > pocket ? split - pocket : 0;

        c.level = level_;
        c.amount = amount_;
        c.planned = true;
        c.active = true;
        c.seatsTotal = uint8(found);
        c.seatsDone = 0;
        for (uint256 i = 0; i < found; i++) {
            (,,,,, uint16 scale,) = door.spectrumOf(assets[i]);
            uint256 buyUsd = tradable * targetBps * scale / 10_000 / 10_000;
            if (buyUsd == 0) revert NothingToBuy();
            uint256 minOut = buyUsd * _MIN_OUT_BPS * 1e20 / (prices[i] * 10_000);
            if (minOut == 0) revert NothingToBuy();
            c.seats[i] = Seat({asset: assets[i], buyUsd: buyUsd, minOut: minOut, split: split, done: false});
        }
        emit EntryPlanned(client_, level_, uint8(found));
    }

    /// @notice One seat per callback (the chunk canon): create the
    ///         client's vault, buy the asset, deposit both legs.
    function onSeat(address rvm_, address client_, uint8 index_) external onlyServiceProvider onlyCallbackSender(rvm_) {
        _executeSeat(client_, index_);
    }

    /// @notice The permissionless crank: the next un-done seat. The
    ///         resilience path when a callback delivery is lost (the
    ///         plan must exist — only the brain can rank).
    function step(address client_) external {
        Completion storage c = _completions[client_];
        if (!c.planned || !c.active) revert NotActive();
        for (uint8 i = 0; i < c.seatsTotal; i++) {
            if (!c.seats[i].done) {
                _executeSeat(client_, i);
                return;
            }
        }
        revert SeatDone();
    }

    // ------------------------------------------------------------ the escape
    /// @notice The client pulls his un-completed credit — always works;
    ///         cancels the remaining seats (the executed ones stay: the
    ///         money is already in the client's OWN vaults, whose exit
    ///         is the redeem).
    function escape() external {
        uint256 amount = credit[msg.sender];
        uint256 bal = usdg.balanceOf(address(this));
        if (amount > bal) amount = bal;
        if (amount == 0) revert NothingToEscape();
        credit[msg.sender] = 0;
        Completion storage c = _completions[msg.sender];
        if (c.active) c.active = false; // the un-executed seats die with the escape
        if (!usdg.transfer(msg.sender, amount)) revert TransferFailed();
        emit Escaped(msg.sender, amount);
    }

    /// @notice Delivery payments / debt covering (an incident lesson:
    ///         canon: debt > 0 silently holds ALL deliveries; only
    ///         this payment clears it; anyone may call — the funds go
    ///         to the proxy for our own debt only).
    function coverDebt() external {
        _coverDebt();
    }

    // -------------------------------------------------------------- internals
    function _executeSeat(address client_, uint8 index_) private {
        Completion storage c = _completions[client_];
        if (!c.planned || !c.active) revert NotActive();
        if (index_ >= c.seatsTotal) revert BadIndex();
        Seat storage s = c.seats[index_];
        if (s.done) revert SeatDone();
        if (credit[client_] < s.split) revert NoArrival();

        // 1. the seat: the client-owned vault, created by the door
        address vault = door.createGuardSafeFor(client_, s.asset, c.level);
        // 2. the buy: the door's per-asset adapter, a permissionless swap
        address adapter = door.adapterOf(s.asset);
        if (!usdg.approve(adapter, s.buyUsd)) revert TransferFailed();
        uint256 bought = ISwapAdapter(adapter).swap(address(usdg), s.asset, s.buyUsd, s.minOut);
        // 3. the deposits: the door's relay — the vault (onlyFactory)
        //    pulls both legs directly from us (the source); the door
        //    authorizes and never holds
        uint256 stableAmt = s.split - s.buyUsd;
        if (!usdg.approve(vault, stableAmt)) revert TransferFailed(); // the vault pulls the stable leg
        if (bought > 0) {
            IERC20Move(s.asset).approve(vault, bought); // and the asset leg
        }
        door.provisionGuardSafe(vault, stableAmt, bought);
        s.done = true;
        c.seatsDone++;
        credit[client_] -= s.split;
        emit SeatCompleted(client_, index_, vault, s.asset, bought);
        if (c.seatsDone == c.seatsTotal) {
            c.active = false;
            emit EntryCompleted(client_, c.level, c.seatsTotal);
        }
    }

    function _consumeArrival(address client_, uint8 level_, uint256 amount_) private {
        Arrival[2] storage q = _arrivals[client_];
        for (uint256 i = 0; i < 2; i++) {
            if (q[i].used && !q[i].consumed && q[i].level == level_ && q[i].amount == amount_) {
                // 05.12 fix (the live level-2 incident, tx 0xf08a3907): a
                // CONSUMED slot frees. The queue is a concurrency guard ("the
                // honest limit is the client's pacing") - two in-flight
                // arrivals max - never a lifetime entry cap: with `consumed`
                // merely flagged, a client's third entry could never arrive
                // (the composable fill reverts QueueFull and dies with it).
                delete q[i];
                return;
            }
        }
        revert NoArrival();
    }

    function _findFeed(address[] calldata feeds_, address feed_) private pure returns (uint256) {
        for (uint256 i = 0; i < feeds_.length; i++) {
            if (feeds_[i] == feed_) return i;
        }
        return type(uint256).max;
    }

    /// @dev Sort by strength desc; the equality band (within _TIE_BPS of
    ///      the leader) re-orders by (yield desc, strength desc) —
    ///      including the leader itself (the band rule: the yield
    ///      decides INSIDE the band). Selection over <=9 rows.
    function _rankAndCut(
        address[9] memory assets,
        uint256[9] memory strengths,
        uint256[9] memory yields,
        uint256[9] memory prices,
        uint256 found
    ) private pure {
        for (uint256 i = 1; i < found; i++) {
            for (uint256 j = i; j > 0 && strengths[j] > strengths[j - 1]; j--) {
                _swapRow(assets, strengths, yields, prices, j, j - 1);
            }
        }
        uint256 leader = strengths[0];
        uint256 bandEnd = 1;
        while (bandEnd < found && (leader - strengths[bandEnd]) * 10_000 <= leader * _TIE_BPS) {
            bandEnd++;
        }
        for (uint256 i = 1; i < bandEnd; i++) {
            for (uint256 j = i; j > 0; j--) {
                bool swapIt =
                    yields[j] > yields[j - 1] || (yields[j] == yields[j - 1] && strengths[j] > strengths[j - 1]);
                if (!swapIt) break;
                _swapRow(assets, strengths, yields, prices, j, j - 1);
            }
        }
    }

    function _swapRow(
        address[9] memory assets,
        uint256[9] memory strengths,
        uint256[9] memory yields,
        uint256[9] memory prices,
        uint256 a,
        uint256 b
    ) private pure {
        (assets[a], assets[b]) = (assets[b], assets[a]);
        (strengths[a], strengths[b]) = (strengths[b], strengths[a]);
        (yields[a], yields[b]) = (yields[b], yields[a]);
        (prices[a], prices[b]) = (prices[b], prices[a]);
    }

    // ---------------------------------------------------------------- views
    function completionOf(address client_)
        external
        view
        returns (uint8 level, uint256 amount, bool planned, bool active, uint8 seatsTotal, uint8 seatsDone)
    {
        Completion storage c = _completions[client_];
        return (c.level, c.amount, c.planned, c.active, c.seatsTotal, c.seatsDone);
    }

    function seatOf(address client_, uint8 index_)
        external
        view
        returns (address asset, uint256 buyUsd, uint256 minOut, uint256 split, bool done)
    {
        Seat storage s = _completions[client_].seats[index_];
        return (s.asset, s.buyUsd, s.minOut, s.split, s.done);
    }

    function arrivalOf(address client_, uint256 slot_)
        external
        view
        returns (uint8 level, uint256 amount, bool used, bool consumed)
    {
        Arrival storage a = _arrivals[client_][slot_];
        return (a.level, a.amount, a.used, a.consumed);
    }
}
