// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {GuardVault} from "./GuardVault.sol";
import {UniswapV4RhSwapAdapter, IPoolManagerRh} from "./adapters/UniswapV4RhSwapAdapter.sol";
import {IAggregatorV3} from "./IAggregatorV3.sol";
import {IDutySource, IGuardVault} from "./IGuardVault.sol";

/// @title GuardSafeFactory — the client's door into the guard vertical
///        (D-2611-3: per-client vaults + reactive self-service onboarding)
/// @notice The client (a human from the landing or an agent by a raw
///         contract call — the same function) brings their stock tokens
///         and picks ONE thing: the RISK LEVEL. The factory then:
///         reads the live feed price as the client's entry reference,
///         deploys the per-asset exchange adapter (once per asset,
///         reused after), deploys a GuardVault OWNED BY THE CLIENT,
///         records it in its own registry, and emits GuardSafeCreated.
///         The reactive brain subscribes to that event and arms the
///         client's rule by itself — no operator in the loop.
/// @dev The door IS the registry (ADR-GUARD-RULES §8): every safe the
///      door deploys lands in `vaultKnown`, and the executor ASKS the
///      factory at action time (pull over push — the registration the
///      26.11 seam intended, without the executor keeping a copy or a
///      second admission role). The client's onboarding transaction
///      touches no other contract's state.
/// @dev The SPECTRUM (which assets are offerable, with which feed and
///      pool key) and the three risk presets are owner-set from the
///      measured output of script/rh-asset-selection.sh (the "index
///      committee": gates by measurement, review by re-run).
///      The position-size admission (client position <= 1% of the
///      measured pool depth) is checked at the deposit scale the
///      landing/agent knows; the honest bound lives in the selection
///      evidence and the landing copy.
///      Onboarding has a PAUSE (the kill-switch for the new-client
///      surface ONLY: existing clients and their exits are untouched —
///      the exit always works, in any system state).
contract GuardSafeFactory {
    address public owner;
    /// @dev P10: immutable against delegatecall.
    address private immutable _original;

    address public immutable executor;
    address public immutable stable; // USDG
    address public immutable poolManager;
    address public immutable quoter;

    /// @notice Admission gate for new clients (the new-surface
    ///         kill-switch; existing safes are never touched).
    bool public onboardingPaused;

    struct SpectrumEntry {
        bool active;
        address feed; // the Chainlink emitter on this chain
        uint24 fee; // the chosen v4 pool tier (hookless only)
        int24 tickSpacing;
        /// The admission band (the measured vol band: low/medium/high =
        /// 1/2/3). The product rule "the client picks the level, the
        /// algorithm picks the asset" is an ON-CHAIN invariant: the door
        /// refuses a seat whose band differs from the requested level
        /// (LevelMismatch) — no operator discipline involved.
        uint8 level;
        /// ADR-ENTRY §6 — the measured per-asset tilt:
        /// targetScaleBps: the level's TARGET share scales by the
        ///   asset's measured volatility (CTA vol-targeting canon:
        ///   share ∝ reference_vol / asset_vol, clamped to
        ///   [5_000, 15_000]). 10_000 = the level as-is. The reference
        ///   is the level's MEDIAN measured vol — half the band scales
        ///   up, half down. Numbers come from the deployment script
        ///   off the measured spectrum; 0 is refused at the door.
        /// accruedYieldBps: the asset's actual accrued dividend yield
        ///   (the multiplier history read off the chain, ADR-ENTRY §7)
        ///   — the income-quality input of the entry rank. Informational
        ///   on-chain (the rank script reads this view).
        uint16 targetScaleBps;
        uint16 accruedYieldBps;
    }
    mapping(address => SpectrumEntry) public spectrumOf;
    address[] public spectrumList;

    /// @notice The door's admission list is ENUMERABLE: any consumer
    ///         (the entry rank, the future completion contract, a
    ///         judge's agent) reads the whole offered set off the
    ///         chain — no out-of-band files.
    function spectrumCount() external view returns (uint256) {
        return spectrumList.length;
    }

    /// @notice One risk level = one fixed preset (the client's only
    ///         choice; the numbers come from the market anchors:
    ///         buffer-ladder 9/15/30% tiers, calibrated by the
    ///         selection script's measured volatility). gapMonths10 =
    ///         the level's dry-spell months × 10 (48/63/113 —
    ///         ADR-DUTY §2: pocket = tariff × G + $0.5).
    struct RiskLevel {
        bool active;
        uint64 warnBps;
        uint64 midBps;
        uint64 hardBps;
        uint64 targetBps;
        uint64 bandBps;
        uint64 cooldown;
        uint64 maxStaleSec;
        uint64 gapMonths10;
    }
    mapping(uint8 => RiskLevel) public riskLevelOf;

    /// @dev The per-asset exchange adapter (the pool is per-asset, the
    ///      adapter pins its key; created on first onboarding, reused).
    mapping(address => address) public adapterOf;

    /// @notice The door's registry: every safe this factory deployed.
    ///         The executor asks THIS at action time (the single
    ///         source of truth for guard-safe provenance; append-only
    ///         like the spectrum — delisting is the pause/kill-switch
    ///         surface, not list surgery).
    mapping(address => bool) public vaultKnown;

    /// @notice v3 (03.12, the completion-lane merge): an owner-vouched
    ///         import of a vault minted by a PREVIOUS door generation —
    ///         the admission continuity when the executor's and the
    ///         brain's factory pointers move to this door. There is no
    ///         cryptographic provenance for v1 mints (the operator
    ///         vouches; single-operator trust, documented); the guard
    ///         surface itself (the immutable executor pair) is what
    ///         keeps an imported vault honest.
    event VaultImported(address indexed vault);

    function importVault(address vault_) external onlyOwner noDelegateCall {
        if (vault_ == address(0)) revert ZeroAddress();
        vaultKnown[vault_] = true;
        emit VaultImported(vault_);
    }

    /// @notice v3 (the completion-lane merge): relay a deposit into a
    ///         vault THIS door minted, on behalf of the calling source
    ///         (the finisher). The vault (onlyFactory) pulls the tokens
    ///         DIRECTLY from the source — this door authorizes the call
    ///         and never touches the money (P5 byte-clean: no transit,
    ///         no balance, nothing to invariant-test).
    event GuardSafeProvisioned(address indexed vault, address indexed source, uint256 stable, uint256 asset);

    error UnknownVault();

    function provisionGuardSafe(address vault_, uint256 stableAmount_, uint256 assetAmount_) external noDelegateCall {
        if (!vaultKnown[vault_]) revert UnknownVault();
        if (stableAmount_ > 0) {
            IGuardVault(vault_).depositStableFor(msg.sender, stableAmount_);
        }
        if (assetAmount_ > 0) {
            IGuardVault(vault_).depositAssetFor(msg.sender, assetAmount_);
        }
        emit GuardSafeProvisioned(vault_, msg.sender, stableAmount_, assetAmount_);
    }

    /// @notice The onboarding event — the exact shape the brain's
    ///         GUARD_SAFE_CREATED subscription decodes. The seven
    ///         preset words travel PACKED in two words (the 13-arg
    ///         plain form does not fit the stack):
    ///         packedLadder = warn | mid<<64 | hard<<128 | target<<192
    ///         packedOps    = band | cooldown<<64 | maxStale<<128
    event GuardSafeCreated(
        address indexed client,
        address indexed vault,
        address indexed asset,
        address feed,
        uint8 level,
        uint256 entryRef,
        uint256 packedLadder,
        uint256 packedOps
    );
    event SpectrumAssetSet(
        address indexed asset, address feed, uint24 fee, int24 tickSpacing, bool active, uint8 level
    );
    event SpectrumMetaSet(address indexed asset, uint16 targetScaleBps, uint16 accruedYieldBps);
    event RiskLevelSet(uint8 indexed level, uint64 warnBps, uint64 midBps, uint64 hardBps);
    event OnboardingPausedSet(bool paused);

    error NotOwner();
    error ZeroAddress();
    error BadParams();
    error AssetNotOfferable();
    error LevelNotOfferable();
    error LevelMismatch();
    error OnboardingPaused();
    error DeadFeed();
    error DutyTariffUnset();
    error DelegateCallNotAllowed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier noDelegateCall() {
        if (address(this) != _original) revert DelegateCallNotAllowed();
        _;
    }

    constructor(address executor_, address stable_, address poolManager_, address quoter_) {
        if (executor_ == address(0) || stable_ == address(0) || poolManager_ == address(0) || quoter_ == address(0)) {
            revert ZeroAddress();
        }
        owner = msg.sender;
        executor = executor_;
        stable = stable_;
        poolManager = poolManager_;
        quoter = quoter_;
        _original = address(this);
    }

    // ------------------------------------------------------------- config

    /// @notice Pin one offerable asset (from the measured spectrum)
    ///         together with its admission band. The door later refuses
    ///         a level seat on a mismatched band — the "client picks
    ///         the level, the algorithm picks the asset" rule, enforced.
    function setSpectrumAsset(
        address asset_,
        address feed_,
        uint24 fee_,
        int24 tickSpacing_,
        bool active_,
        uint8 level_
    ) external onlyOwner noDelegateCall {
        if (asset_ == address(0) || feed_ == address(0) || asset_ == stable) revert ZeroAddress();
        if (fee_ == 0 || fee_ > 1_000_000 || tickSpacing_ <= 0) revert BadParams();
        if (level_ < 1 || level_ > 3) revert BadParams();
        SpectrumEntry storage e = spectrumOf[asset_];
        if (!e.active && active_) {
            spectrumList.push(asset_);
        }
        e.active = active_;
        e.feed = feed_;
        e.fee = fee_;
        e.tickSpacing = tickSpacing_;
        e.level = level_;
        if (e.targetScaleBps == 0) {
            e.targetScaleBps = 10_000; // the level as-is until the measured scale is pinned
        }
        emit SpectrumAssetSet(asset_, feed_, fee_, tickSpacing_, active_, level_);
    }

    /// @notice ADR-ENTRY §6/§7 — pin the measured per-asset tilt: the
    ///         vol-target scale of the level's share (10_000 = as-is)
    ///         and the accrued dividend yield in bps/year (the
    ///         multiplier history read off the chain). Numbers come
    ///         from the deployment script off the measured spectrum —
    ///         never by hand (eyeballing is forbidden).
    function setSpectrumMeta(address asset_, uint16 targetScaleBps_, uint16 accruedYieldBps_)
        external
        onlyOwner
        noDelegateCall
    {
        if (asset_ == address(0)) revert ZeroAddress();
        if (targetScaleBps_ == 0 || targetScaleBps_ < 5_000 || targetScaleBps_ > 15_000) revert BadParams();
        SpectrumEntry storage e = spectrumOf[asset_];
        if (!e.active) revert BadParams();
        e.targetScaleBps = targetScaleBps_;
        e.accruedYieldBps = accruedYieldBps_;
        emit SpectrumMetaSet(asset_, targetScaleBps_, accruedYieldBps_);
    }

    /// @notice Pin one risk level's preset.
    function setRiskLevel(
        uint8 level_,
        uint64 warnBps_,
        uint64 midBps_,
        uint64 hardBps_,
        uint64 targetBps_,
        uint64 bandBps_,
        uint64 cooldown_,
        uint64 maxStaleSec_,
        uint64 gapMonths10_
    ) external onlyOwner noDelegateCall {
        if (!(warnBps_ > 0 && warnBps_ < midBps_ && midBps_ < hardBps_ && hardBps_ <= 10_000)) {
            revert BadParams();
        }
        if (targetBps_ > 10_000 || bandBps_ >= targetBps_ || cooldown_ == 0 || maxStaleSec_ == 0) revert BadParams();
        if (gapMonths10_ == 0) revert BadParams();
        RiskLevel storage r = riskLevelOf[level_];
        r.active = true;
        r.warnBps = warnBps_;
        r.midBps = midBps_;
        r.hardBps = hardBps_;
        r.targetBps = targetBps_;
        r.bandBps = bandBps_;
        r.cooldown = cooldown_;
        r.maxStaleSec = maxStaleSec_;
        r.gapMonths10 = gapMonths10_;
        emit RiskLevelSet(level_, warnBps_, midBps_, hardBps_);
    }

    /// @notice The new-client kill-switch (existing safes: untouched).
    function setOnboardingPaused(bool paused_) external onlyOwner noDelegateCall {
        onboardingPaused = paused_;
        emit OnboardingPausedSet(paused_);
    }

    // ------------------------------------------------------- the client door

    /// @notice Bring your tokens, pick your risk level — the rest is
    ///         the machine's. Deploys YOUR vault (you are its owner:
    ///         your deposits, your always-working exit), fixes the
    ///         live feed price as YOUR entry reference, and emits the
    ///         event the reactive brain arms itself on.
    function createGuardSafe(address asset_, uint8 level_) external noDelegateCall returns (address vault) {
        return _createGuardSafe(msg.sender, asset_, level_);
    }

    /// @notice ADR-ENTRY §9 — the project acts for the client: the same
    ///         door, but the vault's owner is the NAMED client, not the
    ///         caller. One client signature on the entry chain covers
    ///         the whole flow (the relay, the basket, the guard); the
    ///         caller here is the project's completion agent. Creating
    ///         an empty client-owned safe is harmless by construction:
    ///         no funds pass through the factory, the executor bills
    ///         only served actions, and the pocket is the client's own
    ///         deposit carved at entry.
    function createGuardSafeFor(address client_, address asset_, uint8 level_)
        external
        noDelegateCall
        returns (address vault)
    {
        if (client_ == address(0)) revert ZeroAddress();
        return _createGuardSafe(client_, asset_, level_);
    }

    /// @dev The shared door: spectrum/level admission, the LIVE feed
    ///      entry reference, the per-asset adapter, the duty pocket,
    ///      the ADR-ENTRY §6 vol-scaled target/band, the arming event.
    function _createGuardSafe(address client_, address asset_, uint8 level_) private returns (address vault) {
        if (onboardingPaused) revert OnboardingPaused();
        SpectrumEntry storage e = spectrumOf[asset_];
        if (!e.active) revert AssetNotOfferable();
        RiskLevel storage r = riskLevelOf[level_];
        if (!r.active) revert LevelNotOfferable();
        if (e.level != level_) revert LevelMismatch(); // the band rule, enforced
        if (e.targetScaleBps == 0) revert BadParams(); // the measured scale must be pinned

        // the client's entry reference: the LIVE feed answer (a dead
        // feed refuses onboarding — honest, no arming on stale eyes)
        (, int256 answer,,,) = IAggregatorV3(e.feed).latestRoundData();
        if (answer <= 0) revert DeadFeed();
        uint256 entryRef = uint256(answer);

        // the per-asset exchange adapter (hookless pool, created once)
        address adapter = adapterOf[asset_];
        if (adapter == address(0)) {
            IPoolManagerRh.PoolKey memory key = IPoolManagerRh.PoolKey({
                currency0: asset_ < stable ? asset_ : stable,
                currency1: asset_ < stable ? stable : asset_,
                fee: e.fee,
                tickSpacing: e.tickSpacing,
                hooks: address(0)
            });
            adapter = address(new UniswapV4RhSwapAdapter(poolManager, quoter, key));
            adapterOf[asset_] = adapter;
        }

        // the service reserve floor (ADR-DUTY §2): tariff × G + $0.5,
        // read from the executor's LIVE tariff at creation — the one
        // "agreement at the door" (the rate itself stays live). An
        // unset tariff refuses onboarding: no free rides by accident.
        uint256 tariff = IDutySource(executor).dutyTariffWei();
        if (tariff == 0) revert DutyTariffUnset();
        uint256 pocket = tariff * r.gapMonths10 / 10 + 500_000;

        vault = address(new GuardVault(asset_, stable, e.feed, adapter, executor, client_, pocket, address(this)));
        vaultKnown[vault] = true;

        // ADR-ENTRY §6: the level's share scales by the asset's
        // measured volatility (the CTA canon — wild asset, smaller
        // share). The band scales with it, floored at 50 bps so a
        // small share never turns into a churn machine.
        uint256 effTarget = uint256(r.targetBps) * e.targetScaleBps / 10_000;
        uint256 effBand = uint256(r.bandBps) * e.targetScaleBps / 10_000;
        if (effBand < 50) effBand = 50;
        uint256 packedLadder =
            uint256(r.warnBps) | (uint256(r.midBps) << 64) | (uint256(r.hardBps) << 128) | (effTarget << 192);
        uint256 packedOps = effBand | (uint256(r.cooldown) << 64) | (uint256(r.maxStaleSec) << 128);
        emit GuardSafeCreated(client_, vault, asset_, e.feed, level_, entryRef, packedLadder, packedOps);
        return vault;
    }

    /// @dev The per-asset exchange adapter: the pool key comes from the
    ///      spectrum entry (measured, hookless); created on the first
    ///      onboarding of the asset, reused after.
    function _adapterFor(address asset_, SpectrumEntry storage e) private returns (address) {
        address adapter = adapterOf[asset_];
        if (adapter == address(0)) {
            IPoolManagerRh.PoolKey memory key = IPoolManagerRh.PoolKey({
                currency0: asset_ < stable ? asset_ : stable,
                currency1: asset_ < stable ? stable : asset_,
                fee: e.fee,
                tickSpacing: e.tickSpacing,
                hooks: address(0)
            });
            adapter = address(new UniswapV4RhSwapAdapter(poolManager, quoter, key));
            adapterOf[asset_] = adapter;
        }
        return adapter;
    }
}
