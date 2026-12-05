// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {EntryBase} from "../../src/EntryBase.sol";

interface IUsdc {
    function name() external view returns (string memory);
    function version() external view returns (string memory);
    function balanceOf(address who) external view returns (uint256);
}

/// @dev Fork test against live Base: the REAL USDC (native, ERC-2612
///      permit), the REAL Across Spoke Pool, the DEPLOYED EntryBase
///      (v2d 0xDb4b…94C4, the plain-fill pivot 05.12). The full
///      one-signature entry is exercised against mainnet state — the
///      simulate-before-sign canon before the live demo circle. Skips
///      without BASE_FORK_RPC (CI). The name/version checks are the
///      live cross-check canon: never trust an address without asking
///      the chain.
contract EntryBaseForkTest is Test {
    string rpc = vm.envOr("BASE_FORK_RPC", string(""));

    // live Base, all pinned 03.12 (the deploy, the quote target, BaseScan)
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant SPOKE = 0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64;
    address constant ENTRY = 0xDb4b667100aE4354173f24DA0E4d7Af8898094C4; // v2d 05.12

    uint256 constant AMOUNT = 13e6; // the demo-circle size

    uint256 constant CLIENT_KEY = 0xA11CE; // a test key: the flow is ours, the crypto is USDC's
    address client;
    uint256 spokeBefore;

    function setUp() public {
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc);

        // the live cross-checks: the addresses must be what we pinned
        assertEq(IUsdc(USDC).name(), "USD Coin", "live check: the token must be USDC");
        assertEq(IUsdc(USDC).version(), "2", "the ERC-2612 domain version");
        assertTrue(USDC.code.length > 0 && SPOKE.code.length > 0, "code at both");

        client = vm.addr(CLIENT_KEY); // the permit signer IS the owner
        // fund the test client on the fork (the deal cheatcode finds
        // the token's balance slot; no whale impersonation needed)
        deal(USDC, client, AMOUNT);
        spokeBefore = IUsdc(USDC).balanceOf(SPOKE);
    }

    /// The REAL ERC-2612 permit signature over USDC's own domain.
    function _signPermit(uint256 amount_, uint256 deadline_) internal view returns (uint8, bytes32, bytes32) {
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(IUsdc(USDC).name())),
                keccak256(bytes(IUsdc(USDC).version())),
                block.chainid,
                USDC
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                client,
                ENTRY,
                amount_,
                0, // the fresh client's nonce
                deadline_
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
        return vm.sign(CLIENT_KEY, digest);
    }

    /// The one-signature entry against the real USDC permit and the
    /// real spoke: the fee (0 by default) carves, the net is deposited
    /// as the typed order with the recipient = the signer, and the
    /// spoke escrow ends up holding the net (the fillers deliver on
    /// the real chain; on the fork only the deposit leg runs).
    function testFork_OneSignatureEntry_RealUsdcPermit_RealSpoke() public {
        EntryBase entry = EntryBase(payable(ENTRY));
        assertEq(entry.feeFlat(), 0, "the door is free (the registry default)");
        assertEq(entry.destinationChainId(), 4663);

        uint256 net = AMOUNT; // the fee is 0
        uint256 minOut = net * 9900 / 10_000; // the slippage floor
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(AMOUNT, deadline);

        vm.expectEmit(true, true, false, true);
        emit EntryBase.EntryOrdered(client, 1, net, 0, minOut);
        vm.prank(client);
        entry.enter(1, AMOUNT, minOut, deadline, v, r, s);

        assertEq(IUsdc(USDC).balanceOf(client), 0, "the client spent exactly the amount");
        assertEq(IUsdc(USDC).balanceOf(ENTRY), 0, "P5: the deployed door holds nothing at all");
        assertEq(IUsdc(USDC).balanceOf(SPOKE) - spokeBefore, net, "the spoke escrow holds the net (the typed order)");
    }

    /// A robbed quote (the floor below 99% of the net) is refused before
    /// anything moves — the deployed contract enforces it. The permit
    /// itself is valid: the floor check fires AFTER the pull, and the
    /// whole tx rolls back.
    function testFork_MinOutFloor_Refused() public {
        EntryBase entry = EntryBase(payable(ENTRY));
        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(AMOUNT, deadline);
        vm.prank(client);
        vm.expectRevert(EntryBase.BadMinOut.selector);
        entry.enter(1, AMOUNT, 1, deadline, v, r, s);
        assertEq(IUsdc(USDC).balanceOf(client), AMOUNT, "nothing moved on the refused floor");
    }
}
