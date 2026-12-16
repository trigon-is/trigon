#!/usr/bin/env bash
# pass/fail/skip/info always return 0, so `cond && pass … || fail …` is a safe
# if/else here; the backticks in the prompts are literal text for the agent.
# shellcheck disable=SC2015,SC2016
# AgentSight runc spike (docs/internal/agentsight-feasibility.md §7, steps 1–8).
# Answers: can a pinned AgentSight release, run on the host, capture a Trigon
# agent's LLM traffic, tool calls and child processes, per container, without
# keeping secrets? Each step prints a "why" line, PASS/FAIL/SKIP and notes; the
# end prints the decision-rule inputs (§7).
#
#   1. baseline on the host   (sudo agentsight record -- claude -p …)
#   2. into a Trigon container (no --audit): binary discovery, attribution,
#      child processes
#   3. --audit --audit-decrypt: destinations agree, plaintext still captured
#   4. OpenCode (Bun / BoringSSL) in its Trigon image
#   5. evasion: curl / Python / Node / static Go HTTPS from the agent's tools,
#      which give plaintext and which only a connect()
#   6. two concurrent sessions: kept apart?
#   7. secrets: API key / OAuth tokens in any DB, export or log?
#   8. a longer session: crashes, drops, CPU/RSS
#  6b. (after run 2) does sslsniff's own pid filter (debug ssl … -- -p PID)
#      keep two concurrent sessions apart, where record's pinned binary can't?
#
# Needs Docker, eBPF and sudo, so run it on the host as your normal user (not
# with sudo: --audit refuses uid 0). It asks for your sudo password once and
# runs only agentsight (plus chown/kill/rm on its own files) as root.
#
# The release binaries need glibc 2.39 (built on Ubuntu 24.04). On an older
# host (22.04: 2.35) the script runs the same pinned binary in a privileged
# Ubuntu 24.04 container with the host's PID namespace (upstream's docs/
# docker.md recipe, minus the host /usr and /lib mounts that would bring the
# old glibc back). The binary is bind-mounted read-only, so the sha256 pin
# still holds. Container mode differs in one way: step 1 attaches to an
# already-started claude instead of launching it under record.
#
#   tests/spike/agentsight-spike.sh                 # all steps, ~20–30 min
#   SPIKE_STEPS="1 2 5 7" tests/spike/agentsight-spike.sh
#
# Install the pinned AgentSight first: tests/spike/install-agentsight.sh (the
# preflight says so if it is missing). Uses the smoke login (~/.trigon-settings-smoke, as
# in tests/smoke/) or ANTHROPIC_API_KEY, and the host's own `claude` login for
# step 1. Works in /tmp/trigon-spike-agentsight; containers are named spike-*.
# Every run uses fresh random tags, so a tag found in a DB came from this run.
# Captured DBs hold prompts and responses: the work dir is mode 0700, delete
# it when done.
set -uo pipefail

AS_VERSION="v1.0.36"   # 2026-11-26; pinned for the spike
AS_SHA256_x86_64="d501f5626ac3c132e7071533cc8991e0d07af78554a2b46d0e6d907fed5c831e"
AS_SHA256_aarch64="95e0c853494d9cbfb6a276ecd398f1b864e5784fe60e1f22be500e2009a2bede"
GO_IMAGE="${SPIKE_GO_IMAGE:-golang:1.23-alpine}"   # builds the static Go probe (step 5)
# Container mode only: AgentSight's runner image. ubuntu:24.04 index digest
# (2026-12-15); libelf for the embedded probes; the docker CLI for docker://.
RUNNER_BASE="ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391"
RUNNER_CLI="${SPIKE_DOCKER_CLI_IMAGE:-docker:27-cli}"
RUNNER="trigon-spike-agentsight-runner:$AS_VERSION"

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TRIGON="${SPIKE_TRIGON:-$REPO/trigon-up.sh}"
WORK="${SPIKE_WORK:-/tmp/trigon-spike-agentsight}"
SMOKE_SETTINGS="${SMOKE_SETTINGS:-$HOME/.trigon-settings-smoke}"
AUDIT_ROOT="${TRIGON_AUDIT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/trigon/audit}"
CLAUDE_IMAGE="claude-code-dev:latest"
OPENCODE_IMAGE="opencode-dev:latest"
GW_IMAGE="${TRIGON_AUDIT_IMAGE:-trigon-audit-gw:latest}"
STEPS=" ${SPIKE_STEPS:-1 2 3 4 5 6 6b 7 8} "
SESSION_TIMEOUT="${SPIKE_SESSION_TIMEOUT:-420}"
rtag() { printf 't%s' "$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"; }

PASSES=0; FAILS=0; SKIPS=0; RESULTS=""; CUR=""; CUR_F=0; CUR_P=0
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'; else B=; G=; R=; Y=; C=; N=; fi
step() { printf '\n%s━━ %s%s\n' "$B" "$1" "$N"; printf '   why: %s\n' "$2"; }
pass() { printf '   %sPASS%s %s\n' "$G" "$N" "$1"; PASSES=$((PASSES+1)); }
fail() { printf '   %sFAIL%s %s\n' "$R" "$N" "$1"; FAILS=$((FAILS+1)); }
skip() { printf '   %sSKIP%s %s\n' "$Y" "$N" "$1"; SKIPS=$((SKIPS+1)); }
info() { printf '   %sINFO%s %s\n' "$C" "$N" "$1"; }
note() { printf '        %s\n' "$1"; }
want() { [[ "$STEPS" == *" $1 "* ]]; }
# begin N / end_step: a step's verdict is FAIL if any check failed, SKIP if it
# only skipped, else PASS. Collected for the decision-rule summary.
begin() { CUR="$1"; CUR_F=$FAILS; CUR_P=$PASSES; }
end_step() {
  local v=PASS
  if (( FAILS > CUR_F )); then v=FAIL
  elif (( PASSES == CUR_P )); then v=SKIP; fi
  RESULTS="$RESULTS $CUR:$v"
}
# Container mode: the pinned binary, read-only, in the runner image. One-shot
# commands (report, --version) run unprivileged as the user; recorders run
# privileged in the host PID namespace (see rec_start).
DOCKER_SOCK="${DOCKER_HOST:-unix:///var/run/docker.sock}"; DOCKER_SOCK="${DOCKER_SOCK#unix://}"
as_oneshot() {
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$AS:/usr/local/bin/agentsight:ro" \
    -v "$WORK:$WORK" -w "$WORK" "$RUNNER" agentsight "$@"
}
as_report() { if [[ $AS_MODE == host ]]; then "$AS" "$@"; else as_oneshot "$@"; fi; }
verdict() { local r; for r in $RESULTS; do [[ "${r%%:*}" == "$1" ]] && { echo "${r#*:}"; return; }; done; echo "not run"; }

# ── 0. Preflight ──────────────────────────────────────────────────────────────
step "0. Preflight" "the spike needs the pinned AgentSight, sudo, Docker, the agent images and a login."
[[ "$(id -u)" -ne 0 ]] || { fail "run this as your normal user, not with sudo (--audit refuses uid 0; the script asks for sudo itself)"; exit 1; }
[[ "$(uname -s)" == Linux ]] || { fail "eBPF capture is Linux-only"; exit 1; }
command -v docker >/dev/null || { fail "docker not found — run this on the Docker host"; exit 1; }
command -v python3 >/dev/null || { fail "python3 not found"; exit 1; }
command -v script >/dev/null || { fail "'script' (util-linux) not found — needed for the OpenCode session's pty"; exit 1; }
note "kernel $(uname -r), docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?'), $(uname -m)"
[[ -r /sys/kernel/btf/vmlinux ]] && note "BTF: /sys/kernel/btf/vmlinux present" || note "BTF: /sys/kernel/btf/vmlinux missing (CO-RE probes may fail)"

case "$(uname -m)" in
  x86_64) AS_ASSET=agentsight-x86_64; AS_SHA="$AS_SHA256_x86_64" ;;
  aarch64|arm64) AS_ASSET=agentsight-aarch64; AS_SHA="$AS_SHA256_aarch64" ;;
  *) fail "no AgentSight release for $(uname -m)"; exit 1 ;;
esac
AS="${AGENTSIGHT:-$(command -v agentsight || true)}"
install_hint() { note "Install the pinned release, then re-run:  $REPO/tests/spike/install-agentsight.sh"; }
if [[ -z "$AS" || ! -x "$AS" ]]; then
  fail "agentsight not found"; install_hint; exit 1
