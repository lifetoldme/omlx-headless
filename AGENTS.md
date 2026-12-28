# AGENTS.md — SSH-ops playbook for the headless Mac Studio LLM server

This document codifies the operating contract for the Mac Studio: **it is headless, managed only over SSH, and runs exactly one service (oMLX).** AI agents and humans managing this machine must follow these rules.

---

## Operating assumptions

- **Headless.** No display, no monitor, no GUI session in normal operation.
- **SSH-only management.** All operations happen over `ssh <user>@<MAC_STUDIO_IP>`.
- **Passwordless sudo (since 2026-12-27).** `/etc/sudoers.d/local-llm` has `local-llm ALL=(ALL) NOPASSWD: ALL`, added at Steve's request for the Metal toolchain install. It is broad; keep commands scoped, and narrow or remove the drop-in if it is no longer needed.
- **One service: oMLX.** No Docker, no Colima, no Open WebUI, no SearXNG on this box. Those run on unRAID / other hosts.
- **macOS 15+ (Sequoia).** Required by oMLX.
- **32GB unified memory.** Budget tightly: one large model + KV cache + macOS overhead. The Qwen4 oQ3.5e primary is a 35B-A3B MoE (3.8B active) with a 20.5B PLE table: 18.5GB resident with the PLE table on SSD (19.9GB mmap), 31.7GB on disk.

---

## Forbidden operations

Never do any of the following on the Mac Studio:

- ❌ Install GUI applications or assume a browser exists
- ❌ Enable GUI auto-login dialogs that require a display to confirm
- ❌ Assume `open <file>` works (no GUI session)
- ❌ Start Colima, Docker, or any container runtime
- ❌ Install Open WebUI, SearXNG, ChromaDB, or any other LLM-adjacent service
- ❌ Delete `/opt/models/qwen4-35b-a3b-uncensored-oq4e-mtp` (first rollback, uncensored previous primary)
- ❌ Delete `/opt/models/qwen3.8-27b-uncensored-oq4e-fp16-mtp` or `/opt/models/qwen3.8-27b-4bit` (rollback options)
- ❌ Run `brew upgrade omlx` without then re-allowlisting the new interpreter in the firewall (unless the Application Firewall is disabled — check `socketfilterfw --getglobalstate`)
- ❌ Assume the admin UI is reachable at `<MAC_STUDIO_IP>:8000/admin` from the Mac Studio itself without a tunnel — use `localhost:8000/admin` over an SSH tunnel

---

## Service lifecycle

oMLX runs as a Homebrew-managed background service. `brew services` generates and manages the launchd plist — **do not create custom LaunchAgent plists**.

```bash
brew services start omlx      # Start (auto-restart on crash, starts at boot)
brew services stop omlx       # Stop
brew services restart omlx    # Restart
brew services info omlx       # Check status
```

---

## API key auth (0.7.0+)

0.7.0 refuses to bind a non-loopback host (`0.0.0.0`) without a real API key,
and `auth.skip_api_key_verification: true` is itself an error. The failure mode
is quiet: under launchd there is no TTY for the confirmation prompt, so
`brew services start` repeats `Startup canceled. Settings have not been changed.`
in `$(brew --prefix)/var/log/omlx.log` and the API never comes up.

Current settings in `~/.omlx/settings.json` (applied 2026-10-09):

| Key | Value | Purpose |
|---|---|---|
| `auth.api_key` | management key (file is 0600) | Admin API + dashboard login |
| `auth.skip_api_key_verification` | `false` | Required with a non-loopback bind |
| `auth.allow_unauthenticated_inference` | `true` | Keeps the `/v1` inference surface keyless |
| `server.host` | `0.0.0.0` | Unchanged |

Effect:

- **Inference stays keyless on the LAN** — `/v1/chat/completions`,
  `/v1/completions`, `/v1/embeddings`, `/v1/rerank`, `/v1/models`, `/v1/audio`.
  Hermes, Home Assistant, Open WebUI and the Netdata httpcheck need no change.
- **Management needs the key** — `/v1/models/status`, `/admin/api/*`, and the
  `/admin` dashboard login (`POST /api/login`) accept only the key, sent as
  `Authorization: Bearer <key>` or `x-api-key: <key>`. The dashboard login form
  takes the same key.

Load the key into a shell variable instead of pasting it:

```bash
KEY=$(python3 -c 'import json,pathlib;print(json.load(open(pathlib.Path.home()/".omlx/settings.json"))["auth"]["api_key"])')
curl -s -H "Authorization: Bearer $KEY" http://127.0.0.1:8000/v1/models/status
```

---

## Admin UI over SSH tunnel

