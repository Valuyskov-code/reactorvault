// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console2} from "forge-std/Script.sol";
import {EntryBase} from "../src/EntryBase.sol";

interface IUsdcLive {
    function name() external view returns (string memory);
    function version() external view returns (string memory);
    function nonces(address owner) external view returns (uint256);
}

/// @title EnterClient — the one-signature entry, executed for the demo
///        client (the product's frontend equivalent: the CLIENT signs
///        the permit; here the agent holds the demo key). Everything
///        on-chain: the permit digest over USDC's own live domain, the
///        nonce read from the live token, the entry call broadcast as
///        the client. The digest construction is the one proven by
///        test/fork/EntryBaseFork.t.sol against the real USDC.
///
/// Env: CLIENT_KEY (the client's private key), ENTRY (EntryBase),
///      AMOUNT, MIN_OUT (the fresh quote's floor), LEVEL (1|2|3).
contract EnterClient is Script {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    function run() external {
        uint256 key = vm.envUint("CLIENT_KEY");
        address client = vm.addr(key);
        EntryBase entry = EntryBase(payable(vm.envAddress("ENTRY")));
        uint256 amount = vm.envUint("AMOUNT");
        uint256 minOut = vm.envUint("MIN_OUT");
        uint8 level = uint8(vm.envUint("LEVEL"));
        uint256 deadline = block.timestamp + 1 hours;

        // the client's REAL ERC-2612 permit signature: USDC's own domain
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(IUsdcLive(USDC).name())),
                keccak256(bytes(IUsdcLive(USDC).version())),
                block.chainid,
                USDC
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                client,
                address(entry),
                amount,
                IUsdcLive(USDC).nonces(client),
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);

        console2.log("client:", client);
        console2.log("amount:", amount);
        console2.log("minOut:", minOut);

        vm.startBroadcast(key);
        entry.enter(level, amount, minOut, deadline, v, r, s);
        vm.stopBroadcast();
    }
}
