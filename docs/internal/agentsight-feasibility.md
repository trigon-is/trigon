# AgentSight + Trigon — Feasibility Exploration

**Date:** 2026-11-04
**Status:** runc spike done 2026-12-16 (§9). Decision in §9.4: keep tool-call logging in
Trigon; AgentSight is related work and the observer for the microVM track (§10). Sections 1–8 predate the spike. Facts in them about AgentSight come from its paper and
GitHub docs (sources at the end), not from running it. Items marked *(verify)* are
inferences or doc gaps that the spike in §7 has to check.

**Question.** Should Trigon integrate AgentSight (or a similar eBPF observer)? And would
that be a better use of effort than growing the `--audit` feature further, leaving Trigon
leaner? This note sets out what each tool does, where they overlap, and how to decide.

---

## 1. What AgentSight is

An open-source observer for AI agents. Paper: Zheng, Hu, Yu, Quinn, *AgentSight:
System-Level Observability for AI Agents Using eBPF*, PACMI 2025 (UC Santa Cruz,
ShanghaiTech, eunomia-bpf community). Repo `eunomia-bpf/agentsight`, MIT licence, Rust
with C eBPF probes, ~770 stars, crate version 0.2.x (young and changing fast).

It does "boundary tracing" from the host kernel, without modifying the agent:

- **Intent side.** uprobes on the TLS library (`SSL_write`/`SSL_read`) read LLM traffic
  as plaintext before encryption and after decryption. It handles system OpenSSL, Node's
  bundled OpenSSL and the statically linked BoringSSL in Claude Code/Bun binaries, using
  `--binary-path` or auto-discovery.
- **Effect side.** Kernel events: process exec, file opens (incl. `openat2`, io_uring),
  and network activity (`--trace-net`).
- **Correlation.** It links prompts and tool calls to the processes and files they cause,
  with an optional second LLM doing the analysis.
- **Output.** SQLite session DB, JSON export, web UI (`127.0.0.1:7395`), OpenTelemetry
  GenAI spans over OTLP. Overhead under 3% CPU in their evaluation.
- **Requirements.** Linux 5.0+ recommended. Root or `CAP_BPF`/`CAP_SYS_ADMIN`. Running it
  in Docker needs `--privileged --pid=host` and host mounts of `/sys`, `/usr`, `/lib`.

**What it is not.** It only observes: no blocking, no isolation, no egress control. It is
not a harness, because it doesn't launch or contain the agent. Its threat model is
observability and prompt-injection detection, not an adversarial agent trying to evade it.

## 2. Where the two overlap and where they differ

| | Trigon `--audit` (gateway) | AgentSight (eBPF on the host) |
|---|---|---|
| Containment, egress enforcement | **Yes**: agent on an internal net, gateway is the only route | None |
| Destinations | Complete by construction, hostile agent included | Every `connect()` of traced processes. Complete only if attribution is complete *(verify)* |
| Content of LLM traffic | Only with `--audit-decrypt` (MITM with a session CA). Pinned flows stay opaque. **No bodies logged today** | Plaintext from the TLS hooks, no CA. Pinning doesn't matter. Bodies logged |
| Local effects (files, exec) | None | **Yes** |
| Tamper-evidence | Log outside every agent mount, sha256 chain, head printed | DB written by a host process, outside the agent's reach, but not chained |
| Privileges | Unprivileged launcher. `--audit` refuses uid 0. `NET_ADMIN` only in the sidecar | Root / privileged container with host PID namespace |
| Platforms | Linux; macOS partly | Linux only for capture |
| Default privacy | Destination-only (minimal PII) | Captures everything, prompts included; redaction not documented *(verify)* |

**What both share.** Each gives a *hard* guarantee about where traffic goes and a *soft*,
cooperative one about what it says:
- Trigon's decryption fails on pinned flows.
- AgentSight's TLS hooks fail on any crypto they don't know: an agent bringing its own TLS
  or encrypting before sending shows up only as a `connect()` *(inference from how uprobes
  work; verify)*.

So neither tool alone makes content capture unbypassable. This matters for the thesis
(LA1: the covert room is in the content).

## 3. Benefits an integration could bring

1. **Content without a man-in-the-middle.** No CA injected into the agent and no mitmproxy
   TLS termination. Pinning stops being a problem. This replaces the soft half of
   `--audit-decrypt` with a more robust mechanism.