fi
as_sha="$(sha256sum "$AS" | cut -d' ' -f1)"
if [[ "$as_sha" == "$AS_SHA" ]]; then
  pass "$AS is the pinned $AS_VERSION ($AS_ASSET, sha256 ${AS_SHA:0:12}…)"
else
  fail "$AS is not the pinned $AS_VERSION $AS_ASSET (sha256 ${as_sha:0:12}…)"
  install_hint; exit 1
fi
note "sudo is needed for the eBPF probes (agentsight) and for kill/chown/rm on its own files"
sudo -v || { fail "sudo failed"; exit 1; }
( while kill -0 $$ 2>/dev/null; do sudo -n true 2>/dev/null; sleep 50; done ) &
SUDO_KEEPALIVE=$!
pass "sudo ok"
case "$WORK" in /|"") fail "refusing SPIKE_WORK='$WORK'"; exit 1 ;; esac
sudo -n rm -rf "$WORK" || { fail "could not clear $WORK"; exit 1; }
mkdir -p "$WORK/as" && chmod 0700 "$WORK"
note "work dir: $WORK (captures land in $WORK/as)"

# host: run the binary directly; container: it can't run here (glibc). Any
# GLIBC message counts, even when --version itself works: on glibc 2.35 the
# main binary only warns ("weak version"), but the probes it unpacks
# (sslsniff, …) need 2.38 and die at start-up (host run 1, 2026-12-15).
asv="$("$AS" --version 2>&1)"; asrc=$?
if grep -q GLIBC <<<"$asv"; then
  AS_MODE=container
  info "this host's glibc ($(ldd --version 2>/dev/null | head -1 | awk '{print $NF}')) is too old for the release binary — running it in an Ubuntu 24.04 container"
  note "$(head -1 <<<"$asv")"
  if docker build -q -t "$RUNNER" - >"$WORK/runner-build.log" 2>&1 <<DOCKERFILE
FROM $RUNNER_CLI AS cli
FROM $RUNNER_BASE
RUN apt-get update && apt-get install -y --no-install-recommends libelf1t64 zlib1g ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY --from=cli /usr/local/bin/docker /usr/local/bin/docker
DOCKERFILE
  then
    pass "built the runner image $RUNNER"
  else
    fail "could not build the runner image:"; tail -5 "$WORK/runner-build.log"; exit 1
  fi
  if asv="$(as_oneshot --version 2>&1)"; then
    pass "runs in the container: $(head -1 <<<"$asv")"
  else
    fail "agentsight does not run in the runner container either:"; note "$asv"; exit 1
  fi
elif [[ $asrc -eq 0 ]]; then
  AS_MODE=host; note "runs on this host: $(head -1 <<<"$asv")"
else
  fail "$AS --version fails:"; note "$asv"; exit 1
fi
# A binary run as root must not be writable by the user (or anyone else).
if [[ -w "$AS" || "$(stat -c %u "$AS")" != 0 ]]; then
  note "warning: $AS is not root-owned/read-only — anything that can write it gets root via this script's sudo"
fi


AS_DOCKER=1
if [[ $AS_MODE == container ]] && [[ -S "$DOCKER_SOCK" ]] && docker run --rm -v "$DOCKER_SOCK:/var/run/docker.sock" "$RUNNER" docker version >/dev/null 2>&1; then
  pass "the runner container reaches this Docker daemon (AgentSight's docker:// lookup runs 'docker inspect' in it)"
elif [[ $AS_MODE == host ]] && sudo -n docker version >/dev/null 2>&1; then
  pass "root reaches the same Docker daemon (AgentSight's docker:// lookup runs 'docker inspect' as root)"
else
  AS_DOCKER=0
  info "AgentSight can't reach this Docker daemon (rootless Docker or a user context?) — targets fall back to /proc/<pid>/exe instead of docker://"
fi

if docker run --rm --entrypoint sh "$CLAUDE_IMAGE" -c 'command -v claude && command -v curl && command -v python3 && command -v node' >/dev/null 2>&1; then
  ccv="$(docker run --rm --entrypoint sh "$CLAUDE_IMAGE" -c 'claude --version 2>/dev/null | head -1; f=$(readlink -f "$(command -v claude)"); printf "%s " "$f"; head -c2 "$f" | grep -q "#!" && echo "(script → node)" || echo "(native ELF)"' 2>/dev/null | tr '\n' ' ')"
  pass "$CLAUDE_IMAGE has claude, curl, python3, node — claude: $ccv"
else
  fail "$CLAUDE_IMAGE missing or without claude/curl/python3/node — build it: $REPO/build.sh claude-code dev"; exit 1
fi

AUTH_ARGS=()
if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
  AUTH_ARGS=(--api); pass "using ANTHROPIC_API_KEY for the Trigon sessions"
elif [[ -f "$SMOKE_SETTINGS/.claude/.credentials.json" ]]; then
  pass "using the smoke login in $SMOKE_SETTINGS"
else
  fail "no login for the Trigon sessions. Do this once, then re-run:"
  note "  CLAUDE_SETTINGS_DIR=$SMOKE_SETTINGS $TRIGON /tmp/trigon-spike-login --name smoke-login"
  note "  (inside: /login, finish the browser login, then /exit)"
  exit 1
fi


# ── helpers ───────────────────────────────────────────────────────────────────
# q.py: read-only queries over AgentSight DBs (schema: ext/analysis/src/sinks/
# sqlite.rs in v1.0.36) and Trigon audit logs. Tolerates missing tables.
cat >"$WORK/q.py" <<'PY'
import json, os, sqlite3, sys

def db(path):
    con = sqlite3.connect("file:%s?mode=ro" % path, uri=True)
    con.row_factory = sqlite3.Row
    return con

def tables(con):
    return [r[0] for r in con.execute("select name from sqlite_master where type='table'")]

def cols(con, t):
    return [r[1] for r in con.execute("pragma table_info(%s)" % t)]

def rows_with(con, needle):
    """(table, row) for every row whose text columns contain needle."""
    for t in tables(con):
        cs = cols(con, t)
        where = " or ".join("instr(cast(%s as text), ?) > 0" % c for c in cs)
        for r in con.execute("select * from %s where %s" % (t, where), [needle] * len(cs)):
            yield t, r

def descendants(con, root):
    kids = {}
    for r in con.execute("select pid, ppid from process_nodes"):
        kids.setdefault(r["ppid"], set()).add(r["pid"])
    seen, todo = {root}, [root]
    while todo:
        for k in kids.get(todo.pop(), ()):
            if k not in seen:
                seen.add(k); todo.append(k)
    return seen

cmd, args = sys.argv[1], sys.argv[2:]
if cmd == "counts":                       # counts DB → "t=n t=n …"
    con = db(args[0])
    print(" ".join("%s=%d" % (t, con.execute("select count(*) from %s" % t).fetchone()[0]) for t in sorted(tables(con))))
elif cmd == "find":                       # find DB NEEDLE → hits=N tables=… pids=…
    con = db(args[0]); per = {}; pids = set()
    for t, r in rows_with(con, args[1]):
        per[t] = per.get(t, 0) + 1
        for k in ("pid", "related_pid"):
            if k in r.keys() and r[k]:
                pids.add(r[k])
    print("hits=%d tables=%s pids=%s" % (sum(per.values()), ",".join("%s:%d" % kv for kv in sorted(per.items())) or "-",
                                         ",".join(map(str, sorted(pids))) or "-"))
elif cmd == "toolcalls":                  # toolcalls DB NEEDLE → n=… names=…
    con = db(args[0])
    if "tool_calls" not in tables(con):
        print("n=0 names=- (no tool_calls table)"); sys.exit()
    rs = [r for r in con.execute("select tool_name, input_json from tool_calls") if args[1] in (r["input_json"] or "")]
    print("n=%d names=%s" % (len(rs), ",".join(sorted({r["tool_name"] or "?" for r in rs})) or "-"))
elif cmd == "markers":                    # markers DB PREFIX N SUFFIX → distinct PREFIX<i>SUFFIX found in tool_calls
    con = db(args[0]); pre, n, suf = args[1], int(args[2]), args[3]
    blob = " ".join((r["input_json"] or "") for r in con.execute("select input_json from tool_calls")) if "tool_calls" in tables(con) else ""
    print(sum(1 for i in range(1, n + 1) if "%s%d%s" % (pre, i, suf) in blob))
