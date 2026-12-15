# `--audit` — Network Audit Log: Application Design

> **Status:** Application Design (AI-DLC M7 cycle). Consolidates component,
> service, NFR, and infrastructure design for the `--audit` feature. Source of
> record for Construction. Requirements: `docs/audit/inception/requirements/requirements.md`.
> Reasoning primer: `docs/audit-concepts.md`.

## 1. Summary

`--audit` makes a Trigon container session produce an **unbypassable, complete
record of where the agent's traffic went**, written outside the agent's reach.
It is **opt-in** (default off) and changes nothing for runs that don't request it.

Two orthogonal guarantees (see `docs/audit-concepts.md`):

- **Completeness (hard).** The agent is placed on an `internal` Docker network
  with no route to the internet; a **transparent audit gateway** sidecar
  (mitmproxy, `NET_ADMIN` scoped to the sidecar) is its only path out. It logs
  every outbound TCP connection by destination and every DNS query by name,
  and refuses the rest of UDP, ICMP and IPv6, even for a hostile agent that
  ignores proxy settings (§3.1).
- **Depth (soft, opt-in).** `--audit-decrypt` adds TLS interception for flows
  whose client trusts the session CA (the *honest* flows), capturing method/path/
  status. Flows that pin or reject the CA are **passed through opaque but still
  logged by destination** — so depth degrades without ever breaking completeness.

Default depth is **destination-only** (SNI/CONNECT host + byte counts, no
decryption) — a compliance artifact with minimal PII surface.

## 2. Design decisions (locked)

| # | Decision | Rationale / NFR |
|---|----------|-----------------|
| D1 | **Transparent gateway** (A): agent on `internal` net, mitmproxy sidecar dual-homed with `NET_ADMIN`, iptables REDIRECT, is the agent's route out. Logs all destinations incl. hostile. **Fallback (B):** internal-net + explicit `HTTP(S)_PROXY` (drop-by-default) if A is infeasible in Compose. | FR-3, NFR-3, NFR-9 |
| D2 | **Decrypt-refusal = pass-through-SNI** (default). Pinned/hostile flows tunneled opaque, logged by destination. `--audit-decrypt-fail-closed` drops them instead. | NFR-10 |
| D3 | **Log lives in a sidecar-only bind mount** (a private `mktemp -d` dir mounted into the gateway, not the agent). Live during session, agent can't tamper. | NFR-4 |
| D7 | **Finished log outside every agent mount, hash-chained** (approved 2026-10-05). Exported to `${XDG_STATE_HOME:-~/.local/state}/trigon/audit/<project-slug>/` (root overridable via `TRIGON_AUDIT_DIR`), which is on the G1 mount deny-list; dir 0700, files 0444. Records carry a sha256 chain (schema v2) and the head hash is printed at session end. Replaces the earlier copy into `<project>/audit-log/`, which a later session's agent could edit. | NFR-4, SECURITY-14 |
| D4 | **Purpose-built gateway image** `trigon-audit-gw` = mitmproxy + iptables (+ procps), built by `./build.sh --audit-gateway`. The stock mitmproxy image lacks `iptables`, which the transparent REDIRECT needs (would exit 127). Base `mitmproxy/mitmproxy:11.1.3` pinned by digest (multi-arch index) in `compose/audit/Dockerfile`. Serves both destination-only and decrypt paths. | NFR-6, SECURITY-10/13 |
| D5 | **`--audit` + `--playwright-headless` allowed** — headless Chromium stays namespaced, routes through the gateway. `--audit` + `--playwright` (host net) **refused**. | FR-7 |
| D6 | **Flags:** `--audit`, `--audit-decrypt`, `--audit-allow-degraded`, `--audit-decrypt-fail-closed`. | FR-1, NFR-5 |

## 3. Topology

### 3.1 Default (destination-only)