2. **Tool-call logging comes ready-made.** The 11-03 idea ("log parsed tool calls from
   provider traffic") is roughly what AgentSight already records. Trigon wouldn't need to
   write a body parser per provider format (Anthropic, OpenAI via LiteLLM, ...).
3. **A new axis: local effects.** Trigon sees nothing of what the agent does inside its
   mounts (reading credentials that were mounted by mistake, rewriting `.git/hooks`,
   editing its own settings or transcripts). AgentSight sees file opens and execs.
4. **Ecosystem.** OTEL export puts sessions into existing observability stacks.
5. **Less Trigon code** if it replaces planned work rather than adding to it (§5).
6. **For the thesis.** Real Claude Code tool-call samples, collected without modifying the
   agent, are the LA1 hosted-model data. Its LLM analyser is close to LA2.

## 4. How it could be wired in

**Shape A — host process, launched by `trigon-up.sh`** (simplest):
`--observe` starts `sudo agentsight record …` before `compose up`, attached to the agent
container's processes, and stops it in `cleanup`. The DB goes to
`~/.local/state/trigon/observe/<project>/` next to the audit logs. At session end its
sha256 joins the audit chain (or its own chain via `lib/audit_summary.py`).
- Problem: Trigon becomes a launcher that calls `sudo`. That conflicts with the "launch as
  an unprivileged user" stance and with the uid-0 refusal for `--audit`. Alternative: the
  user starts AgentSight themselves and Trigon just prints the command / container PID.

**Shape B — privileged sidecar `observe`** (`privileged: true`, `pid: host`, read-only
host mounts): Compose-native, so it is started and torn down with the session. It shares
no network or PID namespace with the agent, so the agent can't reach it *(verify the web
UI on host loopback is unreachable from the agent net)*. Problem: a privileged container
in the stack is effectively root on the host. That is a large trust addition, though
in a component the agent never touches.

**Shape C — no integration, documented recipe:** a `docs/observe.md` explaining how to run
AgentSight next to a Trigon session. Zero code, zero privilege added to Trigon.

**Open technical questions (all for the spike):**
- **Attribution.** Can AgentSight be limited to *one container's* processes and all their
  descendants (cgroup ID), or only by `--comm`/binary path? The docs don't say how to
  filter per container. Two concurrent Trigon sessions make this matter.
- **Binary inside the overlay.** The Claude Code binary lives in the container's overlay
  filesystem. Does `--binary-path /proc/<pid>/root/...` work for the uprobes? Trigon
  installs Claude Code with `npm install -g` (Node or the native binary, depending on
  version, *verify*) and OpenCode as a Bun binary (BoringSSL).
- **Version churn.** Claude Code is un-pegged (`latest`). Does symbol discovery for
  statically linked BoringSSL survive every update? Pin both tools for the integration.
- **Interplay with `--audit-decrypt`.** The hooks read plaintext *inside* the agent before
  it reaches the gateway, so MITM shouldn't confuse them. Check that both logs agree on
  destinations.
- **Secrets.** Does the DB contain the API key / OAuth token from request headers?
  Redaction is undocumented.

## 5. The "leaner Trigon" question

Remaining or planned audit work, and whether AgentSight could replace it:

| Work item | What it gives | Replaceable by AgentSight? |
|---|---|---|
| Batch 2: all-TCP redirect, REJECT the rest, IPv6 off | "All egress logged *or blocked*": enforcement | **No.** AgentSight doesn't block. Keep it; it is small and half-designed |
| Batch 3: DNS logging | Closes an unlogged channel | Partly: it sees UDP sends with `--trace-net`, but not as a DNS log, and it doesn't block. Keep in Trigon |
| Batch 4: live gates, digest pin, tests, PR | Finishing what exists | No. Needed anyway |
| `--audit-decrypt` depth (method/path/status) | Soft content visibility | **Largely yes**, and more robustly (no CA, pinning irrelevant) |
| Tool-call logging (11-03 idea) | Arguments of tool calls: the thesis-relevant channel | **Yes, probably.** Already AgentSight's core feature |
| G6 egress allow-list | Enforcement | No |
| Local-effects audit (not planned) | Files/exec | Only AgentSight provides it |

**Working hypothesis (to test, not a conclusion):** the split is between *enforcement* and
*observation*. Trigon finishes the enforced gateway (Batches 2–4, later G6), which is
small, close to done, and something no observer provides. It stops growing the
*content-observation* side: `--audit-decrypt` stays as is or is frozen, and tool-call
logging is not built in Trigon. Content and local effects are delegated to AgentSight
(Shape C first, then A or B if the spike goes well). The result: Trigon keeps the hard
guarantees, and the soft, feature-rich part comes from a maintained open-source tool.