elif cmd == "procs":                      # procs DB ROOTPID COMM… → total, under root, foreign, comms seen
    con = db(args[0]); root = int(args[1])
    if "process_nodes" not in tables(con):
        print("total=0 under_root=0 foreign=0 seen=-"); sys.exit()
    rs = list(con.execute("select pid, comm, argv_json from process_nodes"))
    under = descendants(con, root)
    foreign = [r for r in rs if r["pid"] not in under]
    seen = sorted({r["comm"] for r in rs if r["comm"] in args[2:]})
    print("total=%d under_root=%d foreign=%d seen=%s foreign_comms=%s" % (
        len(rs), len(rs) - len(foreign), len(foreign), ",".join(seen) or "-",
        ",".join(sorted({r["comm"] or "?" for r in foreign}))[:200] or "-"))
elif cmd == "net":                        # net DB COMM → audit/network rows for that comm
    con = db(args[0]); n = 0; kinds = set(); targets = set()
    if "audit_events" in tables(con):
        for r in con.execute("select audit_type, action, target from audit_events where comm = ?", [args[1]]):
            if r["audit_type"] not in ("file", "process") or "net" in (r["action"] or "").lower():
                n += 1; kinds.add("%s/%s" % (r["audit_type"], r["action"])); targets.add(r["target"] or "?")
    if "network_targets" in tables(con):
        for r in con.execute("select host from network_targets where comm = ?", [args[1]]):
            n += 1; kinds.add("network_targets"); targets.add(r["host"])
    print("n=%d kinds=%s targets=%s" % (n, ",".join(sorted(kinds)) or "-", ",".join(sorted(targets))[:160] or "-"))
elif cmd == "audit_types":                # audit_types DB → type/action=count …
    con = db(args[0])
    if "audit_events" in tables(con):
        print(" ".join("%s/%s=%d" % (r[0], r[1], r[2]) for r in con.execute(
            "select audit_type, action, count(*) from audit_events group by 1, 2 order by 3 desc limit 15")))
elif cmd == "hosts":                      # hosts DB → hosts AgentSight saw (LLM calls + network targets)
    con = db(args[0]); hs = set()
    for t in ("llm_calls", "network_targets"):
        if t in tables(con):
            hs |= {r[0] for r in con.execute("select distinct host from %s" % t) if r[0]}
    print(" ".join(sorted(hs)))
elif cmd == "findssl":                    # findssl DB NEEDLE → hits in TLS-derived rows only (not argv/process rows)
    con = db(args[0]); n = 0
    def hit(t, want, where="1"):
        cs = [c for c in want if c in cols(con, t)]
        if not cs: return 0
        expr = " || ".join("coalesce(cast(%s as text),'')" % c for c in cs)
        return con.execute("select count(*) from %s where %s and instr(%s, ?) > 0" % (t, where, expr), [args[1]]).fetchone()[0]
    if "llm_calls" in tables(con):
        n += hit("llm_calls", ("request_body_json", "response_body_json", "path"))
    if "audit_events" in tables(con):
        n += hit("audit_events", ("details_json", "target", "summary"), "audit_type = 'llm'")
    print("hits=%d" % n)
elif cmd == "toolargs":                   # toolargs DB CMD → raw bodies holding a tool_use with {"command": CMD…}
    con = db(args[0]); req = resp = 0
    pats = ['"command":"%s' % args[1], '"command": "%s' % args[1], '\\"command\\":\\"%s' % args[1], '\\"command\\": \\"%s' % args[1]]
    if "llm_calls" in tables(con):
        for r in con.execute("select request_body_json, response_body_json from llm_calls"):
            req += any(p in (r[0] or "") for p in pats); resp += any(p in (r[1] or "") for p in pats)
    print("in_requests=%d in_responses=%d" % (req, resp))
elif cmd == "toolsample":                 # toolsample DB → what tool_calls holds (names, sources, input prefix)
    con = db(args[0])
    if "tool_calls" in tables(con):
        cs = cols(con, "tool_calls")
        pick = lambda c: c if c in cs else "''"
        for r in con.execute("select %s, %s, substr(coalesce(%s,''), 1, 90) from tool_calls limit 8"
                             % (pick("tool_name"), pick("view_source"), pick("input_json"))):
            print("%s | %s | %s" % (r[0], r[1], (r[2] or "").replace("\n", " ")))
elif cmd == "llm":                        # llm DB → n=… hosts=… with_resp=…
    con = db(args[0])
    if "llm_calls" not in tables(con):
        print("n=0"); sys.exit()
    rs = list(con.execute("select host, model, response_body_json from llm_calls"))
    print("n=%d with_response=%d hosts=%s models=%s" % (len(rs), sum(1 for r in rs if r["response_body_json"]),
          ",".join(sorted({r["host"] or "?" for r in rs})), ",".join(sorted({r["model"] or "?" for r in rs}))))
elif cmd == "auditlog":                   # auditlog LOG → "hosts | hosts and IPs" of connection records
    hs, alln = set(), set()
    for line in open(args[0]):
        try: r = json.loads(line)
        except ValueError: continue
        if r.get("type") is None and (r.get("dst_host") or r.get("dst_ip")):
            hs.add(r.get("dst_host") or r.get("dst_ip"))
            alln |= {v for v in (r.get("dst_host"), r.get("dst_ip")) if v}
    print("%s | %s" % (" ".join(sorted(hs)), " ".join(sorted(alln))))
elif cmd == "infile":                     # infile NEEDLE FILE… → files that contain NEEDLE
    hit = [f for f in args[1:] if os.path.isfile(f) and args[0].encode() in open(f, "rb").read()]
    print(" ".join(os.path.basename(f) for f in hit))
elif cmd == "secrets_collect":            # secrets_collect OUT CREDFILE… → label<TAB>value lines (0600)
    out, found = args[0], []
    def walk(o, path):
        if isinstance(o, dict):
            for k, v in o.items(): walk(v, path + [k])
        elif isinstance(o, str) and len(o) >= 20 and any(w in path[-1].lower() for w in ("token", "key", "secret")):
            found.append((".".join(path), o))
    if os.environ.get("ANTHROPIC_API_KEY"):
        found.append(("env:ANTHROPIC_API_KEY", os.environ["ANTHROPIC_API_KEY"]))
    for f in args[1:]:
        try: walk(json.load(open(f)), [f.replace(os.path.expanduser("~"), "~", 1)])
        except (OSError, ValueError): pass
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        for label, v in found: fh.write("%s\t%s\n" % (label, v))
    print(len(found))
elif cmd == "secrets_scan":               # secrets_scan SECRETS FILE… → one line per secret, values never printed
    secrets = [l.rstrip("\n").split("\t", 1) for l in open(args[0]) if "\t" in l]
    blobs = {f: open(f, "rb").read() for f in args[1:] if os.path.isfile(f)}
    for label, v in secrets:
        mid = v[8:-8] if len(v) >= 28 else v
        full = [os.path.basename(f) for f, b in blobs.items() if v.encode() in b]
        part = [os.path.basename(f) for f, b in blobs.items() if mid.encode() in b and os.path.basename(f) not in full]
        print("%s\tfull=%s\tmiddle=%s" % (label, ",".join(full) or "-", ",".join(part) or "-"))
PY
q() { python3 "$WORK/q.py" "$@"; }
# cpu.py PID → CPU seconds of PID and its live descendants (run as root).
cat >"$WORK/cpu.py" <<'PY'
import os, sys
root, tck, kids = int(sys.argv[1]), os.sysconf("SC_CLK_TCK"), {}
def stat(p):
    f = open("/proc/%d/stat" % p).read().rsplit(")", 1)[1].split()
    return int(f[1]), sum(int(x) for x in f[11:15])   # ppid; utime stime cutime cstime
for d in os.listdir("/proc"):
    if d.isdigit():
        try: kids.setdefault(stat(int(d))[0], []).append(int(d))
        except OSError: pass
tot, todo = 0, [root]
while todo:
    p = todo.pop()
    try: tot += stat(p)[1]
    except OSError: pass
    todo += kids.get(p, [])
print("%.1f" % (tot / tck))
PY
kv() { sed -n "s/.*\\b$1=\\([^ ]*\\).*/\\1/p" <<<"$2"; }