```
                internal net (no gateway → no direct egress)
   ┌───────────────────────────────────────────────┐
   │  [ agent: trigon ]                             │
   │     cap_drop: ALL, no-new-privileges           │
   │     default route ─────────────► audit-gw      │
   └───────────────────────────────────┬───────────┘
                                        │ dual-homed
                                        ▼
                          [ audit-gw: mitmproxy ]
                            cap_add: NET_ADMIN (sidecar only)
                            iptables: udp+tcp :53 → REDIRECT 127.0.0.1:5353
                                        (inserted ahead of Docker's DNAT)
                                      all other TCP → REDIRECT :8080
                                      UDP/ICMP/other → REJECT (counted)
                            IPv6 off (sysctls + ip6tables REJECT)
                            transparent mode, SNI/CONNECT logging
                            dns mode, query logging → 127.0.0.11
                                        │ default (bridge) net
                                        ▼
                                     NAT → internet
                                        │
                            writes ─────┴──────► private work dir (sidecar-only mount)
                                                   └─► at exit: ~/.local/state/trigon/audit/<project>/
```

- Agent has **no** route to the internet except through `audit-gw` (internal net
  removes the default gateway; the sidecar re-supplies it).
- What leaves, precisely (Batches 2 and 3). Loopback and uid 0 (the gateway's own
  mitmproxy) are exempt; for every other uid, i.e. the agent:
  - **TCP, any port:** every new outbound connection is REDIRECTed to mitmproxy
    and logged by destination. Destination-only mode passes all of it through
    opaque at once (`ignore_hosts=.*`), so server-speaks-first protocols (SSH,
    SMTP, databases) work. Decrypt mode intercepts only :80/:443 and passes the
    other ports through the same way (`ignore_hosts` on `host:port`).
  - **UDP (incl. QUIC), ICMP, every other protocol:** REJECTed in filter
    OUTPUT, not DROPped, so clients fail or fall back to TCP at once. The
    counters go into the log as a `blocked` record at shutdown (§5.1). This
    also closes ICMP tunnels: Docker's default `ping_group_range` lets an
    unprivileged uid ping without `NET_RAW`.
  - **IPv6:** disabled by compose `sysctls` on `audit-gw` (the agent shares
    its netns); `ip6tables` rejects everything but loopback as a second layer.
    The entrypoint refuses to start if IPv6 is still on.
  - **DNS (udp and tcp :53, any destination):** REDIRECTed to mitmproxy's
    dns-mode listener on 127.0.0.1:5353 and logged per query (§5.1). The nat
    jump is *inserted* at the top of OUTPUT: Docker's own
    `-d 127.0.0.11 -j DOCKER_OUTPUT` DNAT is already there, and would
    otherwise hand the embedded resolver's queries to dockerd, which resolves
    them from the host side, unseen. The loopback exemption does not apply to
    :53 (127.0.0.11 is reached via lo). mitmproxy (uid 0, exempt) then answers
    A/AAAA itself and forwards other types whole, both via `/etc/resolv.conf`,
    i.e. Docker's resolver. A filter REJECT (`trigon-blocked:dns`) refuses agent
    packets that still head for 127.0.0.11, so if Docker's rule ever ran
    first, DNS would break rather than leak. The listener is bound to
    127.0.0.1 so its UDP replies leave from the address conntrack un-NATs.
    The filter accepts UDP to 127.0.0.1:5353 explicitly: netfilter fixes a
    packet's output interface before nat runs, so a query REDIRECTed from
    1.1.1.1:53 still has eth0 as its `-o` and misses the lo ACCEPT (found in
    the first host smoke run, where such queries got EPERM).
    Caveats: the resolver the agent addressed is not recorded (every query is
    answered by the gateway; `dig @1.1.1.1` never reaches 1.1.1.1); a forwarded
    non-A/AAAA query goes upstream whole, so data could also hide outside the
    name (its wire size is logged as `bytes_out`); DoH/DoT is TCP, logged by
    destination only; a lookup still in flight in mitmproxy's resolver at the
    moment the gateway stops is not logged (the resolver runs before the
    addon's hook; the agent has exited by then); the healthcheck's sentinel
    query (§7) is answered locally and not logged, whoever sends it.
- Hence the claim is "every TCP connection is logged by destination and every
  DNS query by name; everything else is refused and counted" (completeness by
  construction, NFR-3).

### 3.2 With litellm sidecar (tier-2 providers)

```
[ agent ] ──► [ audit-gw ] ──► internet (provider API direct)
     └───────► [ litellm ]  ──► provider / host Ollama
```

- **Ordering:** the audit gateway wraps the agent's *external* egress; the litellm
  hop is agent→litellm on the internal net (observed as an internal destination),
  and litellm→provider is litellm's own egress. To keep the completeness claim
  honest, **litellm is also placed behind the gateway** (litellm dual-homed:
  internal + gateway-routed), so provider calls are logged too. If that proves
  awkward, the documented degradation is: litellm→provider is *not* agent traffic
  and may be logged at the litellm boundary instead (noted in the summary).
  Resolve concretely during Functional Design against a live stack.