**What would falsify it:**
- Attribution to one container is unreliable or needs fragile per-version tweaks.
- Claude Code / OpenCode inside a container can't be hooked without hand-tuned paths.
- The tool is too unstable to pin (breaking changes between 0.2.x releases).
- Secrets end up in the DB with no way to redact them.
- The privilege cost (root / privileged sidecar) is unacceptable for the target users
  (JSP pipeline, cloud VMs).

In those cases, tool-call logging stays a Trigon feature on top of the existing mitmproxy
addon (secrets design first).

## 6. Runtimes: runc, gVisor, Kata/microVM

**Background.** A Docker container is a host process fenced by namespaces and cgroups. It
shares the host kernel, so a kernel bug can be an escape (threat model #4). Docker lets
you swap the low-level runtime with no change to images or Compose (`runtime:` key):

| Runtime | How it isolates | Kernel the agent talks to | Cost |
|---|---|---|---|
| `runc` (default) | Namespaces + cgroups | The host kernel | ~none |
| gVisor (`runsc`) | A user-space kernel (the Sentry) handles the agent's syscalls | gVisor's | Syscall-heavy work slower, some compatibility gaps. No KVM needed |
| Kata Containers | Each container in a small VM (KVM via QEMU, Cloud Hypervisor or Firecracker) | Its own guest kernel | More memory, slower start. Needs KVM (nested virtualization on cloud VMs) |

**Rule for placing the observer:** it must sit where it can see the agent and the agent
can't reach it. Each runtime moves that place.

- **runc.** Host eBPF sees everything. This is the case §1–5 assume.
- **gVisor.** Host eBPF mostly sees the Sentry, not the agent. Whether TLS uprobes still
  fire is unclear *(verify)*. gVisor's own runtime monitoring streams syscall events to an
  external collector (Falco uses it), which covers the effects side but not plaintext.
  This is the worst fit for AgentSight.
- **Kata / microVM.** From the host the VM is a black box (VM introspection exists but is
  research-grade). **Inside the guest kernel AgentSight works unchanged**, because it is an
  ordinary Linux kernel. See §6a.
- **macOS / Docker Desktop.** Containers already run in a Linux VM. That is the same
  "observer inside the VM" situation, untested.

**The gateway doesn't depend on the runtime.** It works at the network level. A Kata VM's
traffic still leaves through one virtual network card into the host network, so `--audit`
enforcement and the destination log work the same under all three runtimes. A microVM
gives an even cleaner choke point (one virtual NIC, no shared kernel networking).

**Trigon's privacy default.** `--audit` was designed destination-only on purpose
(compliance artifact, minimal PII). Full capture has to stay a separate, loud opt-in on
every runtime.

## 6a. Goal direction: containment and observability together (microVM)

**Status: adopted as a long-term goal (2026-11-04). Not scheduled; depends on the spike
(§7) and a Kata/Firecracker trial.**

The target architecture has three layers, each with a different trust position:

```
 host (trusted)
 ├── audit gateway ............ enforcement + destination log   (outside the VM; hard)
 ├── chained log store ........ receives the streamed events    (outside the VM)
 └── microVM (Kata / Firecracker)
      ├── guest kernel + observer (AgentSight, root in the guest only)
      │      └── streams events out over vsock ──► chained log store
      └── agent (unprivileged in the guest)
```

**Why it is attractive:**
1. **Containment.** Hardware virtualization boundary: a guest-kernel bug doesn't reach the
   host. This closes threat-model #4 (the open "gVisor / Kata" question in §6–7 there).
2. **No host privilege for observation.** The observer needs root only inside a
   disposable VM. No `sudo` from the launcher, no privileged sidecar on the host. This
   removes the main difficulty in §4 (Shapes A and B).
3. **The enforcement/observation split stays clean.** The gateway (hard guarantee) is
   outside the VM and runtime-independent. The observer (soft, rich layer) is inside,
   where the kernel is.
4. **The guest is ours.** Kata lets you customise the guest kernel and rootfs, so the
   observer and its pinned version can be baked into the guest image. That also fixes the
   kernel version AgentSight runs against (fewer surprises than arbitrary host kernels).

**The price, and how to pay it:**
- **The observer sits inside the agent's isolation boundary.** If the agent gets root in
  the guest (easier than a VM escape), it can tamper with the observer. Mitigation:
  stream every event out *as it happens* (vsock or the network) into the host-side
  hash-chained store. A compromised guest can then stop new records or forge future ones,
  but can't change past ones, and the chain shows where the gap starts. Keep the agent
  unprivileged in the guest (`cap_drop: ALL`, `no-new-privileges`, as today).
- **Operations.** KVM access is needed. Cloud VMs need nested virtualization, or bare
  metal / instances that allow it. Kata runs through containerd. Check how cleanly it works
  from Docker Compose versus containerd/nerdctl *(verify)*. Firecracker alone has no
  Docker integration; it would go through Kata or a dedicated launcher.
- **Startup and memory.** ~100 ms–1 s extra start time and a per-VM memory overhead.
  This is fine for interactive sessions; it matters for pipeline fan-out.
- **Playwright, `ipc: host`, `network_mode` tricks.** Fragments that rely on sharing host
  namespaces won't carry over to a VM unchanged. The `--audit` design shares the gateway's
  network namespace with the agent (`network_mode: "service:audit-gw"`), so under Kata it
  needs rethinking (gateway on the VM's network path instead) *(verify)*.

**How it fits Trigon's shape.** A fourth axis, `--runtime runc|gvisor|kata`, next to
provider, agent and mode. Each runtime needs its own `--observe` recipe (host eBPF; gVisor
monitoring; in-guest AgentSight + vsock stream). The gateway needs none.

**Steps toward it (rough order):**
1. The runc spike (§7, steps 1–8): does AgentSight do the job at all?
2. Kata trial without observation: does a plain Trigon session (Claude Code, `--audit`)
   run under the Kata runtime? Note what breaks (network namespace sharing, Playwright).
3. In-guest AgentSight: bake it into a guest image, capture one session, stream events
   out over vsock to a host collector, chain them with `lib/audit_summary.py`.
4. Tamper test: get root in the guest, kill or modify the observer, and confirm the host
   log shows the gap and older records still verify.

## 7. Spike plan (on the Docker host; this dev container has no capabilities for eBPF)

About half a day. Pin an AgentSight release. For each step, record PASS/FAIL and notes.

1. **Baseline on the host.** `sudo agentsight record -- claude -p "…"` with one tool
   call. Are the prompt, response and tool call (with arguments) in the DB?
2. **Into a Trigon container** (no `--audit`). Run the observer on the host, target the
   agent container's Claude Code. Are binary discovery, per-container attribution and
   child processes (a Bash tool call running `curl`) all captured?
3. **With `--audit --audit-decrypt`.** Do the two destination lists agree? Is plaintext
   still captured under MITM?
4. **OpenCode** (Bun / BoringSSL) in its Trigon image.
5. **Evasion check** (soft guarantee). From inside the container, send HTTPS with
   (a) `curl` (system libssl), (b) Python `ssl`, (c) a statically linked Go binary.
   Which give plaintext, which only a `connect()`?
6. **Two concurrent sessions.** Are their events kept apart?
7. **Secrets.** grep the DB and the JSON export for the API key / OAuth token.
8. **Overhead and stability.** One longer session; does anything crash or get dropped?

9. **(Later, separate trial) microVM.** Steps 2–4 of §6a.

**Decision rule.** If 1–4 and 6 pass and 7 is solvable, adopt the hypothesis in §5:
ship Shape C (docs) now, consider A/B later, and drop tool-call logging from Trigon's
plan. If 2 or 6 fail, keep tool-call logging in Trigon and cite AgentSight as related work.

## 8. Similar tools (for the harness survey, "observers" category)

- **AgentSight**: the only agent-specific one; LLM plaintext + system effects.
- **Tetragon** (Cilium): eBPF observation **and** enforcement (kill/deny by policy), not
  LLM-aware. Interesting if Trigon ever wants kernel-level enforcement.
- **Falco**, **Tracee**: eBPF runtime security detection; rules, no TLS plaintext.

These are observers or enforcers at the kernel level, not harnesses. They sit next to
harnesses in the survey.

## 9. Spike results (runc)

**Status: script ready, host run pending.** Script: `tests/spike/agentsight-spike.sh`
(steps 1–8 of §7; run on the Docker host as the normal user, it asks for sudo).

### 9.1 Pinned release and install

**AgentSight v1.0.36** (released 2026-11-26). The project has moved from the 0.2.x
crate assumed in §1 to 1.0.x, with monthly releases. Release assets are static binaries
per architecture. GitHub publishes asset digests, and the script refuses any other
binary:

| Asset | sha256 |
|---|---|
| `agentsight-x86_64` | `d501f5626ac3c132e7071533cc8991e0d07af78554a2b46d0e6d907fed5c831e` |
| `agentsight-aarch64` | `95e0c853494d9cbfb6a276ecd398f1b864e5784fe60e1f22be500e2009a2bede` |

`tests/spike/install-agentsight.sh` downloads the asset, checks the sha256 and installs it
to `/usr/local/bin`.

**Host finding: the release binaries need glibc 2.39.** Every release checked (v1.0.10 to
v1.0.36) is built on Ubuntu 24.04. They are not static, despite the single-file
download. On the spike host (Ubuntu 22.04.5, glibc 2.35, kernel 6.8) the main binary
starts with only a "weak version `GLIBC_2.39`" warning. The probe binaries it unpacks
at runtime (`sslsniff`, …) hard-require `GLIBC_2.38`, so every capture dies at
start-up ("SSL exited during startup"). The
script then runs the same pinned binary, bind-mounted read-only, in a privileged
`ubuntu:24.04` container (digest-pinned, plus `libelf1t64` for the embedded probes
and the Docker CLI for `docker://`) with `--pid=host`. This is upstream's
`docs/docker.md` recipe without the host `/usr` and `/lib` mounts, which would bring
the old glibc back. For Trigon this means a 22.04 host can run AgentSight only as a
privileged container, i.e. Shape B's cost even for Shape A or C. Container mode also
changes step 1: it attaches to an already-started `claude` rather than launching it
under `record --`.

Install it root-owned (`/usr/local/bin`), not in `~/.local/bin` as upstream's guide
suggests: it runs under sudo, so a binary the user can write is a route to root.
Homebrew (`eunomia-bpf/tap`) and `ghcr.io/eunomia-bpf/agentsight` also exist. The spike
uses neither.

### 9.2 What the v1.0.36 source already answers

Read from the tagged source (`collector/src/main.rs`, `cmd_trace.rs`,
`agentsight-capture/src/binary_resolver.rs`, `bpf/sslsniff.c`,
`ext/analysis/src/sinks/sqlite.rs`). The host run confirms or refutes each point.

- **CLI.** `record` is the durable-capture command: `-c/--comm` or `-p/--pid` (mutually
  exclusive), `--binary-path`, `--db`, `--no-server`, `--content-redaction
  preview|full|off`, or `-- <cmd>`. `record -- <cmd>` stops the child before `exec`,
  attaches the probes, then drops it to `SUDO_UID`/`SUDO_GID`, so the agent itself stays
  unprivileged. `debug trace` adds `--trace-net`, `--ssl-uid`, `--http-filter`, OTLP.
  SIGINT and SIGTERM both shut down cleanly.
- **Containers (§4 "binary inside the overlay").** Now first-class:
  `--binary-path docker://<name|id>` runs `docker inspect` (as root) for the init PID,
  walks its descendants and attaches to the first process whose ELF embeds SSL (or maps
  `libssl.so`), via `/proc/<pid>/exe`. There is also `k8s://`. No hand-tuned paths.
- **Attribution (§4).** There is **no per-cgroup filter in the CLI**. The process probe
  binary has `--cgroup-filter`, but `record` doesn't expose it. Per container means
  `-p <agent host PID>` (process probe follows descendants) plus `docker://`. But
  **a pinned `--binary-path` drops sslsniff's pid filter on purpose** (`build_ssl_args`:
  "the uprobe is already scoped to that ELF"). Two Trigon containers from the same image
  run the same ELF (same overlay lower-layer inode), so the SSL side of one recorder
  should also see the other session. Rows keep `pid`, and sslsniff events carry
  `container_id`, so separating them after the fact may be possible. Step 6 measures
  this.
- **Evasion (§2, step 5).** sslsniff hooks the host's own `libssl.so` plus the one
  `--binary-path` target. A Bash-tool child in the container (`curl`, Python) loads the
  *container's* `libssl.so.3`, which is a different inode. Expected result: no plaintext
  from `record`, only process/connect rows. The script also hooks
  `/proc/<pid>/root/…/libssl.so.3` directly, to see whether a second hook would close
  that gap. Static Go (`crypto/tls`) can never be hooked this way.
- **Output.** SQLite (`--db`, else `./agentsight-<ts>.db`). Tables `llm_calls` (request
  and response bodies), `tool_calls` (`tool_name`, `input_json`, `output_json`),
  `process_nodes`, `audit_events`, `network_targets`, `token_usage`,
  `resource_samples`. Export: `report export -o file.json` (snapshot JSON),
  `report prompts --json`, `report audit --json`. OTLP from `debug trace --otel`.
- **Secrets (§4).** Redaction now exists and is **on by default**:
  `--content-redaction preview` masks high-confidence secrets (provider keys incl.
  `sk-ant-`, JWTs, key=value secrets, PII) before storage, keeping a few characters at
  each end. `full` replaces them with `[REDACTED:<rule>]`. The HTTP analyzer also
  removes `Authorization` headers by default. Step 7 greps every DB, export and log for
  the full value *and* a middle slice of each real credential, which preview never
  keeps.
- **Not needed for Trigon:** `bind` (web API plus an optional relay through
  `app.agentsight.us`), `monitor`, `top`, `vis`. The script always passes `--no-server`.

### 9.3 Results

**Run 1 (2026-12-15): invalid, no capture.** The script took the binary's working
`--version` (only a weak-version warning) for host mode, so every recorder's `sslsniff`
died at start-up on glibc 2.38. All FAILs in steps 1–3, 6 and 8 are that. The "passes"
in step 2 (attribution), 5, 6 ("nothing of the other session") and 7 were vacuous:
empty DBs. The script now picks container mode on any GLIBC message, runs a probe
start-up test (0b) before spending sessions, and no longer passes checks on empty
DBs. Usable observations from run 1:
- `docker://<name>` resolution works from the host: it found the agent at
  `/proc/<pid>/exe`. In `claude-code-dev` (Claude Code 2.1.283) that is a **native
  ELF**, `…/@anthropic-ai/claude-code/bin/claude.exe`, not Node. The host's older
  Claude Code (1.0.93, nvm) is `cli.js` on Node, and AgentSight auto-discovered `node`.
- The gateway log for the step-3 session lists `api.anthropic.com`, `example.com`,
  `mcp-proxy.anthropic.com` and `http-intake.logs.us5.datadoghq.com`: Claude Code's own
  telemetry and MCP proxy traffic. Step 3's comparison should expect them.

**Run 2 (2026-12-16): container mode, valid.** 27 pass, 9 fail, 1 skip, 4 min. Probe
start-up test (0b) passed. Claude Code 2.1.283 (native ELF) in `claude-code-dev`, model
`claude-opus-5-5`, OAuth login. The FAILs need reading. Some are script bugs, and one
PASS was a false positive:

| Step | Result | Notes |
|---|---|---|
| 1. Baseline on the host | **inconclusive** (script bug) | The host's Claude Code is 1.0.93 and rejects `--no-session-persistence`, so it exited before the recorder attached ("Cannot access binary-path /proc/<pid>/exe"). Says nothing about AgentSight. |
| 2. Trigon container, no `--audit` | **mostly pass** | `docker://spike-s2` resolved to the native `claude.exe` in the overlay. Plaintext captured: 4 `llm_calls`, all with response bodies. 48 `process_nodes`, all under the agent's PID: `sh`, `curl`, `python3`, `node`, `gohttps`. No foreign processes. **Open:** `tool_calls` had 6 rows but none with the Bash argument `echo tool-<tag>`. Unknown whether the normalised table misses Claude Code's tool calls (e.g. streamed `input_json_delta` fragments) or only stores them differently. The raw tool-use blocks should be in `llm_calls` bodies. |
| 3. `--audit --audit-decrypt` | **pass** | Plaintext still captured under MITM (the hook sits before encryption). AgentSight's hosts (`api.anthropic.com`, `http-intake.logs.us5.datadoghq.com`) are a subset of the gateway's. The gateway alone has `example.com` (curl, not hooked; AgentSight records it only as an IP `NET_CONNECT`) and `mcp-proxy.anthropic.com`. |
| 4. OpenCode | not run | Needs `ANTHROPIC_API_KEY`. |
| 5. Evasion (informational) | **partly a false positive** | The script reported "plaintext=yes (record DB)" for curl, Python, Node and Go. Not true plaintext: the marker URLs are in the probes' **command lines**, which the process probe records (`process_nodes.argv_json`, `audit_events` exec rows), and the DB search covered every table. The real TLS evidence is the raw hooks. With the container's `libssl.so.3` hooked as well, curl and Python plaintext appear; Node (bundled OpenSSL) and static Go do not. Every probe left `NET_CONNECT` rows (curl 7, python3 7, node 1, gohttps 5). Unknown: whether the `claude.exe` hook alone saw anything of curl/Python (expected: no). By-product: command-line capture means a cooperative tool's URLs are visible even without TLS plaintext. |
| 6. Two concurrent sessions | **fail** (as predicted, §9.2) | Each recorder's DB holds the other session's LLM rows: SSL hits, because the pinned `--binary-path` drops sslsniff's pid filter and both containers run the same `claude.exe` inode. Process rows stayed separate (`-p` works there). The leaked rows carry the other agent's PID, so they can be **filtered out afterwards**, but the other session's plaintext has already been written to this session's DB. |
| 7. Secrets | **pass** (OAuth only) | Neither the smoke login's nor the host's OAuth access/refresh tokens are in any DB, export or log (full value or middle slice). No `authorization`/`x-api-key` header names stored, no redaction markers needed: the header stripping does it. API-key auth (`x-api-key`) not covered; needs the `ANTHROPIC_API_KEY` run. |
| 8. Overhead and stability | **stable; tool_calls as step 2** | Recorder up for the whole 15-tool-call session, clean SIGTERM, no drop/lost lines. 16 `llm_calls`, all with responses. Cost: 6.3 s CPU over 34 s wall (≈18 % of one core, incl. 2 s system sampling and stdio capture), 27 MB RSS. Far above the paper's < 3 %, though measured differently (absolute, not relative to the agent). 0 of 15 Bash markers in `tool_calls`: the same open question as step 2. |

**Run 3 (2026-12-16): the open questions.** Steps 1, 2, 5, 8 and a new step **6b**.

| Step | Result | Notes |
|---|---|---|
| 1. Baseline on the host | **plaintext yes; tool call not reached** | Attach mode (`record -p`) captured the host's Claude Code 1.0.93 (Node `cli.js`, auto-discovered `node`): 2 `llm_calls` with prompt and responses. The session then failed with 401 (the host's OAuth token had expired), so no tool call was made. |
| 2. `tool_calls` | **AgentSight doesn't keep Claude Code's tool arguments** | `tool_calls` had one row per Bash call: `tool_name = Bash`, source `view`, **`input_json = {}`**. AgentSight records *that* a tool ran, not *what with*. The arguments are in the raw `llm_calls` **response** bodies (the streamed `tool_use` block). They were not in the request bodies. The likely cause, unverified: requests are stored only as a prefix (§9.2, 256 KiB per SSL record), and Claude Code puts the replayed history at the end of a large body. |
| 5. Evasion (corrected) | **as predicted** | Through `record` (hook on `claude.exe`): no TLS plaintext from any child (curl, Python, Node, Go). With the container's `libssl.so.3` hooked as well: curl and Python give plaintext, Node (bundled OpenSSL) and static Go don't. All four leave `NET_CONNECT` rows. All four URLs are visible in the recorded **command lines**, a side channel that only helps when the tool is cooperative. |
| 6b. sslsniff's own pid filter | **pass: the leak is fixable** | Two concurrent sessions, one `debug ssl … -- -p <agent PID>` listener each, plus an unfiltered control. The control saw both sessions (so the method can see a leak). Each filtered listener saw only its own. Step 6's leak comes from `record` dropping `-p` for pinned binaries, not from a kernel limit. Caveat: `debug ssl` is raw output, without `record`'s DB. With v1.0.36 as shipped, isolation and the session DB don't come together. |
| 8. Overhead | **same as run 2** | 5.6 s CPU over 32 s (≈ 17.5 % of a core), 26 MB RSS, stable, clean stop. `tool_calls` again 0 of 15 with arguments. The raw-body count (0 of 15) looked only at request bodies, a script bug, fixed since. Step 2 shows the arguments are in the responses. |

