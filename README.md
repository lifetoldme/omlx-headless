# Headless Mac Studio LLM Server (oMLX)

A single-purpose, SSH-managed Apple Silicon Mac Studio running [oMLX](https://github.com/jundot/omlx) to serve one local LLM over the LAN to Home Assistant and Hermes Agent (on other hosts). Open WebUI was retired from the homelab on 2026-11-09.

**This Mac is headless.** No display, no Docker, no Colima, no Open WebUI, no SearXNG, no GUI apps. It is managed exclusively over SSH. The only service it runs is oMLX.

---

## Architecture

```
macOS (headless, SSH-only — no Docker, no Colima)
└── oMLX (brew service, auto-restart on crash, starts at boot)
    ├── Port 8000, bound to 0.0.0.0
    ├── Model dir: /opt/models
    ├── Primary: qwen4-35b-a3b-uncensored-oq3.5e (VLM MoE, 35B/3.8B active + 20.5B PLE, oQ3.5e, 31.7GB on disk, uncensored; PLE on SSD)
    │     └── served by Splash M1 1.9.2-m1.1 external engine + DFlash2 draft since 2026-12-28 (context 64K; MLX MTP configured for rollback)
    ├── Rollbacks (on disk, hidden, swappable): qwen4-35b-a3b-uncensored-oq4e-mtp (uncensored, previous primary), qwen3.8-27b-uncensored-oq4e-fp16-mtp (uncensored), qwen3.8-27b-4bit (censored base)
    ├── Profiles (zero extra RAM):
    │   ├── qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool      (thinking OFF — Hermes tool-call + HA voice + Honcho/Frigate; 0.7/0.80/20)
    │   └── qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-thinking  (thinking ON  — HA AI Task; 1.0/0.95/20, effort=high)
    └── Admin UI: :8000/admin  (SSH-tunneled from another machine)

Clients (all on OTHER LAN hosts — nothing else runs on the Mac Studio):
├── Home Assistant          → http://<MAC_STUDIO_IP>:8000/v1
└── Hermes Agent            → http://<MAC_STUDIO_IP>:8000/v1
```

oMLX exposes an OpenAI-compatible endpoint (`/v1/chat/completions`, `/v1/models`) with continuous batching and tiered KV caching (SSD cold tier plus a paged in-memory prefix cache; the optional hot RAM tier is disabled on this 32GB box) — far better than `mlx_lm.server` for concurrent HA + Hermes load on a single endpoint.

---

## Splash external engine (2026-12-28)

The primary Qwen4 model is served through oMLX's Splash external engine instead of the in-process MLX engine: Splash M1 1.9.2-m1.1 (community port `paperniuk/splash`, checksums verified) at `/opt/homebrew/bin/splash-m1`, DFlash2 draft `incoai/Qwen4-35B-A3B-DFlash2` at `/opt/models/qwen4-35b-a3b-dflash2`, on macOS 26.7.5 (Splash needs 26.4+). oMLX 0.8.9 sets `external_engine: splash` on the model; global Splash settings are int8 KV, bf16 activations, 16 GB Splash SSD cache, ANE prefill on, 4 concurrent, strict thinking on. Measured 2026-12-28: prefill 844.6 / 841.8 / 823.4 tok/s at 8K / 32K / 64K (64K TTFT 79.7 s), decode 62.2 / 71.9 / 66.0 tok/s; oMLX memory 23.35 GB counted (21.74 GB actual) at 64K under the 30 GB ceiling. Rollback is `external_engine: null` plus unload; the MLX engine and its custom kernels remain configured. Full ops notes: `AGENTS.md` §Splash external engine.

---

## Hardware Requirements

- Apple Silicon Mac (M1 or later)
- 32GB unified memory recommended (the 27B model at 4-bit is ~16.9GB weights + KV cache)
- macOS 15.0+ (Sequoia) — required by oMLX

---

## Prerequisites

Install Homebrew and the HuggingFace CLI:

```bash
# Homebrew (if not already installed): https://brew.sh
brew install hf
```

oMLX is installed via Homebrew (see [Deployment](#deployment) below) — no `pipx`, no `mlx-lm` direct install. oMLX bundles its own MLX runtime.

---

## Deployment

### 1. Clone the repo

```bash
mkdir -p ~/Developer
cd ~/Developer
git clone https://github.com/<you>/omlx-headless.git
cd omlx-headless
chmod +x scripts/*.sh
```

### 2. Run the install script

```bash
./scripts/install.sh
```

This single command:
1. Installs oMLX via Homebrew (`brew tap jundot/omlx && brew install jundot/omlx/omlx`)
2. Creates `/opt/models` if missing (preserves any existing models)
3. Downloads the primary model: `MLXBits/Qwen4-35B-A3B-Uncensored-oQ3.5e-mlx` (~31.7GB, 7 shards)
4. Preserves the rollback model at `/opt/models/qwen4-35b-a3b-uncensored-oq4e-mtp` if already present
5. Persists oMLX settings (`~/.omlx/settings.json`) with `--model-dir /opt/models --host 0.0.0.0 --port 8000`
6. Starts oMLX as a brew service (`brew services start omlx` — auto-restart on crash, starts at boot)
7. Adds the oMLX listener to the macOS Application Firewall allowlist
8. Runs a health check and prints the LAN endpoint URL

### 3. Configure model profiles (via Admin UI)

Profiles are configured via the oMLX admin panel — there is no GUI on the Mac Studio, so you tunnel in from another machine:

```bash
# On your laptop / another LAN machine:
ssh -L 8000:localhost:8000 <user>@<MAC_STUDIO_IP>
# Then open http://localhost:8000/admin in your local browser
```

In the admin panel:
1. **Pin** the primary model (`qwen4-35b-a3b-uncensored-oq3.5e`) so it stays loaded.
2. **Create two profiles** for the pinned model:
   - `qwen3-8-27b-tool` (`:qwen3-8-27b-tool`) — `enable_thinking: false` (for Hermes tool-call)
   - `qwen3-8-27b-thinking` (`:qwen3-8-27b-thinking`) — thinking ON, `reasoning_effort: high` (for HA AI Task)
3. **Expose both profiles as models** (toggle "Expose as model" on each) so they appear on `/v1/models`.
4. **Keep API key auth on** — 0.7.0 requires it for any non-loopback bind; see [API key and remote access](#api-key-and-remote-access) below.

> **Why profiles?** Hermes tool-call needs thinking OFF (a thinking block can consume the token budget before a tool call is emitted). General chat benefits from thinking ON. Profiles let one loaded model serve both use cases without a second model in memory.

#### API key and remote access

0.7.0 requires a real `auth.api_key` for any non-loopback bind (`0.0.0.0`), and
`auth.skip_api_key_verification: true` is rejected outright. If either is wrong
the launchd service loops on `Startup canceled. Settings have not been changed.`
in `$(brew --prefix)/var/log/omlx.log` and the API never comes up.

The supported config here keeps the key for management and opens inference to
the LAN:

- `~/.omlx/settings.json` → `auth.api_key` set, `auth.skip_api_key_verification: false`,
  `auth.allow_unauthenticated_inference: true`
- Then: `brew services restart omlx`

With `allow_unauthenticated_inference` on, `/v1/chat/completions`,
`/v1/embeddings`, `/v1/rerank` and `/v1/models` stay keyless, so Hermes, Home
Assistant, Open WebUI and the Netdata httpcheck need no change. Management
(`/admin`, `/admin/api/*`, `/v1/models/status`) requires the key, sent as
`Authorization: Bearer <key>` or `x-api-key: <key>`; the dashboard login form
takes the same key. Read it out of `~/.omlx/settings.json` when needed; the file
is mode 0600, so keep it off the wire.

To lock down inference too, leave `allow_unauthenticated_inference` false and
give each client the key. Turning it off later is a client-side migration, not a
server switch: every consumer has to send the header first.

### 4. Verify

```bash
./scripts/status.sh
```

---

## Auto-start (brew services)

oMLX runs as a Homebrew-managed background service. No custom LaunchAgent plists are needed — `brew services` generates and manages the launchd plist automatically.

| Command | Action |
|---|---|
| `brew services start omlx` | Start (auto-restart on crash, starts at boot) |
| `brew services stop omlx` | Stop |
| `brew services restart omlx` | Restart |
| `brew services info omlx` | Check status |

The service reads `~/.omlx/settings.json` (persisted by `install.sh` or `omlx serve --flags`) on start.

> **Auto-login:** The brew service runs as your user and starts at user login. Enable auto-login: System Settings → General → Login Items & Extensions. For a truly headless box, auto-login of a non-admin user is the standard pattern.

---

## Configuration

### oMLX server settings

Settings are persisted to `~/.omlx/settings.json` and can be edited via the admin UI (`:8000/admin`) or by running `omlx serve` with new flags (which overwrites the file).

| Setting | Value | Notes |
|---|---|---|
| Model dir | `/opt/models` | oMLX auto-discovers MLX model subdirectories |
| Host | `0.0.0.0` | Bind to all interfaces for LAN access |
| Port | `8000` | Default oMLX port |
| Memory guard | `custom` / 30 GB ceiling (since 2026-08-22) | Both kernel + oMLX knobs needed — see [Metal wired-memory limit](#metal-wired-memory-limit-prefill-guard-rejections) |
| Chunked prefill | `true` (since 2026-09-11) | `scheduler.chunked_prefill` in `~/.omlx/settings.json`; long prompts are throttled instead of rejected |
| Embedding cap | `bge-m3` `max_context_window: 2048` (since 2026-09-17) | Per-model override in `model_settings.json`; bounds the worst-case embedding batch to ~9 GB pooled (was 33 GB → evictions/507s) — see [Embedding memory cap](#embedding-memory-cap-2026-09-17) |

### Primary model

| Property | Value |
|---|---|
| HuggingFace repo | `MLXBits/Qwen4-35B-A3B-Uncensored-oQ3.5e-mlx` |
| Local path | `/opt/models/qwen4-35b-a3b-uncensored-oq3.5e` |
| Quant | oQ3.5e mixed 3-bit (experts 3.8 bpw; PLE n-gram table 4-bit group-32), 31.74GB on disk (35B MoE + 2B MTP + vision tower; 20.5B PLE table). oQe importance-matrix; `tokenizer-compat` files shipped (no remote tokenizer code) |
| Base | `OpenUncensored/Qwen4-35B-A3B-Uncensored` (refusal ablation of Apache-2.0 `Qwen/Qwen4-35B-A3B`) |
| Architecture | 256-expert MoE, 3.8B active; Gated DeltaNet + Qwen Sparse Attention; 1M native context; 40 layers + 1 MTP layer |
| Tool-call | OpenAI-style tool calls — verified `finish_reason=tool_calls` with clean JSON (`{"city": "Boston"}`) |
| Thinking | ON by default; `reasoning_effort` levels `xhigh` / `high` / `low` / `off` (`medium` is Qwen3.8-only). Verified: off → 0 reasoning tokens; low → shorter traces than high/xhigh |
| Vision | Base64 data-URI images verified ("The image contains red and blue."); video input supported upstream |
| Lightning MTP | `mtp_enabled: true` (native embedded MTP head; `vlm_mtp_enabled: false`); measured accept 68.7–87.6%, ~62–69 tok/s short-prompt decode |
| PLE offload | `qwen4_ple_ssd_offload: true` — **required** on 32GB. Resident 33.3GB vs the 30GB ceiling; oMLX mmaps 19.9GB instead (18.5GB resident) and warns decode is ~2.5× slower than resident |
| oMLX requirement | >= 0.8.5; box runs **0.8.9** since 2026-12-26. The Qwen4 tokenizer needs `xgrammar` + `tiktoken` in the brew venv (`update.sh`/`install.sh` install them). **Custom kernels built** 2026-12-27 (Apple's Metal.xctoolchain from the MobileAsset catalogue; no full Xcode) — see [Metal toolchain and custom kernels](#metal-toolchain-and-custom-kernels-2026-12-27) |

Measured on this box (oMLX 0.8.9, MTP on, PLE on SSD, default KV). Without custom kernels: 6,837-token prompt 381.4 PP tok/s; 31,945-token 311.8 PP; 61,732-token 298.2 PP (104s TTFT). With custom kernels: 7,651-token prompt 594.7 PP; 35,745-token 620.4 PP (57.7s); 62,410-token 609.5 PP (102.4s TTFT); short-prompt decode 72 tok/s (MTP accept 97.3% on a count task). Soft-pressure cycles only at 32K/62K, no evictions, swap ~0.4–0.9GB. The previous Qwen4 oQ4e primary (0.8.5 admin bench, gen 128) measured 328.7/31.6 at 8K, 307.5/35.0 at 32K, 218.9/37.1 at 64K; the old Qwen3.8 primary measured 114.1/16.6 at 8K and 103.3/33.7 at 32K, and could not reach 64K. The 24c/32GB community oQ3.5e rows (oMLX 0.8.6rc1, custom kernels) reached 652–678 PP / 80.7–81.9 TG at 8K and 611/44.5 at 64K.

### Fallback / rollback models

| Property | Value |
|---|---|
| First rollback | `dsif2012/Qwen4-35B-A3B-Uncensored-oQ4e-mtp` at `/opt/models/qwen4-35b-a3b-uncensored-oq4e-mtp` (VLM, oQ4e 4-bit, 34.4GB, uncensored, MTP; previous primary, hidden 2026-12-26) |
| Second rollback | `pyros-vault/Qwen3.8-27B-Uncensored-oQ4e-fp16-mtp` at `/opt/models/qwen3.8-27b-uncensored-oq4e-fp16-mtp` (VLM, ~17GB, uncensored) |
| Third rollback | `mlx-community/Qwen3.8-27B-4bit` at `/opt/models/qwen3.8-27b-4bit` (VLM, ~16.9GB, censored base) |

All three stay on disk as the safety net. If the oQ3.5e primary underperforms on Hermes tool-call loops or breaks client expectations, unhide and pin the uncensored Qwen4 oQ4e first; if that regresses too, use the uncensored Qwen3.8, then the censored 4-bit. No re-download needed.

> **All rollbacks are hidden from clients** (`is_hidden: true`): they do not appear on `/v1/models`, because while the primary is pinned a client that selects one gets HTTP 507 (the pinned model cannot be evicted). To swap, unhide it first (`PUT /admin/api/models/<id>/settings` `{"is_hidden": false}`), then unpin/pin. Re-hide when swapping back. The model IDs are not interchangeable: update both Hermes boxes' provider/fallback configs and their `state.db` per-chat config snapshots (`state_meta` rows `gateway.local_policy.v1:*`), the HA subentries, the Honcho `.env` (`DERIVER_MODEL_CONFIG__MODEL`, `SUMMARY_MODEL_CONFIG__MODEL`), and Frigate's `genai.omlx.model` on every swap; restart each Hermes `gateway` + `dashboard` and Frigate.

### Swapping models

1. Open the admin UI over SSH tunnel (see [Configure model profiles](#configure-model-profiles-via-admin-ui)).
2. In the admin panel, unpin the current model and pin the desired one from `/opt/models/`.
3. oMLX's LRU eviction handles the swap; only one 27B model is loaded at a time on 32GB.

To download a new model to disk:

```bash
hf download <repo-id> --local-dir /opt/models/<name>
```

It will then appear in the admin panel's model list automatically.

---

## Per-app routing guide

All clients point at the same endpoint. The `model` field in requests selects which model/profile to use.

| App | Endpoint | Model field | Profile |
|---|---|---|---|
| **Home Assistant voice** | `http://<MAC_STUDIO_IP>:8000/v1` | `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` | Thinking OFF for minimum voice latency |
| **Home Assistant AI Task** | `http://<MAC_STUDIO_IP>:8000/v1` | `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-thinking` | Thinking ON for richer generated data |
| **Hermes Agent** | `http://<MAC_STUDIO_IP>:8000/v1` | `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` | Thinking OFF for clean tool calls |
| **Jenina's Hermes (10.27.27.34)** | `http://<MAC_STUDIO_IP>:8000/v1` | `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` | Main model is DeepSeek; local-llm provider + fallback use the tool profile |
| **Honcho (Unraid)** | `http://<MAC_STUDIO_IP>:8000/v1` | `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` | Deriver + summary model env in the Dockhand stack `.env` |
| **Frigate (Unraid)** | `http://<MAC_STUDIO_IP>:8000/v1` | `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` | Doorbell review GenAI descriptions (`genai.omlx.model` in `config.yml`) |

Find the Mac Studio's LAN IP:

```bash
# On the Mac Studio:
ipconfig getifaddr en0
# (status.sh also prints it in the Network section)
```

---

## Hermes Agent integration

[Hermes Agent](https://github.com/NousResearch/hermes-agent) is a self-improving AI agent by Nous Research. It works with any OpenAI-compatible endpoint. oMLX has a one-click Hermes integration in the admin panel, but you can also configure it manually:

### Firewall — allow LAN access to :8000

`install.sh` adds the oMLX listener to the macOS Application Firewall allowlist automatically. If you reload the service after a `brew upgrade omlx`, re-run the firewall refresh (the interpreter path changes on upgrade):

```bash
# On the Mac Studio (after omlx upgrade):
OMLX_PID=$(pgrep -f "omlx serve" | head -1)
OMLX_BIN=$(ps -p "$OMLX_PID" -o comm=)
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add "$OMLX_BIN"
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblock "$OMLX_BIN"
```

`update.sh --omlx` does this automatically.

Verify from the Hermes host (not the Mac Studio):

```bash
curl -s http://<MAC_STUDIO_IP>:8000/v1/models | python3 -m json.tool
```

### Install Hermes (on the Hermes host, not the Mac Studio)

```bash
curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash
source ~/.zshrc
```

### Point Hermes at the oMLX endpoint

```bash
hermes model
# → Select "Custom endpoint (self-hosted / VLLM / etc.)"
# → API base URL:  http://<MAC_STUDIO_IP>:8000/v1
# → API key:       (leave blank — inference is keyless via allow_unauthenticated_inference)
# → Model name:    qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool
```

Or set it directly:

```bash
hermes config set model.provider custom
hermes config set model.base_url http://<MAC_STUDIO_IP>:8000/v1
hermes config set model.default qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool
```

> **Use the model alias/profile name, not the local path.** oMLX advertises model IDs (aliases or directory names) on `/v1/models`, not on-disk paths like the old `mlx_lm.server` did. Check `curl http://localhost:8000/v1/models` for the exact IDs to use.

> **Fallback provider:** `fallback_providers` must point at the same tool profile (`qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool`). A fallback to a rollback model can never load while the primary is pinned — the client gets HTTP 507 and the turn fails.

### Context length requirement

Hermes **rejects** endpoints with under 64,000 tokens of context at startup. Qwen4 supports 1M natively; the box advertises `max_context_window: 65536` because Hermes requires at least 64,000. The oQ3.5e primary completed a 61,732-token prompt in 104 s (298 PP tok/s) with soft pressure only; a 128K prefill was not tested.

### Why thinking is disabled for Hermes and HA voice

The `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` profile passes `enable_thinking: false`. Reasoning models emit a reasoning block *before* the answer; in an agent loop that block can consume the entire token budget before a tool call is emitted, and the resulting tool-call JSON is often malformed. In voice, the same failure is worse: an 80-token reply at `reasoning_effort=low` was consumed entirely by reasoning with no spoken answer (measured 2026-12-06). Disabling thinking keeps tool calls clean and voice replies prompt (verified: `finish_reason=tool_calls`, clean JSON; voice turn ~0.9–1.4s LLM-side). The AI Task subentry keeps the thinking profile because latency does not matter there.

### Verify the integration

```bash
# 1. On the Mac Studio — endpoint up and serving the primary model:
curl -s http://localhost:8000/v1/models

# 2. On the Hermes host — reachable over the LAN:
curl -s http://<MAC_STUDIO_IP>:8000/v1/models

# 3. On the Hermes host — Hermes starts without rejecting the endpoint:
hermes

# 4. Run one simple tool-call turn in Hermes (e.g. ask it to list files
#    in the current directory) and confirm the tool call completes
#    end-to-end without a truncated/malformed response.
```

> **If Qwen4 tool-call is unreliable:** unhide and pin the uncensored Qwen4 oQ4e rollback via the admin panel, then update Hermes: `hermes config set model.default qwen4-35b-a3b-uncensored-oq4e-mtp:qwen3-8-27b-tool` (also HA subentries + Honcho `.env`). If that regresses too, use the uncensored Qwen3.8 (`qwen3.8-27b-uncensored-oq4e-fp16-mtp:qwen3-8-27b-tool`), then the censored `qwen3.8-27b-4bit:qwen3-8-27b-tool`. No re-architecting needed.

---

## Open WebUI (retired)

Open WebUI was retired from the homelab on 2026-11-09 (Vikunja #240): container
stopped and archived, data kept for a short window. It is no longer a client of
this Mac. The live clients are Home Assistant and Hermes Agent.

> **SearXNG** still runs on unRAID. It is out of scope for this repo.

---

## Headless SSH operations

See **[AGENTS.md](AGENTS.md)** for the complete SSH-ops playbook. Key points:

- **No GUI on the Mac Studio.** Admin UI is accessed via SSH tunnel: `ssh -L 8000:localhost:8000 <user>@<host>`, then open `http://localhost:8000/admin` on your local machine.
- **Service lifecycle:** `brew services {start,stop,restart,info} omlx`
- **Logs:** `~/.omlx/logs/server.log` + `$(brew --prefix)/var/log/omlx.log`
- **No Docker, no Colima, no LaunchAgent plists.** oMLX is the only service.
- **Passwordless sudo (since 2026-12-27):** `/etc/sudoers.d/local-llm` grants `local-llm ALL=(ALL) NOPASSWD: ALL` (added for the Metal toolchain install; broad, narrow or remove when no longer needed).

---

## Maintenance

```bash
./scripts/status.sh              # Health check
./scripts/cache-report.sh        # Prefix-cache effectiveness (30 days)
./scripts/update.sh              # Update everything (oMLX + re-download model)
./scripts/update.sh --omlx       # Update oMLX via Homebrew (+ rebuild custom kernels)
./scripts/update.sh --models     # Re-download primary model only
./scripts/setup-metal-toolchain.sh # Install Apple's Metal.xctoolchain (no full Xcode)
./scripts/uninstall.sh           # Tear down old stack (preserves models by default)
```

---

## Logs

| Source | Location |
|---|---|
| oMLX application log | `~/.omlx/logs/server.log` |
| oMLX brew service log (stdout/stderr) | `$(brew --prefix)/var/log/omlx.log` |

Tail over SSH:

```bash
ssh <user>@<MAC_STUDIO_IP> 'tail -f ~/.omlx/logs/server.log'
```

---

## Prefix cache health and observability (2026-10-19)

oMLX persists prefix KV blocks on SSD (`~/.omlx/cache`). The optional hot RAM tier is disabled (`cache.hot_cache_max_size: "0"`). On this box the prefix restore is already fast (10.7 ms reconstruct for 9,251 tokens), and a 1GB hot-cache test showed no TTFT gain (0.66 s vs 0.67 s on a 3.3K-token probe), so it stays off.

Validate the cache by sending the same prompt twice. A 9,258-token probe on 2026-10-19:

| Run | TTFT | Cached tokens | Wall |
|---|---:|---:|---:|
| First | 82.5 s | 0 | 82.5 s |
| Second | 0.84 s | 9,251 | 0.89 s |

The log confirms the restore: `Prefix cache restore ... cached=9251 suffix=7 blocks=5 reconstruct=10.671ms`. Cache only helps repeated prefixes. One-shot requests, including the daily vault log-digest job and background summaries, will show 0% and pay the full prefill cost.

### Usage report

`~/.omlx/usage.sqlite3` records prompt, cached, prefill, generation, and wall seconds per model per hour. Run the report from any host that can SSH to the Mac:

```bash
./scripts/cache-report.sh                 # local-llm, 30 days
./scripts/cache-report.sh local-llm 7     # 7 days
```

The report prints a daily summary, the largest cache-miss hours (at least 5K prompt tokens with under 10% cached), and totals per model. `cached_tokens` is server-side prefix reuse, not a client-reported number. The database starts at the 0.7.0 upgrade (2026-10-09); the 2026-10-19 validation probes are included in that day's rows.

### GDN sidecars and cache pruning

The hybrid Qwen3.8 model stores GDN state in `~/.omlx/cache/_gdn_sidecars`. oMLX 0.7.0 reads `cache.gdn_sidecar_precision`; the old 0.6.x key `gdn_sidecar_state_dtype` is ignored. This box records `"gdn_sidecar_precision": "fp32"` (the 0.7.0 default) explicitly.

The 0.7.0 upgrade left pre-upgrade blocks and old TurboQuant/legacy blocks behind. On 2026-10-19 the service was stopped and 165 stale main blocks plus the stale GDN sidecar directories (about 49 GB) were moved to `~/.omlx/cache-pruned-20261019` with a `manifest.tsv`. The live cache dropped from about 77 GB to 31 GB; the 132 current blocks and their sidecar directory were kept. After four days of healthy restores (service up, prefix reconstruct ~19 ms, fresh GDN sidecar dir, no errors) the 46 GB quarantine was deleted on 2026-10-23, taking free space from 255 GB to 300 GB. Settings backups remain at `~/.omlx/*.bak-cache-20261019`.

### Why some days show 0% cached

The 06:00 daily request is the vault log-digest job, a one-shot prompt that cannot reuse a prefix. The 2026-10-12 09:00 burst (three requests, 25.7K prompt tokens, 0 cached) and the 2026-10-16 23:00 burst (four requests, 16.8K prompt tokens, 0 cached) are background or agent jobs with distinct prompts. Multi-turn sessions do cache: 2026-10-11 13:00 reused 32,768 of 72,296 prompt tokens (45.3%).

Client audit: Hermes requests usage and uses the thinking-off tool profile. Home Assistant requests usage; when its date/time injection is enabled, the note goes before the last user message, not at the front. Open WebUI's RAG template changes the prompt after the stable system block, so only the pre-context prefix can cache. No client-side timestamp change is needed.

### What this means

Cache tuning will not make one-shot prompts free. Cold prefill on this M1 Max now runs at about 300–380 tok/s on the oQ3.5e primary (381 at 6.8K, 312 at 32K, 298 at 62K tokens), so 9K takes about 25–30 s; the old Qwen3.8 was ~112 tok/s. Keep routine prompts small, reuse prefixes where the client allows it, and do not buy a faster Mac for this workload.

---

## Troubleshooting

### oMLX service won't start

```bash
brew services info omlx
tail -50 ~/.omlx/logs/server.log
tail -50 "$(brew --prefix)/var/log/omlx.log"
```

Common causes: model directory not found, port 8000 already in use, insufficient RAM.

### Port 8000 conflict

```bash
lsof -nP -iTCP:8000 -sTCP:LISTEN
```

Stop the conflicting process, then `brew services restart omlx`.

### Hermes (remote host) cannot reach oMLX

```bash
# On the Hermes host:
curl -s http://<MAC_STUDIO_IP>:8000/v1/models
```

If this hangs or is refused but `curl http://localhost:8000/v1/models` works on the Mac Studio, the macOS Application Firewall is blocking inbound LAN traffic. Refresh the allowlist:

```bash
OMLX_PID=$(pgrep -f "omlx serve" | head -1)
OMLX_BIN=$(ps -p "$OMLX_PID" -o comm=)
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add "$OMLX_BIN"
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblock "$OMLX_BIN"
```

The oMLX settings bind `--host 0.0.0.0`, so no change to the config is needed — only the OS firewall. Re-run this after every `brew upgrade omlx` (the interpreter path changes). `update.sh --omlx` does this automatically.

### Model not found in admin panel

oMLX auto-discovers models from subdirectories of `--model-dir`. Verify:

```bash
ls -la /opt/models/
# Each subdirectory should contain an MLX model (config.json, model.safetensors, etc.)
```

If a model is missing from the admin panel, it may not be in MLX format or the directory may be empty. Re-download:

```bash
hf download <repo-id> --local-dir /opt/models/<name>
```

Then restart: `brew services restart omlx`.

### RAM pressure / swap on 32GB

The Qwen4 oQ3.5e primary holds **18.5GB resident** (35B MoE with the 20.5B PLE table mmap'd from SSD; 19.9GB mmap) plus a small KV cache and macOS overhead. That is close to the 32GB ceiling by design: a 61,732-token prompt peaked at 28.5GB with soft-pressure cycles only. Mitigations:

- Keep `qwen4_ple_ssd_offload: true` — a resident PLE load does not fit and oMLX forces the SSD path anyway
- Memory guard is already raised to `custom` / 30 GB (see [Metal wired-memory limit](#metal-wired-memory-limit-prefill-guard-rejections)); lower it only if the box destabilizes
- SSD KV cache is enabled (`~/.omlx/cache`, auto-sized; ~133GB limit after 0.8.9 startup)
- Max concurrent requests: 4
- Drop to a rollback model if sustained swap is observed

### Prefill guard behavior and Qwen3.8 context ceiling (historical, 2026-09-11)

Superseded for the Qwen4 primaries: oQ4e completed a 65,536-token prompt at
218.9 PP tok/s on 2026-12-06 (0.8.5), and oQ3.5e completed 61,732 tokens at
298.2 PP tok/s on 2026-12-26 (0.8.9), both with soft pressure only (see the
0.8.5 and 0.8.9 sections below). The ~50K ceiling described here was specific
to Qwen3.8's denser prefill.

oMLX was upgraded `0.6.0rc1` → **`0.6.4`** and `scheduler.chunked_prefill` set to
`true`. Effect on this 32GB box with the 27B primary:

- Long requests are no longer rejected at admission. The scheduler throttles the
  chunked prefill, reclaims pooled Metal buffers (observed 2.1 GB + 1.8 GB) and
  evicts idle helper models (bge-m3, 305 MB) before failing. A hard 400 only
  happens when even a minimum chunk cannot fit.
- A 19.5K-token prompt — the size class that failed on 2026-09-09 — now completes.
- Measured single-prompt admission boundary: **49,152 tokens verified**; the
  65,536 attempt failed mid-prefill at 56,288 tokens (26.88 GB + 1.66 GB
  transient vs the 28.5 GB prefill safety cap = 95% of the 30 GB ceiling).
  Treat **~50K as the practical single-prompt ceiling** on 32GB.
- **State dependence (2026-09-20):** a 55,195-token prompt completes on a fresh
  engine (586 s, ~94 tok/s prefill) but the same prompt is rejected at 43–48K
  tokens once the pooled Metal buffers have grown (~3 GB pool after a few large
  requests). Restart the service for a clean long-context test; a warm pool is
  the binding constraint, not the prompt length.
- Throughput is unchanged vs 0.6.0rc1 (batch 1, 128 gen tokens): PP 114.9 / 111.6
  tok/s and TG 17.2 / 16.1 tok/s at 8K / 16K; peak system memory slightly lower
  (25.8 / 27.7 GB).
- **Gotcha:** the admin context benchmark *applies* the verified boundary to the
  model's `max_context_window` (it wrote 49152). Revert with
  `PUT /admin/api/models/<model-id>/settings` `{"max_context_window": 65536}` —
  Hermes requires ≥64K advertised context.
- TurboQuant KV (4-bit, `skip_last`) was tested on 2026-09-20 and reverted:
  with it enabled the same 55,195-token prompt completed on a fresh engine
  (588.9 s vs 586.1 s without) and decode at 55K was not faster (10.8 vs
  15.5 tok/s, MTP phase). It buys no context or speed on this box and adds KV
  quantization risk. The guard, not KV size, is the ceiling.

### oMLX 0.7.0 (2026-10-09)

`brew upgrade` 0.6.4 → 0.7.0. One breaking change: a non-loopback bind now
requires a real `auth.api_key` and rejects `skip_api_key_verification` — see
[API key and remote access](#api-key-and-remote-access). Applied here: key set,
skip off, `allow_unauthenticated_inference: true`; the `/v1` surface stays
keyless for LAN clients, only management needs the key.

- **Throughput** (batch 1, temp 0, uncached prefill, ~200-token prose):
  PP 113.9 / 108.7, TG 18.0 / 15.9 tok/s at 8K / 16K — parity with 0.6.4
  (114.9 / 111.6, 17.2 / 16.1). A numeric-list task hit 98.4% MTP acceptance
  and 31.8 / 30.6 tok/s, so highly draftable output is much faster.
- **MTP determinism:** greedy temp-0 output is stable with MTP on (upstream
  #4023); the 0.6.x variation (#4214) did not reproduce across 3 runs.
- **Guard:** same shape as 0.6.4 — throttle, reclaim, evict idle helpers
  (bge-m3), then continue. `ceiling=30.0GB` confirmed at startup.
- Rollback assets: configs `~/.omlx/*.json.bak-upgrade-20261009-092235`; 0.6.4
  wheel `~/.omlx/rollback/omlx-0.6.4-cp311-cp311-macosx_15_0_universal2.whl`
  (sha256 `26213a39…`).

### oMLX 0.8.5 + Qwen4 primary (2026-12-06)

`scripts/update.sh --omlx` upgraded 0.7.0 → 0.8.5. On the first admin-API save,
oMLX migrated `model_settings.json` v1 → v3 and `model_profiles.json` v1 → v2.

**Dependency gotcha:** Qwen4's remote tokenizer requires `xgrammar` and
`tiktoken` in the brew venv. A bare `brew upgrade omlx` replaces that venv and
the model fails on load with `ImportError: ... requires xgrammar`. `update.sh`
now installs both after the upgrade; xgrammar pulls torch, and oMLX's torch stub
no-ops when real torch exists.

**Primary:** `dsif2012/Qwen4-35B-A3B-Uncensored-oQ4e-mtp` (Apache-2.0
abliteration of Qwen4-35B-A3B; VLM + native MTP; 34.44GB). Settings:
64K context, `qwen4_ple_ssd_offload: true`, `trust_remote_code: true`,
`mtp_enabled: true`, `vlm_mtp_enabled: false`, `activation_fp16_enabled: true`.
oMLX forces PLE to SSD (resident 36.98GB > 30GB ceiling; mmap 23.54GB) and logs
that decode is ~2.5× slower than resident.

**Measured** (admin bench, batch 1, cold prefix, gen 128): 8K PP/TG 328.7/31.6;
32K 307.5/35.0; 64K 218.9/37.1. Qwen3.8 baseline was 114.1/16.6 at 8K and
103.3/33.7 at 32K and could not complete 64K. The bench upload to omlx.ai was
Cloudflare-blocked (403); results are local.

**Profiles:** `:qwen3-8-27b-tool` (thinking off) and `:qwen3-8-27b-thinking`
(thinking on, `reasoning_effort=high`). Qwen4 accepts xhigh/high/low/off, not
`medium`. Clients: Hermes provider/fallback/models map and both HA
`local_openai` subentries now use the Qwen4 IDs; HA voice keeps `low`.

**Rollback assets:** configs `~/.omlx/*.bak-qwen4-20261206-105250`; Hermes
`config.yaml.bak-qwen4-*`; HA `core.config_entries.bak-qwen4-20261206-165229`.
Both Qwen3.8 models remain on disk but hidden.

### oMLX 0.8.9 + Qwen4 oQ3.5e primary (2026-12-26)

`brew upgrade jundot/omlx/omlx` 0.8.5 → 0.8.9 (built from the tap source,
~7 min). Name the tap formula explicitly: a separate `omlx` cask (the macOS
app) now shares the short name. A brew upgrade replaces the Cellar venv and
drops the custom kernels; `update.sh` rebuilds them from the release sdist
after the upgrade when they were present before it. After the upgrade,
`xgrammar` + `tiktoken` were reinstalled into the new venv. Configs stayed
v3/v3; the `auth` block was untouched and the service bound `0.0.0.0:8000` on
the first start.

**Custom kernels installed 2026-12-27.** The Mac has only CommandLineTools
(no Xcode.app), so Homebrew's `--with-custom-kernel` (full Xcode requirement)
is not available. Instead Apple's Metal toolchain was fetched from the public
MobileAsset catalogue and oMLX's kernels were built from the release sdist —
see [Metal toolchain and custom kernels](#metal-toolchain-and-custom-kernels-2026-12-27).
A `brew upgrade`/`reinstall` wipes them; `update.sh` rebuilds them from the
sdist after the upgrade when they were present before it.

**Primary:** `MLXBits/Qwen4-35B-A3B-Uncensored-oQ3.5e-mlx` (Apache-2.0
abliteration of Qwen4-35B-A3B; VLM + native MTP; 31.74GB, 7 shards). The
n-gram (PLE) table is the same 4-bit group-32 layout as the oQ4e build; the
experts drop to 3.5-bit (3.8 bpw). Settings: 64K context,
`qwen4_ple_ssd_offload: true`, `trust_remote_code: true`, `mtp_enabled: true`,
`vlm_mtp_enabled: false`, `activation_fp16_enabled: true`. oMLX loads
**18.5GB resident** (down from 22.4GB on oQ4e) and mmaps 19.9GB of PLE from
SSD (resident would be 33.3GB > 30GB ceiling).

**Measured** (2026-12-26 without kernels; 2026-12-27 with custom kernels):
without kernels 6,837-token prompt 381.4 PP tok/s, 31,945-token 311.8 PP,
61,732-token 298.2 PP (104 s TTFT), short-prompt decode 61.9–69.3 tok/s (MTP
accept 68.7–87.6%); with kernels 7,651-token prompt 594.7 PP, 35,745-token
620.4 PP (57.7 s), 62,410-token 609.5 PP (102.4 s TTFT), 149-token decode at
72.0 tok/s (MTP accept 97.3% on a count task). Soft-pressure cycles only, no
evictions, swap ~0.4–0.9GB. Functional either way: tool call →
`finish_reason=tool_calls` with clean JSON; reasoning off → 0 reasoning
tokens, low → shorter traces than high/xhigh; base64 PNG → "The image
contains red and blue." The 24c/32GB community oQ3.5e rows reached 652–678 PP
/ 80.7–81.9 TG at 8K and 611/44.5 at 64K on kernel-enabled builds.

### Metal toolchain and custom kernels (2026-12-27)

The box has CommandLineTools only (no Xcode.app; `xcrun metal` missing, and
Homebrew's `depends_on xcode: :build` rejects `--with-custom-kernel`).
Apple ships the Metal compiler as a public MobileAsset with no Apple ID:
`com.apple.MobileAsset.MetalToolchain`, build `27B47` (metal 32023.922.4,
800 MiB). `scripts/setup-metal-toolchain.sh` queries gdmf.apple.com, verifies
the SHA-1, decrypts with `aea`, extracts the archive with
`scripts/lib/extract_apple_archive.py`, mounts the DMG, installs
`/Library/Developer/Toolchains/Metal.xctoolchain`, and symlinks
`/Library/Developer/CommandLineTools/usr/bin/metal` at its launcher so
`xcrun -sdk macosx metal` resolves. It needs sudo for the `/Library` step.

The kernel build itself bypasses Homebrew: from the oMLX release sdist
(`https://github.com/jundot/omlx/archive/refs/tags/v<version>.tar.gz`), with
`cmake>=3.27` and `nanobind==3.1.0` installed into the oMLX venv and
`OMLX_WITH_CUSTOM_KERNEL=1 CMAKE_ARGS="-DPython_EXECUTABLE=<venv>/bin/python"`,
build a wheel with `pip wheel --no-deps --no-build-isolation` and install it
with `pip install --no-deps --ignore-installed` (Homebrew's install has no
RECORD, so `--ignore-installed` is required). The extensions link with
`@loader_path/../../../mlx/lib`, which resolves to the venv's mlx; no rpath
fixup is needed. `update.sh` automates this rebuild after an upgrade.

Artifacts in `~/.omlx/kernels/`: the custom-kernel wheel(s) (first build
`omlx-0.8.9-custom-kernel-cp311-cp311-macosx_26_0_arm64.whl`, sha256
`6fd3dcb1…`; `update.sh` rebuilds write `omlx-0.8.9-cp311-cp311-macosx_26_0_arm64.whl`),
the pre-kernel venv package backup `omlx-venv-0.8.9-nokernel-backup.tar.gz`
(sha256 `1caf6017…`), `build.log`, `metal-toolchain.txt`, and `SHA256SUMS`
(refreshed after each rebuild). `native_kernel_status()` reports attention /
lowbit / oqh / quant_matmul / sparse_index all available; the model reloaded
on restart and all functional checks passed. `setup-metal-toolchain.sh` and
`update.sh --omlx` were both run end to end after the docs were written.

**Profiles:** `p-qwen4u35e-tool` → `:qwen3-8-27b-tool` (thinking off,
0.7/0.80/20) and `p-qwen4u35e-think` → `:qwen3-8-27b-thinking` (thinking on,
`reasoning_effort: high`, 1.0/0.95/20), MTP on both. Exposed IDs are
`qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` and `...-thinking`.

**Clients updated:** Hermes `providers.local-llm.model`, the `models` map, and
`fallback_providers[].model` → the new tool profile; HA's two `local_openai`
subentries (AI Agent/voice → tool, AI Task → thinking; titles updated; core
restarted); Honcho stack `.env` via the Dockhand raw env API
(`DERIVER_MODEL_CONFIG__MODEL`, `SUMMARY_MODEL_CONFIG__MODEL`), redeployed
(run 1373; only `honcho-api-1` and `honcho-deriver-1` recreated, API healthy,
health `{"status":"ok"}`); Frigate `genai.omlx.model` in
`/mnt/user/appdata/frigate/config.yml` (backup
`config.yml.bak-oq35e-20261227-134737`), `--validate-config` passed, container
restarted healthy and `/api/genai/models` lists the oQ3.5e IDs; Jenina's
Hermes (10.27.27.34) provider/fallback + its 71 `state.db` policy snapshots
were still on hidden Qwen3.8 IDs (dormant; main model is DeepSeek) — updated
to the oQ3.5e tool profile, backup `config.yaml.bak-oq35e-20261227-135947` /
`state.db.bak-oq35e-20261227-135953`, gateway + dashboard restarted. Old
primary `qwen4-35b-a3b-uncensored-oq4e-mtp` is hidden and unpinned, still on
disk.

**Frigate 507 bursts (root cause, fixed 2026-12-27 13:47).** Sparse old-ID
507 bursts after the swap (11:55–13:45) were Frigate's doorbell GenAI review
calls: its `genai.omlx.model` still pointed at the oQ4e tool profile.
`docker logs` showed nothing because Frigate only logs the failure at its own
debug level; grep the host config for the old ID after any swap, not just
Hermes/HA/Honcho.

**Hermes state.db gotcha (fixed 2026-12-27 12:09).** The gateway keeps a
per-chat snapshot of the whole config in `state.db` (`state_meta` rows
`gateway.local_policy.v1:*`, field `policy.config_json`); 69 rows still held
the oQ4e ID after the config edit. Updated those snapshots in place (SQLite
backup `state.db.bak-oq35e-20261227-120924`) and restarted `hermes-gateway` +
`hermes-dashboard`. Found while chasing the old-ID 507s; those bursts turned
out to be Frigate's stale GenAI model (below). On future swaps, update these
rows too; older chats can otherwise send the old ID.

**Rollback assets:** configs `~/.omlx/*.bak-omlx089-20261226-190502`; Hermes
`config.yaml.bak-oq35e-20261226-200238`; HA
`core.config_entries.bak-oq35e-20261226-200254`; Honcho `.env` sha256
`60c286c8…` → `455bb86e…`; Jenina Hermes
`config.yaml.bak-oq35e-20261227-135947` /
`state.db.bak-oq35e-20261227-135953`. Rollback order: unhide + pin Qwen4 oQ4e
(uncensored first), then the uncensored Qwen3.8, then the censored 4-bit; flip
Hermes (both boxes), HA, and Honcho IDs.

### Embedding memory cap (2026-09-17)

`bge-m3` is capped at 2,048 tokens (`max_context_window` in
`~/.omlx/model_settings.json`, set live via the admin API; persists across
restarts). Embedding attention buffers are quadratic in sequence length: at the
native 8,194-token limit a 32-input sub-batch needs ≈68 GB, and even a
10-input batch padded to 8,194 needs ≈21 GB — the 2026-09-17 vault re-index
grew the pool to 33 GB, evicted bge-m3, and returned `507` reload-refusals
while the pinned 27B held 17.4 GB. At 2,048 tokens the worst-case batch peaks
the pool at ~9 GB and drains (verified: 4 × 32 × ~4K-token synthetic batches,
all 200, no evictions). All consumers' chunks are far smaller, so recall is
unaffected; clients can override per request with `max_length`. Next levers:
`embedding_batch_size` 32 → 16/8, or a lower cap.

### Metal wired-memory limit (prefill guard rejections)

When oMLX rejects prompts with `prefill_memory_exceeded` / pre-chunk guard errors (empty or timed-out completions, litellm gateways failing), the Metal ceiling is too tight: with the kernel default the Metal cap on 32GB is ~24.96GB and oMLX's guard ceiling sits at ~23.7GB. Raise the kernel cap:

```bash
sudo sysctl -w iogpu.wired_limit_mb=30720
```

This is runtime-only and resets on reboot. `sudo nvram boot-args="iogpu.wired_limit_mb=30720"` is **SIP-blocked** on Apple Silicon — persist with a root LaunchDaemon instead (installed on this box as `com.beaty.wired-limit`):

```xml
<!-- /Library/LaunchDaemons/com.beaty.wired-limit.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.beaty.wired-limit</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/sbin/sysctl</string>
        <string>-w</string>
        <string>iogpu.wired_limit_mb=30720</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
```

```bash
sudo cp <plist> /Library/LaunchDaemons/com.beaty.wired-limit.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/com.beaty.wired-limit.plist
# verify after a reboot:
sysctl -n iogpu.wired_limit_mb   # -> 30720
```

The kernel cap alone is **not enough**: oMLX's process memory enforcer derives its ceiling from `memory_guard_tier` (aggressive tier caps at 87.5% of RAM = 28GB on 32GB). To actually use the raised cap, also set the oMLX side (live-applied, no restart): Memory Guard tier `custom` + custom ceiling `30.0` GB in the admin panel, or `POST /admin/api/global-settings` with `{"memory_guard_tier":"custom","memory_guard_custom_ceiling_gb":30.0}` (0.7.0: send the management key as `Authorization: Bearer <key>` or the admin API returns 401). If the box runs hot, fall back to `aggressive` (28GB ceiling) or lower the custom ceiling.

### oMLX `--host` flag not recognized

If `omlx serve --host 0.0.0.0` errors with an unknown-flag message, check `omlx serve --help` for the current flag name. You can also set it via environment variable: `OMLX_HOST=0.0.0.0 brew services start omlx`, or edit `~/.omlx/settings.json` directly.

---

## Migrating from the old stack

If you're upgrading from the previous multi-service architecture (mlx_lm.server + Colima + Open WebUI + SearXNG on the Mac Studio):

```bash
# 1. Tear down the old stack (preserves /opt/models):
./scripts/uninstall.sh

# 2. Install the new headless oMLX stack:
./scripts/install.sh

# 3. Move Open WebUI and SearXNG to unRAID (out of scope for this repo).
#    Point unRAID's Open WebUI at http://<MAC_STUDIO_IP>:8000/v1
```

---

## Repository Structure

```
omlx-headless/
├── README.md
├── AGENTS.md           # SSH-ops playbook for AI agents and humans
└── scripts/
    ├── install.sh      # One-shot setup: oMLX + model download + firewall
    ├── uninstall.sh    # Idempotent teardown of old + new stack
    ├── status.sh       # Health check
    ├── cache-report.sh # Prefix-cache effectiveness from usage.sqlite3
    ├── update.sh       # Update oMLX and/or re-download models (+ rebuild custom kernels)
    ├── setup-metal-toolchain.sh # Fetch Apple's Metal.xctoolchain (MobileAsset, no Apple ID)
    └── lib/extract_apple_archive.py # AA01/pbzx archive extractor for the toolchain DMG
```