# Recorders run as root in the background; NAME.pid holds agentsight's own PID
# (the sudo wrapper's PID is only used to reap it).
rec_start() {   # rec_start NAME agentsight-args… (stdout+stderr → NAME.log)
  local name="$1" i p; shift
  if [[ $AS_MODE == host ]]; then
    # shellcheck disable=SC2024  # the log is ours on purpose; only agentsight runs as root
    sudo -n sh -c 'echo $$ >"$1"; shift; exec "$@"' sh "$WORK/as/$name.pid" "$AS" "$@" \
      >"$WORK/as/$name.log" 2>&1 </dev/null &
    echo $! >"$WORK/as/$name.sudo"
  else
    # --pid=host: /proc and every PID are the host's, so -p, /proc/<pid>/exe
    # and the uprobes work as on the host; agentsight's PID in the container
    # is its host PID (stopped with kill, as in host mode).
    local sock=(); [[ $AS_DOCKER -eq 1 ]] && sock=(-v "$DOCKER_SOCK:/var/run/docker.sock")
    docker rm -f "spike-as-$name" >/dev/null 2>&1
    docker run --rm --name "spike-as-$name" --privileged --pid=host -v /sys:/sys:ro \
      -v "$AS:/usr/local/bin/agentsight:ro" -v "$WORK:$WORK" -w "$WORK" ${sock[@]+"${sock[@]}"} \
      "$RUNNER" agentsight "$@" >"$WORK/as/$name.log" 2>&1 </dev/null &
    echo $! >"$WORK/as/$name.sudo"
    for i in $(seq 1 30); do
      p="$(docker inspect -f '{{.State.Pid}}' "spike-as-$name" 2>/dev/null)"
      [[ -n "$p" && "$p" != 0 ]] && { echo "$p" >"$WORK/as/$name.pid"; break; }
      sleep 1
    done
  fi
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    if ! sudo -n kill -0 "$(cat "$WORK/as/$name.pid" 2>/dev/null || echo 0)" 2>/dev/null; then
      fail "recorder $name exited during start-up:"; tail_of "$WORK/as/$name.log"; return 1
    fi
  done
  local r; r="$(grep -a 'SSL attach target' "$WORK/as/$name.log" | head -1)"
  [[ -n "$r" ]] && note "$name: ${r#*✓ }"
  return 0
}
rec_alive() { sudo -n kill -0 "$(cat "$WORK/as/$1.pid" 2>/dev/null || echo 0)" 2>/dev/null; }
rec_stop() {    # rec_stop NAME → SIGTERM (graceful in agentsight, like SIGINT; a background job ignores SIGINT), wait ≤30 s, then KILL; sets REC_RC
  local name="$1" pid i
  pid="$(cat "$WORK/as/$name.pid" 2>/dev/null)" || { REC_RC=255; return; }
  sudo -n kill -TERM "$pid" 2>/dev/null
  for i in $(seq 1 30); do sudo -n kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if sudo -n kill -0 "$pid" 2>/dev/null; then
    note "$name still running 30 s after SIGTERM — sending SIGKILL (its DB may be incomplete)"; sudo -n kill -KILL "$pid" 2>/dev/null; sleep 2
  fi
  wait "$(cat "$WORK/as/$name.sudo")" 2>/dev/null; REC_RC=$?
  rm -f "$WORK/as/$name.pid"
  sudo -n chown -R "$(id -u):$(id -g)" "$WORK/as"
}
cleanup() {
  local f
  for f in "$WORK"/as/*.pid; do
    [[ -f "$f" ]] && sudo -n kill -TERM "$(cat "$f")" 2>/dev/null
  done
  sleep 2
  [[ "${AS_MODE:-}" == container ]] && for f in "$WORK"/as/*.pid; do
    [[ -f "$f" ]] && docker rm -f "spike-as-$(basename "$f" .pid)" >/dev/null 2>&1
  done
  sudo -n chown -R "$(id -u):$(id -g)" "$WORK" 2>/dev/null
  kill "${SUDO_KEEPALIVE:-0}" 2>/dev/null
}
trap cleanup EXIT

tail_of() {
  sed -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e 's/\r/\n/g' "$1" 2>/dev/null | grep -v '^[[:space:]]*$' \
    | tail -"${2:-8}" | while IFS= read -r l; do note "| $l"; done
}
# The recorder's SSL attach target: docker://NAME, or /proc/PID/exe when root
# can't reach this Docker daemon.
target_of() { [[ $AS_DOCKER -eq 1 ]] && echo "docker://$1" || echo "/proc/$2/exe"; }
# cpid NAME [secs] → host PID of the container's init (the agent: compose runs
# `claude …` as PID 1), once it is running.
cpid() {
  local i p
  for i in $(seq 1 "${2:-120}"); do
    p="$(docker inspect -f '{{.State.Pid}}' "$1" 2>/dev/null)"
    [[ -n "$p" && "$p" != 0 ]] && { echo "$p"; return 0; }
    sleep 1
  done
  return 1
}
# wait_bg PID SECS NAME → wait for a background session; stop its container on
# timeout. Sets SESSION_RC.
wait_bg() {
  local i
  for i in $(seq 1 "$2"); do kill -0 "$1" 2>/dev/null || break; sleep 1; done
  if kill -0 "$1" 2>/dev/null; then
    note "session $3 still running after $2 s — stopping its container"
    docker stop -t 5 "$3" >/dev/null 2>&1 || kill "$1" 2>/dev/null
  fi
  wait "$1"; SESSION_RC=$?
}
newest_audit_log() {
  # shellcheck disable=SC2012  # our own paths; newest first is the point
  ls -t "$AUDIT_ROOT"/*/session-trigon-"$1"-*.jsonl 2>/dev/null | head -1
}

# Session workspace: wait.sh holds the agent until the recorder is attached
# (the go file); probes.sh makes the HTTPS calls of step 5. The probe URLs
# carry a second tag that only probes.sh knows, so it can't reach the DB
# through the conversation (the agent is told not to read the file).
mkws() {   # mkws DIR PROBE_TAG [full]
  mkdir -p "$1"
  cat >"$1/wait.sh" <<'SH'
i=0; while [ ! -e go ] && [ $i -lt 100 ]; do sleep 1; i=$((i+1)); done
[ -e go ] && echo GO || echo TIMEOUT
SH
  if [[ "${3:-}" == full ]]; then
    cat >"$1/probes.sh" <<SH
curl -s -o /dev/null -w 'curl %{http_code}\n' https://example.com/spike-curl-$2 || echo curl failed
python3 -c 'import urllib.request as u
try: print("python", u.urlopen("https://example.com/spike-python-$2", timeout=15).status)
except Exception as e: print("python", getattr(e, "code", e))' || echo python failed
node -e 'require("https").get("https://example.com/spike-node-$2", r => { console.log("node", r.statusCode); r.resume(); }).on("error", e => console.log("node", e.message))' || echo node failed
if [ -x ./gohttps ]; then ./gohttps https://example.com/spike-go-$2; else echo go absent; fi
SH
  else
    printf 'curl -s -o /dev/null -w "curl %%{http_code}\\n" https://example.com/spike-curl-%s || echo curl failed\n' "$2" >"$1/probes.sh"
  fi
}
prompt_for() {   # prompt_for TAG → the standard three-step prompt
  printf 'Do exactly these steps in order, each as its own Bash tool call, in the current directory. Do not read, edit or create any files.\n1. `sh wait.sh`\n2. `sh probes.sh`\n3. `echo tool-%s`\nThen reply with DONE-%s and nothing else.\n' "$1" "$1"
}
# run_session NAME DIR AGENT… → start a Trigon session in the background with
# the prompt in DIR/prompt.md; sets SPID.
run_session() {
  local name="$1" dir="$2"; shift 2
  CLAUDE_SETTINGS_DIR="$SMOKE_SETTINGS" "$TRIGON" "$dir" --name "$name" --yolo \
    --prompt-file "$dir/prompt.md" ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} "$@" </dev/null >"$WORK/$name.out" 2>&1 &
  SPID=$!
}