### 3.3 `--air-gap --audit`

- `internal: true` with **no** dual-homed gateway leg → zero egress. Zero-egress
  means *nothing left the internal network*, not an empty log (decided
  2026-12-14): `--air-gap` needs a litellm-proxy provider, so a real session
  connects to the litellm sidecar and resolves its name, and every DNS query is
  logged (§3.1). `trigon-up.sh` passes `--air-gap` to `audit_summary.py`, which
  states **"Zero-egress (air-gapped): verified"** (FR-9) when
  - every connection that got through has an internal (private) `dst_ip`, or an
    internal IP literal as `dst_host` — the gateway's only leg is the internal
    network, so a public address means the isolation failed; failed connects are
    not egress and are counted apart;
  - no DNS answer is a public address.
  Otherwise it says **NOT verified** and lists each public or unrecorded
  connection and each publicly answered name. Limit: a forwarded (non-A/AAAA)
  query has no answer in the log (§3.1); that it did not leave the host rests on
  Docker's embedded resolver not forwarding on internal networks, which
  `tests/smoke/audit-batch3.sh` checks on the host (none on Docker 29.2.1). The
  summary shows how many queries were forwarded. An empty log still gets the
  plain `0 outbound requests, 0 DNS queries` line.
- What the log cannot show under `--air-gap`: the internal network has no route
  out, so the kernel refuses a connect or datagram to an outside address before
  any packet exists (`ENETUNREACH`). Nothing leaves and nothing reaches the
  gateway, so such attempts are neither logged nor counted as blocked. Attempts
  that are routable (an internal peer, a closed port) reach the gateway and are
  logged, as failed connects where they fail (live-verified, Batch 4 smoke).

## 4. Components

### C1 — Launcher flag & fragment logic (`trigon-up.sh`)
**Responsibility:** parse the four audit flags; enforce guards; generate the audit
compose fragment (temp yml via `mktemp_yml`, appended to `COMPOSE_FILES`, tracked
in `TEMP_FILES`, removed by the existing `cleanup` trap); inject env into the agent
on the decrypt path; run the summary helper at session end.

Integration points (existing code):
- Flag parse block — `trigon-up.sh:190-208` (add cases alongside `--air-gap`).
- Guard block — mirror `--air-gap` × `--playwright` refusal at `:652-655`.
- Fragment generation — model on the air-gap fragment `:667-701` (network reassign)
  + litellm fragment `:419-446` (sidecar shape).
- Env injection — `EXTRA_ARGS+=(-e ...)` as at `:502-509` (decrypt path only).
- Cleanup — `TEMP_FILES` + `cleanup()` `:349-360`; CA material also registered.

### C2 — Audit gateway sidecar (generated compose service `audit-gw`)
**Responsibility:** be the agent's sole egress path; log every connection; on the
decrypt path, MITM CA-accepting flows and pass through the rest.

- Image: `trigon-audit-gw:latest` (D4) — mitmproxy + iptables, built from
  `compose/audit/Dockerfile` via `./build.sh --audit-gateway`. Base pinned by
  digest (mitmproxy 11.1.3, multi-arch index). `trigon-up.sh` fails closed if it is absent.
- Caps: `cap_add: [NET_ADMIN]` only; inherits base `cap_drop: ALL` +
  `no-new-privileges` for everything else (NFR-9). *Verify* NET_ADMIN alone
  suffices for the iptables REDIRECT; add nothing broader.
- Entry: an addon/script that (a) REDIRECTs all agent TCP to the mitmproxy
  listener, REDIRECTs all agent DNS to a dns-mode listener and REJECTs all
  other agent egress (§3.1), (b) runs mitmproxy in `transparent` + `dns` mode (destination-only) or with
  decryption enabled (`--audit-decrypt`), (c) writes JSONL via a mitmproxy addon.
- Networks: `internal` (agent-facing) + `default` (egress).
- Log target: a private work dir bind-mounted **into this service only**,
  exported to the D7 audit directory at session end (§5.3).

