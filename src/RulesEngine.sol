// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "reactive-lib-omni/base/AbstractReactive.sol";
import {ISystemContract} from "reactive-lib-omni/interfaces/ISystemContract.sol";
import {GuardItem} from "./IGuardVault.sol";

/// @title RulesEngine — the brain (ADR-v2 + ADR-EXPANSION)
/// @notice Product logic ONLY: "if X → ACT" rules, callbacks into the
///         Executor. A rule is keyed by (origin chainId, topic0) so the
///         same event signature from two chains (Chainlink feeds on
///         Sepolia vs Robinhood, Aave events on Sepolia vs Base Sepolia)
///         stays two independent rules. The callback destination chain
///         is configured data, not a code constant — a per-chain
///         Executor instance is the expansion path (ADR-EXPANSION §3).
///         Cash-handling lives elsewhere, not here (P3 canon: mechanics
///         ≠ product; pay-on-delivery billing is the executor's job,
///         ADR-GAS-ARCHITECTURE). Free eyes on its own lREACT tank in
///         every react() + a LowGas cry. Idempotency: a processed-set
///         of (chainId, blockNumber, topic0). P10: noDelegateCall on
///         owner entry points.
contract RulesEngine is AbstractReactive {
    /// @dev The heaviest callback in the system is the alarm rebalance:
    ///      a full pool move measured 796k live (Aave supply with rewards
    ///      accrual dominates). The delivery proxy keeps ~200k of the
    ///      budget for itself (live 11.11: 900k budget → ~705k reached
    ///      the call → revert swallowed by the proxy). 1.2M leaves the
    ///      call ~1M — headroom for market-state variance.
    uint64 public constant CALLBACK_GAS_LIMIT = 1_200_000;

    /// @notice The guard batch chunk: at most this many items ride ONE
    ///         callback order. One ACTED item is ~300k gas measured on
    ///         the live 4663 fork (26.11: quote 70k + v4 swap 130-220k
    ///         + vault share math); the 1.2M order minus the proxy's
    ///         ~80k surcharge and the loop overhead leaves ~3 acting
    ///         items deliverable. The brain's state machine (rung, HWM)
    ///         is write-ahead — an OOG-lost order could not be rolled
    ///         back — so the batch SPLITS instead of overflowing: one
    ///         react, N orders of ≤3 items. The burn stays per-event;
    ///         only the delivery count grows past the chunk.
    uint256 public constant GUARD_BATCH_MAX_ITEMS = 3;

    address public owner;

    /// @notice v2 (chain universality, directive 17.11): every rule
    ///         carries ITS OWN destination chain, executors are a
    ///         "destChainId → address" registry. A new network =
    ///         setExecutor(chain, addr) + a rule with destChain=chain.
    ///         Not a single chain in code.
    mapping(uint256 => address) public executors;

    /// @notice Subscription source chain (set at initialize) and the
    ///         DEFAULT destination chain for rules (per-rule overrides).
    uint256 public sourceChainId;
    uint256 public destChainId;

    bool public initialized;

    struct Rule {
        bool active;
        uint64 cooldown;
        uint64 lastFiredAt;
        uint256 destChainId;
    }

    /// @dev Rule key = keccak256(origin chainId ‖ topic0). Two chains
    ///      emitting the same topic0 → two keys, two cooldowns.
    mapping(bytes32 => Rule) public rules;
    uint256 public firedCount;

    uint256 public gasLowThresholdWei;
    uint256 public gasRefillTargetWei;
    bool public gasAlertArmed = true;

    /// @dev Idempotency (UF §14: duplicate deliveries are the norm):
    ///      one (chainId, emitter, blockNumber, topic0) → one firing.
    ///      The emitter is part of the key since the guard vertical
    ///      (ADR-GUARD-RULES §6): every stock has its own feed on the
    ///      same chain with the SAME AnswerUpdated topic — without the
    ///      emitter two feeds in one block would swallow each other.
    mapping(bytes32 => bool) public processed;

    // ------------------------------------------------------------------
    // Guard vertical (ADR-GUARD-RULES, 25.11; multi-client D-2611-3):
    // the brain keeps the price HISTORY per client (anchor = max(entry,
    // high-water mark SINCE ARMING)) and reacts ONCE per price event,
    // fan-out in GAS-CHUNKED guardAction orders; the executor
    // re-verifies NOW. Freshness and pause are FEED-level (properties
    // of the feed, not the client); the anchor, rung and cooldown are
    // CLIENT-level (each client entered at its own price and time).
    // ------------------------------------------------------------------

    /// @dev 3-arg AnswerUpdated topic0 (canon: subscribe to the
    ///      emitter aggregator, never the proxy).
    uint256 public constant ANSWER_UPDATED_TOPIC = 0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f;

    /// @dev GuardSafeCreated(client indexed, vault indexed, asset
    ///      indexed, feed, level, entryRef, packedLadder, packedOps) —
    ///      the factory's onboarding event on the destination chain;
    ///      the seven preset words travel PACKED in two words
    ///      (GuardSafeFactory._packLadder/_packOps; decoded below).
    ///      The signature must match the factory's declaration EXACTLY
    ///      (test_Seam_OnboardingTopicIsTheFactorysRealEvent guards it:
    ///      the 01.12 live incident — a stale unpacked signature here
    ///      subscribed a topic the factory never emitted).
    uint256 public constant GUARD_SAFE_CREATED_TOPIC =
        uint256(keccak256("GuardSafeCreated(address,address,address,address,uint8,uint256,uint256,uint256)"));

    uint8 public constant GUARD_TRIM = 1;
    uint8 public constant GUARD_EXIT = 2;
    uint8 public constant GUARD_REBUY = 3;
    uint8 public constant GUARD_PAUSE = 4;
    uint8 public constant GUARD_RESUME = 5;

    /// @notice A month of duty, in seconds (ADR-DUTY: the billing
    ///         period, same constant the vault and executor use).
    uint256 public constant DUTY_MONTH = 2_592_000;
    /// @dev ADR-TREND-CORE §8: the rotation carry. vault = the FROM
    ///      safe, param = the TO safe, bound = 0 (the carry does not
    ///      depend on the breakout still holding — the paired REBUY
    ///      carries the bound and re-verifies it).
    uint8 public constant GUARD_ROTATE = 6;
    /// @dev ADR-DUTY §4: the binary monthly invoice. No amount on the
    ///      wire — the safe reads the executor's own LIVE tariff; the
    ///      brain only says WHO and WHEN (the calendar below).
    uint8 public constant GUARD_INVOICE = 7;

    /// @notice FEED-level record: liveness, pause, routing, clients.
    struct GuardFeed {
        bool active; // at least one armed client
        address feed; // the Chainlink emitter on the origin chain
        address asset; // the stock token (one feed = one asset)
        uint256 destChainId;
        uint256 lastUpdateTs; // freshness patrol input
        bool paused;
        bytes32[] clients; // armed client keys
    }

    /// @notice CLIENT-level rule: policy + own price history.
    struct GuardClient {
        bool active;
        address vault; // the client's guard safe on the destination chain
        address asset;
        address client; // the safe's owner — the client-level core key
        uint256 destChainId;
        uint256 entryRef; // the client's entry price (feed decimals)
        uint64 warnBps; // rung 1: trim
        uint64 midBps; // rung 2: exit 50%
        uint64 hardBps; // rung 3: exit 100%
        uint64 targetBps;
        uint64 bandBps;
        uint64 maxStaleSec;
        uint64 cooldown;
        uint64 lastFiredAt;
        uint256 hwm; // high-water mark SINCE ARMING (per client)
        uint8 rung;
        /// ADR-TREND-CORE: the round state (reset at every entry fire)
        uint8 level; // 1..3 → the window family (N, fast, 2N)
        uint8 stepIndex; // share ladder: 0 none, 1 floor, 2 target, 3 ceiling
        uint8 exitDepth; // channel depth this round: 0, 1 fast, 2 N, 3 2N
        uint256 roundEntry; // the breakout price of the current round
        bool lastWinner; // the last closed round was profitable
        /// ADR-ENTRY §5 (the basket): waiting is PER RULE — each seat
        /// (one vault = one asset slice) waits in its own stable and
        /// re-enters on its own feed's breakout. The client-level
        /// single-vault core is gone: a client holds N seats.
        bool waiting;
        /// ADR-DUTY §4: the billing calendar anchor — the invoice month
        /// counts from the arming; the cron patrol re-fires it monthly.
        uint64 lastDutyAt;
    }

    /// @notice The per-feed daily tape (ADR-TREND-CORE §2): event-built
    ///         bars (day, high, low) in a 128-slot ring; 8 window sizes
    ///         × max/min, incremental (value, barIdx) with rescan on
    ///         leader expiry. STRICT windows: size K is served only
    ///         when K closed bars exist.
    struct GuardTape {
        uint64 count; // closed bars, monotone
        uint64 lastDay; // day+1 of the OPEN bar (0 = no bar yet)
        uint256[128] bars; // packed: (day+1) << 192 | high << 96 | low
        uint256[8] maxWin; // packed: value << 64 | barIdx
        uint256[8] minWin; // packed: value << 64 | barIdx
    }

    /// @dev Feed key = keccak256(origin chainId ‖ feed emitter); client
    ///      key = keccak256(feed key ‖ vault). INTERNAL on purpose: the
    ///      auto-generated getters of wide structs hit the stack limit —
    ///      the narrow views below are the public surface.
    mapping(bytes32 => GuardFeed) internal guardFeeds;
    bytes32[] public guardFeedList;
    mapping(bytes32 => GuardClient) internal guardClients;
    mapping(bytes32 => GuardTape) internal tapes;

    /// @dev Origin chain → the guard safe factory whose onboarding
    ///      events arm client rules (reactive self-service).
    mapping(uint256 => address) public guardFactories;

    /// @dev The full policy is readable via the narrow views; the
    ///      event carries the identity only.
    event GuardClientSet(
        bytes32 indexed key, uint256 chainId, address feed, address vault, address asset, uint256 entryRef
    );
    event GuardFactorySet(uint256 indexed chainId, address factory);
    event GuardFired(uint8 kind, address indexed feed, uint256 chainId, uint256 price, uint256 anchor, uint8 rung);
    event TrendFired(
        uint8 indexed kind, address indexed feed, uint256 chainId, uint256 price, uint256 bound, uint8 step, uint8 depth
    );
    event BandFeedsSet(uint256 indexed chainId, uint256 count);
    event TapeSeeded(uint256 indexed chainId, address indexed feed, uint64 bars);
    event GuardStale(address indexed feed, uint256 lastUpdateTs, uint256 age);
    event Unsubscribed(uint256 chainId, address indexed origin, uint256 topic0);
    event GuardFeedUnsubscribed(uint256 indexed chainId, address indexed feed);

    error BadGuardParams();
    error FeedNotArmed();

    /// @dev P10: immutable against delegatecall.
    address private immutable _original;

    event RuleSet(bytes32 indexed key, uint256 chainId, uint256 topic0, bool active, uint64 cooldown);
    event RuleFired(uint256 indexed topic0, uint256 originChainId, uint256 originBlockNumber);
    event Subscribed(uint256 chainId, address indexed origin, uint256 topic0);
    event LowGas(uint256 balance, uint256 target);

    error NotOwner();
    error AlreadyInitialized();
    error NotInitialized();
    error ZeroAddress();
    error BadGasParams();
    error DelegateCallNotAllowed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier noDelegateCall() {
        if (address(this) != _original) revert DelegateCallNotAllowed();
        _;
    }

    constructor() {
        owner = msg.sender;
        _original = address(this);
    }

    function ruleKey(uint256 chainId_, uint256 topic0_) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(chainId_, topic0_));
    }

    function guardKey(uint256 chainId_, address feed_) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(chainId_, feed_));
    }

    /// @notice Owner-facing policy of one client rule (calldata struct:
    ///         one argument instead of thirteen — stack and readability).
    struct GuardPolicy {
        uint256 chainId; // origin (the feed's chain)
        address feed; // the Chainlink emitter
        address asset; // the stock token inside the guard safe
        address vault; // the client's guard safe on the destination chain
        address client; // the safe's owner (the client-level core key)
        uint8 level; // 1..3: the ADR-TREND-CORE window family
        uint256 destChainId; // the executor's chain
        uint256 entryRef; // feed-decimals reference at setup
        uint64 warnBps; // rung 1: trim to target share
        uint64 midBps; // rung 2: exit 50%
        uint64 hardBps; // rung 3: exit 100%
        uint64 targetBps;
        uint64 bandBps;
        uint64 maxStaleSec;
        uint64 cooldown; // entry/pyramid flap guard
    }

    /// @notice Operator path: arm (or re-set) one client rule. Requires
    ///         a wired executor on the destination chain (a subscription
    ///         without a callback destination would waste paid
    ///         deliveries). Re-setting resets the client's price state
    ///         and never duplicates the client list. The self-service
    ///         twin is the factory's GuardSafeCreated event.
    function setGuardRule(GuardPolicy calldata p_) external onlyOwner noDelegateCall {
        if (!initialized) revert NotInitialized();
        _armClient(p_);
    }

    /// @notice Wire the guard safe factory: its GuardSafeCreated events
    ///         on that chain arm client rules by themselves. One static
    ///         subscription, whatever the client flow.
    function setGuardFactory(uint256 chainId_, address factory_) external onlyOwner noDelegateCall {
        if (!initialized) revert NotInitialized();
        if (factory_ == address(0)) revert ZeroAddress();
        if (executors[chainId_] == address(0)) revert ZeroAddress();
        guardFactories[chainId_] = factory_;
        SYSTEM.subscribe(
            chainId_, factory_, GUARD_SAFE_CREATED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
        emit GuardFactorySet(chainId_, factory_);
    }

    /// @notice Wire the band (ADR-TREND-CORE §7): the spectrum feeds of
    ///         the destination chain, subscribed and taped WITHOUT
    ///         clients — the waiting capital watches their breakouts.
    ///         Idempotent per feed; a later client arm reuses the
    ///         record and never double-subscribes.
    function setBandFeeds(uint256 chainId_, address[] calldata feeds_, address[] calldata assets_)
        external
        onlyOwner
        noDelegateCall
    {
        if (!initialized) revert NotInitialized();
        if (feeds_.length != assets_.length) revert BadGuardParams();
        for (uint256 i = 0; i < feeds_.length; i++) {
            if (feeds_[i] == address(0) || assets_[i] == address(0)) revert ZeroAddress();
            bytes32 fkey = guardKey(chainId_, feeds_[i]);
            GuardFeed storage f = guardFeeds[fkey];
            if (!f.active) {
                f.active = true;
                f.feed = feeds_[i];
                f.asset = assets_[i];
                f.destChainId = chainId_;
                guardFeedList.push(fkey);
                SYSTEM.subscribe(
                    chainId_, feeds_[i], ANSWER_UPDATED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
                );
            }
        }
        emit BandFeedsSet(chainId_, feeds_.length);
    }

    /// @notice ADR-ENTRY §2 — the tape seeding: history on demand from
    ///         the chain. The reactive network never re-delivers the
    ///         past, but the feed's own round history lives on the
    ///         origin chain; the operator folds it into daily bars and
    ///         plants them here. One-time per feed (a live tape refuses
    ///         — re-seeding would double bars); the bars ride the SAME
    ///         closing path as live events, so windows are identical.
    ///         Each word: (day+1) << 192 | high << 96 | low, strictly
    ///         increasing days, the LAST bar stays OPEN (live events
    ///         fold into it). ≤127 bars.
    function seedTape(uint256 chainId_, address feed_, uint256[] calldata bars_) external onlyOwner noDelegateCall {
        if (!initialized) revert NotInitialized();
        if (feed_ == address(0)) revert ZeroAddress();
        uint256 n = bars_.length;
        if (n == 0 || n > 127) revert BadGuardParams();
        GuardTape storage t = tapes[guardKey(chainId_, feed_)];
        if (t.count != 0 || t.lastDay != 0) revert BadGuardParams(); // live or seeded already
        uint256 prevDay1;
        uint256 today1 = block.timestamp / 86400 + 1;
        for (uint256 i = 0; i < n; i++) {
            uint256 w = bars_[i];
            uint256 day1 = w >> 192;
            uint256 high = (w >> 96) & SLOT_MASK96;
            uint256 low = w & SLOT_MASK96;
            // sanity: real days, real prices, one bar per day, no future
            if (day1 == 0 || day1 > today1 || (i > 0 && day1 <= prevDay1)) revert BadGuardParams();
            if (low == 0 || high < low) revert BadGuardParams();
            prevDay1 = day1;
            // write the OPEN bar, then close it through the live path —
            // the last word stays open for the live events to fold into
            t.bars[t.count % 128] = w;
            t.lastDay = uint64(day1);
            if (i < n - 1) {
                _advanceWindows(t, t.count, high, low);
                t.count += 1;
            }
        }
        emit TapeSeeded(chainId_, feed_, uint64(t.count));
    }

    /// @dev The shared arming path (operator and reactive onboarding).
    ///      Feed record + one-time subscription; client record keyed by
    ///      (feed, vault); the client list grows on NEW vaults only.
    ///      The FIRST arm initializes the client core (waiting, the
    ///      capital's vault); a re-set of an already-armed vault is the
    ///      operator's re-sync hatch — it also re-points the core
    ///      (ADR-TREND-CORE §6).
    function _armClient(GuardPolicy memory p_) private {
        if (executors[p_.destChainId] == address(0)) revert ZeroAddress();
        if (
            p_.entryRef == 0 || p_.vault == address(0) || p_.feed == address(0) || p_.asset == address(0)
                || p_.client == address(0) || p_.level < 1 || p_.level > 3
        ) {
            revert BadGuardParams();
        }
        if (!(p_.warnBps > 0 && p_.warnBps < p_.midBps && p_.midBps < p_.hardBps && p_.hardBps <= 10_000)) {
            revert BadGuardParams();
        }
        if (p_.targetBps > 10_000 || p_.bandBps >= p_.targetBps) revert BadGuardParams();

        bytes32 fkey = guardKey(p_.chainId, p_.feed);
        GuardFeed storage f = guardFeeds[fkey];
        if (!f.active) {
            f.active = true;
            f.feed = p_.feed;
            f.asset = p_.asset;
            f.destChainId = p_.destChainId;
            guardFeedList.push(fkey);
            SYSTEM.subscribe(
                p_.chainId, p_.feed, ANSWER_UPDATED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
            );
        }

        bytes32 ckey = clientKey(fkey, p_.vault);
        GuardClient storage c = guardClients[ckey];
        bool reSet = c.active;
        if (!reSet) {
            f.clients.push(ckey);
        }
        c.active = true;
        c.vault = p_.vault;
        c.asset = p_.asset;
        c.client = p_.client;
        c.level = p_.level;
        c.destChainId = p_.destChainId;
        c.warnBps = p_.warnBps;
        c.midBps = p_.midBps;
        c.hardBps = p_.hardBps;
        c.targetBps = p_.targetBps;
        c.bandBps = p_.bandBps;
        c.maxStaleSec = p_.maxStaleSec;
        c.cooldown = p_.cooldown;
        c.lastFiredAt = 0;
        c.entryRef = p_.entryRef;
        c.hwm = p_.entryRef; // the anchor starts at entry
        c.rung = 0;
        c.stepIndex = 0;
        c.exitDepth = 0;
        c.roundEntry = 0;
        c.lastWinner = false;
        c.waiting = true; // ADR-ENTRY §5: the seat starts waiting (its stable buys on breakout)
        c.lastDutyAt = uint64(block.timestamp); // ADR-DUTY: a month from arming

        emit GuardClientSet(ckey, p_.chainId, p_.feed, p_.vault, p_.asset, p_.entryRef);
    }

    /// @dev Client key: (feed key, vault). A client re-creating their
    ///      safe gets a NEW vault address = a new rule; a re-broadcast
    ///      onboarding for the SAME vault re-sets it (idempotent).
    function clientKey(bytes32 feedKey_, address vault_) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(feedKey_, vault_));
    }

    // Narrow views (the sensor and the landing feed read these; tests
    // avoid wide tuple destructures).
    function guardHwmOf(uint256 chainId_, address feed_, address vault_) external view returns (uint256) {
        bytes32 ckey = clientKey(guardKey(chainId_, feed_), vault_);
        return guardClients[ckey].hwm;
    }

    function guardRungOf(uint256 chainId_, address feed_, address vault_) external view returns (uint8) {
        bytes32 ckey = clientKey(guardKey(chainId_, feed_), vault_);
        return guardClients[ckey].rung;
    }

    function guardClientActiveOf(uint256 chainId_, address feed_, address vault_) external view returns (bool) {
        bytes32 ckey = clientKey(guardKey(chainId_, feed_), vault_);
        return guardClients[ckey].active;
    }

    function guardClientCountOf(uint256 chainId_, address feed_) external view returns (uint256) {
        return guardFeeds[guardKey(chainId_, feed_)].clients.length;
    }

    function guardPausedOf(uint256 chainId_, address feed_) external view returns (bool) {
        return guardFeeds[guardKey(chainId_, feed_)].paused;
    }

    function guardLastUpdateOf(uint256 chainId_, address feed_) external view returns (uint256) {
        return guardFeeds[guardKey(chainId_, feed_)].lastUpdateTs;
    }

    function guardActiveOf(uint256 chainId_, address feed_) external view returns (bool) {
        return guardFeeds[guardKey(chainId_, feed_)].active;
    }

    function guardClientConfigOf(uint256 chainId_, address feed_, address vault_)
        external
        view
        returns (
            address vault,
            address asset,
            uint256 destChainId,
            uint64 warnBps,
            uint64 midBps,
            uint64 hardBps,
            uint64 targetBps,
            uint64 bandBps,
            uint64 maxStaleSec,
            uint64 cooldown
        )
    {
        bytes32 ckey = clientKey(guardKey(chainId_, feed_), vault_);
        GuardClient storage c = guardClients[ckey];
        return (
            c.vault,
            c.asset,
            c.destChainId,
            c.warnBps,
            c.midBps,
            c.hardBps,
            c.targetBps,
            c.bandBps,
            c.maxStaleSec,
            c.cooldown
        );
    }

    // -------------------------------------------------------------
    // ADR-TREND-CORE views (the landing causal feed + tests)
    // -------------------------------------------------------------

    /// @notice Closed daily bars in the feed's tape (event-built,
    ///         live-read; strict windows need bars ≥ days).
    function tapeBarsOf(uint256 chainId_, address feed_) external view returns (uint256) {
        return tapes[guardKey(chainId_, feed_)].count;
    }

    /// @notice Max high of the last `days_` CLOSED bars; 0 when fewer
    ///         than `days_` bars exist (the strict-window gate).
    function windowMaxOf(uint256 chainId_, address feed_, uint256 days_) external view returns (uint256) {
        GuardTape storage t = tapes[guardKey(chainId_, feed_)];
        if (days_ == 0 || t.count < days_) return 0;
        return _scanMax(t, t.count - days_, t.count - 1) >> 64;
    }

    /// @notice Min low of the last `days_` CLOSED bars; 0 when fewer
    ///         than `days_` bars exist.
    function windowMinOf(uint256 chainId_, address feed_, uint256 days_) external view returns (uint256) {
        GuardTape storage t = tapes[guardKey(chainId_, feed_)];
        if (days_ == 0 || t.count < days_) return 0;
        return _scanMin(t, t.count - days_, t.count - 1) >> 64;
    }

    /// @notice The round state of one client rule: waiting (capital in
    ///         stable), the share-ladder step, the channel-exit depth,
    ///         the round's entry price, the skip-after-winner flag.
    function guardRoundOf(uint256 chainId_, address feed_, address vault_)
        external
        view
        returns (bool waiting, uint8 stepIndex, uint8 exitDepth, uint256 roundEntry, bool lastWinner)
    {
        bytes32 ckey = clientKey(guardKey(chainId_, feed_), vault_);
        GuardClient storage c = guardClients[ckey];
        return (c.waiting, c.stepIndex, c.exitDepth, c.roundEntry, c.lastWinner);
    }

    /// @notice The duty calendar anchor of one client rule (ADR-DUTY
    ///         §4): the invoice fires when now ≥ lastDutyAt + 30 days.
    function guardLastDutyOf(uint256 chainId_, address feed_, address vault_) external view returns (uint256) {
        return guardClients[clientKey(guardKey(chainId_, feed_), vault_)].lastDutyAt;
    }

    function initialize(
        address origin_,
        uint256 sourceChainId_,
        uint256 rateChangeTopic_,
        address executor_,
        uint256 destChainId_,
        uint64 cooldown_
    ) external onlyOwner noDelegateCall {
        if (initialized) revert AlreadyInitialized();
        if (executor_ == address(0)) revert ZeroAddress();
        initialized = true;
        executors[destChainId_] = executor_;
        sourceChainId = sourceChainId_;
        destChainId = destChainId_;
        rules[ruleKey(sourceChainId_, rateChangeTopic_)] =
            Rule({active: true, cooldown: cooldown_, lastFiredAt: 0, destChainId: destChainId_});
        SYSTEM.subscribe(sourceChainId_, origin_, rateChangeTopic_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit Subscribed(sourceChainId_, origin_, rateChangeTopic_);
    }

    function setRule(uint256 chainId_, uint256 topic0_, bool active_, uint64 cooldown_, uint256 destChainId_)
        external
        onlyOwner
        noDelegateCall
    {
        rules[ruleKey(chainId_, topic0_)] =
            Rule({active: active_, cooldown: cooldown_, lastFiredAt: 0, destChainId: destChainId_});
        emit RuleSet(ruleKey(chainId_, topic0_), chainId_, topic0_, active_, cooldown_);
    }

    /// @notice The executor registry: destination chain → the instance on it.
    event ExecutorSet(uint256 indexed destChainId, address executor);

    function setExecutor(uint256 destChainId_, address executor_) external onlyOwner noDelegateCall {
        if (executor_ == address(0)) revert ZeroAddress();
        executors[destChainId_] = executor_;
        emit ExecutorSet(destChainId_, executor_);
    }

    /// @notice Point the network at an emitter of an already-set rule.
    ///         initialize wires only the FIRST rule; the alarm-clock
    ///         rule (the cron emitter, W2.2) arrives this way — the
    ///         live W2.1 brain lacked this hatch and had to be
    ///         redeployed for it. Requires initialization: a
    ///         subscription without a callback destination would waste
    ///         paid deliveries.
    function subscribe(uint256 chainId_, address origin_, uint256 topic0_) external onlyOwner noDelegateCall {
        if (!initialized) revert NotInitialized();
        SYSTEM.subscribe(chainId_, origin_, topic0_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit Subscribed(chainId_, origin_, topic0_);
    }

    /// @notice The decommission hatch, generic: stop any subscription
    ///         by its criteria (the cron patrol tick, the factory
    ///         channel, a rule). Burn containment beyond the deposit
    ///         cap: the delivery list is EDITABLE, not just exhaustible
    ///         — the vendor's unsubscribe removes the matching active
    ///         subscription.
    function unsubscribe(uint256 chainId_, address origin_, uint256 topic0_) external onlyOwner noDelegateCall {
        if (!initialized) revert NotInitialized();
        SYSTEM.unsubscribe(chainId_, origin_, topic0_, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit Unsubscribed(chainId_, origin_, topic0_);
    }

    /// @notice The decommission hatch for a feed: stops the
    ///         AnswerUpdated burn AND deactivates the record. A NEW
    ///         client re-arming the feed re-subscribes it (the
    ///         operator's choice — the FULL kill also unsets the
    ///         spectrum entry at the door; a half-killed feed would
    ///         otherwise arm clients that are never served).
    function unsubscribeFeed(uint256 chainId_, address feed_) external onlyOwner noDelegateCall {
        if (!initialized) revert NotInitialized();
        bytes32 fkey = guardKey(chainId_, feed_);
        if (!guardFeeds[fkey].active) revert FeedNotArmed();
        guardFeeds[fkey].active = false;
        SYSTEM.unsubscribe(chainId_, feed_, ANSWER_UPDATED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit GuardFeedUnsubscribed(chainId_, feed_);
    }

    /// @notice The default destination chain (ADR-EXPANSION §1).
    function setDestChain(uint256 destChainId_) external onlyOwner noDelegateCall {
        destChainId = destChainId_;
    }

    /// @notice Cry threshold: half the depot patrol floor (a safety net
    ///         that fires only when patrols were missed — see ADR-v2).
    function setGasAlert(uint256 thresholdWei_, uint256 targetWei_) external onlyOwner noDelegateCall {
        if (targetWei_ <= thresholdWei_) revert BadGasParams();
        gasLowThresholdWei = thresholdWei_;
        gasRefillTargetWei = targetWei_;
        gasAlertArmed = true;
    }

    function _checkGasEdge() private {
        if (gasLowThresholdWei == 0) {
            return;
        }
        if (!gasAlertArmed) {
            if (address(this).balance >= gasRefillTargetWei) {
                gasAlertArmed = true;
            }
        }
        if (gasAlertArmed && address(this).balance < gasLowThresholdWei) {
            gasAlertArmed = false;
            emit LowGas(address(this).balance, gasRefillTargetWei);
        }
    }

    /// @dev Delivery semantics (judge review 22.11): a `processed` mark is
    ///      written for every consumed event — including one absorbed by an
    ///      inactive rule or by the cooldown. Rules are repeatable sources
    ///      (cron re-emits, alerts re-fire), so an absorbed event is not a
    ///      loss; one-shot rules would need a queue and are out of MVP
    ///      scope. The cooldown, however, only starts counting on a REAL
    ///      fire: an unwired destination chain never burns it.
    ///      Guard vertical: a feed event runs the per-client ladder
    ///      (one react, gas-chunked orders per event — the burn is
    ///      per-event, deliveries grow past GUARD_BATCH_MAX_ITEMS);
    ///      a factory event arms a client (reactive onboarding); every
    ///      other event runs the staleness patrol, then the generic path.
    function react(LogRecord calldata log_) external override onlySystem {
        _checkGasEdge();
        bytes32 key = keccak256(abi.encodePacked(log_.chainId, log_.contractAddress, log_.blockNumber, log_.topic0));
        if (processed[key]) {
            return;
        }
        processed[key] = true;

        if (log_.topic0 == ANSWER_UPDATED_TOPIC) {
            bytes32 fkey = guardKey(log_.chainId, log_.contractAddress);
            GuardFeed storage f = guardFeeds[fkey];
            if (f.active) {
                _feedEvaluate(f, fkey, log_);
                return;
            }
        }
        if (log_.topic0 == GUARD_SAFE_CREATED_TOPIC) {
            if (guardFactories[log_.chainId] == log_.contractAddress) {
                _onboardClient(log_);
                return;
            }
        }
        _checkGuardStaleness();
        _checkDutyCalendar();

        Rule storage rule = rules[ruleKey(log_.chainId, log_.topic0)];
        if (!rule.active) {
            return;
        }
        if (uint64(block.timestamp) < rule.lastFiredAt + rule.cooldown) {
            return;
        }
        address executor = executors[rule.destChainId];
        if (executor == address(0)) {
            return; // destination chain not wired — the rule stays silent, the cooldown is NOT burned
        }
        rule.lastFiredAt = uint64(block.timestamp);
        firedCount += 1;
        emit RuleFired(log_.topic0, log_.chainId, log_.blockNumber);
        bytes memory payload = abi.encodeWithSignature("rebalance(address,uint256)", address(0), log_.blockNumber);
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: rule.destChainId, recipient: executor, gasLimit: CALLBACK_GAS_LIMIT, payload: payload
            })
        );
    }

    // ------------------------------------------------------------------
    // Guard internals (ADR-GUARD-RULES + multi-client D-2611-3)
    // ------------------------------------------------------------------

    /// @dev AnswerUpdated(int256 current, uint256 roundId, uint256
    ///      updatedAt) — the 3-arg canon. TWO live layouts (the 04.12
    ///      deaf-ear layer 3, paid live): the classic Chainlink layout
    ///      keeps all three args in data; the vendor spectrum INDEXES
    ///      current (topic1) and roundId (topic2), leaving only
    ///      updatedAt in data. Dispatch on the data length; a negative
    ///      indexed current stays negative through the bytes32→int256
    ///      reinterpretation, so the sanity canon holds for both.
    ///      Then the FEED bookkeeping (freshness, resume), then the
    ///      daily tape update (ADR-TREND-CORE §2), then every client's
    ///      OWN ladder + trend pass — all fired clients ride the chunked
    ///      orders of ONE react (burn per event; deliveries grow past
    ///      GUARD_BATCH_MAX_ITEMS only).
    function _feedEvaluate(GuardFeed storage f, bytes32 fkey, LogRecord calldata log_) private {
        int256 current;
        uint256 updatedAt;
        if (log_.data.length >= 0x60) {
            (current,, updatedAt) = abi.decode(log_.data, (int256, uint256, uint256));
        } else {
            current = int256(log_.topic1);
            updatedAt = abi.decode(log_.data, (uint256));
        }
        if (current <= 0) {
            return; // sanity canon: a bad answer never touches the state
        }
        uint256 price = uint256(current);
        f.lastUpdateTs = updatedAt;
        _tapeUpdate(tapes[fkey], price, updatedAt);

        bool resume = f.paused;
        if (resume) {
            f.paused = false;
        }
        GuardItem[] memory items = _clientsEvaluate(f, tapes[fkey], log_, price, resume);
        if (items.length == 0) {
            return;
        }
        _fireBatch(f.feed, f.asset, f.destChainId, log_.blockNumber, items);
    }

    /// @dev Every client's own ladder + trend pass, one frame (stack):
    ///      the resume slot first, then the per-client items. All fired
    ///      clients ride the chunked orders of ONE react.
    function _clientsEvaluate(
        GuardFeed storage f,
        GuardTape storage t,
        LogRecord calldata log_,
        uint256 price,
        bool resume
    ) private returns (GuardItem[] memory items) {
        uint256 n = f.clients.length;
        GuardItem[] memory fired = new GuardItem[](2 * n + 1); // + the resume slot
        uint256 k = 0;
        if (resume) {
            fired[k] = GuardItem({vault: address(0), kind: GUARD_RESUME, param: 0, param2: 0, bound: 0});
            k += 1;
        }
        for (uint256 i = 0; i < n; i++) {
            GuardClient storage c = guardClients[f.clients[i]];
            if (!c.active) {
                continue;
            }
            // the percentage floor net (ADR-GUARD-RULES), then the
            // trend pass (ADR-TREND-CORE) — both may fire per client
            k = _ladderEvaluate(c, f, log_, price, fired, k);
            k = _trendEvaluate(c, t, price, log_.chainId, f.feed, fired, k);
        }
        items = new GuardItem[](k);
        for (uint256 i = 0; i < k; i++) {
            items[i] = fired[i];
        }
    }

    /// @dev The percentage floor net (ADR-GUARD-RULES): the anchor =
    ///      max(entry, HWM since arming), rungs trim/exit50/exit100.
    ///      Deepening only — the old recovery-rebuy is gone: only
    ///      breakouts re-enter now (ADR-TREND-CORE, the registry 01.12).
    ///      Own frame: keeps the evaluate loop thin (stack).
    function _ladderEvaluate(
        GuardClient storage c,
        GuardFeed storage f,
        LogRecord calldata log_,
        uint256 price,
        GuardItem[] memory fired,
        uint256 k
    ) private returns (uint256) {
        if (price > c.hwm) {
            c.hwm = price; // the client's OWN high since arming
        }
        uint256 anchor = c.hwm > c.entryRef ? c.hwm : c.entryRef;
        uint8 rung = _rungOf(c, anchor, price);
        if (rung > c.rung) {
            fired[k] = _fireDeepening(c, f.feed, log_.chainId, price, anchor, rung);
            return k + 1;
        }
        return k;
    }

    /// @dev Deepening (or first crossing): fires regardless of the
    ///      cooldown — worse news does not wait (ADR-GUARD-RULES §4).
    ///      The hard rung (full exit) also ENDS THE ROUND
    ///      (ADR-TREND-CORE §3): back to waiting, the winner flag set
    ///      for the next entry's skip decision.
    function _fireDeepening(
        GuardClient storage c,
        address feed_,
        uint256 chainId_,
        uint256 price,
        uint256 anchor,
        uint8 rung
    ) private returns (GuardItem memory item) {
        uint8 kind = GUARD_EXIT;
        uint256 param = 10_000;
        uint256 param2 = 0;
        uint256 bound;
        if (rung == 1) {
            kind = GUARD_TRIM;
            param = c.targetBps;
            param2 = c.bandBps;
            bound = _pct(anchor, 10_000 - c.warnBps);
        } else if (rung == 2) {
            param = 5_000;
            bound = _pct(anchor, 10_000 - c.midBps);
        } else {
            bound = _pct(anchor, 10_000 - c.hardBps);
            _endRound(c, price);
        }
        emit GuardFired(kind, feed_, chainId_, price, anchor, rung);
        c.rung = rung;
        c.lastFiredAt = uint64(block.timestamp);
        return GuardItem({vault: c.vault, kind: kind, param: param, param2: param2, bound: bound});
    }

    /// @dev The round is over (full exit): this SEAT's capital back to
    ///      waiting (ADR-ENTRY §5 — per-rule waiting, the basket); the
    ///      winner flag feeds the level-1 skip-after-winner gate. An
    ///      unknown round entry (a legacy asset holder that never
    ///      entered via breakout) never sets the skip.
    function _endRound(GuardClient storage c, uint256 price) private {
        if (!c.active || c.waiting) {
            return; // no round to end (or already waiting)
        }
        c.waiting = true;
        c.exitDepth = 3;
        c.stepIndex = 0;
        c.lastWinner = c.roundEntry != 0 && price > c.roundEntry;
    }

    /// @dev Reactive onboarding: the factory's GuardSafeCreated event,
    ///      decoded and armed. The destination chain IS the factory's
    ///      chain (the vault lives there). A malformed event dies
    ///      loudly (BadGuardParams) — the processed mark is already
    ///      written, so a retry needs the next event.
    function _onboardClient(LogRecord calldata log_) private {
        address client = address(uint160(log_.topic1));
        address vault = address(uint160(log_.topic2));
        address asset = address(uint160(log_.topic3));
        (address feed, uint8 level, uint256 entryRef, uint256 packedLadder, uint256 packedOps) =
            abi.decode(log_.data, (address, uint8, uint256, uint256, uint256));
        GuardPolicy memory p;
        p.chainId = log_.chainId;
        p.feed = feed;
        p.asset = asset;
        p.vault = vault;
        p.client = client;
        p.level = level;
        p.destChainId = log_.chainId;
        p.entryRef = entryRef;
        p.warnBps = uint64(packedLadder);
        p.midBps = uint64(packedLadder >> 64);
        p.hardBps = uint64(packedLadder >> 128);
        p.targetBps = uint64(packedLadder >> 192);
        p.bandBps = uint64(packedOps);
        p.cooldown = uint64(packedOps >> 64);
        p.maxStaleSec = uint64(packedOps >> 128);
        _armClient(p);
    }

    /// @dev Staleness patrol: runs on any non-feed event (the cron
    ///      ladder of the destination networks). One PAUSE per stale
    ///      episode, feed-level; the threshold is the STRICTEST of the
    ///      armed clients' maxStaleSec (any client demanding freshness
    ///      pauses the feed). The fresh AnswerUpdated resumes.
    function _checkGuardStaleness() private {
        uint256 n = guardFeedList.length;
        if (n == 0) {
            return;
        }
        for (uint256 i = 0; i < n; i++) {
            GuardFeed storage f = guardFeeds[guardFeedList[i]];
            if (!f.active || f.paused || f.lastUpdateTs == 0) {
                continue;
            }
            uint256 maxStale = type(uint64).max;
            for (uint256 j = 0; j < f.clients.length; j++) {
                GuardClient storage c = guardClients[f.clients[j]];
                if (c.active && c.maxStaleSec < maxStale) {
                    maxStale = c.maxStaleSec;
                }
            }
            if (maxStale == type(uint64).max) {
                continue; // no armed clients
            }
            uint256 age = block.timestamp - f.lastUpdateTs;
            if (age > maxStale) {
                f.paused = true;
                emit GuardStale(f.feed, f.lastUpdateTs, age);
                GuardItem[] memory items = new GuardItem[](1);
                items[0] = GuardItem({vault: address(0), kind: GUARD_PAUSE, param: 0, param2: 0, bound: 0});
                _fireBatch(f.feed, f.asset, f.destChainId, block.number, items);
            }
        }
    }

    function _rungOf(GuardClient storage c, uint256 anchor, uint256 price) private view returns (uint8) {
        // anchor ≥ price always (hwm was just updated), so no underflow
        uint256 dd = (anchor - price) * 10_000 / anchor;
        if (dd >= c.hardBps) return 3;
        if (dd >= c.midBps) return 2;
        if (dd >= c.warnBps) return 1;
        return 0;
    }

    function _pct(uint256 value, uint256 bps) private pure returns (uint256) {
        return value * bps / 10_000;
    }

    // ------------------------------------------------------------------
    // ADR-TREND-CORE internals: the tape, the windows, the trend pass
    // ------------------------------------------------------------------

    uint256 private constant SLOT_MASK96 = (1 << 96) - 1;
    uint256 private constant SLOT_MASK64 = (1 << 64) - 1;

    /// @dev Window sizes, max and min each: [10,15,20,30,40,55,60,110]
    ///      (a single-value lookup: a fixed memory array would sit on
    ///      the stack and blow the frame). Level → indices
    ///      (ADR-TREND-CORE §1):
    ///      L1: fast 0, entry 2, full 4  → 10/20/40
    ///      L2: fast 1, entry 3, full 6  → 15/30/60
    ///      L3: fast 2, entry 5, full 7  → 20/55/110
    ///      (the entry window doubles as the mid-exit window; the full
    ///      window doubles as the 2N skip-after-winner window).
    function _winDays(uint256 i) private pure returns (uint64) {
        if (i == 0) return 10;
        if (i == 1) return 15;
        if (i == 2) return 20;
        if (i == 3) return 30;
        if (i == 4) return 40;
        if (i == 5) return 55;
        if (i == 6) return 60;
        return 110;
    }

    function _levelFastIdx(uint8 level) private pure returns (uint256) {
        return level == 3 ? 2 : level - 1;
    }

    function _levelEntryIdx(uint8 level) private pure returns (uint256) {
        return level == 3 ? 5 : level + 1;
    }

    function _levelFullIdx(uint8 level) private pure returns (uint256) {
        return level == 1 ? 4 : (level == 2 ? 6 : 7);
    }

    /// @dev The daily bar update: one bar per UTC day (bucket = the
    ///      event's updatedAt), intraday extremes fold in; a new day
    ///      closes the open bar (windows advance) and opens the next.
    ///      Out-of-order rounds are ignored (closed bars are immutable).
    function _tapeUpdate(GuardTape storage t, uint256 price, uint256 updatedAt) private {
        uint256 day1 = updatedAt / 86400 + 1;
        if (t.lastDay == 0) {
            t.bars[0] = (day1 << 192) | (price << 96) | price;
            t.lastDay = uint64(day1);
            return;
        }
        if (day1 < t.lastDay) {
            return;
        }
        uint256 slot = t.bars[t.count % 128]; // the OPEN bar
        uint256 high = (slot >> 96) & SLOT_MASK96;
        uint256 low = slot & SLOT_MASK96;
        if (day1 == t.lastDay) {
            if (price > high) high = price;
            if (price < low) low = price;
            t.bars[t.count % 128] = (day1 << 192) | (high << 96) | low;
            return;
        }
        // a new day: the open bar closes at the absolute index `count`
        _advanceWindows(t, t.count, high, low);
        t.count += 1;
        t.bars[t.count % 128] = (day1 << 192) | (price << 96) | price;
        t.lastDay = uint64(day1);
    }

    /// @dev Incremental window advance on the bar (index j, extremes
    ///      high/low) that just closed: a new extreme takes the lead;
    ///      an expired leader triggers a bounded rescan of the last K
    ///      closed bars. Amortized O(1) per window per day.
    function _advanceWindows(GuardTape storage t, uint256 j, uint256 high, uint256 low) private {
        for (uint256 i = 0; i < 8; i++) {
            uint256 K = _winDays(i);
            uint256 w = t.maxWin[i];
            uint256 val = w >> 64;
            if (val == 0 || high >= val) {
                t.maxWin[i] = (high << 64) | j;
            } else if (j >= K && (w & SLOT_MASK64) < j + 1 - K) {
                t.maxWin[i] = _scanMax(t, j + 1 - K, j);
            }
            w = t.minWin[i];
            val = w >> 64;
            if (val == 0 || low <= val) {
                t.minWin[i] = (low << 64) | j;
            } else if (j >= K && (w & SLOT_MASK64) < j + 1 - K) {
                t.minWin[i] = _scanMin(t, j + 1 - K, j);
            }
        }
    }

    /// @dev Max high over the closed bars [from..to] (inclusive),
    ///      packed (value << 64 | the argmax index).
    function _scanMax(GuardTape storage t, uint256 from, uint256 to) private view returns (uint256) {
        uint256 bestV;
        uint256 bestI;
        for (uint256 j = to;; j--) {
            uint256 slot = t.bars[j % 128];
            if ((slot >> 192) == 0) break; // a never-written slot: safety
            uint256 high = (slot >> 96) & SLOT_MASK96;
            if (high > bestV) {
                bestV = high;
                bestI = j;
            }
            if (j == from) break;
        }
        return (bestV << 64) | bestI;
    }

    /// @dev Min low over the closed bars [from..to], packed likewise.
    function _scanMin(GuardTape storage t, uint256 from, uint256 to) private view returns (uint256) {
        uint256 bestV = type(uint256).max;
        uint256 bestI;
        for (uint256 j = to;; j--) {
            uint256 slot = t.bars[j % 128];
            if ((slot >> 192) == 0) break;
            uint256 low = slot & SLOT_MASK96;
            if (low < bestV) {
                bestV = low;
                bestI = j;
            }
            if (j == from) break;
        }
        return bestV == type(uint256).max ? 0 : ((bestV << 64) | bestI);
    }

    function _winMax(GuardTape storage t, uint256 i) private view returns (uint256) {
        return t.maxWin[i] >> 64;
    }

    function _winMin(GuardTape storage t, uint256 i) private view returns (uint256) {
        return t.minWin[i] >> 64;
    }

    /// @dev Struct literal in its own frame — the pass functions stay
    ///      stack-thin (the five-field literal + emits overflow them).
    function _guardItem(address vault_, uint8 kind, uint256 p, uint256 p2, uint256 b)
        private
        pure
        returns (GuardItem memory)
    {
        return GuardItem({vault: vault_, kind: kind, param: p, param2: p2, bound: b});
    }

    /// @dev The trend dispatcher per client (ADR-TREND-CORE §1–§5):
    ///      waiting → the entry pass; in position → the weakness pass,
    ///      then the pyramid (only while NO channel exit has fired
    ///      this round — exits are terminal, re-entry needs a new
    ///      breakout; and only on the vault holding the capital).
    ///      Split frames: the pass functions stay stack-thin.
    function _trendEvaluate(
        GuardClient storage c,
        GuardTape storage t,
        uint256 price,
        uint256 chainId_,
        address feed_,
        GuardItem[] memory fired,
        uint256 k
    ) private returns (uint256) {
        if (!c.active) {
            return k; // safety: the evaluate loop only hands armed records
        }
        if (c.waiting) {
            return _trendEntry(c, t, price, chainId_, feed_, fired, k);
        }
        k = _trendWeakness(c, t, price, chainId_, feed_, fired, k);
        if (c.exitDepth != 0) {
            return k; // a channel exit is terminal for the round; the
            // money must be HERE to pyramid
        }
        return _trendPyramid(c, t, price, chainId_, feed_, fired, k);
    }

    /// @dev The exit channel: the full (2N) min break exits 100% and
    ///      ends the round; the N min exits 50%; the fast min trims to
    ///      target. Monotone depth, worse news first, the cooldown
    ///      bypassed (the ADR-GUARD-RULES §4 canon — worse news does
    ///      not wait).
    function _trendWeakness(
        GuardClient storage c,
        GuardTape storage t,
        uint256 price,
        uint256 chainId_,
        address feed_,
        GuardItem[] memory fired,
        uint256 k
    ) private returns (uint256) {
        uint256 fullIdx = _levelFullIdx(c.level);
        uint256 entryIdx = _levelEntryIdx(c.level);
        uint256 fastIdx = _levelFastIdx(c.level);
        if (t.count >= _winDays(fullIdx) && price < _winMin(t, fullIdx)) {
            if (c.exitDepth < 3) {
                c.exitDepth = 3;
                _endRound(c, price);
                uint256 bound = _winMin(t, fullIdx);
                fired[k] = _guardItem(c.vault, GUARD_EXIT, 10_000, 0, bound);
                emit TrendFired(GUARD_EXIT, feed_, chainId_, price, bound, c.stepIndex, 3);
                return k + 1;
            }
        } else if (t.count >= _winDays(entryIdx) && price < _winMin(t, entryIdx)) {
            if (c.exitDepth < 2) {
                c.exitDepth = 2;
                uint256 bound = _winMin(t, entryIdx);
                fired[k] = _guardItem(c.vault, GUARD_EXIT, 5_000, 0, bound);
                emit TrendFired(GUARD_EXIT, feed_, chainId_, price, bound, c.stepIndex, 2);
                return k + 1;
            }
        } else {
            if (t.count >= _winDays(fastIdx) && price < _winMin(t, fastIdx) && c.exitDepth < 1) {
                c.exitDepth = 1;
                uint256 bound = _winMin(t, fastIdx);
                fired[k] = _guardItem(c.vault, GUARD_TRIM, c.targetBps, c.bandBps, bound);
                emit TrendFired(GUARD_TRIM, feed_, chainId_, price, bound, c.stepIndex, 1);
                return k + 1;
            }
        }
        return k;
    }

    /// @dev The entry: the N-day max breakout (the 2N window after a
    ///      profitable round on level 1 — skip-after-winner), gated by
    ///      the client cooldown. A capital-in-another-vault entry
    ///      prepends the ROTATE carry. The round starts (§3): the
    ///      anchor, rungs and ladder reset from the breakout price.
    function _trendEntry(
        GuardClient storage c,
        GuardTape storage t,
        uint256 price,
        uint256 chainId_,
        address feed_,
        GuardItem[] memory fired,
        uint256 k
    ) private returns (uint256) {
        uint256 wIdx = _levelEntryIdx(c.level);
        if (c.lastWinner && c.level == 1) {
            wIdx = _levelFullIdx(c.level); // skip-after-winner: the 2N window
        }
        if (
            t.count < _winDays(wIdx) || price <= _winMax(t, wIdx)
                || uint64(block.timestamp) < c.lastFiredAt + c.cooldown
        ) {
            return k;
        }
        uint256 wMax = _winMax(t, wIdx);
        // ADR-ENTRY §5: the seat re-enters its OWN vault — the waiting
        // stable lives there (per-rule waiting). The cross-vault carry
        // (GUARD_ROTATE) is now an operator's tool (rotateStableTo +
        // the factory's createGuardSafeFor), not a brain order: the
        // basket redeploys seats deliberately, not reactively [revisit].
        fired[k] = _guardItem(c.vault, GUARD_REBUY, c.targetBps - c.bandBps, c.bandBps, wMax);
        k += 1;
        _startRound(c, price);
        emit TrendFired(GUARD_REBUY, feed_, chainId_, price, wMax, 1, 0);
        return k;
    }

    /// @dev The round starts at the breakout (§3): the anchor, rungs and
    ///      ladders reset from the breakout price. Own frame: eight
    ///      sequential resets would blow the caller.
    function _startRound(GuardClient storage c, uint256 price) private {
        c.waiting = false;
        c.roundEntry = price;
        c.stepIndex = 1;
        c.exitDepth = 0;
        c.lastWinner = false;
        c.rung = 0;
        c.hwm = price;
        c.lastFiredAt = uint64(block.timestamp);
    }

    /// @dev The share-ladder pyramid on new fast-window highs: floor →
    ///      target → ceiling, then a repeatable cooldown-bounded trim
    ///      back to the ceiling. The vault's band no-ops keep it safe.
    function _trendPyramid(
        GuardClient storage c,
        GuardTape storage t,
        uint256 price,
        uint256 chainId_,
        address feed_,
        GuardItem[] memory fired,
        uint256 k
    ) private returns (uint256) {
        uint256 fastIdx = _levelFastIdx(c.level);
        if (t.count < _winDays(fastIdx) || price <= _winMax(t, fastIdx)) {
            return k; // no strength event
        }
        if (uint64(block.timestamp) < c.lastFiredAt + c.cooldown) {
            return k;
        }
        c.lastFiredAt = uint64(block.timestamp);
        if (c.stepIndex < 3) {
            c.stepIndex += 1;
            uint256 target = c.stepIndex == 1
                ? (c.targetBps - c.bandBps)  // the floor (a resynced record)
                : (c.stepIndex == 2 ? c.targetBps : (c.targetBps + c.bandBps));
            fired[k] = _guardItem(c.vault, GUARD_REBUY, target, 0, 0);
            emit TrendFired(GUARD_REBUY, feed_, chainId_, price, 0, c.stepIndex, c.exitDepth);
            return k + 1;
        }
        // at the ceiling: trim back to it (repeatable, cooldown-bounded)
        fired[k] = _guardItem(c.vault, GUARD_TRIM, c.targetBps + c.bandBps, 0, 0);
        emit TrendFired(GUARD_TRIM, feed_, chainId_, price, 0, c.stepIndex, c.exitDepth);
        return k + 1;
    }

    /// @dev The duty calendar (ADR-DUTY §4): rides the SAME cron patrol
    ///      as the staleness pass — any non-feed event checks every
    ///      armed client's month; due clients ride one INVOICE batch
    ///      per feed (the burn stays per-event). A BLIND tape never
    ///      bills: the feed's last answer must be fresher than the
    ///      client's own staleness bound (the executor re-verifies at
    ///      delivery anyway). Write-ahead: the calendar advances on the
    ///      fire, a lost delivery skips the month (the re-set hatch).
    function _checkDutyCalendar() private {
        uint256 nFeeds = guardFeedList.length;
        if (nFeeds == 0) {
            return;
        }
        for (uint256 i = 0; i < nFeeds; i++) {
            bytes32 fkey = guardFeedList[i];
            GuardFeed storage f = guardFeeds[fkey];
            if (!f.active) {
                continue;
            }
            uint256 n = f.clients.length;
            if (n == 0) {
                continue;
            }
            GuardItem[] memory items = new GuardItem[](n);
            uint256 k = 0;
            for (uint256 j = 0; j < n; j++) {
                GuardClient storage c = guardClients[f.clients[j]];
                if (!c.active || c.lastDutyAt == 0) {
                    continue;
                }
                if (block.timestamp < c.lastDutyAt + DUTY_MONTH) {
                    continue; // the month is not up
                }
                if (f.lastUpdateTs == 0 || block.timestamp > f.lastUpdateTs + c.maxStaleSec) {
                    continue; // a blind tape never bills
                }
                items[k] = GuardItem({vault: c.vault, kind: GUARD_INVOICE, param: 0, param2: 0, bound: 0});
                k += 1;
                c.lastDutyAt = uint64(block.timestamp); // write-ahead
            }
            if (k == 0) {
                continue;
            }
            GuardItem[] memory batch = new GuardItem[](k);
            for (uint256 j = 0; j < k; j++) {
                batch[j] = items[j];
            }
            _fireBatch(f.feed, f.asset, f.destChainId, block.number, batch);
        }
    }

    /// @dev The batched orders, GAS-CHUNKED: at most GUARD_BATCH_MAX_ITEMS
    ///      items per callback order (one acted item ≈ 300k gas on the
    ///      live 4663 fork vs the 1.2M order — a bigger single order
    ///      would OOG at delivery and be LOST while the brain's
    ///      write-ahead state machine has already advanced). The wire
    ///      format is FLAT: the sender placeholder is the FIRST
    ///      32-byte slot of the encoded args — exactly where the
    ///      network's first-payload-slot substitution writes the
    ///      callback sender (W2.2 canon; a wrapper tuple would prepend
    ///      an offset word and corrupt the substitution — caught by
    ///      the red first-slot test).
    function _fireBatch(
        address feed_,
        address asset_,
        uint256 destChainId_,
        uint256 originBlockNumber_,
        GuardItem[] memory items_
    ) private {
        address executor = executors[destChainId_];
        if (executor == address(0)) {
            return; // not wired — silent (the state machine already advanced)
        }
        uint256 total = items_.length;
        for (uint256 i = 0; i < total; i += GUARD_BATCH_MAX_ITEMS) {
            uint256 n = total - i;
            if (n > GUARD_BATCH_MAX_ITEMS) {
                n = GUARD_BATCH_MAX_ITEMS;
            }
            GuardItem[] memory chunk = new GuardItem[](n);
            for (uint256 j = 0; j < n; j++) {
                chunk[j] = items_[i + j];
            }
            bytes memory payload = abi.encodeWithSignature(
                "guardAction(address,address,address,uint256,(address,uint8,uint256,uint256,uint256)[])",
                address(0), // the sender placeholder, substituted at delivery
                feed_,
                asset_,
                originBlockNumber_,
                chunk
            );
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: destChainId_, recipient: executor, gasLimit: CALLBACK_GAS_LIMIT, payload: payload
                })
            );
        }
    }
}