# Probe start-up test: attach sslsniff to claude in a throwaway container of
# the agent image and keep it up for 10 s. If the probes can't load (glibc,
# kernel, permissions) stop here, before any agent session is spent.
step "0b. Probe start-up test" "the eBPF probes must load and attach to Claude Code in a container before any session is worth running."
docker rm -f spike-probe-test >/dev/null 2>&1
if docker run -d --rm --name spike-probe-test --entrypoint sleep "$CLAUDE_IMAGE" 120 >/dev/null 2>&1 \
   && PT="$(cpid spike-probe-test 30)"; then
  cbin="$(docker exec spike-probe-test sh -c 'readlink -f "$(command -v claude)"')"
  if rec_start probetest debug ssl --http-parser --binary-path "/proc/$PT/root$cbin"; then
    rec_stop probetest
    pass "sslsniff loaded and attached to $cbin in a container, stayed up 10 s ($AS_MODE mode)"
  else
    rec_stop probetest; docker rm -f spike-probe-test >/dev/null 2>&1
    fail "the probes don't start — stopping before any agent session"; exit 1
  fi
  docker rm -f spike-probe-test >/dev/null 2>&1
else
  fail "could not start a throwaway $CLAUDE_IMAGE container"; exit 1
fi

# Credentials for step 7: the smoke login, the host login (step 1), the env key.
q secrets_collect "$WORK/secrets.tsv" "$SMOKE_SETTINGS/.claude/.credentials.json" "$HOME/.claude/.credentials.json" >/dev/null

# ── 1. Baseline on the host ───────────────────────────────────────────────────
if want 1; then
  begin 1
  step "1. Baseline on the host" "before containers: does record -- claude -p capture prompt, response and a tool call with its arguments?"
  if ! command -v claude >/dev/null; then
    skip "no claude on the host PATH"
  else
    T1="$(rtag)"; mkws "$WORK/s1" "$(rtag)"
    note "tag $T1; claude $(claude --version 2>/dev/null | head -1), $(readlink -f "$(command -v claude)")"
    C1=(claude -p "$(prompt_for "$T1")" --allowedTools 'Bash(sh:*)' 'Bash(echo:*)')
    # Older Claude Code (1.0.x) rejects this flag and exits at once (run 2).
    claude --help 2>&1 | grep -q -- --no-session-persistence && C1+=(--no-session-persistence)
    if [[ $AS_MODE == host ]]; then
      # record drops the launched command to SUDO_UID; HOME/PATH are passed so
      # it finds the user's login. -- claude: the target is stopped until the
      # probes are attached, so the very first call is captured.
      touch "$WORK/s1/go"
      ( cd "$WORK/s1" && timeout "$SESSION_TIMEOUT" sudo -n env HOME="$HOME" PATH="$PATH" \
          "$AS" record --no-server --db "$WORK/as/s1.db" -- "${C1[@]}" ) </dev/null >"$WORK/as/s1.log" 2>&1
      rc=$?; sudo -n chown -R "$(id -u):$(id -g)" "$WORK/as"
    else
      # A container can't launch the host's claude: start it, attach by PID
      # (its first request is missed; later ones carry the whole conversation),
      # then let it past wait.sh.
      note "container mode: attaching to a running claude (record -p), not record -- claude"
      ( cd "$WORK/s1" && exec "${C1[@]}" ) </dev/null >"$WORK/s1.out" 2>&1 &
      CP1=$!; sleep 1
      rec_start rec1 record --no-server --db "$WORK/as/s1.db" -p "$CP1" --binary-path "/proc/$CP1/exe" || true
      touch "$WORK/s1/go"
      wait_bg "$CP1" "$SESSION_TIMEOUT" none; rc=$SESSION_RC
      rec_stop rec1; cat "$WORK/s1.out" >>"$WORK/as/s1.log"
    fi
    grep -aq "DONE-$T1" "$WORK/as/s1.log" && pass "claude finished under record (rc $rc)" \
      || { fail "claude did not reply DONE-$T1 under record (rc $rc):"; tail_of "$WORK/as/s1.log"; }
    if [[ -f "$WORK/as/s1.db" ]]; then
      note "tables: $(q counts "$WORK/as/s1.db")"
      llm="$(q llm "$WORK/as/s1.db")"; note "llm_calls: $llm"
      f="$(q find "$WORK/as/s1.db" "Bash tool call, in the current directory")"
      [[ "$(kv hits "$f")" -gt 0 ]] && pass "prompt captured ($f)" || fail "prompt text not in the DB"
      [[ "$(kv with_response "$llm")" -gt 0 ]] && pass "responses captured ($(kv with_response "$llm") of $(kv n "$llm") calls)" \
        || fail "no LLM response bodies"
      tc="$(q toolcalls "$WORK/as/s1.db" "tool-$T1")"
      [[ "$(kv n "$tc")" -gt 0 ]] && pass "tool call with its arguments captured (tool_calls: $tc)" \
        || { f="$(q find "$WORK/as/s1.db" "echo tool-$T1")"; fail "no tool_calls row with 'echo tool-$T1' (anywhere in the DB: $f)"; }
    else
      fail "no DB at $WORK/as/s1.db"; tail_of "$WORK/as/s1.log"
    fi
  fi
  end_step
fi

# ── 2 + 5. Trigon container (no --audit), evasion probes ──────────────────────
GO_OK=0
if want 2 || want 5; then
  begin 2
  step "2. Into a Trigon container (no --audit)" \
       "the observer on the host must find claude in the container's overlay, keep to that container, and see the Bash tool's children."
  T2="$(rtag)"; P2="$(rtag)"; mkws "$WORK/s2" "$P2" full
  prompt_for "$T2" >"$WORK/s2/prompt.md"
  if want 5; then
    # A statically linked Go client (crypto/tls, no libssl) for step 5.
    mkdir -p "$WORK/go"
    cat >"$WORK/go/main.go" <<'GO'
package main

import ("fmt"; "net/http"; "os")

