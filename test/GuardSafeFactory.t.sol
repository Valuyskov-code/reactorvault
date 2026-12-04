// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {GuardSafeFactory} from "../src/GuardSafeFactory.sol";
import {GuardVault} from "../src/GuardVault.sol";
import {RulesEngine} from "../src/RulesEngine.sol";
import {Executor, IExecutorVault} from "../src/Executor.sol";
import {AssetVault} from "../src/AssetVault.sol";
import {GasVault, IGasVault} from "../src/GasVault.sol";
import {GuardItem} from "../src/IGuardVault.sol";
import {OmniMockSystem} from "./mocks/OmniMockSystem.sol";
import {MockFeed} from "./mocks/MockFeed.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {IReactive} from "reactive-lib-omni/interfaces/IReactive.sol";
import {IPayable} from "reactive-lib-omni/interfaces/IPayable.sol";

/// @dev The client's door (D-2611-3, red-first). The factory composes
///      the deployed family: the vault is OWNED BY THE CLIENT, the
///      per-asset exchange adapter is created once and reused, the
///      door records the safe in its registry (the executor asks at
///      action time — the seam push-registration died with NotOwner
///      against the real executor, 26.11), and the onboarding event
///      is the exact shape the reactive brain arms itself on. The
///      full-loop test drives factory -> brain -> batch end to end.
///      The executor here is the REAL one — the permissive mock that
///      masked the seam is gone for good.
contract GuardSafeFactoryTest is Test {
    address internal constant OMNI_SYSTEM = 0x8888888888888888888888888888888888888888;
    uint256 constant SOURCE_CHAIN = 11155111;
    uint256 constant GUARD_CHAIN = 4663;

    uint256 constant RATE_CHANGE_TOPIC = uint256(
        keccak256(
            "ReserveDataUpdated(uint256 indexed reserve,uint256 liquidityRate,uint256 stableBorrowRate,uint256 variableBorrowRate,uint256 liquidityIndex,uint256 variableBorrowIndex)"
        )
    );
    uint256 constant ANSWER_UPDATED = 0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f;

    uint256 constant PRICE = 100e8;

    OmniMockSystem sys;
    RulesEngine engine;
    Executor exec;
    MockFeed feed;
    GuardSafeFactory factory;

    address tsla = makeAddr("tsla");
    address usdg = makeAddr("usdg");
    address pm = makeAddr("poolManager");
    address quoter = makeAddr("quoter");
    address client = makeAddr("client");
    address clientB = makeAddr("clientB");
    address brainExecutor = makeAddr("executor");

    uint64 constant WARN = 500;
    uint64 constant MID = 1000;
    uint64 constant HARD = 2000;
    uint64 constant TARGET = 5000;
    uint64 constant BAND = 1000;
    uint64 constant COOLDOWN = 1 hours;
    uint64 constant MAX_STALE = 900;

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

    function setUp() public {
        OmniMockSystem impl = new OmniMockSystem();
        vm.etch(OMNI_SYSTEM, address(impl).code);
        sys = OmniMockSystem(payable(OMNI_SYSTEM));

        engine = new RulesEngine();
        engine.initialize(makeAddr("origin"), SOURCE_CHAIN, RATE_CHANGE_TOPIC, brainExecutor, SOURCE_CHAIN, 1 hours);
        engine.setExecutor(GUARD_CHAIN, brainExecutor);
        engine.setRule(SOURCE_CHAIN, RATE_CHANGE_TOPIC, false, 1 hours, SOURCE_CHAIN);

        // the REAL executor (the permissive mock masked the seam once)
        AssetVault chassisVault = new AssetVault();
        GasVault fund = new GasVault();
        exec = new Executor(
            brainExecutor,
            IPayable(payable(makeAddr("proxy"))),
            IExecutorVault(address(chassisVault)),
            IGasVault(address(fund))
        );
        feed = new MockFeed();
        factory = new GuardSafeFactory(address(exec), usdg, pm, quoter);
        exec.setDutyTariff(150_000); // ADR-DUTY: the door refuses an unset tariff
        factory.setSpectrumAsset(tsla, address(feed), 3000, 60, true, 1);
        factory.setRiskLevel(1, WARN, MID, HARD, TARGET, BAND, COOLDOWN, MAX_STALE, 48);
        exec.setGuardFactory(address(factory));

        vm.warp(4 hours);
        feed.setRound(int256(PRICE), block.timestamp);
    }

    function _packedLadder() private pure returns (uint256) {
        return uint256(WARN) | (uint256(MID) << 64) | (uint256(HARD) << 128) | (uint256(TARGET) << 192);
    }

    function _packedOps() private pure returns (uint256) {
        return uint256(BAND) | (uint256(COOLDOWN) << 64) | (uint256(MAX_STALE) << 128);
    }

    // ------------------------------------------------------------- creation

    /// The seam, red first (26.11, pre-deploy): against the REAL
    /// executor the factory's push-registration died with NotOwner,
    /// killing the client's whole onboarding transaction — the
    /// permissive mock had masked it. The door-is-the-registry fix:
    /// onboarding touches no other contract's state, the factory
    /// records the safe, and the executor's door pointer pulls.
    function test_CreateGuardSafe_RealExecutor_Seam() public {
        assertEq(exec.guardFactory(), address(factory), "the executor's door pointer is wired");

        vm.prank(client);
        address vault = factory.createGuardSafe(tsla, 1);

        assertTrue(factory.vaultKnown(vault), "the door recorded its safe");
        assertFalse(factory.vaultKnown(makeAddr("junk")), "a vault the door never made is unknown");
        assertTrue(GuardVault(vault).owner() == client, "the CLIENT owns the safe");
    }

    function test_CreateGuardSafe_DeploysClientOwnedVault() public {
        vm.prank(client);
        address vault = factory.createGuardSafe(tsla, 1);

        assertEq(GuardVault(vault).owner(), client, "the CLIENT owns the safe");
        assertTrue(factory.vaultKnown(vault), "the door recorded the safe");
        assertEq(GuardVault(vault).assetToken(), tsla);
        assertEq(GuardVault(vault).stableToken(), usdg);
        assertNotEq(factory.adapterOf(tsla), address(0), "the exchange adapter exists");
    }

    function test_SecondClient_NewVault_ReusedAdapter() public {
        vm.startPrank(client);
        address v1 = factory.createGuardSafe(tsla, 1);
        vm.stopPrank();
        address adapter1 = factory.adapterOf(tsla);

        vm.startPrank(clientB);
        address v2 = factory.createGuardSafe(tsla, 1);
        vm.stopPrank();

        assertNotEq(v1, v2, "every client gets their OWN safe");
        assertEq(factory.adapterOf(tsla), adapter1, "the per-asset adapter is reused");
        assertEq(GuardVault(v2).owner(), clientB);
        assertTrue(factory.vaultKnown(v2));
    }

    function test_EventCarriesLiveEntryAndPreset() public {
        feed.setRound(int256(123e8), block.timestamp); // the live price at onboarding
        // the adapter consumes the first factory nonce, the vault the next
        uint64 n = uint64(vm.getNonce(address(factory)));
        address vaultExpected = vm.computeCreateAddress(address(factory), n + 1);
        vm.expectEmit(true, true, true, true);
        emit GuardSafeCreated(client, vaultExpected, tsla, address(feed), 1, 123e8, _packedLadder(), _packedOps());
        vm.prank(client);
        factory.createGuardSafe(tsla, 1);
    }

    // -------------------------------------------------------------
    // ADR-ENTRY §6/§9: the measured tilt and the project-acted door
    // -------------------------------------------------------------

    function test_SpectrumMeta_ScalesTargetAndBand() public {
        factory.setSpectrumMeta(tsla, 5_000, 120); // 50% scale, 1.2% accrued yield

        feed.setRound(int256(123e8), block.timestamp);
        uint64 n = uint64(vm.getNonce(address(factory)));
        address vaultExpected = vm.computeCreateAddress(address(factory), n + 1);
        // the vol-scaled preset: target 5000 -> 2500, band 1000 -> 500
        uint256 packedLadder = uint256(WARN) | (uint256(MID) << 64) | (uint256(HARD) << 128) | (uint256(2_500) << 192);
        uint256 packedOps = uint256(500) | (uint256(COOLDOWN) << 64) | (uint256(MAX_STALE) << 128);
        vm.expectEmit(true, true, true, true);
        emit GuardSafeCreated(client, vaultExpected, tsla, address(feed), 1, 123e8, packedLadder, packedOps);
        vm.prank(client);
        factory.createGuardSafe(tsla, 1);

        (,,,,, uint16 scale, uint16 yieldBps) = factory.spectrumOf(tsla);
        assertEq(scale, 5_000, "the measured scale is pinned");
        assertEq(yieldBps, 120, "the accrued yield is pinned");
    }

    function test_SpectrumMeta_DefaultScaleIsLevelAsIs() public {
        (,,,,, uint16 scale,) = factory.spectrumOf(tsla);
        assertEq(scale, 10_000, "a freshly pinned asset defaults to the level as-is");
    }

    function test_SpectrumMeta_Refusals() public {
        vm.expectRevert(GuardSafeFactory.ZeroAddress.selector);
        factory.setSpectrumMeta(address(0), 5_000, 0);
        vm.expectRevert(GuardSafeFactory.BadParams.selector);
        factory.setSpectrumMeta(tsla, 0, 0); // an unset scale
        vm.expectRevert(GuardSafeFactory.BadParams.selector);
        factory.setSpectrumMeta(tsla, 15_001, 0);
        vm.expectRevert(GuardSafeFactory.BadParams.selector);
        factory.setSpectrumMeta(tsla, 4_999, 0);
        address junk = makeAddr("junk");
        vm.expectRevert(GuardSafeFactory.BadParams.selector); // not in the spectrum
        factory.setSpectrumMeta(junk, 5_000, 0);
    }

    function test_CreateGuardSafeFor_ProjectActsForClient() public {
        address project = makeAddr("project");
        vm.prank(project);
        address vault = factory.createGuardSafeFor(client, tsla, 1);

        assertEq(GuardVault(vault).owner(), client, "the NAMED client owns the safe, not the caller");
        assertTrue(factory.vaultKnown(vault), "the door recorded the safe");
    }

    function test_CreateGuardSafeFor_ZeroClient_Refused() public {
        vm.expectRevert(GuardSafeFactory.ZeroAddress.selector);
        factory.createGuardSafeFor(address(0), tsla, 1);
    }

    function test_CreateGuardSafeFor_EventArmsTheBrainForTheClient() public {
        engine.setGuardFactory(GUARD_CHAIN, address(factory));

        address project = makeAddr("project");
        vm.prank(project);
        address vault = factory.createGuardSafeFor(clientB, tsla, 1);

        // simulate the delivery of the onboarding event to the brain
        vm.prank(OMNI_SYSTEM);
        engine.react(
            IReactive.LogRecord({
                chainId: GUARD_CHAIN,
                contractAddress: address(factory),
                topic0: REAL_GUARD_SAFE_CREATED,
                topic1: uint256(uint160(clientB)),
                topic2: uint256(uint160(vault)),
                topic3: uint256(uint160(tsla)),
                data: abi.encode(address(feed), uint8(1), PRICE, _packedLadder(), _packedOps()),
                blockNumber: 600,
                opCode: 0,
                blockHash: 0,
                txHash: 0,
                logIndex: 0
            })
        );

        assertTrue(
            engine.guardClientActiveOf(GUARD_CHAIN, address(feed), vault), "the brain armed the NAMED client's rule"
        );
    }

    // ------------------------------------------------------------- refusals

    function test_UnknownAsset_Refused() public {
        vm.prank(client);
        vm.expectRevert(GuardSafeFactory.AssetNotOfferable.selector);
        factory.createGuardSafe(makeAddr("junk"), 1);
    }

    function test_UnknownLevel_Refused() public {
        vm.prank(client);
        vm.expectRevert(GuardSafeFactory.LevelNotOfferable.selector);
        factory.createGuardSafe(tsla, 9);
    }

    /// @dev The product rule on-chain: a level seat only on the asset's
    ///      own admission band — "the client picks the level, the
    ///      algorithm picks the asset" is enforced by the door.
    function test_LevelMismatch_Refused_BothWays() public {
        // tsla is admitted as band 1; level 2 has an active preset
        factory.setRiskLevel(2, WARN, MID, HARD, TARGET, BAND, COOLDOWN, MAX_STALE, 63);
        vm.prank(client);
        vm.expectRevert(GuardSafeFactory.LevelMismatch.selector);
        factory.createGuardSafe(tsla, 2); // the asset's band is 1, not 2

        // and an asset of another band does not serve level 1
        address nvda = makeAddr("nvda");
        factory.setSpectrumAsset(nvda, address(feed), 3000, 60, true, 3);
        vm.prank(client);
        vm.expectRevert(GuardSafeFactory.LevelMismatch.selector);
        factory.createGuardSafe(nvda, 1);
    }

    /// @dev The admission list is enumerable off the chain — the entry
    ///      rank and any agent read the offered set from the door.
    function test_Spectrum_EnumerableOffChain() public {
        assertEq(factory.spectrumCount(), 1, "one admitted asset");
        assertEq(factory.spectrumList(0), tsla, "the list carries the asset");
        (,,,, uint8 band, uint16 scale,) = factory.spectrumOf(tsla);
        assertEq(band, 1, "the admission band is readable");

        // delisting keeps the list append-only (the kill-switch is the
        // active flag, not list surgery)
        factory.setSpectrumAsset(tsla, address(feed), 3000, 60, false, 1);
        assertEq(factory.spectrumCount(), 1, "append-only");
        (bool active,,,,,,) = factory.spectrumOf(tsla);
        assertFalse(active, "delisted");
    }

    function test_PausedOnboarding_Refused_ExistingUntouched() public {
        vm.prank(client);
        address vault = factory.createGuardSafe(tsla, 1);

        factory.setOnboardingPaused(true);
        vm.prank(clientB);
        vm.expectRevert(GuardSafeFactory.OnboardingPaused.selector);
        factory.createGuardSafe(tsla, 1);

        // the kill-switch touches ONLY the new-client surface
        assertEq(GuardVault(vault).owner(), client, "existing safes untouched");
        assertTrue(factory.vaultKnown(vault));
    }

    function test_DeadFeed_Refused() public {
        feed.setRound(int256(0), block.timestamp);
        vm.prank(client);
        vm.expectRevert(GuardSafeFactory.DeadFeed.selector);
        factory.createGuardSafe(tsla, 1);
    }

    function test_BadLadder_Refused() public {
        vm.expectRevert(GuardSafeFactory.BadParams.selector);
        factory.setRiskLevel(2, 1000, 1000, 2000, 5000, 1000, COOLDOWN, MAX_STALE, 48); // warn == mid
    }

    // ------------------------------------------------------------- the full loop

    /// The submission story in one test: the client creates a safe (the
    /// factory emits the event), the reactive brain arms the client rule
    /// from the event BY ITSELF, and the next price event produces the
    /// batched callback that names the client's vault.
    /// The onboarding topic is derived from the factory's DECLARED event
    /// signature — never read back from the brain (the 01.12 live
    /// incident: the brain subscribed a stale unpacked signature, the
    /// full loop forged the topic from the brain's own constant, and the
    /// seam never met the real event).
    uint256 constant REAL_GUARD_SAFE_CREATED =
        uint256(keccak256("GuardSafeCreated(address,address,address,address,uint8,uint256,uint256,uint256)"));

    /// @dev The seam must hold exactly: what the brain subscribes is what
    ///      the factory emits. Any drift = clients silently never armed.
    function test_Seam_OnboardingTopicIsTheFactorysRealEvent() public {
        assertEq(
            engine.GUARD_SAFE_CREATED_TOPIC(),
            REAL_GUARD_SAFE_CREATED,
            "brain must subscribe the factory's real GuardSafeCreated"
        );
    }

    function test_FullLoop_FactoryEventArmsBrain() public {
        engine.setGuardFactory(GUARD_CHAIN, address(factory));

        vm.prank(client);
        address vault = factory.createGuardSafe(tsla, 1);

        // simulate the delivery of the onboarding event to the brain
        // (the topic is the REAL one the factory emitted above)
        uint256 createdTopic = REAL_GUARD_SAFE_CREATED;
        vm.prank(OMNI_SYSTEM);
        engine.react(
            IReactive.LogRecord({
                chainId: GUARD_CHAIN,
                contractAddress: address(factory),
                topic0: createdTopic,
                topic1: uint256(uint160(client)),
                topic2: uint256(uint160(vault)),
                topic3: uint256(uint160(tsla)),
                data: abi.encode(address(feed), uint8(1), PRICE, _packedLadder(), _packedOps()),
                blockNumber: 500,
                opCode: 0,
                blockHash: 0,
                txHash: 0,
                logIndex: 0
            })
        );

        assertTrue(engine.guardClientActiveOf(GUARD_CHAIN, address(feed), vault), "the brain armed the client rule");
        assertEq(engine.guardClientCountOf(GUARD_CHAIN, address(feed)), 1);

        // the price cracks the hard rung: ONE batch, the item names the client's vault
        feed.setRound(int256(80e8), block.timestamp);
        vm.prank(OMNI_SYSTEM);
        engine.react(
            IReactive.LogRecord({
                chainId: GUARD_CHAIN,
                contractAddress: address(feed),
                topic0: ANSWER_UPDATED,
                topic1: 0,
                topic2: 0,
                topic3: 0,
                data: abi.encode(int256(80e8), uint256(1), uint256(block.timestamp)),
                blockNumber: 501,
                opCode: 0,
                blockHash: 0,
                txHash: 0,
                logIndex: 0
            })
        );

        GuardItem[] memory items = new GuardItem[](1);
        items[0] = GuardItem({vault: vault, kind: 2, param: 10_000, param2: 0, bound: 80e8});
        bytes memory expected = abi.encodeWithSignature(
            "guardAction(address,address,address,uint256,(address,uint8,uint256,uint256,uint256)[])",
            address(0),
            address(feed),
            tsla,
            501,
            items
        );
        bool found = false;
        uint256 n = sys.callbackCount();
        for (uint256 i = 0; i < n; i++) {
            (,,, bytes memory p, address requester) = sys.callbackRequests(i);
            if (keccak256(p) == keccak256(expected) && requester == address(engine)) {
                found = true;
                break;
            }
        }
        assertTrue(found, "the batched callback names the client's vault, hard-exit");
    }

    // ---------------------------------------- v3: the provision relay + import

    /// @dev The completion lane's deposit seam: the door RELAYS (its
    ///      registry vouches the vault), the VAULT pulls both legs
    ///      directly from the source — the door never holds a wei
    ///      (P5 byte-clean: no transit, nothing to invariant-test).
    function test_ProvisionGuardSafe_TheDoorRelaysNeverHolds() public {
        MockERC20 stock = new MockERC20("TSLA", 18);
        MockERC20 stable = new MockERC20("USDG", 6);
        GuardSafeFactory f2 = new GuardSafeFactory(address(exec), address(stable), pm, quoter);
        f2.setSpectrumAsset(address(stock), address(feed), 3000, 60, true, 1);
        f2.setRiskLevel(1, WARN, MID, HARD, TARGET, BAND, COOLDOWN, MAX_STALE, 48);

        vm.prank(client);
        address vault = f2.createGuardSafe(address(stock), 1);

        address source = makeAddr("source"); // the finisher stand-in
        stock.mint(source, 10e18);
        stable.mint(source, 1000e6);
        vm.startPrank(source);
        stock.approve(vault, 10e18);
        stable.approve(vault, 1000e6);
        f2.provisionGuardSafe(vault, 1000e6, 10e18);
        vm.stopPrank();

        assertEq(GuardVault(vault).stableBalance(), 1000e6, "the stable leg landed");
        assertEq(GuardVault(vault).assetBalance(), 10e18, "the asset leg landed");
        assertEq(stable.balanceOf(address(f2)), 0, "P5: the door never held a wei");
        assertEq(stock.balanceOf(address(f2)), 0, "P5: the door never held a wei");
        assertTrue(GuardVault(vault).owner() == client, "the client owns the proceeds");
    }

    function test_ProvisionGuardSafe_UnknownVaultRefused() public {
        vm.prank(client);
        vm.expectRevert(GuardSafeFactory.UnknownVault.selector);
        factory.provisionGuardSafe(makeAddr("junk"), 1, 1);
    }

    /// @dev The admission continuity when the pointers move to a new
    ///      door generation: the owner vouches for a v1-minted vault.
    function test_ImportVault_TheAdmissionContinuity() public {
        address oldVault = makeAddr("oldGenerationVault");
        assertFalse(factory.vaultKnown(oldVault));
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(GuardSafeFactory.NotOwner.selector);
        factory.importVault(oldVault);
        factory.importVault(oldVault);
        assertTrue(factory.vaultKnown(oldVault));
    }
}