### C3 — Summary / parse helper (`lib/audit_summary.py`)
**Responsibility:** read the JSONL log, emit the human-readable session summary
(unique destinations, per-destination request counts, total bytes, first/last
timestamps, decrypted-vs-metadata-only counts, DNS query count and every unique
query name, and a "0 outbound requests, 0 DNS queries" line when empty). Pure function over the log file; no Docker. Follows the existing
embedded-`lib/*.py` pattern (`parse_provider.py`, `merge_mcp.py`).

## 5. Data design — audit log

### 5.1 JSONL record (one connection/request per line)

```jsonc
{
  "v": 2,                          // schema version
  "prev": "9f86d0…",               // sha256 (hex) of the previous line; GENESIS for the first (§5.4)
  "ts": "2026-08-15T12:34:56.789Z",// ISO-8601 UTC, connection/request start
  "mode": "metadata" | "decrypted",// per-record depth
  "dst_host": "api.anthropic.com", // SNI / CONNECT host; "" if IP-literal
  "dst_ip": "203.0.113.7",         // resolved / literal peer IP
  "dst_port": 443,
  "bytes_out": 1234,               // agent→dst
  "bytes_in": 5678,                // dst→agent
  "error": "…",                    // only on a failed connection attempt (bytes 0)
  "policy": "pass-through",        // only on a refused MITM (decrypt mode): or "fail-closed"
  // decrypted-only, redacted per NFR-1 (never present in metadata mode):
  "method": "POST",
  "path": "/v1/messages",          // query string tokens stripped (NFR-1)
  "status": 200
}
```

- `mode` marks each record's depth so a mixed log (some flows decrypted, some
  passed through) is self-describing.
- **Decrypt refused (D2, Batch 4).** A client that rejects the session CA
  aborts its TLS handshake with mitmproxy; no flow exists, but mitmproxy has
  usually connected upstream already. The addon's `tls_failed_client` hook
  logs it as a connection record with `error: "client refused the MITM: …"`
  and `policy`. Under pass-through-SNI (default) it then adds
  `^<host>:<port>$` to `ignore_hosts` (mitmproxy matches it against both the
  SNI and the address), so that host's later connections tunnel opaque and are
  logged like destination-only flows. The refused connection itself is lost:
  the client sees one TLS failure and recovers on retry. Under
  `--audit-decrypt-fail-closed` every attempt is refused and logged. Before
  Batch 4 this was not implemented: a refused connection left no record, and
  retries kept failing (checked against mitmdump 11.1.3).
- **`blocked` record (Batch 2).** At shutdown the addon reads the gateway's
  REJECT counters (`iptables`/`ip6tables -L TRIGON_EGRESS`, the rules tagged
  `trigon-blocked:<name>`) and appends one more chained record, after the
  connection records:

  ```jsonc
  {"v": 2, "prev": "…", "ts": "…", "type": "blocked",
   "blocked": {"udp":   {"packets": 12, "bytes": 840},
               "icmp":  {"packets": 3,  "bytes": 252},
               "other": {"packets": 0,  "bytes": 0},
               "ipv6":  {"packets": 0,  "bytes": 0}},
   "error": "…"}                    // only if a counter listing failed
  ```

  Records without `type` are connection records. Counters are packets, not
  connections (a retrying client counts several times), and cumulative: an
  addon reload writes an earlier snapshot, and the summary uses the last one.
  A failed listing is reported in `error` rather than as zeros. Batch 3 adds
  `"dns"`: agent packets to 127.0.0.11 that bypassed the DNS listener (should
  stay 0).
- **`dns` record (Batch 3).** One chained record per DNS query message the
  agent sends (retransmissions included), written when the query arrives at
  the dns-mode listener, before anything is forwarded:

  ```jsonc
  {"v": 2, "prev": "…", "ts": "…", "type": "dns",
   "transport": "udp" | "tcp",
   "qname": "c2VjcmV0.evil.example",  // in full: names can carry data
   "qtype": "A",                      // name, or "TYPE<n>" (RFC 3597)
   "questions": [{"qname": "…", "qtype": "…"}],  // only if more than one
   "opcode": 5,                       // only if not a standard QUERY
   "bytes_out": 41,                   // the query's wire size
   // one of:
   "rcode": "NOERROR", "answers": ["93.184.215.14"],  // resolved by mitmproxy (A/AAAA)
   "upstream": "127.0.0.11:53",       // other types: forwarded there
   "error": "…"}                      // could not be resolved
  ```

  A forwarded query's answer is not logged (it is inbound). Logging at
  request time rather than at the response means a forwarded query that never
  gets an answer, or reuses an earlier query's id, is still recorded.