### 9.4 Decision

The §7 rule: adopt the hypothesis if 1–4 and 6 pass and 7 is solvable; if 2 or 6 fail,
keep tool-call logging in Trigon and cite AgentSight as related work.

**Decision: keep tool-call logging in Trigon (direction A in §10). Cite AgentSight as
related work and keep it as the observer for the microVM track (direction B).**

- **Step 6 failed as shipped, but 6b shows it is fixable.** The leak comes from one
  upstream choice: `record` drops sslsniff's pid filter for pinned binaries. A
  `record` option to keep it, or exposing the probe's existing `--cgroup-filter`,
  would fix it. Worth proposing upstream. Until then, host-level AgentSight with
  parallel sessions means either leaking or raw output without the DB.
- **Step 2 removed the main reason to delegate.** The hypothesis (§5) counted on
  AgentSight's tool-call logging being "ready-made" (§3, benefit 2). For Claude Code it
  isn't: `tool_calls` keeps the tool name and drops the arguments. Using AgentSight would
  still mean parsing Anthropic's streamed `tool_use` blocks ourselves. That is the same
  parser direction A needs, just fed from a different source.
- **Costs found on the way:** a 22.04 host needs a privileged container (§9.1), about
  18 % of a core per session, and a fast-moving dependency.
- **What AgentSight does well**, for the thesis and the survey: plaintext without a CA,
  unaffected by MITM (step 3); exact per-agent process trees with command lines; no
  OAuth tokens stored (step 7, OAuth only; API keys untested). It remains the
  reference for the local-effects axis.

