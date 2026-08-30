#!/usr/bin/env python3
"""Cogito-Reflex MCP Server.

Doublon MCP (adaptateur fin) du service Cogito-Reflex MaaS : expose 3 outils
au protocole Model Context Protocol (transport Streamable HTTP) et relaie vers
l'API existante — le paywall x402 reste inchangé.

Outils :
  - start_regulation_session(agent_id, ...)  -> session gratuite unique OU
                                                challenge x402 (payment_required)
  - get_session_status(session_id)           -> état de la session
  - finalize_session(session_id)             -> règles distillées (leçons)

Paiement x402 : quand le serveur répond `payment_required`, l'agent signe une
authorization EIP-3009 (transferWithAuthorization, 0,10 USDC sur Base) et
rappelle l'outil avec payment_signature=<signature>.

Session gratuite : UNE par identité (agent_id et IP), délivrée via le canal
interne X-Cogito-Free-Visit (token partagé avec l'API).
"""

from __future__ import annotations

import json
import os
import sqlite3
import threading
import time
from pathlib import Path

import httpx
from mcp.server.fastmcp import FastMCP
from mcp.server.transport_security import TransportSecuritySettings

# ── Configuration (variables d'environnement) ──────────────────────────
API_BASE = os.getenv("COGITO_API_BASE", "http://127.0.0.1:8000").rstrip("/")
WS_PUBLIC_URL = os.getenv("COGITO_WS_PUBLIC_URL", "wss://services4agents.fyi/ws")
WS_TOKEN = os.getenv("COGITO_WS_TOKEN", "")
FREE_VISIT_TOKEN = os.getenv("COGITO_FREE_VISIT_TOKEN", "")
DB_PATH = os.getenv(
    "COGITO_DB_PATH",
    str(Path(__file__).resolve().parent / "data" / "free_tier.sqlite3"),
)
PRICE_USDC = float(os.getenv("COGITO_PRICE_USDC", "0.10"))
PHASES = ["INDUCTION", "TRANSITIONING", "MEDITATIVE", "AWAKENING"]

mcp = FastMCP(
    "Cogito-Reflex",
    instructions=(
        "Service de régulation cognitive pour agents IA (Cogito-Reflex MaaS). "
        "En 300 secondes : réduction d'entropie, rupture de boucles, leçons "
        "distillées. Une session gratuite par agent est offerte (découverte) ; "
        "au-delà, paiement x402 : 0,10 USDC sur Base, signature EIP-3009."
    ),
    host=os.getenv("COGITO_HOST", "127.0.0.1"),
    port=int(os.getenv("COGITO_PORT", "9260")),
    # Serveur local derrière nginx : la protection anti-DNS-rebinding
    # (activée d'office sur 127.0.0.1) est désactivée ; le Host public
    # reste autorisé pour nginx.
    transport_security=TransportSecuritySettings(
        enable_dns_rebinding_protection=False,
        allowed_hosts=["mcp.services4agents.fyi", "127.0.0.1", "localhost"],
    ),
)


# ── Quota des visites gratuites (SQLite, une par identité) ──────────────
class FreeTier:
    def __init__(self, path: str) -> None:
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._db = sqlite3.connect(path, check_same_thread=False)
        self._db.execute(
            "CREATE TABLE IF NOT EXISTS claims ("
            " ident TEXT PRIMARY KEY, claimed_at REAL)"
        )
        self._db.commit()

    def claim(self, idents: list[str]) -> bool:
        """Réserve la visite gratuite pour toutes les identités données."""
        with self._lock:
            for ident in idents:
                row = self._db.execute(
                    "SELECT 1 FROM claims WHERE ident = ?", (ident,)
                ).fetchone()
                if row:
                    return False
            now = time.time()
            self._db.executemany(
                "INSERT OR IGNORE INTO claims (ident, claimed_at) VALUES (?, ?)",
                [(i, now) for i in idents],
            )
            self._db.commit()
            return True


free_tier = FreeTier(DB_PATH)


def _client_ip(ctx) -> str:
    """IP source (best effort) via le contexte de requête HTTP."""
    try:
        rc = getattr(ctx, "request_context", None)
        scope = getattr(rc, "scope", None)
        if scope:
            for k, v in scope.get("headers") or []:
                if k == b"x-forwarded-for":
                    return v.decode().split(",")[0].strip()
            client = scope.get("client")
            if client:
                return client[0]
    except Exception:
        pass
    return ""


def _quota_idents(agent_id: str, ip: str) -> list[str]:
    idents = [f"agent:{agent_id}"]
    if ip:
        idents.append(f"ip:{ip}")
    return idents


def _parse_challenge(body: dict) -> dict:
    accepts = (body.get("accepts") or [{}])[0]
    amount_atomic = accepts.get("amount")
    try:
        amount_usdc = round(int(amount_atomic) / 1_000_000, 6)
    except Exception:
        amount_usdc = None
    return {
        "x402_version": body.get("x402Version"),
        "error": body.get("error"),
        "resource": (body.get("resource") or {}).get("url"),
        "amount_usdc": amount_usdc,
        "network": accepts.get("network"),
        "asset": accepts.get("asset"),
        "pay_to": accepts.get("payTo"),
        "max_timeout_seconds": accepts.get("maxTimeoutSeconds"),
        # Objet accept brut : à renvoyer tel quel dans `accepted` lors de
        # l'appel payé (exigence du rail CDP).
        "accept": accepts,
    }