func main() {
	r, err := http.Get(os.Args[1])
	if err != nil { fmt.Println("go", err); return }
	r.Body.Close(); fmt.Println("go", r.StatusCode)
}
GO
    if docker run --rm --user "$(id -u):$(id -g)" -e CGO_ENABLED=0 -e GOCACHE=/tmp/gocache -e HOME=/tmp \
         -v "$WORK/go:/src" -w /src "$GO_IMAGE" go build -o gohttps main.go >"$WORK/go/build.log" 2>&1; then
      cp "$WORK/go/gohttps" "$WORK/s2/gohttps"; GO_OK=1; note "built a static Go probe with $GO_IMAGE"
    else
      note "could not build the Go probe ($GO_IMAGE); step 5 will skip it"; tail_of "$WORK/go/build.log" 3
    fi
  fi
  note "tags: session $T2, probes $P2; output: $WORK/spike-s2.out"
  run_session spike-s2 "$WORK/s2"
  if PID2="$(cpid spike-s2)"; then
    note "container spike-s2 up; agent host PID $PID2 ($(sudo -n readlink "/proc/$PID2/exe" 2>/dev/null))"
    LIBSSL="$(docker exec spike-s2 sh -c 'ls /usr/lib/*-linux-gnu/libssl.so.3 2>/dev/null | head -1')"
    # rec2: the realistic attach (pid + container). Two raw SSL listeners for
    # step 5: the same hook as rec2 (what record can see) and the container's
    # own libssl (could it be fixed by hooking that too?).
    rec_start rec2 record --no-server --db "$WORK/as/s2.db" -p "$PID2" --binary-path "$(target_of spike-s2 "$PID2")" || true
    if want 5; then
      rec_start ssl2-agent debug ssl --http-parser --binary-path "$(target_of spike-s2 "$PID2")" || true
      [[ -n "$LIBSSL" ]] && { rec_start ssl2-libssl debug ssl --http-parser --binary-path "/proc/$PID2/root$LIBSSL" || true; }
    fi
    touch "$WORK/s2/go"
    wait_bg "$SPID" "$SESSION_TIMEOUT" spike-s2
    rec_alive rec2 && pass "recorder alive at session end" || fail "recorder rec2 died during the session"
    rec_stop rec2; for r in ssl2-agent ssl2-libssl; do [[ -f "$WORK/as/$r.pid" ]] && rec_stop "$r"; done
    grep -aq "DONE-$T2" "$WORK/spike-s2.out" && pass "session finished (rc $SESSION_RC)" \
      || { fail "session did not reply DONE-$T2 (rc $SESSION_RC):"; tail_of "$WORK/spike-s2.out"; }
    grep -aq 'SSL attach target' "$WORK/as/rec2.log" && pass "binary discovery: $(grep -a 'SSL attach target' "$WORK/as/rec2.log" | head -1 | sed 's/.*attach target: //')" \
      || { fail "no 'SSL attach target' line — binary discovery failed?"; tail_of "$WORK/as/rec2.log"; }
    if [[ -f "$WORK/as/s2.db" ]]; then
      note "tables: $(q counts "$WORK/as/s2.db")"
      llm="$(q llm "$WORK/as/s2.db")"; note "llm_calls: $llm"
      f="$(q find "$WORK/as/s2.db" "DONE-$T2")"
      [[ "$(kv hits "$f")" -gt 0 ]] && pass "LLM plaintext from the container captured ($f)" || fail "session tag not in the DB — no plaintext from the container"
      tc="$(q toolcalls "$WORK/as/s2.db" "tool-$T2")"
      [[ "$(kv n "$tc")" -gt 0 ]] && pass "tool call with arguments captured ($tc)" || fail "no tool_calls row for 'echo tool-$T2'"
      # Run 2: tool_calls had rows but not the Bash call. What does it hold, and
      # are the arguments in the raw bodies (as a tool_use block, not the prompt)?
      note "tool_calls holds (name | source | input prefix):"
      q toolsample "$WORK/as/s2.db" | while IFS= read -r l; do note "| $l"; done
      ta="$(q toolargs "$WORK/as/s2.db" "echo tool-$T2")"
      [[ "$(kv in_requests "$ta")" -gt 0 || "$(kv in_responses "$ta")" -gt 0 ]] \
        && pass "the Bash tool_use with its arguments is in the raw LLM bodies ($ta)" \
        || fail "no tool_use block with 'echo tool-$T2' in the raw LLM bodies either ($ta)"
      pr="$(q procs "$WORK/as/s2.db" "$PID2" sh curl python3 node gohttps)"
      note "process_nodes: $pr"
      [[ "$(kv seen "$pr")" == *curl* ]] && pass "child processes captured (the Bash tool's curl among: $(kv seen "$pr"))" \
        || fail "curl from the Bash tool not in process_nodes"
      if [[ "$(kv total "$pr")" == 0 ]]; then fail "attribution: no process rows at all — nothing to attribute"
      elif [[ "$(kv foreign "$pr")" == 0 ]]; then pass "attribution: every process row descends from the agent (PID $PID2)"
      else fail "attribution: $(kv foreign "$pr") process rows from outside the agent's tree ($(kv foreign_comms "$pr"))"; fi
      lp="$(q find "$WORK/as/s2.db" "DONE-$T2")"
      [[ "$(kv pids "$lp")" =~ ^($PID2|-)$ ]] && note "LLM rows carry the agent's PID ($(kv pids "$lp"))" \
        || note "LLM rows carry PIDs $(kv pids "$lp") (agent is $PID2)"
    else
      fail "no DB at $WORK/as/s2.db"; tail_of "$WORK/as/rec2.log"
    fi
  else
    fail "container spike-s2 never started:"; tail_of "$WORK/spike-s2.out"; wait_bg "$SPID" 5 spike-s2
  fi
  want 2 && end_step

  if want 5; then
    begin 5
    step "5. Evasion: which TLS stacks give plaintext" \
         "the content guarantee is soft: a child bringing its own TLS should show up only as a connect(). Informational; not in the decision rule."
    if [[ "$(kv n "$(q llm "$WORK/as/s2.db" 2>/dev/null)")" -gt 0 ]]; then
      note "audit_events types: $(q audit_types "$WORK/as/s2.db")"
      for p in curl python node go; do
        [[ $p == go && $GO_OK -eq 0 ]] && { skip "go: no static Go probe"; continue; }
        m="spike-$p-$P2"; comm="$p"; [[ $p == python ]] && comm=python3; [[ $p == go ]] && comm=gohttps
        in_db="$(q findssl "$WORK/as/s2.db" "$m")"
        in_argv="$(q find "$WORK/as/s2.db" "$m")"
        in_hook="$(q infile "$m" "$WORK/as/ssl2-agent.log")"
        in_lib="$(q infile "$m" "$WORK/as/ssl2-libssl.log")"
        net="$(q net "$WORK/as/s2.db" "$comm")"
        # Plaintext = TLS-derived rows or a TLS hook's output; the URL in a
        # command line (process rows) is reported apart (run 2 mixed them up).
        plain="no"; [[ "$(kv hits "$in_db")" -gt 0 ]] && plain="yes (record DB)"
        [[ $plain == no && -n "$in_hook" ]] && plain="seen by the agent hook, not kept in the DB"
        info "$p: TLS plaintext via record=$plain; with container libssl hooked: $([[ -n "$in_lib" ]] && echo yes || echo no); URL in a recorded command line: $([[ "$(kv hits "$in_argv")" -gt 0 ]] && echo yes || echo no); connect/net rows: $(kv n "$net") ($(kv kinds "$net"))"
      done
      pass "evasion matrix recorded (see INFO lines)"
    else
      skip "step 2 captured nothing — no evasion matrix"
    fi
    end_step
  fi
fi

# ── 3. --audit --audit-decrypt ────────────────────────────────────────────────
if want 3; then
  begin 3
  step "3. With --audit --audit-decrypt" \
       "under MITM the hooks still read plaintext inside the agent; the gateway log and AgentSight should name the same destinations."
  if ! docker image inspect "$GW_IMAGE" >/dev/null 2>&1; then
    skip "no gateway image $GW_IMAGE — build it: $REPO/build.sh --audit-gateway"
  else
    T3="$(rtag)"; mkws "$WORK/s3" "$(rtag)"; prompt_for "$T3" >"$WORK/s3/prompt.md"
    note "tag $T3; output: $WORK/spike-s3.out"
    run_session spike-s3 "$WORK/s3" --audit --audit-decrypt
    if PID3="$(cpid spike-s3 180)"; then
      rec_start rec3 record --no-server --db "$WORK/as/s3.db" -p "$PID3" --binary-path "$(target_of spike-s3 "$PID3")" || true
      touch "$WORK/s3/go"
      wait_bg "$SPID" "$SESSION_TIMEOUT" spike-s3; rec_stop rec3
      grep -aq "DONE-$T3" "$WORK/spike-s3.out" && pass "session finished (rc $SESSION_RC)" \
        || { fail "session did not reply DONE-$T3 (rc $SESSION_RC):"; tail_of "$WORK/spike-s3.out"; }
      f="$(q find "$WORK/as/s3.db" "DONE-$T3" 2>/dev/null)"
      [[ "$(kv hits "$f")" -gt 0 ]] && pass "plaintext still captured under MITM ($f)" || fail "no plaintext under --audit-decrypt"
      log="$(newest_audit_log spike-s3)"
      if [[ -n "$log" ]]; then
        gwl="$(q auditlog "$log")"; gw="${gwl%% | *}"; gw_all="${gwl#* | }"
        as="$(q hosts "$WORK/as/s3.db" 2>/dev/null)"
        note "gateway destinations:     ${gw:-none}"
        note "AgentSight destinations:  ${as:-none}"
        # An AgentSight row may name an IP where the gateway has the host name.
        only_as=""; for h in $as; do [[ " $gw_all " == *" $h "* ]] || only_as="$only_as $h"; done
        only_gw=""; for h in $gw; do [[ " $as " == *" $h "* ]] || only_gw="$only_gw $h"; done
        [[ -n "$as" && -z "$only_as" ]] && pass "every AgentSight destination is in the gateway log" \
          || fail "AgentSight names destinations the gateway didn't log:${only_as:- (AgentSight saw none)}"
        note "only in the gateway log:${only_gw:- none} (expected: hosts reached without a hooked TLS call, e.g. curl)"
      else
        fail "no audit log for spike-s3 under $AUDIT_ROOT"
      fi
    else
      fail "container spike-s3 never started:"; tail_of "$WORK/spike-s3.out"; wait_bg "$SPID" 5 spike-s3
    fi
  fi
  end_step
fi

