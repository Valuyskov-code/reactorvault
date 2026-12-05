#!/usr/bin/env python3
"""ReactorVault MCP server — a minimal, read-only, dependency-free stdio server.

Protocol: Model Context Protocol, the stateless 2026-07-28 revision
(newline-delimited JSON-RPC over stdio, per-request `_meta`, mandatory
`server/discover`), with a legacy `initialize` fallback for pre-2026 clients.

Tools (all read-only):
  get_manifest()            — the machine map (deployments.json), verbatim
  get_portfolio(vault)      — a vault's live balances, read from the public chain
  get_entry_recipe()        — the one-signature entry recipe for agent-clients

Security posture (OWASP MCP Security Cheat Sheet, applied):
  - Least privilege: this server can only READ — eth_call/eth_getCode against
    the public RPC endpoint named in the manifest, plus one local file
    (deployments.json). It holds no keys, no secrets, no write path, no shell.
  - Input validation: every argument is validated before use (address shape);
    anything else is rejected as a tool error.
  - Output sanitization: results are plain JSON text; nothing sensitive exists
    to leak by construction.
  - Rate limiting: not applicable (a local stdio subprocess the agent owns).
  - Errors travel in results (isError: true), not in the protocol, so the
    calling model can read and recover.

Usage (next to your agent):
    python3 script/mcp-server.py
The server reads JSON-RPC lines from stdin and writes one JSON line per reply
to stdout. Nothing else is ever written to stdout (stdio rule).

Run from the repository root; deployments.json is located relative to this file.
"""

import json
import re
import sys
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MANIFEST_PATH = REPO / "deployments.json"
SUPPORTED_VERSIONS = ["2026-07-28", "2025-11-25"]
SERVER_INFO = {"name": "reactorvault-readonly", "version": "1.0.0"}

RPC_4663 = None  # resolved lazily from the manifest (single source of truth)

TOKENS = {
    "0xaf3d76f1834a1d425780943c99ea8a608f8a93f9": ("AAPL", 18, "0xBb11A21267cFDb63d4935d99a499133DD1744ACb", 8),
    "0x117cc2133c37b721f49de2a7a74833232b3b4c0c": ("SPY", 18, "0x78BCB218fA04B9b3a278eBc865Ed320BF8DEFBAc", 8),
}
USDG = "0x5fc5360d0400a0fd4f2af552add042d716f1d168"
SEL = {
    "code": "eth_getCode",
    "assetToken": "0x1083f761",
    "bal": "0x70a08231",
    "ans": "0x50d25bcd",
    "symbol": "0x95d89b41",
}
ADDR_RE = re.compile(r"^0x[0-9a-fA-F]{40}$")


def rpc(method, params):
    global RPC_4663
    if RPC_4663 is None:
        manifest = json.load(open(MANIFEST_PATH))
        RPC_4663 = manifest["chains"]["4663"]["rpc"]
    req = urllib.request.Request(
        RPC_4663,
        data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
        headers={
            "Content-Type": "application/json",
            "User-Agent": "reactorvault-readonly-mcp/1.0 (+https://github.com/Valuyskov-code/reactorvault)",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.loads(r.read().decode())


def call(to, data):
    res = rpc("eth_call", [{"to": to, "data": data}, "latest"])
    if "result" not in res:
        raise ValueError(f"chain error: {json.dumps(res.get('error', res))[:200]}")
    return res["result"]


def word(h):
    return int(h, 16) if h and h != "0x" else 0


# ----------------------------- the tools -----------------------------------


def tool_get_manifest(_args):
    text = MANIFEST_PATH.read_text()
    return "application/json", text


def tool_get_portfolio(args):
    vault = args.get("vault", "")
    if not isinstance(vault, str) or not ADDR_RE.match(vault):
        raise ValueError("argument 'vault' must be a 0x… address (40 hex chars)")
    v = vault.lower()
    code = rpc("eth_getCode", [v, "latest"]).get("result", "0x")
    if not code or code == "0x":
        raise ValueError(f"no vault contract at {vault} (chain 4663)")
    asset = "0x" + call(v, SEL["assetToken"])[26:66].lower()
    arg = v[2:].rjust(64, "0")
    tok_bal = word(call(asset, SEL["bal"] + arg))
    st_bal = word(call(USDG, SEL["bal"] + arg))
    meta = TOKENS.get(asset)
    out = {"vault": vault}
    if meta:
        sym, dec, feed, fdec = meta
        price = word(call(feed, SEL["ans"])) / 10**fdec
        tok = tok_bal / 10**dec
        out.update(
            asset=sym,
            asset_tokens=tok,
            feed_price_usd=price,
            asset_usd=round(tok * price, 2),
            stable_usd=st_bal / 1e6,
            total_usd=round(tok * price + st_bal / 1e6, 2),
        )
    else:
        sym_hex = call("0x" + asset[2:], SEL["symbol"])
        length = int(sym_hex[66:130] or "0", 16)
        chars = sym_hex[130 : 130 + length * 2]
        sym = "".join(chr(int(chars[i : i + 2], 16)) for i in range(0, len(chars), 2))
        out.update(asset=sym or "?", asset_tokens=tok_bal / 1e18, stable_usd=st_bal / 1e6, total_usd=None)
    return "text/plain", json.dumps(out, indent=2)


def tool_get_entry_recipe(_args):
    text = (
        "The one-signature entry (an agent becomes a client), on Base (8453):\n"
        "\n"
        "1. Read deployments.json (the machine map) — EntryBase (the live v2 instance),\n"
        "   and abi/EntryBase.json (the ABI).\n"
        "2. Build the client's ERC-2612 permit over the LIVE USDC domain:\n"
        "   - name() and version() read from the token itself,\n"
        "   - chainId = 8453, verifyingContract = USDC,\n"
        "   - Permit(owner=client, spender=EntryBase, value=amount, nonce=nonces(client),\n"
        "     deadline=now+1h); digest = EIP-712; sign with the client key.\n"
        "3. Call EntryBase.enter(level, amount, minOut, deadline, v, r, s):\n"
        "   - level: 1 (low risk) | 2 (balanced) | 3 (growth) — the three plans;\n"
        "   - amount >= 10e6 ($10 minimum; entry fee is currently 0);\n"
        "   - minOut >= 99% of the net (MIN_OUT_FLOOR_BPS = 9900).\n"
        "4. The chain completes autonomously: the order crosses, the reactive brain\n"
        "   plans, the finisher creates client-owned vaults and buys the basket.\n"
        "   Watch your own events: EntryOrdered -> EntryPlanned -> SeatCompleted\n"
        "   (SeatCompleted carries your vault addresses).\n"
        "5. The exit, anytime, only your key: GuardVault.withdrawAll().\n"
        "\n"
        "The reference implementation of steps 2-3 is script/EnterClient.s.sol\n"
        "(a Foundry script; the digest construction is proven by\n"
        "test/fork/EntryBaseFork.t.sol against the live USDC)."
    )
    return "text/plain", text


TOOLS = {
    "get_manifest": {
        "description": "The ReactorVault machine map (deployments.json), verbatim: every deployed contract address by generation and chain, every event topic0 with its plain-English meaning, live RPC endpoints and explorers.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
        "fn": tool_get_manifest,
    },
    "get_portfolio": {
        "description": "Read a vault's live balances from the public chain (chain 4663): the asset leg with its feed price, the stable reserve, and the USD total.",
        "inputSchema": {
            "type": "object",
            "properties": {"vault": {"type": "string", "description": "the vault address, 0x… (40 hex chars)"}},
            "required": ["vault"],
            "additionalProperties": False,
        },
        "fn": tool_get_portfolio,
    },
    "get_entry_recipe": {
        "description": "The one-signature entry recipe: how an agent becomes a ReactorVault client (USDC permit + EntryBase.enter), with the exit invariant.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
        "fn": tool_get_entry_recipe,
    },
}


# ----------------------------- the protocol ---------------------------------


def reply(req_id, result):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "result": result}) + "\n")
    sys.stdout.flush()


