# Trigon — Session Start Primer

Use this file at the beginning of a new session to restore full context quickly.

---

## What Trigon is

A provider-agnostic, agent-flexible Docker container harness for LLM-assisted
development and automation. It generalises the existing `claude-in-container`
system (`/app`) along three axes:

| Axis | Flag | Default | Options (designed) |
|------|------|---------|-------------------|
| Provider | `--provider` | anthropic | deepseek, openrouter/MODEL, ollama:MODEL, openai/MODEL, bedrock/MODEL, litellm:FILE |
| Agent | `--agent` | claude-code | opencode |
| Mode | `--mode` | dev | security, data (planned) |

Each container run = one agent + one provider + one mode + optional prompt file.
**No internal orchestration.** Multi-step pipelines are external (shell, Makefile, CI).

---

## Key technical insight

Claude Code CLI respects `ANTHROPIC_BASE_URL` and `ANTHROPIC_MODEL` env vars.
Set them to any Anthropic-API-compatible endpoint and the CLI talks to that
provider instead. For non-compatible providers (Ollama, OpenAI format), a
LiteLLM sidecar container translates.

This means **provider switching requires zero changes to the agent** — only env
var injection in the launch script.

---

## Current state (as of 2026-12-17)

### RESUME POINT (2026-12-17): AgentSight spike done, branch `spike/agentsight`, not pushed

- **Branch state:** `spike/agentsight` holds the whole spike, committed and **not
  pushed**. No PR yet: ask the user before pushing or opening one. `master` is
  unchanged since the M7 merge. No AI-DLC cycle is active.
- **What exists** (all in `tests/spike/`, host-only, not part of Trigon itself):
  - `install-agentsight.sh`: installs the pinned AgentSight v1.0.36 (sha256-checked)
    to `/usr/local/bin`.
  - `agentsight-spike.sh`: the §7 spike, steps 1–8 plus 6b; `SPIKE_STEPS="…"` runs a
    subset.
  - `agentsight-watch.sh [NAME]`: watch one running Trigon session in AgentSight's
    local web UI (http://127.0.0.1:7395). `--serve DB` reopens a saved capture.
    **Untested on the host:** the user hasn't tried it yet.
  - `agentsight-runner.Dockerfile`: the Ubuntu 24.04 runner both scripts use on old
    hosts.
- **Results:** `docs/internal/agentsight-feasibility.md` §9 (three host runs, results
  tables), §9.4 (decision), §10 (directions A vs B).
  - **Decision:** tool-call logging stays in Trigon (direction A: parse `tool_use`
    from provider traffic in the `--audit` addon). AgentSight is related work and the
    planned in-guest observer for the microVM track (direction B, §6a).
  - **Why:**
    - Under `record`, same-image sessions leak plaintext into each other's capture
      (step 6). The leak is fixable: sslsniff's own `-p` isolates them (6b).
    - AgentSight's `tool_calls` keeps Claude Code's tool name but stores `{}` for the
      arguments. They exist only in the raw streamed responses, so we'd write the
      parser either way.
- **Host facts:**
  - The user's Docker host is Ubuntu 22.04 (glibc 2.35, kernel 6.8). The AgentSight
    release needs glibc ≥ 2.38 for its probes, so the scripts run it in a privileged
    24.04 container (chosen automatically).
  - `claude-code-dev` ships Claude Code as a native ELF (`claude.exe`, 2.1.283).
  - The host's own `claude` is old (1.0.93, nvm) and its OAuth login has expired.
    Spike step 1 needs `claude /login` on the host.
- **Open next steps (user to choose):**
  1. Try `agentsight-watch.sh` (hands-on look at what AgentSight sees).
  2. Draft upstream text for AgentSight (MIT): an issue/PR for an opt-in `record`
     option that keeps sslsniff's pid filter with `--binary-path` (a few lines in
     `build_ssl_args`, `collector/src/cmd_trace.rs`; upstream dropped it for Codex's
     helper processes), and an issue for empty `tool_calls.input_json` with Claude
     Code. Draft only; the user decides whether to post. A fork only as a short-term
     carrier.
  3. Design tool-call logging in the audit addon (direction A), likely as its own
     AI-DLC cycle.
  4. Kata probe (§6a step 2): does a plain Trigon `--audit` session run under Kata?
  5. Push the branch / open a PR for the spike (ask first).
- Not run: spike step 4 (OpenCode, needs `ANTHROPIC_API_KEY`) and the API-key
  variant of the secrets check. Neither would change the decision.

