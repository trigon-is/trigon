# Trigon

[![CI](https://github.com/trigon-is/trigon/actions/workflows/ci.yml/badge.svg)](https://github.com/trigon-is/trigon/actions/workflows/ci.yml) ![License](https://img.shields.io/badge/license-Apache--2.0-blue) ![Status](https://img.shields.io/badge/status-v0.x%20pre--release-orange)

A provider-agnostic, agent-flexible Docker container harness for LLM-assisted development and automation.

Each invocation is one self-contained unit — **agent + provider + mode → one container run → output / exit**. There is no internal orchestration; multi-step pipelines are built externally in shell, Makefiles, or CI.

```bash
./trigon-up.sh [PROJECT_PATH ...] [FLAGS]
```

---

## Why Trigon

Trigon aims to be a tool for flexible, safe, responsible, and effective AI
infrastructure and development, for individuals and organizations.

Trigon is an open-source Docker harness that launches AI coding agents — Claude Code,
OpenCode, and others, sandboxed in isolated containers, and pointed at any LLM backend, featuring custom toolsets and prompts.

When using Claude Code's CLI, Trigon takes advantage of Claude Code honouring the `ANTHROPIC_BASE_URL` and `ANTHROPIC_MODEL` environment variables. Point them at any Anthropic-compatible endpoint and the same agent talks to a different model — no code changes. Trigon builds on that one insight and generalises it along three independent axes:

| Axis | Flag | What it selects | Default |
|------|------|-----------------|---------|
| **Provider** | `--provider` | Which LLM backend answers requests | `anthropic` |
| **Agent** | `--agent` | Which coding agent runs in the container | `claude-code` |
| **Mode** | `--mode` | Which domain toolset is installed | `dev` |

These compose freely: any provider, with any agent, in any mode. Providers that don't speak the Anthropic format are handled transparently by a LiteLLM sidecar (see [Providers](#providers)).

---

## Prerequisites

- **Docker** with the **Compose v2** plugin (`docker compose`); `docker-compose` v1 also works
- **bash** 4+ recommended. The script avoids bash-4-only features, so macOS's stock bash 3.2 also works.
- **python3** on the host (used by the helper scripts in [`lib/`](lib/) for provider-YAML parsing and MCP config merging — standard library only, no `pip` packages needed)
- An account or API key for whichever provider you use (see [Authentication](#authentication))

**Platforms:**

- **Linux** — the reference platform, tested on Ubuntu.
- **macOS** — supported; BSD-userland portability fixes are applied (e.g. `mktemp`). Note: `--air-gap` and remote-Ollama networking rely on Linux Docker bridge behaviour and are untested on macOS.
- **Windows** — via **WSL2**, which is a real Linux environment and the closest to native; run Trigon from inside the WSL2 distro, not from native Windows.

---

## Quick start

```bash
# 1. Build the agent image once (Claude Code, dev mode)
./build.sh

# 2. Launch an interactive session against your project
./trigon-up.sh ~/my-project
```

On first launch with the default `anthropic` provider, Claude Code prompts you to log in (`/login`). That session is saved (see [Settings persistence](#settings-persistence)), so it's a one-time step per container name.

More examples:

```bash
# DeepSeek for cost-sensitive tasks (Anthropic-compatible, no proxy)
./trigon-up.sh ~/my-project --provider deepseek --api

# Local model, air-gapped (LiteLLM sidecar translates to Ollama)
./trigon-up.sh ~/my-project --provider ollama:qwen2.5 --air-gap

# Security audit (nmap, gobuster, nuclei, Go tools baked in)
./trigon-up.sh ~/my-project --mode security

# Non-interactive pipeline run
./trigon-up.sh ~/my-project --prompt-file scout.md --provider deepseek --api
```

Run `./trigon-up.sh --help` for the full flag reference.

---

## Flags

| Flag | Default | Description |
|------|---------|-------------|
| `--provider NAME` | `anthropic` | Model provider. See [Providers](#providers) and [docs/providers.md](docs/providers.md) |
| `--agent NAME` | `claude-code` | Agent frontend (`claude-code`, `opencode`). See [Agents](#agents) |
| `--mode NAME` | `dev` | Domain toolset (`dev`, `security`). See [Modes](#modes) |
| `--name NAME` | `trigon-<agent>` | Container name; also keys the settings persistence directory |
| `--api` | off | Inject the provider's API key (`~/.anthropic_api_key` or `~/.{provider}_api_key`, or the env var named in the provider YAML) |
| `--yolo` | off | Skip agent permission prompts (`--dangerously-skip-permissions`; claude-code only) |
| `--root` | off | Run the container as root |
| `--playwright` | off | Playwright MCP via host Chrome on `localhost:9222` (host networking) |
| `--playwright-headless` | off | Playwright MCP with headless Chromium inside the container — no host Chrome, works with all providers |
| `--mcp NAME=URL` | — | Attach an external HTTP MCP server (repeatable). Merged into the project `.mcp.json` and restored on exit; a host-gateway route makes a server on the host reachable at `host.docker.internal`. Coexists with `--playwright`/`--playwright-headless`. See [docs/mcp.md](docs/mcp.md). |
| `--mcp-key VALUE` | — | Bearer token for `--mcp` servers, sent as `Authorization: Bearer VALUE`. Passed via env so the secret is never written into `.mcp.json`. |
| `--air-gap` | off | Block all outbound internet from the agent container. Requires a local provider (e.g. `--provider ollama:MODEL`); the LiteLLM sidecar retains host access for model calls. Incompatible with `--mcp` (host access is blocked). |
| `--audit` | off | Send agent egress through an enforced audit gateway the agent can't bypass: every outbound TCP connection is logged by destination and every DNS query by name to `~/.local/state/trigon/audit/<project>/` (hash-chained, outside the project); UDP (incl. QUIC), ICMP and IPv6 are refused. Destination-only depth by default. Opt-in; incompatible with `--playwright` and `--root`, and refused when run as root. See [Network audit log](#network-audit-log) |
| `--audit-decrypt` | off | Additionally MITM-decrypt flows whose TLS client trusts the injected session CA (honest flows) for method/path/status. Not an anti-exfil control. Requires `--audit` |
| `--audit-decrypt-fail-closed` | off | On decrypt refusal (cert pinning), keep refusing that host instead of passing its later connections through opaque (default). Every refusal is logged either way. Requires `--audit-decrypt` |
| `--audit-allow-degraded` | off | Fail-open: launch even if the audit gateway is unhealthy (default is fail-closed). Requires `--audit` |
| `--allow-unsafe-mount` | off | Override the mount deny-list and mount a sensitive path (`/`, `$HOME`, `/etc`, `~/.ssh`, …) anyway. See [Security defaults](#security-defaults) |
| `--allow-metadata` | off | Proceed with `--playwright` even when the cloud metadata service (`169.254.169.254`) is reachable from the host |
| `--prompt-file PATH` | — | Non-interactive: pass prompt content, run, and exit on completion |
| `--max-budget USD` | — | Cap API spend for pipeline runs (claude-code only) |
| `--security` | — | Alias for `--mode security` (backward compat) |
| `--dry-run` | off | Resolve the provider, assemble compose files and env, print the command that would run, then exit — no container is started. Handy for debugging and used by the test suite |
| `-h`, `--help` | — | Show usage and exit |

Multiple project directories can be passed as positional arguments (up to 32). The first mounts to `/app`, subsequent ones to `/app_2`, `/app_3`, … in order. Only the directories given are mounted.

---

## Authentication

How the agent authenticates depends on the provider.

**Anthropic (default) — two options:**

- **Subscription (OAuth):** launch normally and run `/login` inside Claude Code. The OAuth token is stored in the settings directory and reused on every later run with the same `--name`.
- **API key:** pass `--api` to inject `ANTHROPIC_API_KEY` from your environment, or from `~/.anthropic_api_key` if the env var is unset. Billed per token.

**Third-party providers** always require an API key. Either export the provider's env var (e.g. `export DEEPSEEK_API_KEY=...`) or place it in `~/.{provider}_api_key` and pass `--api`. The exact env var name is declared in each `providers/*.yml`. Local providers (`ollama:*`) need no key.

> **Note:** don't mix an OAuth login and an injected API key in the same settings directory — Claude Code treats that as an auth conflict. Use a fresh `--name` to keep API-key runs separate from your logged-in session. `trigon-up.sh` warns when it detects this.

---

## Building images

```bash
./build.sh                                   # claude-code, dev mode (default)
./build.sh --mode security                   # claude-code, security mode
./build.sh --agent opencode                  # opencode, dev mode
```

Each `(agent, mode)` pair produces its own tagged image, e.g. `claude-code-dev:latest`, `claude-code-security:latest`.

The Claude Code CLI version defaults to npm `latest`. Pin a specific version if `latest` introduces a regression mid-project:

```bash
./build.sh --claude-version 2.1.144
./build.sh --agent opencode --opencode-version 0.x.y
```

---

## Providers

Trigon resolves providers in two tiers.

**Tier 1 — direct (no proxy, zero overhead).** Providers that speak the Anthropic Messages API natively. `ANTHROPIC_BASE_URL` and `ANTHROPIC_MODEL` are set; no extra containers.

| Provider | Example |
|----------|---------|
| `anthropic` | default |
| `deepseek` | `--provider deepseek` |
| `openrouter/MODEL` | `--provider openrouter/anthropic/claude-sonnet-4-5` |

**Tier 2 — LiteLLM sidecar.** Providers that need format translation. A LiteLLM container starts alongside the agent and exposes an Anthropic-compatible endpoint; the agent sees no difference.

| Provider | Example |
|----------|---------|
| `ollama:MODEL` | `--provider ollama:qwen2.5` |
| `openai/MODEL` | `--provider openai/gpt-4o` |
| `bedrock/MODEL` | `--provider bedrock/anthropic.claude-3-5-sonnet` |
| `litellm:CONFIG` | `--provider litellm:./my-config.yaml` (escape hatch) |

Provider config lives in `providers/*.yml`. For the full per-provider reference, model aliases (`fast`/`smart`/`reason`), privacy notes, **running Ollama on a remote machine over an SSH tunnel**, and how to add a provider, see **[docs/providers.md](docs/providers.md)** and the [schema spec](providers/schema.md).

---

## Agents

The `--agent` flag selects the coding agent that runs in the container. The provider is separate — it's the LLM the agent queries.

- **`claude-code`** (default) — Anthropic's Claude Code CLI. Mature tool-use loop, `CLAUDE.md` project context, MCP support, session persistence. Works with every provider tier.
- **`opencode`** — the open-source [OpenCode](https://opencode.ai) agent, with native multi-provider support. **Current limitations in Trigon:** dev mode only (no `--mode security`); `--yolo` and `--max-budget` have no effect (no equivalent flags).

Both agents support non-interactive `--prompt-file` pipeline mode. See **[docs/agents.md](docs/agents.md)** for the full comparison and how to add an agent.

---

## Modes

| Mode | Tools | Use case |
|------|-------|---------|
| `dev` | Python, Node, git, standard build tools | Software development |
| `security` | nmap, gobuster, nuclei, ffuf, Go tools | Pentesting, security audits |
| `data` *(planned — not yet implemented)* | pandas, numpy, LaTeX/xelatex, dbt | Data analysis, report generation |

See **[docs/modes.md](docs/modes.md)** for what each mode installs and how to add one.

---

## Security defaults

Trigon treats the container as untrusted (see [docs/threat-model.md](docs/threat-model.md)). Out of the box:

- **Non-root** — the container process runs as your UID/GID (`--root` opts out, restoring only the baseline file/uid capabilities dpkg/npm need).
- **All capabilities dropped, no privilege escalation** — `cap_drop: ALL` + `no-new-privileges`; modes/flags add back only what they need (security mode: `NET_RAW`/`NET_ADMIN`; `--playwright-headless`: `SYS_PTRACE`).
- **Resource limits** — defaults of 4096 pids / 8 GB RAM / all host cores; override per run with `TRIGON_PIDS_LIMIT`, `TRIGON_MEM_LIMIT`, `TRIGON_CPUS`.
- **Mount deny-list** — refuses to mount `/`, `$HOME`, `/etc`, `/root`, credential directories (`~/.ssh`, `~/.aws`, `~/.claude`, …) and Trigon settings dirs; symlinks are resolved first. `--allow-unsafe-mount` overrides.
- **Cloud metadata guard** — `--playwright` (host networking) refuses to launch when `169.254.169.254` is reachable, so a prompt-injected agent can't grab instance credentials on a cloud VM. `--allow-metadata` overrides.

No Docker socket is ever mounted, and there is no `privileged` mode.

---

## Network audit log

`--audit` records **where the agent's traffic went** — a complete, tamper-resistant
egress log for a container session. It is opt-in and changes nothing for runs that
don't request it.

```bash
# Log every outbound destination (SNI/host + bytes), no decryption:
./trigon-up.sh ~/my-project --audit

# Also capture method/path/status for honest (CA-accepting) flows:
./trigon-up.sh ~/my-project --audit --audit-decrypt
```

Two independent guarantees:

- **Completeness (enforced, unbypassable).** The agent shares the audit
  gateway's network namespace, so the gateway's rules decide what leaves, even if
  the agent ignores proxy settings or is actively hostile:
  - every outbound **TCP** connection, on any port, is redirected to a mitmproxy
    sidecar and logged by destination;
  - **UDP** (including QUIC/HTTP-3), **ICMP**, **IPv6** and every other protocol
    are refused, and the refused packets are counted in the log. REJECT rather
    than DROP, so clients fall back to TCP at once (Chromium's QUIC does);
    UDP tools such as VPNs, NTP clients, mosh or `nmap -sU` stop working;
  - every **DNS** query (UDP or TCP port 53, to any resolver, including
    Docker's built-in one) is answered by the gateway and logged by name, type
    and answer. Query names can carry data, so the summary lists every one. A
    query aimed at an outside resolver (`dig @1.1.1.1`) is answered by the
    gateway too and never reaches that resolver. DNS-over-HTTPS/TLS is ordinary
    TCP: logged by destination (e.g. `dns.google:443`), names not visible.

  `NET_ADMIN` is scoped to the sidecar only; the agent keeps `cap_drop: ALL`.
- **Depth (opt-in, cooperative).** `--audit-decrypt` MITM-decrypts flows whose TLS
  client trusts the injected session CA — i.e. *honest* flows — for path/header/
  status detail (secrets and bodies are never written). A pinned or hostile flow
  can't be decrypted, but is **still logged by destination**, so completeness holds:
  the refused handshake is logged, and that host:port is passed through opaque
  from then on (the client's first connection fails; a retry works), unless
  `--audit-decrypt-fail-closed` is set.
  `--audit-decrypt` is therefore **not** an anti-exfil control — only completeness
  (with `--air-gap`, or the future egress allow-list) is.

Output lands **outside the project**, in
`${XDG_STATE_HOME:-~/.local/state}/trigon/audit/<project>/` (set `TRIGON_AUDIT_DIR`
to move the root). It holds a JSON Lines log plus a human-readable summary
(hash-chain status, unique destinations, byte totals, decrypted-vs-metadata
counts, DNS query names, packets refused by protocol). During the session the sidecar writes the log where the agent cannot
reach it. Afterwards it sits in a directory on the mount deny-list (directory
0700, files 0444), so no later session's agent can mount it either.

Every record carries the sha256 of the line before it, and at session end Trigon
prints the chain's **head hash**. Keep that hash somewhere outside the audit
directory; you can then check later that the log is unchanged:

```bash
python3 lib/audit_summary.py --verify ~/.local/state/trigon/audit/<project>/session-….jsonl <head>
```

The chain alone catches edits, deletions and reordering. Lines cut off the end,
or a log rewritten wholesale, are caught only against the recorded head. The
chain is tamper-evident, not a signature (see
[design §5.4](docs/audit-design.md)).

`--audit` fails closed if the gateway can't start (`--audit-allow-degraded` opts
into fail-open). It refuses to combine with `--playwright` (host networking is
unobservable) or `--root`, and refuses to run as the root user: the gateway
exempts uid 0 from interception, so a root agent would go unlogged.
`--air-gap --audit` produces a zero-egress proof: the summary states
"Zero-egress (air-gapped): verified" when every connection (e.g. to the litellm
sidecar) went to an internal address and no DNS query was answered with a
public one, and lists whatever broke that otherwise.

Design and rationale: **[docs/audit-design.md](docs/audit-design.md)** and the
conceptual primer **[docs/audit-concepts.md](docs/audit-concepts.md)**.

The gateway runs a purpose-built image (mitmproxy + iptables) — build it once with
`./build.sh --audit-gateway`; `--audit` fails closed if it is missing.

> **Status:** shipped behind `--dry-run`-tested wiring; the enforced-routing and
> decrypt paths are undergoing live-container verification, consistent with the
> other runtime-hardening controls.

## Settings persistence

Each named container (`--name`) gets its own settings directory on the host at `~/.trigon-settings-<name>`. It holds Claude Code's OAuth token, conversation history, and configuration, and persists across container runs — which is what makes login a one-time step per name.

---

## Project status

Trigon is **pre-release (v0.x)**. The core `claude-code + anthropic + dev/security` path is the stable reference; everything else layers on without breaking it.

| Milestone | Scope | Status |
|-----------|-------|--------|
| M0 | Repository bootstrap | ✅ Done |
| M1 | `--provider` switching (tier 1 + tier 2) | ✅ Done |
| M2 | Mode-aware build + `--playwright-headless` | ✅ Done |
| M3 | `--air-gap` network isolation | ✅ Done |
| M4 | Data mode (LaTeX) | ⏸ Deferred |
| M5 | OpenCode agent | ✅ Basic (further testing in progress) |
| M6 | Publication prep (docs, CI, benchmarks) | 🔲 In progress |
| M7 | Network audit log (`--audit`) | 🔶 Implemented (live-container verification pending) |

Full detail and gate conditions: [docs/v1_milestones_roadmap.md](docs/v1_milestones_roadmap.md).

---

## Directory structure

```
trigon/
├── trigon-up.sh             # main entrypoint
├── build.sh                 # build agent images
│
├── lib/                     # host-side helper scripts (python3, stdlib only)
│   ├── parse_provider.py    # provider YAML → shell vars
│   └── merge_mcp.py         # merge --mcp servers into .mcp.json
│
├── agents/
│   ├── claude-code/
│   │   ├── Dockerfile       # multi-stage: base → mode-{dev|security} → final
│   │   └── wrapper.sh       # mode-context-injecting entrypoint
│   └── opencode/
│       ├── Dockerfile
│       ├── wrapper.sh       # provider-config-generating entrypoint
│       └── provider-map.yml
│
├── modes/                   # per-mode package lists + context prompts
│   ├── dev/                 # packages.txt, requirements.txt
│   ├── security/            # + context.md (security tools prompt)
│   └── data/                # placeholder (planned)
│
├── providers/               # provider YAML configs
│   ├── schema.md
│   ├── anthropic.yml
│   ├── deepseek.yml
│   ├── openrouter.yml
│   ├── ollama.yml
│   ├── openai.yml
│   ├── bedrock.yml
│   └── custom-example.yml
│
├── compose/
│   ├── base.yml                  # shared service definition
│   ├── security.yml              # security mode fragment
│   ├── litellm.yml               # LiteLLM sidecar reference template
│   ├── mcp-config-template.json  # Playwright MCP (host Chrome)
│   ├── mcp-config-headless.json  # Playwright MCP (in-container Chromium)
│   └── audit/                    # --audit gateway assets (entrypoint + mitmproxy addon)
│   # litellm / playwright / air-gap / audit fragments are generated at runtime
│
└── docs/
    ├── providers.md
    ├── agents.md
    ├── modes.md
    ├── mcp.md               # external --mcp HTTP servers
    ├── pipelines.md
    ├── trigon-architecture.md
    └── internal/            # planning & strategy docs (not user-facing)
```

---

## Origin

Trigon generalises [claude-in-container](https://github.com/Bergurth/claude-in-container) along three axes: provider, agent, and mode. The working `claude-code + anthropic + dev/security` implementation is the reference; the rest of the system layers on top without breaking it.

---

## License

Apache-2.0 — see [LICENSE](LICENSE).
