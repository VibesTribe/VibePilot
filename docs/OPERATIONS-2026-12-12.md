# VibePilot Operations — Auth, DB Drift, and Model Routing

**Date:** 2026-12-12
**Scope:** Governor API auth, governor database schema drift, model catalog/routing sync.

This note records what changed, why, and how to verify or refresh it. Secrets are never
stored in either repository.

---

## 1. Governor API authentication

The governor listens on `127.0.0.1:8080` and is published as
`https://webhooks.vibestribe.rocks`.

- Every `/api/*` route requires `Authorization: Bearer <GOVERNOR_API_TOKEN>`.
- **Direct loopback requests are exempt**: a request is exempt only when its remote address
  is loopback **and** it carries none of `X-Forwarded-For`, `X-Real-IP`, or
  `CF-Connecting-IP`. Cloudflare always adds forwarding headers, so tunnel traffic cannot
  use the exemption. This keeps local scripts (courier, maintenance) working.
- `/status` remains public.
- The webhook path no longer accepts a missing auth header (the old fail-open
  "accepting for debugging" branch is gone). GitHub HMAC is verified when
  `GITHUB_WEBHOOK_SECRET` is set.
- The VibeFlow dashboard calls a same-origin Vercel function,
  `/api/governor?path=/api/...`, which injects the bearer token server-side. The browser
  never holds the token.

Token locations:
- systemd drop-in `~/.config/systemd/user/vibepilot-governor.service.d/60-api-token.conf`
  (mode 600).
- Vercel project environment variable (marked Secret).

Verification:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://webhooks.vibestribe.rocks/api/todos   # 401
curl -s -o /dev/null -w '%{http_code}\n' https://webhooks.vibestribe.rocks/status      # 200
curl -s -o /dev/null -w '%{http_code}\n' \
  'https://vibeflow-dashboard.vercel.app/api/governor?path=%2Fapi%2Ftodos'             # 200
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/api/todos               # 200 (loopback)
```

---

## 2. Governor database schema drift

Migration: `governor/supabase/migrations/050_schema_drift_fixes_20261212.sql`
(additive, idempotent; no destructive statements).

| Change | Why |
|---|---|
| `orchestrator_events.payload jsonb` | Vault audit and event writers insert `payload`; the table only had `details`. |
| `projects.deploy_url`, `projects.tech_stack` | `/api/projects` selects/inserts both; the table lacked them (caused 500). |
| `UNIQUE (connector_id)` on `connector_usage` | `upsert_connector_usage` uses `ON CONFLICT (connector_id)`. |
| `UNIQUE (platform_id)` on `platform_usage` | `upsert_platform_usage` uses `ON CONFLICT (platform_id)`. |
| `code_graph_snapshots` table + project index | The dashboard queries it every refresh; it did not exist. |
| `sealed` and `vibepilot` rows in `projects` | Restore the Sealed tile and the VibePilot platform dashboard tile on a fresh database. The overview special-cases slug `vibepilot`; without that row there is no way to open the platform dashboard. |

Verify:

```bash
psql -h /var/run/postgresql -p 5432 -d vibepilot -c "\d orchestrator_events" | grep payload
psql -h /var/run/postgresql -p 5432 -d vibepilot -c "\d connector_usage"   | grep UNIQUE
psql -h /var/run/postgresql -p 5432 -d vibepilot -c "\d platform_usage"    | grep UNIQUE
psql -h /var/run/postgresql -p 5432 -d vibepilot -Atc \
  "select slug, display_name, deploy_url from projects"
```

The governor log should have no `SQLSTATE 42P10` (missing unique constraint),
`42703` (missing column), or `42P01` (missing table) errors after restart.

---

## 3. Model routing and connectors

**How routing resolves models:** the router matches a cascade entry to a connector by
exact `models_available` ID in `config/connectors.json`. `config/models.json` is the
Gemini API catalog (37 entries). The startup validator now accepts IDs present in either
`models.json` **or** any connector's `models_available`, matching runtime behavior.

Current `free_cascade` (16 entries):

- Gemini: `gemini-2.5-flash-lite`, `gemini-3-flash-preview`,
  `gemini-3.1-flash-lite-preview`
- Groq: `openai/gpt-oss-120b`, `openai/gpt-oss-20b`, `qwen/qwen3.8-27b`
- OpenRouter (free only): `openrouter/free`, `google/gemma-4-31b-it:free`,
  `google/gemma-4-26b-a4b-it:free`, `scaledown/toolcall:free`,
  `meta/muse-ember-1.1:free`, `recursive/flint-v1.1:free`
- NVIDIA NIM (free fallback): `nvidia/nemotron-3.5-bolt-e4b`,
  `nvidia/nemotron-3.5-lightning-30b-a3b`,
  `nvidia/nemotron-3.5-super-vl-120b-a12b`,
  `nvidia/nemotron-3-ultra-550b-a55b`

Notes:
- **NVIDIA NIM is active again.** It was `disabled`, which is why Nemotron was not
  covering when other providers ran out. The current Nemotron 3/3.5 models are used as
  free fallback.
- **Nemotron exclusions removed** from `model_policy.yaml` for code generation, planning,
  code review, testing, and consultant fallback. The old "nemotron doesn't do code right"
  note was months stale.
- **DeepSeek** stays out of the free cascade (paid). Its connector is active; the vault
  holds the current key (synced from Hermes). Verify health rather than embedding the key.
- **OpenRouter** uses free models only; the previous list was mostly retired. The rebuilt
  list comes from the live `/api/v1/models` pricing check.
- Nemotron Lightning/Super/Ultra are reasoning models: they can spend tokens in
  `reasoning_content` before the answer. Give generous `max_tokens`; Bolt is the plain
  fast option.
- The router load-balances across the cascade (round-robin + least-loaded), so fallback
  models are normal candidates, not strictly last resort.

Refresh procedure:

1. Run the TokenFinder scan (cron `a315f05eaae5`) to refresh the catalog.
2. Update `config/connectors.json` `models_available` for changed providers. Use exact
   provider model IDs.
3. Update `config/routing.json` `free_cascade` to match.
4. Restart: `systemctl --user restart vibepilot-governor`.
5. Check startup log: `free_cascade has N entries, all valid in models.json/connectors`.
6. Check health: `HEALTH CHECK OK` for each active connector.

Verification:

```bash
journalctl --user -u vibepilot-governor --since "2 min ago" --no-pager \
  | grep -E 'free_cascade|HEALTH CHECK'
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/api/dashboard   # 200
```

Transient upstream failures (429 rate limit, 503) are logged as
`HEALTH CHECK FAILED ... (connector remains registered but may fail at runtime)`.
They are not necessarily configuration errors; recheck before editing lists.

---

## 4. File map

- Auth middleware: `governor/internal/webhooks/server.go`
- Startup validation: `governor/cmd/governor/startup_validate.go`
- Routing: `governor/config/routing.json`
- Connectors: `governor/config/connectors.json`
- Model policy: `governor/config/model_policy.yaml`
- DB drift migration: `governor/supabase/migrations/050_schema_drift_fixes_20261212.sql`
- Dashboard proxy: `vibeflow/api/governor.js`
- Vault secrets: governor vault (encrypted with `VAULT_KEY`); no keys in git.

Relevant commits: `3a89ff0` (DB drift), `5592b50` (model sync),
`c1e1cb2` (NVIDIA NIM re-enable), `877e498` (Nemotron policy + Super),
vibeflow `c74846d` (proxy deploy).