- **Never** written: request/response bodies; `Authorization` /
  `Proxy-Authorization` headers; API keys; query-string tokens (NFR-1). Path is
  recorded with the query string stripped.
- IP-literal connections: `dst_host: ""`, logged by `dst_ip` (NFR-3 caveat b).

### 5.2 Session summary (`summary-<compose-project>-<ts>.txt`)
Human-readable: hash-chain status and head hash, total requests, DNS queries
(counted apart from requests), unique destinations (sorted by count), total
bytes, first/last timestamp, decrypted vs metadata-only counts, blocked
packets, every unique DNS query name with its count and types, and — when
there are neither connections nor DNS queries — an explicit
`0 outbound requests, 0 DNS queries — zero-egress verified` line (FR-9).
Under `--air-gap` it adds the internal-only zero-egress statement (§3.3).
Agent-chosen strings (query names, hosts) are escaped for the terminal.

### 5.3 Location and layout (D7)
```
${TRIGON_AUDIT_DIR:-${XDG_STATE_HOME:-~/.local/state}/trigon/audit}/   # 0700
  <project-slug>/                          # 0700; basename + cksum of the full path
    session-<compose-project>-<ts>.jsonl   # 0444, the machine log
    summary-<compose-project>-<ts>.txt     # 0444, written by C3
```
- `<compose-project>` is the per-launch `trigon-<name>-<6 hex>` (§7), so two
  concurrent sessions on one project never write the same file.
- The deny-list in `mount_denied_reason()` (threat-model G1) covers the root,
  everything under it and every directory that contains it (e.g. `~/.local`).
  It applies to every launch, not only `--audit` ones, so no agent container can
  mount a finished log. `--allow-unsafe-mount` overrides it with a warning, as
  for the rest of G1.
- During the session the sidecar writes to a private `mktemp -d` dir (D3). The
  finalize step copies the log here, writes the summary and chmods both 0444.
  If the directory can't be created, the work dir is kept and its path printed,
  never deleted.
- The project's `audit-log/` is no longer written.

### 5.4 Hash chain (schema v2)

**Construction.** Each line is the JSON record, serialized ASCII-only with
sorted keys and no spaces. Its `prev` field is the lowercase hex sha256 of the
previous line's exact bytes (without the newline). The first record's `prev` is
the fixed GENESIS value: 64 zeros. The **head** is the sha256 of the last line,
or GENESIS for an empty log. The addon serializes, links and writes each line
under one lock. If mitmproxy reloads the addon, it resumes from the file's last
line.

**Verification.** `lib/audit_summary.py` is strict: every line must be a v2
object whose `prev` matches, and blank, malformed or unterminated lines fail.
It writes the chain status and head into the summary. `trigon-up.sh` prints the
head at session end, and `audit_summary.py --verify LOG [HEAD]` re-checks a log
later, optionally against the recorded head.

What the chain **does** guarantee:
- An edit to any line but the last, a deletion of any line but the last, any
  reordering, or an insertion fails verification on its own, because the next
  line's `prev` no longer matches.
- Checked against the head recorded at session end, **any** change is detected,
  including an edit to the last line and lines cut off the end.

What it does **not** guarantee:
- **Tail truncation is caught only against the recorded head.** Removing the
  last *k* lines leaves a valid, shorter chain. An emptied file verifies as a
  valid zero-record log.
- **It is not a signature.** The chain is unkeyed, so anyone with write access
  to the file can rewrite it and recompute every hash. Only a head kept outside
  the audit directory exposes that. The summary file doesn't help, because it
  sits next to the log and can be rewritten along with it.
- **It doesn't make the log immutable.** Modes 0444 and 0700 prevent
  accidents, but the owning user can chmod them and root ignores them.
  Protection from the *agent* comes from the location (the deny-list), not from
  the chain.
- **It says nothing about traffic the gateway never saw.** Completeness is §3
  and Batches 2–3. The chain also starts with the addon: a compromised gateway
  can write a consistent but false chain.

Stronger options, not implemented: anchoring the head somewhere external (a
commit, a ticket, an RFC 3161 timestamp), or signing it with a key the agent
never sees.

