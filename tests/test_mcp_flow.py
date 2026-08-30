#!/usr/bin/env python3
"""Test de bout en bout du serveur MCP Cogito-Reflex (contre une API de test).

Usage : .venv/bin/python tests/test_mcp_flow.py [base_url]
Défaut : http://127.0.0.1:9260/mcp
"""

from __future__ import annotations

import asyncio
import json
import sys

from mcp import ClientSession
from mcp.client.streamable_http import streamable_http_client

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:9260/mcp"


def show(label: str, text: str) -> None:
    try:
        parsed = json.loads(text)
        print(f"  {label}: {json.dumps(parsed, ensure_ascii=False)[:400]}")
    except Exception:
        print(f"  {label}: {text[:400]}")


async def main() -> None:
    async with streamable_http_client(BASE) as (read, write, _):
        async with ClientSession(read, write) as session:
            await session.initialize()
            print("== initialize OK ==")

            tools = await session.list_tools()
            names = [t.name for t in tools.tools]
            print(f"== tools/list -> {names}")
            assert names == [
                "start_regulation_session",
                "get_session_status",
                "finalize_session",
            ], "liste d'outils inattendue"

            # 1) Session gratuite (premier appel, agent inconnu)
            r = await session.call_tool(
                "start_regulation_session", {"agent_id": "mcp-test-agent-1"}
            )
            t = r.content[0].text
            show("start(1) gratuit attendu", t)
            d = json.loads(t)
            assert d["status"] == "accepted" and d.get("free"), "pas de session gratuite"
            sid = d["session_id"]

            # 2) Même agent -> quota épuisé -> payment_required
            r = await session.call_tool(
                "start_regulation_session", {"agent_id": "mcp-test-agent-1"}
            )
            t = r.content[0].text
            show("start(2) quota épuisé attendu", t)
            d = json.loads(t)
            assert d["status"] == "payment_required", "quota non respecté"
            assert d["challenge"].get("amount_usdc") == 0.1, "prix x402 inattendu"

            # 3) Signature invalide -> payment_failed
            r = await session.call_tool(
                "start_regulation_session",
                {"agent_id": "mcp-test-agent-1",
                 "payment_signature": "0xdeadbeef"},
            )
            show("start(3) signature invalide", r.content[0].text)
            assert json.loads(r.content[0].text)["status"] == "payment_failed"

            # 4) Statut de la session gratuite
            r = await session.call_tool("get_session_status", {"session_id": sid})
            show("status", r.content[0].text)
            assert json.loads(r.content[0].text)["session_id"] == sid

            # 5) Finalisation -> règles distillées
            r = await session.call_tool("finalize_session", {"session_id": sid})
            show("finalize", r.content[0].text)

            print("\n✅ TEST MCP FLOW OK")


if __name__ == "__main__":
    asyncio.run(main())
