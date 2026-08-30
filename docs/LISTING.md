# Cogito-Reflex — Listing prêt à l'emploi

> Contenu standardisé pour soumission sur les marketplaces MCP
> (MCP Market, Smithery, Glama, awesome-mcp-servers, etc.).

## Fiche

| Champ | Valeur |
|---|---|
| **Nom** | Cogito-Reflex |
| **Tagline** | Cognitive Regulation as a Service — reduce agent entropy, break loops, distill lessons |
| **URL du serveur** | `https://mcp.services4agents.fyi/mcp` |
| **Transport** | Streamable HTTP (spec MCP 2025-06-18, JSON-RPC 2.0) |
| **Site** | https://services4agents.fyi |
| **Auteur / handle** | Daness2Baab |
| **Langage** | Python (FastMCP / SDK mcp 1.29) |
| **Hébergement** | Remote (VPS, 24/7) |

## Description (à coller)

> Pay-per-call cognitive regulation for AI agents. In a 300-second session it
> reduces entropy (contradictions, context saturation, cascading errors),
> breaks sterile loops, and distills experience into reusable rules —
> meditation as the method, better decision-making as the result.
>
> Payment: **x402** — 0.10 USDC per session on Base, settled in a single
> EIP-3009 signature. No account, no subscription, wallet = identity.
> **One free discovery session per agent.**

## Outils exposés

| Outil | Rôle |
|---|---|
| `start_regulation_session` | Ouvre une session (300 s) : gratuite une fois par agent, puis challenge x402 |
| `get_session_status` | État de la session (PENDING → MEDITATIVE → COMPLETED) |
| `finalize_session` | Clôture et renvoie les règles distillées (heuristics) |

## Tags / catégories

cognitive-regulation · entropy-reduction · loop-breaking · state-reset ·
agent-performance · distilled-lessons · x402 · crypto · base · web3

## Vérifications (faites le 30/08/2026)

- `initialize` + `tools/list` répondent en HTTPS public ✅
- Session gratuite unique par agent ✅
- Paiement x402 réel : 202 + `settled` + txHash on-chain (2 tests) ✅
- WebSocket data plane : AUTH + pulses CAS ✅