## 6. Interfaces — flag surface

| Flag | Effect |
|------|--------|
| `--audit` | Enable audit gateway; destination-only logging (default depth). |
| `--audit-decrypt` | Add TLS interception for CA-accepting flows; inject session CA into the agent trust store; capture method/path/status (redacted). |
| `--audit-decrypt-fail-closed` | On MITM refusal, **drop** the flow instead of pass-through-SNI (D2 strict variant). No effect without `--audit-decrypt`. |
| `--audit-allow-degraded` | Opt into **fail-open**: if the gateway can't start, launch unaudited with a loud warning (default is fail-closed, NFR-5). |

Guards:
- `--audit` + `--playwright` → **refuse** (host netns unobservable; FR-7),
  mirroring `:652-655`.
- `--audit-decrypt` / `--audit-decrypt-fail-closed` without `--audit` → error.
- `--audit` implies the agent goes on the internal net; if combined with
  `--air-gap`, no dual-homed egress leg is added (§3.3).

## 7. Service orchestration & lifecycle

1. **Assembly:** `--audit` appends the generated `audit-gw` fragment to
   `COMPOSE_FILES` and reassigns the agent to the internal net (air-gap-style).
2. **Startup (fail-closed, NFR-5):** agent `depends_on: audit-gw:
   condition: service_healthy` (mirrors the litellm healthcheck pattern
   `:439-444`). If `audit-gw` is unhealthy, compose never starts the agent →
   the session does not run unaudited. `--audit-allow-degraded` relaxes this.
   Healthy (`compose/audit/healthcheck.py`) means the transparent listener
   accepts a TCP connection **and** the DNS listener answers a TXT query for
   `trigon-healthcheck.invalid` with the marker only the audit addon sets — so
   a gateway whose DNS isn't being logged never turns healthy (Batch 3).
3. **Runtime:** all agent egress transits `audit-gw`; each flow is appended to the
   JSONL on the sidecar-only mount.
4. **Session end:** `trigon-up.sh` invokes `lib/audit_summary.py` on the JSONL to
   write the summary; the `cleanup` trap removes generated fragments + CA material
   (NFR-7). The JSONL + summary are exported to the D7 directory (§5.3) and the
   chain head is printed (§5.4). Finalize runs from the
   `cleanup` trap, so the log is exported even when the session exits non-zero or
   the launcher is interrupted.
5. **Isolation between sessions:** every compose call carries a per-launch
   project, `-p trigon-<name>-<6 hex>`, so each session has its own `audit-gw`,
   networks and litellm sidecar. Finalize's `rm --stop audit-gw` therefore stops
   only this session's gateway, and `compose down` at exit removes the session's
   networks.

## 8. NFR design mapping

| NFR | Design realization |
|-----|--------------------|
| NFR-1 redaction | Destination-only mode records no path/header/body by construction. Decrypt-mode addon strips `Authorization`/`Proxy-Authorization`, API keys, query tokens; never writes bodies. |
| NFR-2 cert-pinning | Decrypt path injects the CA (`NODE_EXTRA_CA_CERTS` for Claude Code/Node). Verification step in Build & Test: confirm the agent's *own* provider calls still succeed under decrypt; D2 pass-through prevents a pinned provider call from breaking the run. |
| NFR-3 completeness | The agent shares the sidecar's netns and holds no `NET_ADMIN`, so the sidecar's rules are its only way out (D1-A). Every outbound TCP connection is logged by destination and every DNS query by name; UDP, ICMP, IPv6 and other protocols are rejected and counted (§3.1). Documented caveats: the DNS caveats in §3.1; metadata mode can't see content; IP-literals logged by IP; guarantee holds only for the gateway topology → FR-7 refuses host-net. |
| NFR-4 tamper-resistance | During the session the log is on a **sidecar-only** bind mount (D3). Afterwards it is exported to a deny-listed host dir (0700/0444) that no agent can mount, and a sha256 hash chain, whose head is printed at session end, makes later edits detectable (D7, §5.4). |
| NFR-5 fail-closed | `depends_on: service_healthy`; no agent launch if gateway unhealthy, and healthy requires the DNS listener to answer through the addon (§7). `--audit-allow-degraded` opts into fail-open. |
| NFR-6 pinned image | mitmproxy pinned by digest (D4). |
| NFR-7 cleanup | Generated fragment, CA material, temp config in `TEMP_FILES`; removed by `cleanup` trap on EXIT/INT/TERM. |
| NFR-8 testability | `--dry-run` surfaces the fragment; `tests/cli/audit.bats` + `tests/test_audit_summary.py` (+ PBT). |
| NFR-9 least-privilege | `audit-gw` is `cap_drop: ALL` + `cap_add: [NET_ADMIN, DAC_OVERRIDE]` — NET_ADMIN for the iptables REDIRECT/REJECT rules (and reading their counters), DAC_OVERRIDE so root can write the log/CA into the host-owned (`mktemp`, uid-1000) bind mount (dropping ALL strips DAC_OVERRIDE, so uid-0 is otherwise blocked by ordinary perms). Both scoped to the sidecar; the agent keeps `cap_drop: ALL`. |
| NFR-10 hard vs soft | Completeness (routing) unbypassable; decryption (CA trust) cooperative. Docs/`--help` never call `--audit-decrypt` unbypassable; pass-through default keeps completeness when decrypt fails. |