def reply_err(req_id, code, message, data=None):
    err = {"code": code, "message": message}
    if data is not None:
        err["data"] = data
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": req_id, "error": err}) + "\n")
    sys.stdout.flush()


def with_serverinfo(result):
    result.setdefault("_meta", {})["io.modelcontextprotocol/serverInfo"] = SERVER_INFO
    return result


def handle(msg):
    if "id" not in msg:  # a notification: never answered
        return
    req_id = msg["id"]
    method = msg.get("method", "")
    params = msg.get("params") or {}
    meta = params.get("_meta") if isinstance(params, dict) else None

    if isinstance(meta, dict) and "io.modelcontextprotocol/protocolVersion" in meta:
        version = meta["io.modelcontextprotocol/protocolVersion"]
        if version not in SUPPORTED_VERSIONS:
            return reply_err(req_id, -32022, "Unsupported protocol version", {"supported": SUPPORTED_VERSIONS})

    if method == "initialize":  # legacy 2025-11-25 handshake
        return reply(
            req_id,
            with_serverinfo(
                {
                    "protocolVersion": "2025-11-25",
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                    "instructions": "Read-only ReactorVault tools: get_manifest, get_portfolio, get_entry_recipe.",
                }
            ),
        )

    if method == "server/discover":  # modern, mandatory
        return reply(
            req_id,
            with_serverinfo(
                {
                    "supportedProtocolVersions": SUPPORTED_VERSIONS,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                    "instructions": "Read-only ReactorVault tools: get_manifest, get_portfolio, get_entry_recipe.",
                }
            ),
        )

    if method == "ping":
        return reply(req_id, {})

    if method == "tools/list":
        tools = [
            {"name": name, "description": t["description"], "inputSchema": t["inputSchema"]}
            for name, t in TOOLS.items()
        ]
        return reply(req_id, with_serverinfo({"tools": tools, "resultType": "complete"}))

    if method == "tools/call":
        name = params.get("name")
        if name not in TOOLS:
            return reply(
                req_id,
                {
                    "content": [{"type": "text", "text": f"unknown tool: {name!r}"}],
                    "isError": True,
                    "resultType": "complete",
                },
            )
        try:
            mime, text = TOOLS[name]["fn"](params.get("arguments") or {})
            return reply(
                req_id,
                {
                    "content": [{"type": "text", "text": text}],
                    "structuredContent": None if mime == "text/plain" else {"mimeType": mime},
                    "resultType": "complete",
                },
            )
        except Exception as e:  # tool errors travel in results, not the protocol
            return reply(
                req_id,
                {"content": [{"type": "text", "text": f"{type(e).__name__}: {e}"}], "isError": True, "resultType": "complete"},
            )

    return reply_err(req_id, -32601, f"method not found: {method}")


def main():
    sys.stdout.reconfigure(line_buffering=True)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as e:
            reply_err(None, -32700, f"parse error: {e}")
            continue
        try:
            handle(msg)
        except Exception as e:  # protocol-level failures only
            reply_err(msg.get("id"), -32603, f"internal error: {e}")


if __name__ == "__main__":
    main()