The oMLX admin dashboard is at `:8000/admin` on the Mac Studio. Since the Mac is headless, you tunnel to it from another machine and open it in your local browser (on 0.7.0 the login form takes the management API key — see [API key auth](#api-key-auth-070)):

```bash
# On your laptop / another LAN machine:
ssh -L 8000:localhost:8000 <user>@<MAC_STUDIO_IP>

# Then, in your LOCAL browser (not on the Mac Studio):
#   http://localhost:8000/admin
```

The tunnel forwards your local port 8000 to the Mac Studio's port 8000. The admin UI is used for:
- Pinning the primary model
- Configuring profiles (thinking on/off)
- Viewing per-model settings, memory usage, and benchmarking
- One-click Hermes / OpenCode / Codex integration setup

**Never** assume `open http://localhost:8000/admin` works on the Mac Studio — there is no GUI.

---

## Logs

| Source | Location |
|---|---|
| oMLX application log | `~/.omlx/logs/server.log` |
| oMLX brew service log | `$(brew --prefix)/var/log/omlx.log` |

Tail over SSH:

```bash
ssh <user>@<MAC_STUDIO_IP> 'tail -f ~/.omlx/logs/server.log'
# Or:
ssh <user>@<MAC_STUDIO_IP> 'tail -f "$(brew --prefix)/var/log/omlx.log"'
```

---

## Model management

Models live in `/opt/models/<name>`. oMLX auto-discovers MLX-format model subdirectories.

### Current models on disk

| Directory | Model | Role |
|---|---|---|
| `/opt/models/qwen4-35b-a3b-uncensored-oq3.5e` | `MLXBits/Qwen4-35B-A3B-Uncensored-oQ3.5e-mlx` | **Primary** (VLM MoE, 35B total / 3.8B active + 20.5B PLE, oQ3.5e 3-bit experts + 4-bit PLE table, 31.7GB on disk, uncensored, native Lightning MTP; PLE forced to SSD, 18.5GB resident) |
| `/opt/models/qwen4-35b-a3b-uncensored-oq4e-mtp` | `dsif2012/Qwen4-35B-A3B-Uncensored-oQ4e-mtp` | First rollback (VLM MoE, oQ4e 4-bit, 34.4GB, uncensored, MTP; hidden from `/v1/models` 2026-12-26) |
| `/opt/models/qwen3.8-27b-uncensored-oq4e-fp16-mtp` | `pyros-vault/Qwen3.8-27B-Uncensored-oQ4e-fp16-mtp` | Second rollback (VLM, oQ4e 4-bit + FP16 MTP head, ~17GB, uncensored; hidden since 2026-12-06) |
| `/opt/models/qwen3.8-27b-4bit` | `mlx-community/Qwen3.8-27B-4bit` | Third rollback (VLM, 4-bit, ~16.9GB, censored base; hidden since 2026-09-11) |
| `/opt/models/bge-m3` | `BAAI/bge-m3` | Embeddings (HA / RAG) |
| `/opt/models/qwen3-reranker` | `Qwen/Qwen3-Reranker` | Reranking |

The Qwen3.6 fallbacks (`qwen3.6-27b-optiq`, `qwen3.6-27b-heretic2-uncensored`) are no longer on disk as of 2026-08-22. Rollback order on this box: unhide + pin `qwen4-35b-a3b-uncensored-oq4e-mtp` first (uncensored); if a Hermes tool-call regression persists, fall back to `qwen3.8-27b-uncensored-oq4e-fp16-mtp`, then the censored `qwen3.8-27b-4bit`.

Qwen4 requires oMLX >= 0.8.5; the box runs **0.8.9** since 2026-12-26 (0.8.5 from 2026-12-06, 0.7.0 from 2026-10-09). Keep oMLX current via `scripts/update.sh --omlx` — after 0.7.0 the service needs the API key settings below before it will bind `0.0.0.0`, and after 0.8.5 the Qwen4 tokenizer needs `xgrammar` + `tiktoken` in the brew venv (the update script installs both; a bare upgrade replaces the venv and breaks Qwen4 loads). Name the tap formula (`jundot/omlx/omlx`): a separate `omlx` cask (the macOS app) now shares the short name. **Custom kernels are built** (2026-12-27) from the release sdist against Apple's Metal.xctoolchain installed via `scripts/setup-metal-toolchain.sh` (no full Xcode.app; Homebrew's `--with-custom-kernel` is not usable without Xcode). A `brew upgrade`/`reinstall` wipes them; `update.sh` rebuilds them after the upgrade when they were present before it.

Note: native MTP (`mtp_enabled: true`) and VLM MTP (`vlm_mtp_enabled: true`) are mutually exclusive in `model_settings.json` — oMLX rejects the settings entry if both are true. They are also exclusive with DFlash and, for `vlm_mtp_enabled`, with TurboQuant KV.

**Native Lightning MTP is the correct toggle for this model (set 2026-09-20).** The checkpoint ships one embedded MTP layer (`text_config.mtp_num_hidden_layers = 1`, 29 `mtp.*` tensors), which native `mtp_enabled` uses directly. `vlm_mtp_enabled` requires an external drafter via `vlm_mtp_draft_model`; with that unset the toggle is silently inert. The 2026-08-22 swap had set only `vlm_mtp_enabled: true`, so MTP ran disabled until 2026-09-20. Verified active in the log (`Speculative backend selected … Lightning MTP`, `MTP[n] … accept=…`).

### Downloading a new model

```bash
hf download <huggingface-repo-id> --local-dir /opt/models/<name>
```

It will appear in the admin panel's model list after a service restart (or immediately if oMLX watches the directory).

### Swapping the primary model

1. SSH-tunnel to the admin UI (see above).
2. Unpin the current model, pin the desired one from `/opt/models/`.
3. oMLX's LRU eviction handles the swap — only one large model is loaded at a time on 32GB.
4. Update any client configs (Hermes, Home Assistant) to use the new model ID. Open WebUI was retired 2026-11-09, so it is no longer a client.

Headless alternative: stop the service, flip `is_pinned` in `~/.omlx/model_settings.json`, start.

### Do NOT delete the rollback

The censored rollback at `/opt/models/qwen3.8-27b-4bit` is the safety net in case the uncensored primary underperforms on Hermes tool-call loops. Keep it on disk even when not pinned.

**Hidden rollbacks:** all three rollbacks are `is_hidden: true` (the censored Qwen3.8 base since 2026-09-11, the uncensored Qwen3.8 since the 2026-12-06 Qwen4 switch, the Qwen4 oQ4e since the 2026-12-26 oQ3.5e switch), so they no longer appear on `/v1/models`. While the primary is pinned, any client that names a hidden model directly gets **HTTP 507** — a pinned model is never evicted to make room. Hiding removes the footgun; it does not prevent a direct request to the ID.

To swap to a rollback: **unhide it first** (admin UI toggle, or `PUT /admin/api/models/<id>/settings` `{"is_hidden": false}`), then unpin the primary and pin the rollback. Re-hide it when swapping back. Remember to flip the Hermes provider/fallback IDs (plus its `state.db` per-chat config snapshots in `state_meta` rows `gateway.local_policy.v1:*`), the HA subentry IDs, and the Honcho `.env` (`DERIVER_MODEL_CONFIG__MODEL`, `SUMMARY_MODEL_CONFIG__MODEL` via Dockhand) too, then restart Hermes `gateway` + `dashboard`; the model IDs are not interchangeable.

---

## Profile management

Profiles are configured via the admin UI (SSH-tunneled). They expose one loaded model as multiple model IDs on `/v1/models` at zero extra RAM cost.

For headless management (no tunnel), the same state lives in JSON:

| File | Contents |
|---|---|
| `~/.omlx/model_settings.json` | Per-model settings incl. `is_pinned`, `is_default` |
| `~/.omlx/model_profiles.json` | Profiles incl. `display_name`, `api_name`, `expose_as_model` |

Edit while the service is stopped (`brew services stop omlx`), then start. Profile `api_name` is what appears after `:` in the exposed model ID (`<model-id>:<api_name>`).

### Current profiles

| Profile name | Thinking | Sampling (defaults only) | Use case |
|---|---|---|---|
| `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-tool` (profile `p-qwen4u35e-tool`) | OFF | temp 0.7 / top_p 0.80 / top_k 20 | Hermes Agent tool-call + HA voice + Honcho deriver/summary (no reasoning block) |
| `qwen4-35b-a3b-uncensored-oq3.5e:qwen3-8-27b-thinking` (profile `p-qwen4u35e-think`) | ON, `reasoning_effort=high` | temp 1.0 / top_p 0.95 / top_k 20 | Home Assistant AI Task (richer generated data) |

Samplers follow Qwen's published presets (thinking 1.0/0.95/20; non-thinking 0.7/0.80/20) as *defaults*: `force_sampling` stays false so client values win where they set them (HA sends temperature 0.6; Hermes auxiliary tasks send 0.1/0). The non-thinking `presence_penalty: 1.5` preset is deliberately omitted — Qwen warns it can degrade structured tool calls.

The thinking profile carries `chat_template_kwargs: {"reasoning_effort": "high"}` (no `forced_ct_kwargs`), so any client that omits the field gets `high`; per-request `reasoning_effort` still overrides. **Qwen4 supports `xhigh` / `high` / `low` / `off`, not `medium`** — the old Qwen3.8 `medium` value must not be reused. Home Assistant's voice subentry uses the **thinking-off tool profile** (live feedback 2026-12-06: at `low` effort an 80-token voice reply was consumed entirely by reasoning with no answer); the AI Task subentry stays on the thinking profile.

Profile `api_name`s deliberately match the old model (`qwen3-8-27b-tool` / `qwen3-8-27b-thinking`) so client-side profile names stay familiar; the exposed ID still changes because it is `<model-id>:<api_name>`.

### Why

Hermes tool-call needs thinking OFF — a `<think>` block can consume the token budget before a tool call is emitted. General chat benefits from thinking ON. Profiles let one loaded model serve both use cases.

---

## Firewall

The macOS Application Firewall blocks incoming connections by default. `install.sh` and `update.sh --omlx` automatically add the oMLX listener binary to the allowlist when the firewall is enabled.

**Current state on this box: Application Firewall is DISABLED** (`socketfilterfw --getglobalstate` → "Firewall is disabled"). No rule refresh is needed after upgrades while it stays disabled; `update.sh` checks this automatically.

If it is ever re-enabled, after every `brew upgrade omlx` the Python interpreter path changes, so the old firewall rule no longer applies. Re-allowlist:

```bash
OMLX_PID=$(pgrep -f "omlx serve" | head -1)
OMLX_BIN=$(ps -p "$OMLX_PID" -o comm=)
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --add "$OMLX_BIN"
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblock "$OMLX_BIN"
```

`update.sh --omlx` does this automatically. If you upgrade omlx manually, run the above or `./scripts/update.sh --omlx`.

---

## Wired memory limit (iogpu.wired_limit_mb)

Apple Silicon caps how much unified memory Metal can wire. oMLX's process memory enforcer computes its ceiling as `min(static, dynamic, metal_cap)` where `metal_cap` comes from this sysctl. **Two knobs must both be raised** — the kernel sysctl alone does nothing because oMLX's static ceiling (tier-dependent) still caps at 28GB (aggressive tier = 87.5% of 32GB).

**Current state (raised to 30GB on 2026-08-22):**

- Kernel: `iogpu.wired_limit_mb = 30720` — set at runtime via `sudo sysctl -w iogpu.wired_limit_mb=30720`
- Persistence: root LaunchDaemon `/Library/LaunchDaemons/com.beaty.wired-limit.plist` runs that sysctl at boot (nvram boot-args route is SIP-blocked)
- oMLX: `~/.omlx/settings.json` → `memory_guard_tier: "custom"`, `memory_guard_custom_ceiling_gb: 30.0` (live-applied via `POST /admin/api/global-settings`, no restart needed)

**To change the limit:**

1. `sudo sysctl -w iogpu.wired_limit_mb=<MB>` (immediate)
2. Update the value in the LaunchDaemon plist, then `sudo launchctl unload /Library/LaunchDaemons/com.beaty.wired-limit.plist && sudo launchctl load -w /Library/LaunchDaemons/com.beaty.wired-limit.plist`
3. Match it in oMLX: set `memory_guard_tier: "custom"` + `memory_guard_custom_ceiling_gb` (or via admin UI Memory Guard settings)

**Rollback if the box destabilizes** (30GB = 93.75% of 32GB, ~2GB left for macOS):

```bash
sudo sysctl -w iogpu.wired_limit_mb=28672   # revert plist value too
# and in oMLX: memory_guard_tier: "aggressive" (ceiling drops back to 28GB)
```

Verify: `sysctl iogpu.wired_limit_mb` and the enforcer startup line in `~/.omlx/logs/server.log` (`ceiling=…`).

---

## Prefill memory guard: chunked prefill + context ceiling (2026-09-11)

`0.6.0rc1 → 0.6.4` upgrade plus `~/.omlx/settings.json` →
`scheduler.chunked_prefill: true` (service stopped for the edit, then started).

**Observed behavior (32GB, 27B primary):**

- Requests are admitted and the scheduler throttles the chunked prefill instead
  of rejecting at admission: log lines `adaptive_prefill_throttle` →
  `Reclaimed N GB of pooled Metal buffers` → optional `Evicting idle model
  'bge-m3'` → continue. Hard 400 (`prefill_memory_exceeded`) only when even a
  minimum chunk cannot fit.
- A 19.5K-token prompt (the size class that failed 2026-09-09) now completes.
- Measured single-prompt boundary: **49,152 tokens verified**; 65,536 failed
  mid-prefill at 56,288 tokens (26.88GB + 1.66GB transient vs the 28.5GB safety
  cap). Practical single-prompt ceiling ≈ **50K tokens**.
- No throughput regression vs 0.6.0rc1 (PP 114.9/111.6, TG 17.2/16.1 tok/s at
  8K/16K); peak system memory slightly lower.
- Guard failures can be state-dependent: a 32K bench test failed at 28,672
  tokens right after 8K+16K runs, while a fresh engine admitted ~56K.

**Admin context benchmark gotcha:** `POST /admin/api/bench/context/start` with
`target_tokens` *applies* the verified boundary to the model's
`max_context_window` when it completes. Revert (live, no restart):

```bash
curl -X PUT http://127.0.0.1:8000/admin/api/models/<model-id>/settings \
  -H 'Content-Type: application/json' -d '{"max_context_window": 65536}'
```

Hermes requires ≥64K advertised, so never leave it below 65536.

**Rollback assets (2026-09-11):**

- Configs: `~/.omlx/{model_settings,model_profiles,settings}.json.bak-upgrade-20260911-145625`
- oMLX 0.6.0rc1 wheel: `~/.omlx/rollback/omlx-0.6.0rc1-cp311.whl` (sha256 `632fe4df…`, matches the v0.6.0rc1 release asset)

**Next lever if ~50K is insufficient:** none found on this hardware. TurboQuant
KV (4-bit, `skip_last: true`) was tested on 2026-09-20 and reverted — with it
enabled a 55,195-token prompt completed on a fresh engine in 588.9s vs 586.1s
without, and decode at 55K was *slower* (10.8 vs 15.5 tok/s in the MTP phase).
The prefill guard, not KV size, is the ceiling. Remaining options are freeing
system memory / restarting the service for a clean pool, or reducing client
context (Hermes compression threshold).

---

## oMLX 0.7.0 upgrade (2026-10-09)

`brew upgrade` 0.6.4 → 0.7.0, about 4 minutes including dependencies; the API was
down 09:23–09:31 EDT. The upgrade surfaced the 0.7.0 auth gate (see
[API key auth](#api-key-auth-070)) — the service would not bind `0.0.0.0` until
`auth.api_key` was set, `skip_api_key_verification` false, and
`allow_unauthenticated_inference` true.

Behavior verified on this box:

- **Rebuilt memory guard.** An 8K counting prefill that needed headroom logged
  `adaptive_prefill_throttle`, evicted idle bge-m3, and completed — no 400s.
  Startup confirms `Process memory enforcer started (tier=custom,
  ceiling=30.0GB, interval=1.0s)`.
- **Exact Lightning MTP.** Upstream #4023 makes MTP verify rows bit-identical
  to serial decode; the old greedy temp-0 variation (#4214) does not reproduce:
  3/3 identical runs. Adaptive draft depth now reaches d4 (0.6.4 topped out
  at d3).
- **Throughput** (batch 1, temperature 0, uncached prefill, prose generations
  of ~200 tokens): PP 113.9 / 108.7 and TG 18.0 / 15.9 tok/s at 8K / 16K,
  parity with the 0.6.4 baseline (114.9 / 111.6, 17.2 / 16.1). On a numeric-list
  task MTP accepted 98.4% (tok/cycle 4.65) and TG reached 31.8 / 30.6 tok/s, so
  the upside is real when drafts land.
- **Verification battery:** tool profile returns `finish_reason=tool_calls`
  with clean JSON; `reasoning_effort` still changes `usage.prompt_tokens`
  (xhigh/medium/low = 59/17/47); base64 data-URI vision answers "Red and blue.";
  bge-m3 returns 1024-dim embeddings; `/v1/models` lists the same 5 IDs at
  2048/40960/65536 context.

**Rollback assets (2026-10-09):**

- Configs: `~/.omlx/{settings,model_settings,model_profiles}.json.bak-upgrade-20261009-092235`
- oMLX 0.6.4 wheel: `~/.omlx/rollback/omlx-0.6.4-cp311-cp311-macosx_15_0_universal2.whl` (sha256 `26213a39…`, matches the v0.6.4 release asset)

---

## oMLX 0.8.5 upgrade + Qwen4 primary (2026-12-06)

`scripts/update.sh --omlx` upgraded 0.7.0 → 0.8.5 (deps incl. python@3.11.18,
llvm, rust; about 5 minutes). The settings file version migrated 1 → 3 and the
profiles file 1 → 2 on the first admin-API save; oMLX rewrites the whole file in
the current schema, so do not hand-write v1 JSON after this.

**Qwen4 loader dependency.** 0.8.5 discovers `qwen4_moe` natively, but the
remote Qwen4 tokenizer needs `xgrammar` and `tiktoken` in the brew venv
(xgrammar also pulls torch). A bare `brew upgrade omlx` replaces the Cellar venv and the model then
fails with `ImportError: ... requires xgrammar`. `update.sh` now installs both
with `$(brew --prefix omlx)/libexec/bin/pip install xgrammar tiktoken` after the
upgrade. Real torch is present as an xgrammar dependency; oMLX's torch stub
detects it and no-ops, so this is safe.

**Model:** `dsif2012/Qwen4-35B-A3B-Uncensored-oQ4e-mtp` — oQ4e of the
OpenUncensored abliteration, Apache-2.0, VLM + native MTP, 7 shards,
34.44GB on disk. Settings: `max_context_window: 65536`,
`qwen4_ple_ssd_offload: true`, `trust_remote_code: true`, `mtp_enabled: true`,
`vlm_mtp_enabled: false`, `activation_fp16_enabled: true`.

**PLE is forced to SSD on this box.** Resident PLE would be 36.98GB against the
30GB ceiling; oMLX mmaps 23.54GB from the checkpoint and warns decode is
~2.5× slower than a resident load. That is expected and required on 32GB.

**Benchmark** (oMLX admin bench, `code_python`, generation 128, cold prefix,
batch 1; PP/TG tok/s):

| Prompt | Qwen4 | Qwen3.8-27B baseline |
|---|---|---|
| 8K | 328.7 / 31.6 | 114.1 / 16.6 |
| 32K | 307.5 / 35.0 | 103.3 / 33.7 |
| 64K | 218.9 / 37.1 | not reachable (~50K ceiling) |

64K completes: TTFT 299s, peak 30.0GB, system used 31.76/32GB, soft-pressure
cycles only (`deferring enforcement`, pooled buffers drained), no evictions.
The bench's omlx.ai upload is Cloudflare-blocked (403); results are local only.

**Functional checks:** tool profile returns `finish_reason=tool_calls` with
clean JSON; base64 data-URI vision answers "red and blue"; reasoning effort
`off` / `high` / `xhigh` yields 0 / 140 / 170 reasoning tokens; `/v1/models`
lists five IDs, all LLM IDs at 65536. Profiles were created via
`POST /admin/api/models/<id>/profiles` with MTP on to match the base.

**Clients updated:** Hermes `providers.local-llm.model`, `models` map, and
`fallback_providers[].model` → the Qwen4 tool profile; HA's two
`local_openai` subentries → the Qwen4 thinking profile (voice keeps
`reasoning_effort=low`). Open WebUI was retired 2026-11-09, so it was not
updated. The old Qwen3.8 primary is hidden from `/v1/models` but stays on disk.

**Rollback assets (2026-12-06):**

- Configs: `~/.omlx/*.bak-qwen4-20261206-105250`
- Hermes: `/home/hermes/.hermes/config.yaml.bak-qwen4-*`
- HA: `/config/.storage/core.config_entries.bak-qwen4-20261206-165229`
- Old model: `/opt/models/qwen3.8-27b-uncensored-oq4e-fp16-mtp` (unhide, unpin
  Qwen4, pin it, then flip Hermes/HA IDs back)
- oMLX 0.7.0 is not retained as a wheel; downgrade through the tap if needed

---

## oMLX 0.8.9 + Qwen4 oQ3.5e primary (2026-12-26)

`brew upgrade jundot/omlx/omlx` 0.8.5 → 0.8.9 (built from the tap source, ~7
minutes). Use the tap formula name, not the short `omlx`: a separate `omlx`
cask (the macOS app) now exists. Configs stayed at model_settings v3 /
model_profiles v3; the `auth` block was untouched and the service bound
`0.0.0.0:8000` on the first start. `xgrammar` + `tiktoken` were reinstalled
into the new Cellar venv after the upgrade.

**Custom kernels built 2026-12-27 (no full Xcode).** The Mac has only
CommandLineTools; `brew reinstall --with-custom-kernel` cannot pass Homebrew's
`depends_on xcode: :build`. Instead:
1. `scripts/setup-metal-toolchain.sh` fetches Apple's
   `com.apple.MobileAsset.MetalToolchain` build 27B47 (metal 32023.922.4) from
   gdmf.apple.com (no Apple ID), verifies SHA-1, decrypts with `aea`,
   extracts with `scripts/lib/extract_apple_archive.py`, and installs
   `/Library/Developer/Toolchains/Metal.xctoolchain` +
   `/Library/Developer/CommandLineTools/usr/bin/metal` symlink so
   `xcrun -sdk macosx metal` works.
2. Custom kernel wheel built from the oMLX sdist with `OMLX_WITH_CUSTOM_KERNEL=1`
   (`cmake>=3.27` + `nanobind==3.1.0` in the venv, `pip wheel --no-deps
   --no-build-isolation`, then `pip install --no-deps --ignore-installed`;
   Homebrew's install has no RECORD). The extensions' rpath
   `@loader_path/../../../mlx/lib` resolves to the venv's mlx. `update.sh`
   rebuilds the wheel after an upgrade when kernels were present before it.
3. `native_kernel_status()` now reports attention/lowbit/oqh/quant_matmul/
   sparse_index all available; model reloaded, functional checks passed.

Artifacts in `~/.omlx/kernels/`: custom-kernel wheel(s) (first build
`omlx-0.8.9-custom-kernel-cp311-cp311-macosx_26_0_arm64.whl`, sha256
`6fd3dcb1…`; `update.sh` rebuilds write the plain-named wheel), the pre-kernel
venv backup `omlx-venv-0.8.9-nokernel-backup.tar.gz` (sha256 `1caf6017…`),
`build.log`, `metal-toolchain.txt`, `SHA256SUMS` (refreshed per rebuild).
`setup-metal-toolchain.sh` and `update.sh --omlx` were both exercised end to
end on 12-27 (update.sh rebuilt + installed kernels and restarted cleanly).

**Model:** `MLXBits/Qwen4-35B-A3B-Uncensored-oQ3.5e-mlx` — oQe quant of the
OpenUncensored abliteration, Apache-2.0, VLM + MTP + vision, 7 shards,
31.74GB. Experts at 3.8 bpw; the n-gram (PLE) table is the same 4-bit
group-32 layout as oQ4e. `tokenizer-compat` files ship at the repo root.
Settings: `max_context_window: 65536`, `qwen4_ple_ssd_offload: true`,
`trust_remote_code: true`, `mtp_enabled: true`, `vlm_mtp_enabled: false`,
`activation_fp16_enabled: true`. oMLX loads **18.5GB resident** (oQ4e was
22.4GB) and mmaps 19.9GB of PLE from SSD (resident would be 33.3GB > 30GB
ceiling).

**Measured** (0.8.9, MTP on, default KV). Without kernels (12-26):
6,837-token prompt 381.4 PP tok/s; 31,945-token 311.8 PP; 61,732-token
298.2 PP (104 s TTFT). With kernels (12-27): 7,651-token prompt 594.7 PP;
35,745-token 620.4 PP (57.7 s); 62,410-token 609.5 PP (102.4 s TTFT); 149-token
decode 72.0 tok/s (MTP accept 97.3% on a count task). Soft-pressure cycles
only, no evictions, swap ~0.4–0.9GB. The 24c/32 GB community oQ3.5e rows
(0.8.6rc1, kernels) reached 652–678 PP / 80.7–81.9 TG at 8K and 611/44.5 at
64K.

**Functional checks:** tool profile returns `finish_reason=tool_calls` with
clean JSON (`{"city": "Boston"}`); reasoning off → 0 reasoning tokens, low →
shorter traces than high/xhigh; base64 data-URI PNG → "The image contains red
and blue."

**Profiles:** `p-qwen4u35e-tool` → `:qwen3-8-27b-tool` (thinking off,
0.7/0.80/20); `p-qwen4u35e-think` → `:qwen3-8-27b-thinking` (thinking on,
`reasoning_effort=high`, 1.0/0.95/20); MTP on both.

**Clients updated:** Hermes config (provider model, models map,
`fallback_providers`) → new tool profile; HA `local_openai` subentries
(AI Agent/voice → tool, AI Task → thinking) + titles, core restarted; Honcho
stack `.env` via Dockhand raw env API (`DERIVER_MODEL_CONFIG__MODEL`,
`SUMMARY_MODEL_CONFIG__MODEL`), redeploy run 1373 (only api + deriver
recreated, API healthy); Frigate `genai.omlx.model` in
`/mnt/user/appdata/frigate/config.yml` (backup
`config.yml.bak-oq35e-20261227-134737`), config validated, container
restarted healthy, `/api/genai/models` lists the oQ3.5e IDs; Jenina's Hermes
(10.27.27.34, `/home/jenina/.hermes/`) provider/fallback + its 71 `state.db`
`local_policy` snapshots were still on hidden Qwen3.8 IDs, updated to the
oQ3.5e tool profile (backup `config.yaml.bak-oq35e-20261227-135947` /
`state.db.bak-oq35e-20261227-135953`), gateway + dashboard restarted. Old
primary `qwen4-35b-a3b-uncensored-oq4e-mtp` is unpinned + hidden and stays on
disk.

**Frigate GenAI client (507 bursts).** Sparse old-ID 507s after the swap
(11:55–13:45) came from Frigate's doorbell GenAI review calls: its
`genai.omlx.model` still named the oQ4e tool profile. Frigate only logs the
failure at its own debug level, so `docker logs` shows nothing. When swapping,
grep the host config for the old model ID: `/mnt/user/appdata/frigate/config.yml`
as well as Hermes/HA/Honcho. Frigate's GenAI call summary (2026-12-14) is in
`knowledge/homelab/frigate.md`.

**Hermes state.db per-chat config snapshots.** The gateway stores a snapshot
of the whole config per chat in `state.db` → `state_meta` rows keyed
`gateway.local_policy.v1:*`, field `policy.config_json` (JSON string, 5
occurrences of the model ID). Both Hermes boxes do this:
`/home/hermes/.hermes/state.db` on 10.27.27.7 (69 snapshots held the oQ4e ID;
fixed 12-27, backup `state.db.bak-oq35e-20261227-120924`) and
`/home/jenina/.hermes/state.db` on 10.27.27.34 (71 snapshots held the Qwen3.8
IDs; fixed 12-27, backup `state.db.bak-oq35e-20261227-135953`). The 507 bursts
themselves were Frigate's stale genai model (below). On every swap: update
these rows on both boxes and restart `hermes-gateway` + `hermes-dashboard`;
older chats can otherwise send old IDs.

**Rollback assets (2026-12-26):**

- Configs: `~/.omlx/*.bak-omlx089-20261226-190502`
- Hermes: `/home/hermes/.hermes/config.yaml.bak-oq35e-20261226-200238`
- HA: `/config/.storage/core.config_entries.bak-oq35e-20261226-200254`
- Honcho `.env` sha256 `60c286c8…` → `455bb86e…`
- Frigate: `/mnt/user/appdata/frigate/config.yml.bak-oq35e-20261227-134737`
- Jenina Hermes: `/home/jenina/.hermes/config.yaml.bak-oq35e-20261227-135947`,
  `/home/jenina/.hermes/state.db.bak-oq35e-20261227-135953`
- Custom kernels: `~/.omlx/kernels/` (wheel + pre-kernel venv backup +
  `SHA256SUMS`); Metal toolchain at
  `/Library/Developer/Toolchains/Metal.xctoolchain` (asset build 27B47)
- Old model: `/opt/models/qwen4-35b-a3b-uncensored-oq4e-mtp` (unhide, unpin
  oQ3.5e, pin it, then flip Hermes/HA/Honcho/Frigate IDs back; rollback order
  then uncensored Qwen3.8, then censored `qwen3.8-27b-4bit`)
- No oMLX wheel retained; downgrade through the tap if needed

---

## Prefix cache and sidecar hygiene (2026-10-19)

The primary is a hybrid model. oMLX persists prefix KV blocks on SSD under
`~/.omlx/cache`, plus GDN state sidecars for the recurrent layers. The optional
hot RAM tier is disabled (`cache.hot_cache_max_size: "0"`). A 1GB hot-cache test
showed no TTFT gain (0.66 s vs 0.67 s on a 3.3K-token probe) and reduced free
memory, so keep it off on 32GB.

Validation: a 9,258-token prompt sent twice. First run 82.49 s with 0 cached;
second 0.89 s with 9,251 cached. The log shows `Prefix cache restore ...
cached=9251 suffix=7 blocks=5 reconstruct=10.671ms`. Cache only helps repeated
prefixes; one-shot jobs pay full prefill.

### GDN sidecar precision

0.7.0 reads `cache.gdn_sidecar_precision`. The 0.6.x key
`cache.gdn_sidecar_state_dtype` is ignored, and a missing new key resolves to
`fp32`. This box records `"gdn_sidecar_precision": "fp32"` explicitly. Do not
switch to `rht_int16` without a quality test; it was the 0.6.0 default, not an
intentional choice.

### Stale cache prune (2026-10-19, quarantine deleted 2026-10-23)

The 0.7.0 upgrade left pre-upgrade, TurboQuant, and legacy blocks in the cache.
The service was stopped, 165 stale main blocks and the stale GDN sidecar dirs
were moved to `~/.omlx/cache-pruned-20261019` (see `manifest.tsv`), and the live
cache went from about 77 GB to 31 GB. The 132 current blocks and their sidecar
dir were kept.

Verified 2026-10-23: the service was up with all five model IDs, prefix restore
reconstructed in ~19 ms, the live cache had rebuilt a fresh GDN sidecar dir, and
there were no errors in `server.log`. The 46 GB quarantine was then deleted
(free space 255 GB -> 300 GB). The pre-prune cache blocks are gone, so there is
no rollback to them; the live cache is the only cache state. Settings backups at
`~/.omlx/*.bak-cache-20261019` are untouched. Never prune the live cache while
the service is running; the cache index is in memory.

### Cache report

`scripts/cache-report.sh [host] [days]` prints daily cache percentages,
prefill/generation seconds, effective tok/s, and the largest cache-miss hours.
The source is `~/.omlx/usage.sqlite3`, which starts at the 0.7.0 upgrade
(2026-10-09). `cached_tokens` is server-side prefix reuse.

### Client audit (2026-10-19)

- Hermes: requests `include_usage`; the local primary is the thinking-off tool
  profile.
- Home Assistant: requests `include_usage`; when its date/time injection is
  enabled, the note goes before the last user message, not at the front of the
  prefix.
- Open WebUI: the RAG template changes the prompt after the stable system block,
  so only the pre-context prefix caches. Do not move RAG context ahead of the
  user query.
- The daily 06:00 0% request is the one-shot vault log-digest job, not a cache
  regression.

---

## Embedding memory cap (2026-09-17)

`bge-m3` carries `max_context_window: 2048` in `~/.omlx/model_settings.json`
(set live via `PUT /admin/api/models/bge-m3/settings {"max_context_window": 2048}`;
survives restarts — verified 2026-09-17 19:08 EDT). Why:

- The embedding forward pass materializes attention per input; buffers scale
  ~seq² × heads. At the model-native 8,194 tokens a full 32-input sub-batch
  (`scheduler.embedding_batch_size: 32`) needs ≈68 GB of attention
  (~2.14 GB per input), and even a 10-input mixed batch padded to 8,194 needs
  ~21 GB — unreachable on 32 GB.
- 2026-09-17: the Hermes vault re-index pushed pooled Metal buffers to 33 GB →
  hard pressure → bge-m3 evicted → `507 Cannot load bge-m3` (a reload would
  push past the 30 GB ceiling with the pinned 27B resident at 17.4 GB).
- With the 2,048 cap the worst-case 32-input batch peaks the pool at ~9 GB and
  drains; the enforcer's "deferring destructive enforcement" lets the in-flight
  batch finish. Verified: 4 × 32 inputs × ~4K tokens → all HTTP 200, no
  evictions, ~18 s/batch; a post-restart long input logs `max_length=2048`.

Consumers' chunks sit far under 2,048 tokens (vault ≤2,200 chars ≈ 700 tokens;
Open WebUI ~1K chars), so recall is unaffected. Clients can still override per
request with `max_length`.

Next levers if pressure returns: `scheduler.embedding_batch_size` 32 → 16/8
(halves/quarters the per-batch peak; costs throughput), or lower the cap.
Do not raise the memory ceiling — 30 GB is 93.75% of RAM.

---

## Tuning notes (2026-09-20)

Applied on top of the 2026-08-22 VLM swap. Baseline: 16.9 TG at short context
(no MTP), global samplers 1.0/0.95/0 (top_k off), template default `xhigh`
reasoning, TurboQuant off.

### Native MTP

`vlm_mtp_enabled: true` → `mtp_enabled: true` on the base model **and both
profiles** — profile model-specific fields override the base at engine
construction, so all three must agree or profile requests reload a non-MTP
variant. The engine auto-reloads on the next request. Measured 300-token
decode: 16.9 → 18.8 tok/s (+8–11%), accept 99.5–100%, ~3.5 tok/cycle, adaptive
depth 1–3. The gain is below the 20–30% seen on other chips because the 48
Gated DeltaNet layers serialise multi-token verify (a 4-token verify costs
~2.65x a single-token step). Community M1 Max rows at 8K report 22–24 TG.

### Reasoning effort

oMLX 0.6.4 forwards a top-level `reasoning_effort` into
`chat_template_kwargs`; the model template defaults to `xhigh` and accepts only
`xhigh`/`medium`/`low`. Forwarding is provable from `usage.prompt_tokens`: the
template injects an effort instruction for xhigh/low and none for medium
(83/41/71 tokens for the same prompt).

Thinking profile, routine itinerary prompt (max 3000): xhigh 2016 tok/116.8s,
medium 2014 tok/116.4s, low 1535 tok/89.9s. On a hard architecture prompt both
xhigh and medium hit a 4000-token budget before finishing, so medium is a
default, not a guarantee. Defaults: thinking profile `medium`, HA voice `low`.

### Samplers

Official Qwen presets as profile defaults with `force_sampling: false`, so
client values still win (HA temperature 0.6, Hermes auxiliary 0.1/0).
Tool-call smoke test after the change: clean `tool_calls`, correct JSON
arguments.

---

## Benchmarking checklist

Use when measuring any change on this box:

1. Name the exact model file and quant (oQ4e-fp16-mtp, not "4-bit").
2. Set reasoning effort explicitly and verify it is forwarded (compare
   `usage.prompt_tokens`; effort changes the rendered prompt).
3. Record the context length at measurement time, not the allocation.
4. Separate prefill, decode, TTFT, total wall time, and tokens generated.
5. Run MTP off and on with the same prompt/context; record acceptance rate
   (log: `MTP[n] … accept=…`).
6. Test at least two context depths (8K and 64K if that is the real workflow).
7. Verify multi-turn tool use, not just one-shot completion.
8. Repeat the task; single samples swing widely at temperature 1.0.
9. Watch memory pressure and swap (`vm_stat`, `sysctl vm.swapusage`); the
   prefill guard is state-dependent — restart the service for a clean pool.
10. Judge completed work per hour, not tokens per second in isolation.

---

## Verification commands

Quick health check from the Mac Studio over SSH:

```bash
# Service status:
brew services info omlx

# Process:
pgrep -fa "omlx serve"

# API:
curl -s http://localhost:8000/v1/models | python3 -m json.tool

# Admin UI reachable:
curl -sf http://localhost:8000/admin >/dev/null && echo "admin OK"

# RAM pressure:
vm_stat | head -5
sysctl vm.swapusage
```

From another LAN host (verifies firewall + binding):

```bash
curl -s http://<MAC_STUDIO_IP>:8000/v1/models | python3 -m json.tool
```

---

## Endpoint contract for clients

| Property | Value |
|---|---|
| Base URL | `http://<MAC_STUDIO_IP>:8000/v1` |
| API key | Inference: none (`allow_unauthenticated_inference: true`). Management/admin: `auth.api_key` from `~/.omlx/settings.json` (Bearer or `x-api-key`); dashboard login uses the same key |
| Endpoints | `/v1/chat/completions`, `/v1/completions`, `/v1/models`, `/v1/embeddings`, `/v1/rerank` |
| Model field | Use the model ID or profile name from `/v1/models` (not the on-disk path) |

---

## What lives where (quick reference)

| Concern | Where |
|---|---|
| oMLX binary | `$(brew --prefix)/bin/omlx` |
| oMLX venv Python | `$(brew --prefix)/opt/omlx/libexec/bin/python` (the actual listener) |
| Model dir | `/opt/models/` |
| oMLX settings | `~/.omlx/settings.json` |
| oMLX usage DB | `~/.omlx/usage.sqlite3` |
| Cache quarantine (deleted 2026-10-23) | `~/.omlx/cache-pruned-20261019` (no longer present) |
| oMLX logs | `~/.omlx/logs/server.log`, `$(brew --prefix)/var/log/omlx.log` |
| oMLX cache (optional SSD) | `~/.omlx/cache/` (if `--paged-ssd-cache-dir` enabled) |
| Repo | `~/Developer/omlx-headless/` (or wherever cloned) |
| Scripts | `scripts/install.sh`, `scripts/uninstall.sh`, `scripts/status.sh`, `scripts/cache-report.sh`, `scripts/update.sh` |
---

## Splash external engine (2026-12-28)

Primary `qwen4-35b-a3b-uncensored-oq3.5e` is served by the **Splash M1** external engine through oMLX 0.8.9, on **macOS 26.7.5 (25G450)** (Splash M1 binary needs macOS 26.4+; updated from 26.3 on 2026-12-28).

| Item | Value |
|---|---|
| Launcher | `/opt/homebrew/bin/splash-m1` (Splash 1.9.2-m1.1, `paperniuk/splash` release 1.9.2-m1.1, checksums verified) |
| Install dir | `~/Library/Application Support/Splash-M1/1.9.2-m1.1` (`install-m1.sh`; no GUI app) |
| Draft | `/opt/models/qwen4-35b-a3b-dflash2` (`incoai/Qwen4-35B-A3B-DFlash2`, helper, hidden from `/v1/models`) |
| Model setting | `external_engine: "splash"` on `qwen4-35b-a3b-uncensored-oq3.5e` (base + both profiles) |
| Global Splash | `splash_path=/opt/homebrew/bin/splash-m1`, `splash_kv_format=int8`, `splash_activations=bf16`, `splash_ssd_cache_gb=16`, `splash_ane_prefill=true`, `splash_max_concurrent_requests=4`, `splash_strict_thinking=true`, `splash_exact_cached_states=false` |
| Logs | `~/.omlx/logs/splash/omlx--qwen4-35b-a3b-uncensored-oq3.5e-*.log` + `~/.omlx/logs/server.log` |

Notes:

- Splash ignores the MLX-engine toggles while it serves this model (MTP, custom kernels, `activation_fp16_enabled`); leave them configured for rollback. DFlash2 replaces MTP.
- PLE table 12.8 GB streams from SSD (206 MiB row cache); routed experts 14.7 GB resident. oMLX counts 23.35 GB (Splash actual 21.74 GB) at 64K under the 30 GB ceiling; bge-m3 embeddings load alongside; no pressure/evictions, swap 0.
- Keep `int8` KV + `bf16` activations on M1 Max (`nvfp4` KV and `bf16` state regress per paperniuk #171). `splash_strict_thinking=true` avoids Qwen4 thinking-only stops (#157).
- `qwen4-35b-a3b-dflash2` is a helper draft (`is_helper: true`, `is_hidden: true`). Do not delete it or pick it as a client model.
- Load: 5.8 s weights + ~40 s warmup cold; ~9 s warm restart. Admin bench (2026-12-28, code_python, gen 128): 8K PP/TG 844.6/62.2; 32K 841.8/71.9; 64K 823.4/66.0 (TTFT 79.7 s). Prior MLX + custom kernels: 594.7/620.4/609.5 PP (64K TTFT 102.4 s), 72 TG.
- Rollback: `PUT /admin/api/models/qwen4-35b-a3b-uncensored-oq3.5e/settings {"external_engine": null}` then unload/reload (MLX path untouched). Optional: `uninstall-m1.sh` and remove the draft folder.
- macOS update note: headless `softwareupdate -i -R` needs volume-owner auth, and its restart/logout step (`SACLOStartLogoutWithOptions`) fails from an SSH session. Run inside the GUI session: `sudo launchctl asuser 501 /usr/sbin/softwareupdate -i "LABEL" -R --agree-to-license --user local-llm --stdinpass` with the password piped with NO trailing newline; it authenticates, logs out, installs and reboots.
- Do NOT `brew upgrade omlx` casually (wipes custom kernels); 0.8.9 already serves Splash.