## 9. Test design (for Build & Test)

- **`tests/cli/audit.bats`** (no Docker, via `--dry-run`):
  - `--audit` emits an `audit-gw` service + reassigns the agent to the internal net.
  - `audit-gw` has `cap_add: NET_ADMIN` and the agent does **not**.
  - `--audit` + `--playwright` refuses to launch.
  - `--audit-decrypt-fail-closed` / `--audit-decrypt` without `--audit` errors.
  - `--air-gap --audit` adds no external gateway leg.
  - agent `depends_on: audit-gw` healthy (fail-closed); `--audit-allow-degraded` drops it.
  - `audit-gw` (and only it) gets the IPv6-off and `route_localnet` sysctls;
    the real `entrypoint.sh` run against fake `iptables`/`mitmdump` installs
    the redirect and reject rules before mitmdump starts, and fails closed when
    IPv6 is on or a rule can't be installed.
  - DNS (Batch 3): the :53 jumps are inserted at the top of nat OUTPUT, the
    udp/53 ACCEPT is gone and the 127.0.0.11 REJECT sits before the lo ACCEPT;
    mitmdump gets the dns listener on the redirect port; the fragment's
    healthcheck runs `healthcheck.py`, which is healthy only with the addon's
    answer (fake listeners: addon, plain resolver, silent, absent).
- **`tests/test_audit_summary.py`** (host-side unit + PBT, NFR-8/PBT-02/03/07/08/09):
  - round-trip: serialize records → parse → summary counts match (PBT).
  - malformed/partial lines are skipped without crashing (PBT robustness).
  - redaction: no `Authorization`/key/token substrings survive into any output.
  - empty log → "0 outbound requests" summary; a DNS-only log is not zero-egress.
  - `--air-gap`: internal-only connections and answers → verified; a public
    connection, an unrecorded address or a public DNS answer → NOT verified;
    failed connects and forwarded queries don't break the claim.
  - `dns` records: answered / forwarded / failed / multi-question queries, the
    healthcheck sentinel answered and not logged; summary names escaped.
  - hash chain (v2): addon output verifies, and the head is the hash of the last
    line. PBT: any single-line edit, delete or reorder is detected, by the chain
    alone unless only the last line is touched, otherwise by the recorded head.
- **Live-container verification (parked — no Docker in dev sessions):** enforced
  routing (agent cannot reach the internet except via `audit-gw`); `--audit-decrypt`
  doesn't break Claude Code's own provider calls; `--air-gap --audit` zero-egress.

## 10. Open items carried to Construction / Functional Design

- Exact mechanism to pin the agent's default route to `audit-gw` in Compose
  without granting the agent `NET_ADMIN` (the crux of D1-A feasibility; decides
  whether the B fallback is needed).
- Concrete litellm ordering (§3.2) against a live stack.
- mitmproxy addon shape for JSONL + redaction; digest pin selection.
- Whether `--playwright-headless` egress is confirmed to transit the gateway in a
  live run (expected yes; verify).

## 11. Prior art / differentiation
VibePod (verified, see requirements §Prior Art) is the inverse: always-decrypt but
**cooperative/bypassable** completeness — a developer inspection tool. Trigon
`--audit` is **enforced/unbypassable completeness + destination-only depth by
default** — a compliance artifact. Carry this framing into the README.