Not run: step 4 (OpenCode) and the API-key variant of step 7. Neither would change the
decision.

## 10. Direction: tool-call logging in Trigon vs. microVM + in-guest AgentSight

**A — tool-call logging in the gateway.** Extend the `--audit` mitmproxy addon. Under
`--audit-decrypt` it already sees provider traffic. Parse the `tool_use` blocks
(Anthropic streaming format first, OpenAI via LiteLLM later) into chained log
records. Secrets design first.

**B — one session per microVM, AgentSight inside (§6a).** Each session gets its own
guest kernel and observer, and events stream out over vsock to a host-side chained
store. The gateway stays outside the VM.

| Perspective | A | B |
|---|---|---|
| What is seen | Prompts, responses, tool calls on the wire | The same, plus file opens and processes; no CA needed |
| Blind spots | Clients refusing the session CA (pinning); nothing inside the container | Agents or tools with their own TLS (step 5: Node, Go: connect only); root in the guest can tamper (mitigated by streaming out live) |
| Parallel sessions | Fine: one gateway per session | Fine by construction: one kernel and observer per session (the step-6 problem can't arise) |
| Isolation | Unchanged (shared host kernel) | Large gain: closes threat-model #4 (kernel escape) |
| Effort | Small, on working code | Large, with open questions: KVM / nested virtualization, Kata with Compose, the gateway's `network_mode` sharing, Playwright, guest images, vsock collector |
| Dependencies | Own code + mitmproxy | AgentSight (young, monthly releases) + Kata/Firecracker |
| Platforms | Linux; macOS partly | Linux with KVM only |
| Cost per session | Proxy overhead | VM memory and start-up + ~18 % of a core (step 8) |
| Thesis | Tool-call data soon (LA1) | Novel: containment and observation in layers |

**They are not exclusive.** The gateway is outside the VM in B as well, so A's logging
carries over unchanged and becomes an independent second view: on the wire versus in
the kernel. The `tool_use` parser A needs is also what B needs on top of AgentSight's
raw bodies (step 2). **Order:** A now. For B, start with the cheap probe (§6a step 2):
does a plain Trigon session with `--audit` run under Kata, and what breaks? No
AgentSight in that probe. B's further steps depend on what breaks.

## 11. Follow-ups (2026-12-17)

- **Hands-on viewing:** `tests/spike/agentsight-watch.sh [session-name]` attaches the
  pinned AgentSight to one running Trigon session and serves its built-in UI on
  `127.0.0.1:7395` (embedded in the binary; no cloud). Captures go to
  `~/.local/state/trigon/agentsight/` (0700). One session at a time (step 6 leak).
  Not yet tried on the host.
- **Upstream candidates** (AgentSight is MIT):
  1. An opt-in `record` option to keep sslsniff's `-p` when `--binary-path` is
     pinned. Evidence: step 6b. Upstream's reason for dropping it was Codex's
     short-lived helper processes, so make it opt-in, not a default change.
  2. An issue: `tool_calls.input_json` is `{}` for Claude Code 2.1.283 while the raw
     response holds the `tool_use` input. Attach a minimal capture.

  Prefer upstream to a fork. A local build on 22.04 would also avoid the glibc
  problem, but needs the Rust/clang/libbpf toolchain.

## Sources

- Paper: https://arxiv.org/abs/2508.02736
- Repo: https://github.com/eunomia-bpf/agentsight (README, `docs/docker.md`, `docs/usage.md`)
- Trigon: `docs/audit-design.md`, `docs/audit/aidlc-state.md` (completion plan),
  `docs/threat-model.md` §6–7, `docs/session-start.md` (ideas 2026-11-03)