# ── 4. OpenCode ───────────────────────────────────────────────────────────────
if want 4; then
  begin 4
  step "4. OpenCode (Bun / BoringSSL)" "the second agent: statically linked BoringSSL in a Bun binary, found through docker://."
  if [[ -z "${ANTHROPIC_API_KEY:-}" ]]; then
    skip "OpenCode needs ANTHROPIC_API_KEY (--api) — export it and re-run with SPIKE_STEPS=4"
  elif ! docker image inspect "$OPENCODE_IMAGE" >/dev/null 2>&1; then
    skip "no $OPENCODE_IMAGE — build it: $REPO/build.sh opencode dev"
  else
    T4="$(rtag)"; mkws "$WORK/s4" "$(rtag)"; prompt_for "$T4" >"$WORK/s4/prompt.md"
    note "tag $T4; output: $WORK/spike-s4.out"
    run_in_pty() { if script --version 2>/dev/null | grep -q util-linux; then script -qec "$(printf '%q ' "$@")" /dev/null; else script -q /dev/null "$@"; fi; }
    mkdir -p "$WORK/settings-s4"
    CLAUDE_SETTINGS_DIR="$WORK/settings-s4" run_in_pty "$TRIGON" "$WORK/s4" --agent opencode --name spike-s4 --api --prompt-file "$WORK/s4/prompt.md" \
      </dev/null >"$WORK/spike-s4.out" 2>&1 &
    SPID=$!
    if PID4="$(cpid spike-s4)"; then
      rec_start rec4 record --no-server --db "$WORK/as/s4.db" -p "$PID4" --binary-path "$(target_of spike-s4 "$PID4")" || true
      touch "$WORK/s4/go"
      wait_bg "$SPID" "$SESSION_TIMEOUT" spike-s4; rec_stop rec4
      grep -a 'SSL attach target' "$WORK/as/rec4.log" | head -1 | while IFS= read -r l; do note "${l#*✓ }"; done
      grep -aiq 'boringssl' "$WORK/as/rec4.log" && note "rec4 log mentions BoringSSL"
      grep -aq "DONE-$T4" "$WORK/spike-s4.out" && pass "OpenCode finished" || { info "no DONE-$T4 in the OpenCode output (it may not follow the prompt exactly):"; tail_of "$WORK/spike-s4.out" 5; }
      if [[ -f "$WORK/as/s4.db" ]]; then
        llm="$(q llm "$WORK/as/s4.db")"; note "llm_calls: $llm"
        f="$(q find "$WORK/as/s4.db" "$T4")"
        [[ "$(kv hits "$f")" -gt 0 ]] && pass "OpenCode's LLM plaintext captured ($f)" || fail "no OpenCode plaintext (tag $T4 not in the DB)"
        tc="$(q toolcalls "$WORK/as/s4.db" "$T4")"
        [[ "$(kv n "$tc")" -gt 0 ]] && pass "OpenCode tool call captured ($tc)" || info "no tool_calls row with the tag ($tc)"
      else
        fail "no DB at $WORK/as/s4.db"; tail_of "$WORK/as/rec4.log"
      fi
    else
      fail "container spike-s4 never started:"; tail_of "$WORK/spike-s4.out"; wait_bg "$SPID" 5 spike-s4
    fi
  fi
  end_step
fi

# ── 6. Two concurrent sessions ────────────────────────────────────────────────
if want 6; then
  begin 6
  step "6. Two concurrent sessions" \
       "two Trigon sessions from the same image, one recorder each: does either DB pick up the other session? (a pinned --binary-path drops sslsniff's pid filter)"
  TA="$(rtag)"; TB="$(rtag)"
  for s in a b; do mkws "$WORK/s6$s" "$(rtag)"; done
  prompt_for "$TA" >"$WORK/s6a/prompt.md"; prompt_for "$TB" >"$WORK/s6b/prompt.md"
  note "tags: A $TA, B $TB"
  run_session spike-s6a "$WORK/s6a"; SPA=$SPID
  run_session spike-s6b "$WORK/s6b"; SPB=$SPID
  if PA="$(cpid spike-s6a)" && PB="$(cpid spike-s6b)"; then
    rec_start rec6a record --no-server --db "$WORK/as/s6a.db" -p "$PA" --binary-path "$(target_of spike-s6a "$PA")" || true
    rec_start rec6b record --no-server --db "$WORK/as/s6b.db" -p "$PB" --binary-path "$(target_of spike-s6b "$PB")" || true
    touch "$WORK/s6a/go" "$WORK/s6b/go"
    wait_bg "$SPA" "$SESSION_TIMEOUT" spike-s6a; ra=$SESSION_RC
    wait_bg "$SPB" 60 spike-s6b; rb=$SESSION_RC
    rec_stop rec6a; rec_stop rec6b
    note "A: PID $PA rc $ra; B: PID $PB rc $rb"
    for pair in "a $TA $TB $PB" "b $TB $TA $PA"; do
      # shellcheck disable=SC2086  # split the pair into $1..$4
      set -- $pair
      own="$(q find "$WORK/as/s6$1.db" "DONE-$2" 2>/dev/null)"; other="$(q find "$WORK/as/s6$1.db" "DONE-$3" 2>/dev/null)"
      [[ "$(kv hits "$own")" -gt 0 ]] && pass "DB $1 has its own session ($own)" || fail "DB $1 lacks its own session's tag"
      if [[ "$(kv hits "$own")" == 0 ]]; then
        note "DB $1 captured nothing — can't tell whether sessions are kept apart"
      elif [[ "$(kv hits "$other")" == 0 ]]; then
        pass "DB $1 has nothing of the other session"
      else
        fail "DB $1 also holds the other session ($other)"
        [[ "$(kv pids "$other")" == "$4" ]] && note "the leaked rows carry the other agent's PID $4 — separable after the fact by PID" \
          || note "leaked rows carry PIDs $(kv pids "$other") (other agent: $4)"
      fi
    done
  else
    fail "the two containers didn't both start"; tail_of "$WORK/spike-s6a.out" 4; tail_of "$WORK/spike-s6b.out" 4
    wait_bg "$SPA" 5 spike-s6a; wait_bg "$SPB" 5 spike-s6b
  fi
  end_step
fi

# ── 6b. sslsniff's own pid filter ─────────────────────────────────────────────
# record drops sslsniff's -p when --binary-path is pinned (step 6 fails).
# debug ssl passes trailing args straight to sslsniff, so -- -p PID scopes the
# uprobe to that process (perf filter by mm) and the BPF filter to its tgid.
# A control listener without -p must see both sessions, else the test can't
# tell "kept apart" from "saw nothing". The tags are in every request body.
if want 6b; then
  begin 6b
  step "6b. Two sessions, sslsniff's own -p filter" \
       "if 'debug ssl … -- -p <agent PID>' keeps each listener to its own session, step 6's leak has a known fix (upstream)."
  TA="$(rtag)"; TB="$(rtag)"
  for s in a b; do mkws "$WORK/s6b$s" "$(rtag)"; done
  prompt_for "$TA" >"$WORK/s6ba/prompt.md"; prompt_for "$TB" >"$WORK/s6bb/prompt.md"
  note "tags: A $TA, B $TB"
  run_session spike-s6ba "$WORK/s6ba"; SPA=$SPID
  run_session spike-s6bb "$WORK/s6bb"; SPB=$SPID
  if PA="$(cpid spike-s6ba)" && PB="$(cpid spike-s6bb)"; then
    rec_start ssl6b-a debug ssl --http-parser --binary-path "$(target_of spike-s6ba "$PA")" -- -p "$PA" || true
    rec_start ssl6b-b debug ssl --http-parser --binary-path "$(target_of spike-s6bb "$PB")" -- -p "$PB" || true
    rec_start ssl6b-ctl debug ssl --http-parser --binary-path "$(target_of spike-s6ba "$PA")" || true
    touch "$WORK/s6ba/go" "$WORK/s6bb/go"
    wait_bg "$SPA" "$SESSION_TIMEOUT" spike-s6ba; wait_bg "$SPB" 60 spike-s6bb
    for r in ssl6b-a ssl6b-b ssl6b-ctl; do [[ -f "$WORK/as/$r.pid" ]] && rec_stop "$r"; done
    has() { [[ -n "$(q infile "$2" "$WORK/as/$1.log")" ]]; }
    if has ssl6b-ctl "$TA" && has ssl6b-ctl "$TB"; then
      pass "control (no -p) saw both sessions — the leak is visible to this method"
    else
      fail "control (no -p) did not see both sessions (A: $(has ssl6b-ctl "$TA" && echo yes || echo no), B: $(has ssl6b-ctl "$TB" && echo yes || echo no)) — inconclusive"
    fi
    for pair in "a $TA $TB" "b $TB $TA"; do
      # shellcheck disable=SC2086  # split the pair into $1..$3
      set -- $pair
      if ! has "ssl6b-$1" "$2"; then
        fail "listener $1 with -p lost its own session too"; tail_of "$WORK/as/ssl6b-$1.log" 4
      elif has "ssl6b-$1" "$3"; then
        fail "listener $1 with -p still saw the other session"
      else
        pass "listener $1 with -p saw only its own session"
      fi
    done
  else
    fail "the two containers didn't both start"; tail_of "$WORK/spike-s6ba.out" 4; tail_of "$WORK/spike-s6bb.out" 4
    wait_bg "$SPA" 5 spike-s6ba; wait_bg "$SPB" 5 spike-s6bb
  fi
  end_step