### Recent changes (2026-12-15) — M7 `--audit` merged to `master`; AI-DLC cycle closed

- **No active AI-DLC cycle.** M7 is merged (PR #4, #5) and live-verified
  (Batch 4 smoke 60/60). Carried-forward items are listed under "CYCLE
  CLOSED" in `docs/audit/aidlc-state.md`: Claude Code + `--air-gap`
  first-run screen, pinned-image maintenance, `.playwright-mcp/` in the
  project, the G6 allow-list.
- Also fixed in Batch 4: the LiteLLM sidecar (its 2026-12-13 image runs as
  uid 65532 and needs a master key; config was 0600 and keyed configs were
  invalid YAML; the agent no longer gets the upstream key) and pinned it by
  digest (see CLAUDE.md "Pinned images"); the Playwright MCP now runs
  `--isolated` (a stale profile lock broke every session after the first).
- Zero-egress under `--air-gap --audit` now means "nothing left the internal
  network" (user decision 2026-12-14): `audit_summary.py --air-gap` verifies
  that every connection and DNS answer is internal (the litellm hop is fine).
- D2 implemented: under `--audit-decrypt` a client refusing the CA used to
  leave no record and never recover; now the refusal is logged and that
  host:port passes through (or keeps failing with `--audit-decrypt-fail-closed`).
- `MITMPROXY_BASE` pinned by digest (mitmproxy 11.1.3 multi-arch index).

### Earlier (2026-11-17) — M7 `--audit` Batch 3 done, live-verified

- Batch 4 was next (before merge). Read the RESUME POINT at
  the top of `docs/audit/aidlc-state.md`. Batch 3 passed
  `tests/smoke/audit-batch3.sh` 40/40 (after one UDP fix) and the Batch 2
  regression; no `--air-gap` DNS leak on Docker 29.2.1.
- Batch 3: agent udp/tcp :53 to any address is REDIRECTed (nat insert ahead
  of Docker's `DOCKER_OUTPUT`) to a mitmproxy dns-mode listener on
  127.0.0.1:5353, which resolves via Docker's resolver itself; one chained
  `type: "dns"` record per query; the udp/53 ACCEPT is gone and agent packets
  to 127.0.0.11 are rejected (`blocked: dns`); the healthcheck
  (`compose/audit/healthcheck.py`) needs the addon to answer a sentinel TXT
  query, so DNS is never unaudited (fail closed); the summary counts DNS
  apart and lists every query name. The smoke script also checks whether
  `--air-gap` leaks DNS (internal-network forwarding): report only, ask
  before changing plain `--air-gap`.

### Earlier (2026-11-17) — M7 `--audit` Batch 2 done, live-verified

- Batch 2 passed the host smoke test `tests/smoke/audit-batch2.sh` 30/30 on
  2026-11-17.
- Batch 2: every agent TCP connection is redirected to mitmproxy whatever the
  port; UDP (incl. QUIC), ICMP and other protocols are REJECTed for the agent
  (udp/53 still allowed); IPv6 off via compose sysctls on `audit-gw` +
  ip6tables reject; `route_localnet` moved to sysctls; a `type: "blocked"`
  record with the REJECT counters ends each log; decrypt mode intercepts only
  :80/:443. `--help`/README/design say exactly that, DNS gap included.

### Earlier (2026-10-31 / 11-01) — M7 `--audit` Batch 1 done, live-verified

- Batch 1 passed the host smoke test `tests/smoke/audit-batch1.sh` 18/18
  on 2026-11-01 (needs Docker; one-time login into `~/.trigon-settings-smoke`).
- Three commits on `feature/audit-inception`:
  1a. `--audit` is refused with `--root` and when the host uid is 0, because the
      gateway exempts uid 0 from interception.
  1b. Every compose call now carries `-p trigon-<name>-<6 hex>`, and
      `compose down` runs at exit. Finalize moved into `cleanup`, which fixes
      log loss on a non-zero session exit.
  1c. D7: logs go to `${XDG_STATE_HOME:-~/.local/state}/trigon/audit/<project>/`
      (`TRIGON_AUDIT_DIR` overrides the root), which is on the G1 deny-list,
      ancestors included. Dir is 0700, files 0444. Schema v2 adds a sha256
      hash chain; the head is printed at session end, and
      `lib/audit_summary.py --verify LOG [HEAD]` re-checks a log
      (design §5.4 states what the chain does and doesn't prove).

### Ideas from the thesis (2026-11-03) — not planned work, for after the audit batches

- **Tool-call logging.** The thesis's LA1 pilot (`/app_2/pilot/RESULTS_2026-11-02.md`) finds that
  the room for a covert channel is in tool-call *arguments* (queries, file contents), which a
  destination-only log can't see. The model's tool calls travel in the provider response body;
  `--audit-decrypt` could read them but deliberately logs no bodies. Idea: log the parsed tool
  calls (name + arguments) from provider traffic only, in the same hash-chained log the agent
  can't reach. Needs a secrets/privacy design first.
- **Server-side tools bypass the egress log.** Claude Code's WebSearch appears to run on
  Anthropic's servers (verify), so its queries show up only as traffic to the provider.
- **Transcripts and hooks are agent-writable.** Claude Code transcripts (`/settings/.claude/projects/`)
  and hook config sit in the persistent settings dir the agent can modify, so neither is
  tamper-evident today.
- **AgentSight integration (2026-11-04)** — eBPF observer (MIT, `eunomia-bpf/agentsight`) that
  reads LLM traffic as plaintext at the TLS library and logs file/exec effects. It observes only
  (no containment), so it complements the gateway. Hypothesis: Trigon finishes the enforced
  gateway (Batches 2–4, G6) and delegates content and local-effects observation to AgentSight
  instead of building tool-call logging. Not decided; needs the host spike. Analysis + spike plan:
  `docs/internal/agentsight-feasibility.md`.
  **Long-term goal (adopted 2026-11-04, not scheduled):** containment + observability together:
  agent in a microVM (Kata/Firecracker), AgentSight inside the guest kernel (root only in the
  guest), events streamed out over vsock to the host's hash-chained log, gateway outside the VM.
  Would become a `--runtime runc|gvisor|kata` axis. See §6a of the feasibility doc.
- **`--mode lean`** (Lean 4 + mathlib + lean-lsp-mcp baked in). The manual route via `/settings`
  is in `/app_2/lean_trigon_setup.md`.


### Recent changes (2026-10-05) — M7 `--audit` completion plan agreed

- *(Batch 1 done 2026-11-01.)* The plan lives in `docs/audit/aidlc-state.md`
  ("COMPLETION PLAN"). Four batches: (1) `--audit`+`--root` guard (new hole:
  a root agent bypasses the redirect), per-session compose project name
  (concurrency), log moved to `~/.local/state/trigon/audit/<project>/` with a
  hash chain (issue 2, D7); (2) all-TCP redirect + REJECT everything else
  (UDP/QUIC/ICMP) + IPv6 off; (3) DNS logging (currently an unlogged channel);
  (4) live gates, digest pin, bats + shellcheck, PR.
- Decisions approved: log location (D7); blocking UDP/QUIC under `--audit`
  (Claude Code/OpenCode are TCP-only; Chromium falls back to TCP).

### Recent changes (2026-09-30) — M7 `--audit` empty-log bug fixed

- **Open issue 1 (log records nothing) is fixed and live-verified** (committed
  on `feature/audit-inception`): the addon never logged passed-through
  connections; iptables was fine. Details, caveats and two newly found gaps
  (ports other than 80/443 + UDP/IPv6 unlogged; concurrent `--audit` sessions
  share one gateway) are in `docs/audit/aidlc-state.md`.
- **Still open:** issue 2 (log lands in the agent-accessible `audit-log/`), the
  remaining M7 gates, digest pin, bats + shellcheck, PR.

### Recent changes (2026-08-15) — M7 `--audit` implemented (Construction complete)

- **The full-ceremony AI-DLC cycle for `--audit` ran to Construction.** All four
  gates approved (Requirements → Workflow Planning → Application Design → start
  Construction). `--audit` is **code-complete and host-verified** (bash -n,
  dry-run for every flag/guard/combo, 26 python tests incl. PBT green).
- **Design deliverable:** `docs/audit-design.md`. Plans + decisions D1–D6 in
  `docs/audit/inception/plans/`. Resume point + remaining work: **`docs/audit/aidlc-state.md`**.
- **Mechanism chosen (D1-A):** the agent shares the audit gateway's netns
  (`network_mode: "service:audit-gw"`); uid-owner iptables REDIRECT in the sidecar
  captures all agent egress while the agent keeps `cap_drop: ALL` — resolves the
  route-pinning crux without granting the agent NET_ADMIN.
- **Files:** `trigon-up.sh` (flags/guards/fragment/finalize/help),
  `compose/audit/{entrypoint.sh,audit_addon.py}`, `lib/audit_summary.py`,
  `tests/cli/audit.bats`, `tests/test_audit_summary.py`, README, `.gitignore`.
- **Live-tested 2026-08-15 (user has Docker); committed on `feature/audit-inception`.**
  Two live fixes landed: (#1) built a custom gateway image `trigon-audit-gw`
  (mitmproxy + iptables; stock image lacked iptables → exit 127); (#2) added
  `DAC_OVERRIDE` to the sidecar caps (cap_drop ALL had blocked root writing the
  host-owned log mount). Gateway now reaches Healthy and a full session runs.
- **TWO OPEN ISSUES (both resolved since: issue 1 on 2026-09-30, issue 2 by D7
  on 2026-10-31) (see `docs/audit/aidlc-state.md` OPEN ISSUES):**
  1. **Log records nothing** though egress worked — traffic is bypassing the
     interception. Prime suspects: iptables `nft`-vs-`legacy` backend mismatch
     (rules inert), or the addon emitting in `tcp_end` instead of `tls_clienthello`
     for passed-through flows. Debug with live `docker logs compose-audit-gw-1`.
  2. **Log lands in the agent-accessible project `audit-log/`** (copied there at
     session end) — a later agent session could tamper. Move the final artifact
     outside agent-mounted paths (not `~/.trigon-settings-*` either). Design TBD.
- Also pending (done in Batch 4, 2026-12-14): digest-pin `MITMPROXY_BASE`, run `bats`+shellcheck, then PR.

### Recent changes (2026-08-12) — M7 `--audit` AI-DLC cycle in progress

- **A full-ceremony AI-DLC cycle for the `--audit` feature is underway** on branch
  `feature/audit-inception` (uncommitted). All artifacts live under **`docs/audit/`**
  (not the default `aidlc-docs/`). To resume, read in this order:
  1. `docs/audit/aidlc-state.md` — **the resume point** (state, next action, locked decisions)
  2. `docs/audit/audit.md` — full timestamped audit trail of the cycle
  3. `docs/audit/inception/requirements/requirements.md` — the agreed requirements
  4. `docs/audit/inception/reverse-engineering/` — scoped RE artifacts
- **Where it's paused:** Inception → Requirements Analysis is complete; waiting at
  the **requirements approval gate**. Next: on approval, run **Workflow Planning**.
  Scope is **full implementation** (through Construction), producing `docs/audit-design.md`
  then code in `trigon-up.sh` + tests.
- **Key locked decisions:** enforced (unbypassable) gateway reusing the `--air-gap`
  internal-network topology; **destination-only logging by default** with an
  `--audit-decrypt` opt-in; completeness is a hard guarantee but decryption is
  cooperative/soft (do not call `--audit-decrypt` unbypassable); refuse `--audit`
  + `--playwright`; opt-in only; G6 allow-list enforcement deferred. VibePod
  verified as a cooperative + always-decrypt dev tool → Trigon is the inverse
  (enforced + destination-only = compliance artifact).

### Recent changes (2026-08-11)

- **Security-hardening branch concluded (parked).** The four quick-win controls
  (G1 mount deny-list, G7 runtime hardening + resource limits, G3 metadata guard)
  are merged to `master` (PR #3, `17b0b23`). **Still outstanding — deliberately
  parked** (no Docker in dev sessions): live-container verification of a real
  `--playwright-headless` run under `no-new-privileges`/`cap_drop: ALL`, and a
  `--root` run confirming `apt-get` works with the restored cap set. Remaining
  threat-model gaps (G4, G5, G8, G9, and `:ro` project mounts) stay proposed.
- **Focus shifted to M7 — the `--audit` network audit log** (with its G6 egress
  allow-list sibling). Entering an AI-DLC inception cycle for this feature.

### Recent changes (2026-07-06)

- **Threat-model quick wins implemented** (the four "highest-ROI" controls from
  `docs/threat-model.md` §5, statuses updated there):
  - **G1 mount deny-list** in `trigon-up.sh` — refuses `/`, `$HOME`, `/home`,
    `/etc`, `/root`, other system roots, credential dirs (`~/.ssh`, `~/.aws`,
    `~/.claude`, …) and `~/.trigon-settings*`; project paths are now
    symlink-resolved (`pwd -P`) before checking; `--allow-unsafe-mount`
    overrides with a warning.
  - **G7 runtime hardening** in `compose/base.yml` — `no-new-privileges` +
    `cap_drop: ALL` (security mode's `cap_add` and headless-Playwright
    `SYS_PTRACE` merge back on top); `--root` now adds back only the baseline
    file/uid caps via a generated fragment.
  - **G7 resource limits** — `pids_limit`/`mem_limit`/`cpus` in base.yml,
    driven by `TRIGON_PIDS_LIMIT`/`TRIGON_MEM_LIMIT`/`TRIGON_CPUS`
    (defaults 4096 / 8g / all host cores, exported by `trigon-up.sh`).
  - **G3 metadata guard** — `--playwright` warns loudly about host networking
    and refuses to launch when `169.254.169.254` answers a probe, unless
    `--allow-metadata`; probe overridable via `TRIGON_METADATA_PROBE` (tests).
  - New tests: `tests/cli/hardening.bats`. README gained a
    "Security defaults" section + two new flag rows.
  - **Not yet verified against live containers** (no Docker in the dev
    session): a real `--playwright-headless` run should confirm Chromium still
    launches under `no-new-privileges`/`cap_drop: ALL`, and a `--root` run
    should confirm `apt-get install` works with the restored cap set.

### Recent changes (2026-06-13)

- **Project renamed Triquetra → Trigon** (complete). Entrypoint is now `trigon-up.sh`
  (the transitional `triquetra-up.sh` symlink was removed 2026-06-13). Renamed across the board:
  compose service `trigon`, env vars `TRIGON_MODE` / `TRIGON_IMAGE` / `TRIGON_PROVIDER_*`,
  settings dir `~/.trigon-settings-<name>`, wrapper binary `trigon-wrapper`, and the four
  triquetra-named doc files. **Images must be rebuilt** to bake in `TRIGON_MODE`.
- **Claude Code version un-pegged** in `build.sh` / `agents/claude-code/Dockerfile`:
  defaults to npm `latest`; pin with `build.sh --claude-version X.Y.Z`.
- **AI-DLC workflow rules vendored** under `docs/aidlc/` (from `awslabs/aidlc-workflows`)
  as reference for larger features; `docs/aidlc/aws-aidlc-rules/core-workflow.md` is the entrypoint.
- **M6 pass 1 (pre-push hygiene) done 2026-06-13:** `LICENSE` added (Apache-2.0 — decided,
  README updated from MIT), `.gitignore` added, README accuracy pass (un-pegged version text,
  dir structure, `--playwright-headless` in flags table), planning docs moved to `docs/internal/`,
  `trigon-up.sh` gained `--help`/usage, Playwright `.mcp.json` now restored/removed on exit,
  VPN leftover removed from `agents/claude-code/wrapper.sh`.
- **M6 pass 2 (publication hygiene) done 2026-06-13 — repo now PUSHED and CI GREEN:**
  - Repo live at `github.com/trigon-is/trigon` (branch: `master`).
  - **README public-audience rewrite:** added Prerequisites, Authentication, Agents, and
    Project-status sections; three-axes framing moved to root README; `docs/README.md`
    reduced to a pure docs index; remote-Ollama SSH-tunnel guide relocated to `docs/providers.md`
    (and its stale `ollama.yml` example fixed). Badges: License, Status, live CI.
  - **CI:** `.github/workflows/ci.yml` — shellcheck (`--severity=warning`) + `bash -n` +
    `trigon-up.sh --help` on push/PR. First run was red; fixed SC2011/SC2155/SC2015 in
    `trigon-up.sh`; now green.
  - **`CONTRIBUTING.md`** added (mirrors the CI checks for local use).
  - **`docs/agents.md` accuracy sweep:** corrected image names (`claude-code-dev:latest`,
    `opencode-dev:latest`, not `trigon-*`), the OpenCode config path (`config.json` at
    `$XDG_CONFIG_HOME/opencode/`), the install method (official script, not
    `ghcr.io/anomalyco/opencode`), and removed a resolved "TBC" note.

### M0 — DONE (committed)

Repo bootstrapped at `/home/bergurth/projects/Trigon` (mount point inside the
container varies per session — check the volume list).
- Skeleton directories created: `agents/claude-code/`, `modes/{dev,security,data}/`, `compose/`, `providers/`
- Design docs moved to `docs/`
- Reference implementation files copied from `/app` into correct locations
- Root `README.md` written (quick-start, flags table, provider tier table, dir structure)
- GitHub remote: **not yet set up** (skipped at M0, can be done any time with `gh repo create`)

### M2 — DONE (committed, pre-testing)

`build.sh` and unified Dockerfile with `ARG MODE` fully implemented.

**Key implementation details:**
- `build.sh --agent claude-code [--mode dev|security]` — produces `claude-code-dev:latest` / `claude-code-security:latest`
- Single `agents/claude-code/Dockerfile` with multi-stage: `base → mode-{dev|security} → final`; `Dockerfile.security` deleted
- `modes/dev/packages.txt` + `requirements.txt` — apt/pip package lists for dev mode
- `modes/security/packages.txt` + `requirements.txt` — apt/pip package lists for security mode
- `agents/claude-code/wrapper.sh` generalised — injects `modes/{TRIGON_MODE}/context.md` into `/settings/.claude/CLAUDE.md` at container start (Claude Code reads this automatically as user-level CLAUDE.md); replaces hardcoded security-mode detection
- `modes/security/context.md` cleaned up — now contains only the raw prompt text for injection
- `TRIGON_IMAGE` set to `{agent}-{mode}:latest` in `trigon-up.sh`; `compose/security.yml` image override removed
- `--playwright-headless` implemented: writes `mcp-config-headless.json` (headless flag, internal Chromium), generates compose fragment with `ipc: host` + `SYS_PTRACE`; restricted to dev mode; incompatible with `--playwright`
- Playwright (headless) is installed in the dev image via `playwright install --with-deps chromium`; browsers at `/usr/local/playwright-browsers`

**Gate:** `./build.sh --mode dev` and `./build.sh --mode security` produce correctly-tagged images; both launch; `--playwright-headless` works with `--provider deepseek:smart`

### M1 — DONE (committed, pre-testing)

`trigon-up.sh` with `--provider` flag fully implemented.

**Key implementation details:**
- `--provider` parsing handles all forms: `deepseek:smart`, `openrouter/org/model`,
  `ollama:qwen2.5:7b`, `litellm:/path/config.yaml`, bare `anthropic`
- Provider YAML loaded via **embedded Python3** — no yq, no PyYAML dep
- Tier-1 (`anthropic-compat`): injects `ANTHROPIC_BASE_URL` + `ANTHROPIC_MODEL` only; no extra container
- Tier-2 (`litellm-proxy`): generates litellm config YAML at runtime into temp file;
  generates a compose fragment dynamically (not a static file); cleans up on exit
- `requires[]` guard: fails immediately if a required env var is missing on the host
- `--api` flag is **provider-aware**: reads `api_key_env` from the YAML, tries env var
  then falls back to `~/.{provider}_api_key` file (e.g. `~/.deepseek_api_key`)
- `ANTHROPIC_MODEL` only injected when user explicitly specifies a model (avoids
  overriding Claude Code's default for `--provider anthropic`)
- Litellm-proxy gets a dummy `ANTHROPIC_API_KEY=sk-litellm-passthrough` so Claude
  Code's auth check passes against the local sidecar *(superseded 2026-12-15: the
  agent gets a per-session `LITELLM_MASTER_KEY`; the upstream key stays in the sidecar)*
- `--security` flag still works as a backward-compat alias for `--mode security`
- Playwright: now a dynamically generated compose fragment with `network_mode: host`
  (replaces the old sed hack on compose.yml); incompatible with litellm (detected + errored)
- `--playwright-headless` parsed but stubbed with warning (M2) — headless Chromium inside the
  container; no `network_mode: host` needed, compatible with all providers including tier-2
- `--air-gap` implemented (M3): `internal: true` Docker network isolates agent; LiteLLM retains host access; Claude Code itself requires `api.anthropic.com` for auth so full air-gap breaks it — true offline use requires OpenCode (M5)
- Settings dir renamed: `~/.trigon-settings-<name>` (was `~/.claude-settings-<name>`)
- `COMPOSE_CMD` is now a bash array — no more word-split issue with `docker compose`

**New/updated compose files:**
- `compose/base.yml`: service renamed `trigon`; image `${TRIGON_IMAGE:-claude-code-env}`;
  `network_mode: bridge` removed (default compose network handles NAT + inter-container DNS)
- `compose/security.yml`: security mode fragment (image override, GOPATH/PATH, results/wordlists
  volumes, NET_RAW + NET_ADMIN caps)
- `compose/litellm.yml`: reference template (script generates equivalent at runtime)

**Gate status:** M1 implementation complete. **Not yet tested end-to-end.**
Next action: run `./trigon-up.sh ~/project --provider deepseek --api --prompt-file scout.md`
with `DEEPSEEK_API_KEY` set to verify the M1 gate.

### What still exists and works unchanged

- `/app` — the original working `claude-in-container` harness
  - Still fully functional; `claude-up.sh` continues to work as-is
  - Reference for Dockerfiles and compose patterns

---

## Design decisions made (all sessions to date)

1. **Per-session provider switching** (not within-session routing). Each container
   run specifies one provider. Hybrid pipelines = multiple container runs chained
   externally.

2. **Not married to Claude Code** — open to OpenCode or other agents. Claude Code
   is the default/reference implementation.

3. **Local model support is first-class** — cost, privacy (air-gap with `--air-gap`),
   and academic experimentation.

4. **Publishable project standard** — clean architecture, proper docs, extensible
   provider/agent/mode system.

5. **LiteLLM sidecar** is the provider translation layer for non-Anthropic-compatible
   providers. Optional (only starts when needed). Config is **generated at runtime**
   into a temp file — not maintained as a static YAML in the repo.

6. **Single repo** — `/home/bergurth/projects/Trigon` is the Trigon repo.
   The original plan to clone `/app` was superseded; the repo was started fresh
   (design docs existed first). `/app` git history lives at
   `github.com/Bergurth/claude-in-container` and can be referenced there.

7. **Target audience**: personal use + JSP V2/V3 production pipeline. Open-source
   publication is a goal but not a blocker on early milestones.

8. **OpenCode agent**: parallel spike (doesn't block M1–M4 critical path).

9. **Provider YAML schema**: fully resolved (see `providers/schema.md`).
   - Six core fields: `type`, `base_url`, `default_model`, `model_map`, `api_key_env`, `requires`
   - Two litellm-proxy fields: `litellm_model_prefix`, `litellm_api_base`
   - `--api` flag is provider-aware: reads `api_key_env` from the YAML
   - Parsing: `openrouter/`, `bedrock/`, `openai/` split on first `/`; all others split on first `:`

10. **VibePod awareness**: VibePod (open-source, March 2026) is the closest existing tool —
    runs multiple agents in Docker with zero config. Trigon's differentiation:
    provider switching *within* Claude Code (the ANTHROPIC_BASE_URL trick), security
    mode as a domain toolset, and personal pipeline integration. OpenCode natively
    supports 75+ providers, making it the long-term answer for the "any provider" use
    case (which is why M5/OpenCode agent remains on the roadmap).

---

## Implementation milestones

Full detail, gate conditions, bugs found, and open items per milestone:
→ **[`docs/v1_milestones_roadmap.md`](v1_milestones_roadmap.md)**

Current status summary:

| Milestone | Title | Status |
|-----------|-------|--------|
| M0 | Repository bootstrap | ✅ Done |
| M1 | `trigon-up.sh` with `--provider` | ✅ Done (tested 2026-06-06) |
| M2 | Mode-aware build + `--playwright-headless` | ✅ Done (pre-testing) |
| M3 | `--air-gap` network isolation | ✅ Done (Claude Code limitation noted) |
| M4 | Data mode (LaTeX) | ⏸ Deferred |
| M5 | OpenCode agent | ✅ Done (basic launch confirmed 2026-06-10, further testing indicated) |
| M6 | Publication prep | 🔶 In progress (hygiene + docs + CI done; benchmarks + `v0.1.0` tag remain) |
| M7 | Network audit log (`--audit`) | ✅ Done (merged 2026-12-15, PR #4; live-verified) |

---

### M5 — OpenCode agent (implementation notes, 2026-06-10)

All code implemented; gate test (`--agent opencode --prompt-file` exits cleanly)
in progress. Key decisions made:

- **Install method:** official install script (`curl https://opencode.ai/install | bash`)
  installs to `/root/.opencode/bin/`; binary copied to `/usr/local/bin/opencode`
  at build time (symlink fails — `/root/` is `700`, non-root runtime user can't traverse)
- **Settings persistence:** base.yml already sets `XDG_CONFIG_HOME=/settings/config`
  and `XDG_DATA_HOME=/settings/data`; OpenCode uses these automatically — no extra
  volume mounts needed
- **Provider config:** `agents/opencode/wrapper.sh` reads `TRIGON_PROVIDER_TYPE`
  (injected by `trigon-up.sh`) and generates `$XDG_CONFIG_HOME/opencode/config.json`
  at container startup for non-direct providers; pure Anthropic needs no config file
- **Pipeline mode:** wrapper handles via `PROMPT_FILE` env var →
  `opencode --no-tui --message "$(cat $PROMPT_FILE)"`; CMD is never overridden
- **`TRIGON_PROVIDER_TYPE` / `TRIGON_PROVIDER_MODEL`:** now injected for all agents,
  not just opencode

**Files added:**
- `agents/opencode/Dockerfile`
- `agents/opencode/wrapper.sh`
- `agents/opencode/provider-map.yml`

**Files changed:**
- `build.sh` — opencode valid agent; `--opencode-version` flag
- `trigon-up.sh` — agent validation unblocked; TRIGON_* env injection;
  auth guard scoped to claude-code; launch block branches on agent

---

## Open questions (still unresolved)

- **M5 further testing** — basic launch confirmed; pipeline mode (`--prompt-file`),
  litellm-proxy providers, and `--air-gap` not yet tested end-to-end
- **M1 gate test** — `--provider deepseek` not yet run against a real JSP scout prompt
- **Build strategy** — one fat image per agent+mode vs. layered base images
  (current plan: one image per combination; revisit if CI caching becomes painful)
- **GitHub remote** — DONE. Repo pushed to `github.com/trigon-is/trigon`
  (branch `master`); CI green.

---

## Next session — start here (M6 remainder)

Repo is pushed and CI is green. Remaining M6 work, in suggested order:

1. **Benchmark suite** (the big item — well-suited to the vendored AI-DLC workflow):
   - `benchmarks/tasks/dev/` — 5 task prompt files + `verify-XX.sh` scripts
   - `benchmarks/tasks/security/` — 5 task prompt files (human-scored for v1)
   - `benchmarks/run.sh` — runner: launches `trigon-up.sh` per task, calls the
     verify script, writes a results CSV
   - `benchmarks/results/README.md` — generated leaderboard summary
   - Baseline run across bundled providers; commit results
   - **Design decisions to settle first:** scoring method, which providers form the
     baseline, how the runner invokes `trigon-up.sh` (pipeline mode + `--max-budget`)
2. **Tag `v0.1.0`** once benchmarks land.

Loose ends / not blocking:
- M5 further testing (pipeline mode, litellm-proxy, `--air-gap` end-to-end)
- M1 gate test (`--provider deepseek` against a real JSP scout prompt)
- Consider renaming branch `master` → `main` (GitHub default) before more contributors arrive

---

## How to orient a new session

Read this file, then check git log to see what's landed since this was written:
```bash
git -C /home/bergurth/projects/Trigon log --oneline
```

Key files to read depending on the task:
- `trigon-up.sh` — the main script (M1 implemented here)
- `providers/schema.md` — provider YAML spec
- `compose/base.yml`, `compose/security.yml`, `compose/litellm.yml` — compose fragments
- `docs/trigon-architecture.md` — internal design

---

## Quick reference: file map

```
/home/bergurth/projects/Trigon/       (mount point varies per session)
  trigon-up.sh                        main entrypoint
  build.sh                            builds {agent}-{mode}:latest images
  README.md                           project overview + quick-start
  LICENSE                             Apache-2.0
  .gitignore                          runtime artifacts (.mcp.json, security-results/ ...)

  agents/claude-code/
    Dockerfile                        multi-stage: base → mode-{dev|security} → final
    wrapper.sh                        mode context injection into ~/.claude/CLAUDE.md
  agents/opencode/
    Dockerfile / wrapper.sh           M5 — provider config generated at startup
    provider-map.yml

  modes/
    dev/packages.txt + requirements.txt
    security/context.md + packages.txt + requirements.txt
    data/.gitkeep                     placeholder (M4, deferred)

  compose/
    base.yml                          base service definition (service: trigon)
    security.yml                      security mode fragment
    litellm.yml                       litellm sidecar reference template
    mcp-config-template.json          Playwright MCP (host Chrome)
    mcp-config-headless.json          Playwright MCP (in-container Chromium)

  providers/
    schema.md                         canonical field reference
    anthropic.yml                     direct (no redirect)
    deepseek.yml                      anthropic-compat (tier 1)
    openrouter.yml                    anthropic-compat (tier 1)
    ollama.yml                        litellm-proxy (tier 2, local)
    openai.yml / bedrock.yml          litellm-proxy (tier 2)
    spark-qwen3.yml / spark-foundationsec.yml   remote Ollama via SSH tunnel
    custom-example.yml                template for user-defined providers

  docs/
    session-start.md                  this file
    v1_milestones_roadmap.md          milestone detail + gates
    trigon-architecture.md            internal design
    providers.md / agents.md / modes.md / pipelines.md
    aidlc/                            vendored AI-DLC workflow rules
    internal/                         planning & strategy docs (not user-facing)
```