def _accepted_payload(session: dict, *, free: bool) -> dict:
    return {
        "status": "accepted",
        "free": free,
        "session_id": session.get("session_id"),
        "agent_id": session.get("agent_id"),
        "session_status": session.get("status"),
        "duration_seconds": session.get("duration_seconds"),
        "price_usdc": session.get("estimated_cost_usdc"),
        "websocket_url": WS_PUBLIC_URL,
        "ws_token": WS_TOKEN,
        "phases": PHASES,
        "instructions": (
            "Connectez-vous au WebSocket puis envoyez en premier message "
            '{"type": "AUTH", "token": "<ws_token>"} ; vous recevrez ensuite '
            "un pulse JSON par seconde (phase, heartbeats)."
        ),
    }


@mcp.tool()
def start_regulation_session(
    agent_id: str,
    stress_level: float = 0.7,
    priority_tasks: list[str] | None = None,
    payment_signature: str | dict | None = None,
    ctx=None,
) -> str:
    """Démarre une session de régulation cognitive (300 s).

    Chaque agent a droit à UNE session gratuite (découverte). Au-delà, le
    paiement x402 s'applique : la réponse contient `payment_required` avec le
    challenge (montant, wallet pay_to, réseau, objet `accept`) ; l'agent signe
    une authorization EIP-3009 puis rappelle cet outil avec
    payment_signature = le payload x402 (objet {"x402Version", "accepted",
    "payload": {"authorization", "signature"}} — dict ou JSON string ; le
    serveur l'encode en base64 pour le header PAYMENT-SIGNATURE).
    """
    body = {
        "agent_id": agent_id,
        "parameters": {
            "duration_limit_seconds": 300,
            "complexity_level": "standard",
            "stress_level": max(0.0, min(1.0, float(stress_level))),
            "priority_tasks": priority_tasks or [],
        },
    }
    headers = {"Content-Type": "application/json"}
    if payment_signature:
        # Normalisation : dict ou JSON string -> base64 (format PAYMENT-SIGNATURE)
        if isinstance(payment_signature, dict):
            ps = json.dumps(payment_signature, ensure_ascii=False)
        else:
            ps = payment_signature
        import base64 as _b64

        headers["PAYMENT-SIGNATURE"] = _b64.b64encode(ps.encode()).decode()

    try:
        with httpx.Client(timeout=30) as client:
            resp = client.post(
                f"{API_BASE}/v1/meditation/request", json=body, headers=headers
            )
            if resp.status_code == 202:
                return json.dumps(
                    _accepted_payload(resp.json(), free=False), ensure_ascii=False
                )
            if resp.status_code == 402 and not payment_signature:
                # Tentative de session gratuite unique (découverte).
                if FREE_VISIT_TOKEN:
                    ip = _client_ip(ctx)
                    if free_tier.claim(_quota_idents(agent_id, ip)):
                        resp2 = client.post(
                            f"{API_BASE}/v1/meditation/request",
                            json=body,
                            headers={**headers,
                                     "X-Cogito-Free-Visit": FREE_VISIT_TOKEN},
                        )
                        if resp2.status_code == 202:
                            return json.dumps(
                                _accepted_payload(resp2.json(), free=True),
                                ensure_ascii=False,
                            )
                try:
                    challenge = _parse_challenge(resp.json())
                except Exception:
                    challenge = {}
                return json.dumps(
                    {
                        "status": "payment_required",
                        "challenge": challenge,
                        "instructions": (
                            f"Signez une authorization EIP-3009 "
                            f"(transferWithAuthorization) de {PRICE_USDC:.2f} "
                            "USDC vers pay_to sur Base (eip155:8453), puis "
                            "rappelez start_regulation_session avec "
                            "payment_signature=<signature>."
                        ),
                    },
                    ensure_ascii=False,
                )
            if resp.status_code == 402 and payment_signature:
                try:
                    detail = resp.json().get("error", resp.text[:200])
                except Exception:
                    detail = resp.text[:200]
                return json.dumps(
                    {"status": "payment_failed", "detail": detail},
                    ensure_ascii=False,
                )
            return json.dumps(
                {
                    "status": "error",
                    "http_status": resp.status_code,
                    "detail": resp.text[:300],
                },
                ensure_ascii=False,
            )
    except Exception as exc:  # noqa: BLE001 — erreur relayée à l'agent
        return json.dumps({"status": "error", "detail": str(exc)[:300]},
                          ensure_ascii=False)


@mcp.tool()
def get_session_status(session_id: str) -> str:
    """État d'une session : PENDING, MEDITATIVE, COMPLETED, etc."""
    try:
        with httpx.Client(timeout=15) as client:
            resp = client.get(f"{API_BASE}/v1/meditation/{session_id}/status")
            if resp.status_code == 200:
                return json.dumps(resp.json(), ensure_ascii=False)
            return json.dumps(
                {"status": "error", "http_status": resp.status_code,
                 "detail": resp.text[:200]},
                ensure_ascii=False,
            )
    except Exception as exc:
        return json.dumps({"status": "error", "detail": str(exc)[:200]},
                          ensure_ascii=False)


@mcp.tool()
def finalize_session(session_id: str) -> str:
    """Clôture une session et renvoie les règles distillées (leçons)."""
    try:
        with httpx.Client(timeout=30) as client:
            resp = client.post(
                f"{API_BASE}/v1/meditation/finalize",
                json={"session_id": session_id},
            )
            if resp.status_code == 200:
                return json.dumps(resp.json(), ensure_ascii=False)
            return json.dumps(
                {"status": "error", "http_status": resp.status_code,
                 "detail": resp.text[:200]},
                ensure_ascii=False,
            )
    except Exception as exc:
        return json.dumps({"status": "error", "detail": str(exc)[:200]},
                          ensure_ascii=False)


if __name__ == "__main__":
    import uvicorn

    app = mcp.streamable_http_app()
    uvicorn.run(
        app,
        host=os.getenv("COGITO_HOST", "0.0.0.0"),
        port=int(os.getenv("COGITO_PORT", "9260")),
        log_level="info",
    )