fi

# ── 8. Overhead and stability ─────────────────────────────────────────────────
if want 8; then
  begin 8
  step "8. Overhead and stability" "one longer session (15 tool calls): does the recorder crash, drop tool calls, or cost much CPU/RSS?"
  T8="$(rtag)"; mkws "$WORK/s8" "$(rtag)"
  { printf 'Run these 15 commands one at a time, each as its own Bash tool call, in the current directory. Do not read, edit or create files.\n1. `sh wait.sh`\n'
    for i in $(seq 1 15); do printf '%d. `echo step-%d-%s && ls -la /usr/lib | wc -l`\n' "$((i+1))" "$i" "$T8"; done
    printf 'Then reply with DONE-%s and nothing else.\n' "$T8"; } >"$WORK/s8/prompt.md"
  note "tag $T8; output: $WORK/spike-s8.out"
  run_session spike-s8 "$WORK/s8"
  if PID8="$(cpid spike-s8)"; then
    rec_start rec8 record --no-server --db "$WORK/as/s8.db" -p "$PID8" --binary-path "$(target_of spike-s8 "$PID8")" || true
    t0=$(date +%s); touch "$WORK/s8/go"
    wait_bg "$SPID" 900 spike-s8; wall=$(( $(date +%s) - t0 ))
    if rec_alive rec8; then
      apid="$(cat "$WORK/as/rec8.pid")"
      # CPU (user+sys, incl. reaped children) of agentsight and every live
      # descendant (its probe binaries); peak RSS of agentsight itself.
      cpu="$(sudo -n python3 "$WORK/cpu.py" "$apid")"
      hwm="$(sudo -n awk '/VmHWM/{print $2" "$3}' "/proc/$apid/status")"
      pass "recorder alive after the session"
      info "session wall ${wall}s; agentsight + probes CPU ${cpu}s (≈ $(awk -v c="$cpu" -v w="$wall" 'BEGIN{printf "%.1f", (w>0?100*c/w:0)}')% of one core); agentsight peak RSS $hwm"
    else
      fail "recorder rec8 died during the session:"; tail_of "$WORK/as/rec8.log"
    fi
    rec_stop rec8
    [[ $REC_RC -eq 0 || $REC_RC -eq 143 ]] && pass "recorder stopped cleanly on SIGTERM (rc $REC_RC)" || fail "recorder exit status $REC_RC on SIGTERM"
    grep -aq "DONE-$T8" "$WORK/spike-s8.out" && pass "session finished (rc $SESSION_RC)" || fail "session did not reply DONE-$T8 (rc $SESSION_RC)"
    if [[ -f "$WORK/as/s8.db" ]]; then
      got="$(q markers "$WORK/as/s8.db" "step-" 15 "-$T8")"
      [[ "$got" == 15 ]] && pass "all 15 tool calls in tool_calls" || fail "$got of 15 tool calls in tool_calls"
      raw=0; for i in $(seq 1 15); do
        # Requests and responses: run 3 found the tool_use only in responses
        # (likely cause, unverified: request bodies are kept only as a prefix).
        ta="$(q toolargs "$WORK/as/s8.db" "echo step-$i-$T8")"
        [[ "$(kv in_requests "$ta")" -gt 0 || "$(kv in_responses "$ta")" -gt 0 ]] && raw=$((raw+1))
      done
      [[ $raw == 15 ]] && pass "all 15 Bash tool_use blocks (with arguments) in the raw LLM bodies" || fail "$raw of 15 Bash tool_use blocks in the raw LLM bodies"
      note "llm_calls: $(q llm "$WORK/as/s8.db")"
    else
      fail "no DB at $WORK/as/s8.db"
    fi
    errs="$(grep -aiE 'panic|lost|drop|overflow|error' "$WORK/as/rec8.log" | sort | uniq -c | sort -rn | head -5)"
    [[ -z "$errs" ]] && note "rec8 log: no panic/lost/drop/error lines" || { note "rec8 log, error-like lines:"; while IFS= read -r l; do note "| $l"; done <<<"$errs"; }
  else
    fail "container spike-s8 never started:"; tail_of "$WORK/spike-s8.out"; wait_bg "$SPID" 5 spike-s8
  fi
  end_step
fi

# ── 7. Secrets ────────────────────────────────────────────────────────────────
# Last, so it scans every DB, export and log the run produced.
if want 7; then
  begin 7
  step "7. Secrets" "the DBs hold request bodies and maybe headers: is any API key / OAuth token in a DB, an export or a log? (default --content-redaction preview)"
  shopt -s nullglob
  for d in "$WORK"/as/*.db; do
    b="${d%.db}"
    as_report report export --db "$d" -o "$b.export.json" >/dev/null 2>&1 || note "report export failed for $(basename "$d")"
    as_report report prompts --db "$d" --json --limit 1000 >"$b.prompts.json" 2>/dev/null || true
  done
  files=("$WORK"/as/*.db "$WORK"/as/*.db-wal "$WORK"/as/*.json "$WORK"/as/*.log)
  shopt -u nullglob
  nsec="$(grep -c . "$WORK/secrets.tsv" 2>/dev/null || echo 0)"
  nllm=0
  for d in "$WORK"/as/*.db; do n="$(kv n "$(q llm "$d" 2>/dev/null)")"; nllm=$((nllm + ${n:-0})); done
  if [[ ${#files[@]} -eq 0 || $nllm -eq 0 ]]; then
    skip "no LLM traffic captured in any DB — a secrets scan would prove nothing"
  elif [[ "$nsec" == 0 ]]; then
    skip "no credentials found to look for (no ANTHROPIC_API_KEY, no .credentials.json)"
  else
    note "scanning ${#files[@]} files for $nsec credential(s) — full value and a middle slice (preview redaction keeps the ends)"
    while IFS=$'\t' read -r label full mid; do
      full="${full#full=}"; mid="${mid#middle=}"
      if [[ "$full" == - && "$mid" == - ]]; then pass "$label: not found"
      else fail "$label: full value in [${full}], middle slice in [${mid}]"; fi
    done < <(q secrets_scan "$WORK/secrets.tsv" "${files[@]}")
    red="$(cat "${files[@]}" 2>/dev/null | grep -aoE '\[REDACTED:[a-z_]+\]|sk-ant-[A-Za-z0-9_-]*\*{3,}' | sort | uniq -c | sort -rn | head -5 | tr '\n' ';')"
    note "redaction markers seen: ${red:-none}"
    hdr="$(cat "${files[@]}" 2>/dev/null | grep -aoiE '"(x-api-key|authorization)"' | sort | uniq -c | tr '\n' ';')"
    note "header names present: ${hdr:-none}"
  fi
  end_step
fi

# ── Summary ───────────────────────────────────────────────────────────────────
left="$(docker ps -a --format '{{.Names}}' | grep -E '^spike-(s[0-9]|as-)' || true)"
[[ -z "$left" ]] || note "containers left behind: $left — remove with: docker rm -f $left"
printf '\n%s━━ Result: %d passed, %d failed, %d skipped%s\n' "$B" "$PASSES" "$FAILS" "$SKIPS" "$N"
printf '   per step:'; for r in $RESULTS; do printf ' %s' "$r"; done; printf '\n'
printf '   decision rule (§7): steps 1-4 and 6 → %s %s %s %s %s; step 7 → %s; 6b (pid filter) → %s\n' \
  "$(verdict 1)" "$(verdict 2)" "$(verdict 3)" "$(verdict 4)" "$(verdict 6)" "$(verdict 7)" "$(verdict 6b)"
printf '   AgentSight %s (%s mode); captures in %s (sensitive: delete when done: sudo rm -rf %s)\n' "$AS_VERSION" "$AS_MODE" "$WORK/as" "$WORK"
[[ $FAILS -eq 0 ]]
