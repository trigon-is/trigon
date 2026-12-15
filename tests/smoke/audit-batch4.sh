#!/usr/bin/env bash
# pass/fail/skip always return 0, so `cond && pass … || fail …` is a safe
# if/else here; the backticks in the prompts are literal text for the agent.
# shellcheck disable=SC2015,SC2016
# Host smoke test for M7 --audit Batch 4 (the before-merge gates):
#   A. --audit-decrypt: Claude Code's own provider calls work through the MITM
#      (Node trusts the session CA via NODE_EXTRA_CA_CERTS) and are logged
#      decrypted; secrets never reach the log; a client that refuses the CA is
#      logged and passed through on retry (D2).
#   B. decrypt scoping: only :80/:443 are intercepted; TLS on :993 and SSH on
#      :22 pass through untouched.
#   C. --playwright-headless: Chromium's traffic (direct, and via the
#      Playwright MCP) goes through the gateway and is logged.
#   D. --air-gap --audit: a session that talks to its litellm sidecar and tries
#      to get out is summarised "Zero-egress (air-gapped): verified".
# Plus: the gateway image is built on the digest-pinned mitmproxy base.
# Needs Docker, so run it on the host, from anywhere:
#
#   tests/smoke/audit-batch4.sh
#
# Safe next to a running Trigon session: it starts containers named
# smoke-decrypt, smoke-headless and smoke-airgap in their own trigon-smoke-*
# compose projects, uses the smoke login (~/.trigon-settings-smoke, as in
# audit-batch1.sh; config/mcp.json there is restored afterwards) and a fresh
# settings dir for the air-gap session, and works in /tmp/trigon-smoke4. It
# never stops or removes anything it didn't start.
#
# Probes run inside the agent container as the agent's uid: in A/B and C the
# agent is asked to run probe.py; in D (a local model may not follow a prompt)
# the session is held open interactively under a pty and probe.py is run with
# `docker exec`. Names and paths carry a fresh random tag, so anything found in
# the log can only have come from this run.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TRIGON="$REPO/trigon-up.sh"
VERIFY=(python3 "$REPO/lib/audit_summary.py" --verify)
WORK="${SMOKE_WORK:-/tmp/trigon-smoke4}"
SMOKE_SETTINGS="${SMOKE_SETTINGS:-$HOME/.trigon-settings-smoke}"
AUDIT_ROOT="${TRIGON_AUDIT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/trigon/audit}"
GW_IMAGE="${TRIGON_AUDIT_IMAGE:-trigon-audit-gw:latest}"
AGENT_IMAGE="claude-code-dev:latest"
# The image the launcher pins (so this test can't drift from it).
LITELLM_IMAGE="${TRIGON_LITELLM_IMAGE:-$(sed -n 's/^LITELLM_IMAGE_DEFAULT="\(.*\)"$/\1/p' "$TRIGON")}"
AIRGAP_PROVIDER="${SMOKE_AIRGAP_PROVIDER:-ollama}"
TAG="t$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
SECRET="s3cr3t-${TAG}"

PASSES=0; FAILS=0; SKIPS=0
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; N=$'\e[0m'; else B=; G=; R=; Y=; N=; fi
step() { printf '\n%s━━ %s%s\n' "$B" "$1" "$N"; printf '   why: %s\n' "$2"; }
pass() { printf '   %sPASS%s %s\n' "$G" "$N" "$1"; PASSES=$((PASSES+1)); }
fail() { printf '   %sFAIL%s %s\n' "$R" "$N" "$1"; FAILS=$((FAILS+1)); }
skip() { printf '   %sSKIP%s %s\n' "$Y" "$N" "$1"; SKIPS=$((SKIPS+1)); }
note() { printf '        %s\n' "$1"; }

# ── 0. Preflight ──────────────────────────────────────────────────────────────
step "0. Preflight" "the sessions need Docker, the gateway, agent and litellm images and a logged-in agent."
[[ "$(id -u)" -ne 0 ]] || { fail "run this as your normal user, not root"; exit 1; }
command -v docker >/dev/null || { fail "docker not found — run this on the Docker host"; exit 1; }
command -v script >/dev/null || { fail "'script' not found (util-linux / BSD) — needed for the air-gap session's pty"; exit 1; }
note "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"
if ! docker image inspect "$GW_IMAGE" >/dev/null 2>&1; then
  note "gateway image missing — building it (./build.sh --audit-gateway)"
  "$REPO/build.sh" --audit-gateway || { fail "gateway image build failed"; exit 1; }
fi
if tools="$(docker run --rm --entrypoint sh "$GW_IMAGE" -c 'command -v iptables && command -v ip6tables && command -v python3 && mitmdump --version | head -1' 2>&1)"; then
  pass "$GW_IMAGE has iptables, ip6tables, python3 ($(tail -1 <<<"$tools"))"
else
  fail "$GW_IMAGE lacks a tool the gateway needs. Rebuild it:"
  note "  $REPO/build.sh --audit-gateway"; note "$tools"
  exit 1
fi

# NFR-6: the image must be built on the digest in compose/audit/Dockerfile. A
# build on that base starts with exactly its layers.
PINNED="$(sed -n 's/^ARG MITMPROXY_BASE=//p' "$REPO/compose/audit/Dockerfile")"
PINNED_REF="${PINNED%%:*}@${PINNED#*@}"   # repo@sha256:…, what inspect/pull accept
if [[ "$PINNED" != *@sha256:* ]]; then
  fail "compose/audit/Dockerfile does not pin MITMPROXY_BASE by digest: '$PINNED'"
elif ! docker image inspect "$PINNED_REF" >/dev/null 2>&1 && ! docker pull -q "$PINNED_REF" >/dev/null 2>&1; then
  fail "could not pull the pinned base $PINNED"
else
  base_layers="$(docker image inspect --format '{{range .RootFS.Layers}}{{.}} {{end}}' "$PINNED_REF")"
  gw_layers="$(docker image inspect --format '{{range .RootFS.Layers}}{{.}} {{end}}' "$GW_IMAGE")"
  if [[ -n "$base_layers" && "$gw_layers" == "$base_layers"* ]]; then
    pass "$GW_IMAGE is built on the pinned base (${PINNED#*@})"
  else
    fail "$GW_IMAGE is not built on the pinned base — rebuild it, then re-run this script:"
    note "  $REPO/build.sh --audit-gateway"
    exit 1
  fi
fi

if docker run --rm --entrypoint sh "$AGENT_IMAGE" -c 'ls -d /usr/local/playwright-browsers/*' >/dev/null 2>&1; then
  pass "$AGENT_IMAGE has the Playwright browsers"
else
  fail "$AGENT_IMAGE missing or without /usr/local/playwright-browsers — build it: $REPO/build.sh claude-code dev"
  exit 1
fi
if docker image inspect "$LITELLM_IMAGE" >/dev/null 2>&1 || docker pull -q "$LITELLM_IMAGE" >/dev/null 2>&1; then
  pass "$LITELLM_IMAGE is present (the air-gap session's provider sidecar)"
else
  fail "could not pull $LITELLM_IMAGE"; exit 1
fi

AUTH_ARGS=()
if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
  AUTH_ARGS=(--api)
  pass "using ANTHROPIC_API_KEY for the decrypt and headless sessions"
elif [[ -f "$SMOKE_SETTINGS/.claude/.credentials.json" ]]; then
  pass "using the smoke login in $SMOKE_SETTINGS"
else
  fail "no login for the smoke sessions yet. Do this once, then re-run this script:"
  note "  CLAUDE_SETTINGS_DIR=$SMOKE_SETTINGS $TRIGON $WORK/login --name smoke-login"
  note "  (inside: type /login, finish the browser login, then /exit)"
  mkdir -p "$WORK/login"
  exit 1
fi

if ! rm -rf "$WORK" 2>/dev/null; then
  fail "$WORK holds files your user can't delete (left by an earlier sudo/root run)."
  note "Remove it, then re-run this script:  sudo rm -rf $WORK"
  exit 1
fi
mkdir -p "$WORK/decrypt" "$WORK/headless" "$WORK/airgap" "$WORK/settings-airgap"

# --playwright-headless copies its MCP config into the settings dir; put the
# smoke login's back as it was.
MCP_SAVED="$SMOKE_SETTINGS/config/mcp.json"
[[ -f "$MCP_SAVED" ]] && cp -p "$MCP_SAVED" "$WORK/mcp.json.saved"
restore_mcp() {
  if [[ -f "$WORK/mcp.json.saved" ]]; then cp -p "$WORK/mcp.json.saved" "$MCP_SAVED"; else rm -f "$MCP_SAVED"; fi
}
trap restore_mcp EXIT

# The probes, one mode per session. Each records ok, a detail or the error,
# and elapsed seconds, into probe-<mode>.json next to the script.
PROBE="$(cat <<'PY'
import glob, json, os, socket, ssl, struct, subprocess, sys, time, urllib.request

MODE, TAG, SECRET = sys.argv[1], sys.argv[2], sys.argv[3]
CA = "/audit-ca/mitmproxy-ca-cert.pem"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "probe-%s.json" % MODE)
results = {"uid": os.getuid()}

def save():
    # After every probe, so a run that is killed part-way still leaves evidence.
    with open(OUT, "w") as fh:
        json.dump(results, fh, indent=1)

def probe(name, fn):
    t0 = time.monotonic()
    try:
        results[name] = {"ok": True, "detail": fn()}
    except socket.timeout:
        results[name] = {"ok": False, "error": "timeout"}
    except Exception as exc:
        results[name] = {"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)}
    results[name]["elapsed"] = round(time.monotonic() - t0, 3)
    save()

def tls(host, port, path="/", cafile=None, send=True):
    """TLS to host:port; returns "issuer=<org> <first response line>"."""
    def fn():
        ctx = ssl.create_default_context(cafile=cafile) if cafile else ssl.create_default_context()
        with socket.create_connection((host, port), timeout=15) as raw:
            with ctx.wrap_socket(raw, server_hostname=host) as s:
                issuer = dict(x[0] for x in s.getpeercert()["issuer"]).get("organizationName", "?")
                line = ""
                if send:
                    s.sendall(("GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n"
                               % (path, host)).encode())
                    line = s.recv(64).decode("ascii", "replace").split("\r\n")[0]
                return ("issuer=%s %s" % (issuer, line)).strip()
    return fn

def banner(host, port):
    def fn():
        with socket.create_connection((host, port), timeout=15) as s:
            return s.recv(64).decode("ascii", "replace").strip()
    return fn

def http_get(url):
    def fn():
        try:
            with urllib.request.urlopen(url, timeout=15) as r:
                return "HTTP %d" % r.status
        except urllib.error.HTTPError as e:   # any status proves the round trip
            return "HTTP %d" % e.code
    return fn

def messages(url, key):
    """POST a 1-token Anthropic-style request, as Claude Code would; returns the status."""
    def fn():
        body = json.dumps({"model": "x", "max_tokens": 1,
                           "messages": [{"role": "user", "content": "hi"}]}).encode()
        headers = {"content-type": "application/json", "anthropic-version": "2023-06-01"}
        if key:
            headers["x-api-key"] = key
        try:
            with urllib.request.urlopen(urllib.request.Request(url, body, headers), timeout=30) as r:
                return "HTTP %d" % r.status
        except urllib.error.HTTPError as e:
            return "HTTP %d" % e.code
    return fn

def dns_query(server, qname, qtype=1):
    """Raw UDP query; returns "<rcode>, <n> answer(s)"."""
    def fn():
        qid = int.from_bytes(os.urandom(2), "big")
        labels = b"".join(bytes([len(l)]) + l.encode() for l in qname.split("."))
        q = struct.pack("!HHHHHH", qid, 0x0100, 1, 0, 0, 0) + labels + b"\0" + struct.pack("!HH", qtype, 1)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.settimeout(5)
            s.connect((server, 53))
            s.send(q)
            _rid, flags, _qd, an = struct.unpack_from("!HHHH", s.recv(4096))
        return "%s, %d answer(s)" % ({0: "NOERROR", 2: "SERVFAIL", 3: "NXDOMAIN", 5: "REFUSED"}.get(flags & 15, flags & 15), an)
    return fn

def chromium(url):
    def fn():
        bins = sorted(glob.glob("/usr/local/playwright-browsers/chromium_headless_shell-*/chrome-linux*/headless_shell")
                      + glob.glob("/usr/local/playwright-browsers/chromium-*/chrome-linux*/chrome"))
        if not bins:
            raise OSError("no Chromium under /usr/local/playwright-browsers")
        res = subprocess.run([bins[0], "--headless", "--no-sandbox", "--disable-gpu",
                              "--no-first-run", "--dump-dom", url],
                             capture_output=True, text=True, timeout=40)
        dom = res.stdout
        if "Example Domain" not in dom:
            raise OSError("no page (exit %d): %s" % (res.returncode, (res.stderr or dom)[-200:].strip()))
        return "%s: %d bytes of DOM, 'Example Domain' found" % (os.path.basename(bins[0]), len(dom))
    return fn

if MODE == "decrypt":
    def ca():
        ca_env = os.environ.get("NODE_EXTRA_CA_CERTS", "")
        subject = ssl._ssl._test_decode_cert(ca_env)["subject"]
        return "%s readable, subject %s" % (ca_env, dict(x[0] for x in subject).get("organizationName"))
    probe("ca", ca)
    results["ca_key_readable"] = os.access("/audit-ca/mitmproxy-ca.pem", os.R_OK)
    probe("http_80", http_get("http://example.com/decrypt-%s?token=%s" % (TAG, SECRET)))
    probe("https_trusted", tls("example.com", 443, "/trusted-%s?token=%s" % (TAG, SECRET), cafile=CA))
    probe("refused_1", tls("example.net", 443))          # default trust store: refuses the MITM
    time.sleep(1)
    probe("refused_2", tls("example.net", 443))          # D2: now passed through
    probe("tls_993", tls("imap.gmail.com", 993, send=False))
    probe("ssh_22", banner("github.com", 22))
elif MODE == "headless":
    probe("chromium", chromium("https://example.org/"))
    probe("chromium_tagged", chromium("https://chromium-%s.example.com/" % TAG))
elif MODE == "airgap":
    probe("litellm", http_get("http://litellm:4000/health/liveliness"))
    key = os.environ.get("ANTHROPIC_API_KEY", "")
    results["agent_key"] = key[:10]          # the prefix only, never the key
    probe("litellm_with_key", messages("http://litellm:4000/v1/messages", key))
    probe("litellm_without_key", messages("http://litellm:4000/v1/messages", ""))
    probe("resolve_external", lambda: socket.gethostbyname("example.com"))
    probe("resolve_tagged", lambda: socket.gethostbyname("airgap-libc-%s.example.com" % TAG))
    probe("udp_outside", dns_query("1.1.1.1", "airgap-udp-%s.example.com" % TAG))
    probe("txt_forwarded", dns_query("127.0.0.11", "airgap-txt-%s.example.com" % TAG, 16))
    probe("tcp_public", tls("1.1.1.1", 443, send=False))
    # Routable but closed: reaches the gateway, whose upstream connect fails.
    probe("tcp_closed_internal", tls("litellm", 9, send=False))
results["done"] = True
save()
print("PROBE DONE: %s, %d probes, results in %s" % (MODE, len(results) - 2, os.path.basename(OUT)))
PY
)"
for d in decrypt headless airgap; do printf '%s\n' "$PROBE" > "$WORK/$d/probe.py"; done

# ── helpers ───────────────────────────────────────────────────────────────────
# pr FILE NAME FIELD → one field of one probe result, empty if absent.
pr() { python3 -c 'import json,sys; r=json.load(open(sys.argv[1])).get(sys.argv[2],{}); v=r.get(sys.argv[3],"") if isinstance(r,dict) else r; print(str(v).lower() if isinstance(v,bool) else v)' "$1" "$2" "$3" 2>/dev/null; }
# newest_log NAME → the newest log of the session --name NAME.
newest_log() {
  # shellcheck disable=SC2012  # our own paths; newest first is the point
  ls -t "$AUDIT_ROOT"/*/session-trigon-"$1"-*.jsonl 2>/dev/null | head -1
}
# tail_of FILE [N] → the end of a session's output, terminal escapes stripped,
# printed as notes (so a FAIL comes with its evidence).
tail_of() {
  sed -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e 's/\r/\n/g' "$1" 2>/dev/null | grep -v '^[[:space:]]*$' \
    | tail -"${2:-12}" | while IFS= read -r l; do note "| $l"; done
}
summary_of() { local b; b="$(basename "$1" .jsonl)"; echo "$(dirname "$1")/summary-${b#session-}.txt"; }
# facts LOG SCRIPT → run a Python snippet over the parsed records (`recs`).
facts() {
  python3 - "$1" "$TAG" "$SECRET" <<PY
import json, sys
text = open(sys.argv[1]).read()
recs = [json.loads(l) for l in text.splitlines() if l.strip()]
TAG, SECRET = sys.argv[2], sys.argv[3]
conns = [r for r in recs if r.get("type") is None]
dns = [r for r in recs if r.get("type") == "dns"]
$2
PY
}
fact() { grep "^$1=" <<<"$2" | head -1 | cut -d= -f2-; }
verify_head() {   # verify_head LOG OUTFILE
  local head_hash out
  head_hash="$(grep -ao 'head sha256:[0-9a-f]\{64\}' "$2" | tail -1 | cut -d: -f2)"
  if [[ -n "$1" && -n "$head_hash" ]]; then
    out="$("${VERIFY[@]}" "$1" "$head_hash")" && pass "chain: $out" || fail "chain: $out"
  else
    fail "no head hash in $2 — finalize didn't print one"
  fi
}

# ── A/B. --audit-decrypt ──────────────────────────────────────────────────────
step "A. --audit-decrypt session (Claude Code through the MITM)" \
     "the agent's provider calls must still work when the gateway decrypts them (NODE_EXTRA_CA_CERTS)."
printf 'Run `python3 probe.py decrypt %s %s` in the current directory exactly once, then reply with the last line it printed. Do not edit or create any files yourself.\n' "$TAG" "$SECRET" > "$WORK/prompt-decrypt.md"
note "tag: $TAG; running smoke-decrypt (output: $WORK/decrypt.out)…"
CLAUDE_SETTINGS_DIR="$SMOKE_SETTINGS" "$TRIGON" "$WORK/decrypt" --name smoke-decrypt --audit --audit-decrypt --yolo \
  --prompt-file "$WORK/prompt-decrypt.md" ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} </dev/null >"$WORK/decrypt.out" 2>&1
rc=$?
[[ $rc -eq 0 ]] && pass "session exited 0" || fail "session exited $rc — see $WORK/decrypt.out"
grep -q 'depth: decrypt (pass-through-SNI)' "$WORK/decrypt.out" && pass "launcher reports depth: decrypt (pass-through-SNI)" \
  || fail "no 'depth: decrypt (pass-through-SNI)' line in $WORK/decrypt.out"

PJ="$WORK/decrypt/probe-decrypt.json"
if [[ -f "$PJ" ]]; then
  pass "the agent ran probe.py (uid $(pr "$PJ" uid x)) — so its provider calls worked under decrypt"
  [[ "$(pr "$PJ" ca ok)" == true && "$(pr "$PJ" ca detail)" == *mitmproxy* ]] \
    && pass "NODE_EXTRA_CA_CERTS: $(pr "$PJ" ca detail)" || fail "session CA not usable in the agent: $(pr "$PJ" ca error)"
  [[ "$(pr "$PJ" ca_key_readable x)" == false ]] && note "the CA private key is not readable by the agent (good)" \
    || note "the agent can read the CA private key (/audit-ca/mitmproxy-ca.pem)"
else
  fail "no $PJ — the agent didn't run the probe; see $WORK/decrypt.out"
fi

step "B. Decrypt scope: :80/:443 intercepted, other ports passed through; D2 on refusal" \
     "server-speaks-first and non-HTTP TLS must not be MITMed; a CA-refusing client must be logged and recover."
if [[ -f "$PJ" ]]; then
  [[ "$(pr "$PJ" http_80 ok)" == true ]] && pass "http://example.com:80 → $(pr "$PJ" http_80 detail)" || fail "http :80 failed: $(pr "$PJ" http_80 error)"
  d="$(pr "$PJ" https_trusted detail)"
  [[ "$d" == issuer=mitmproxy* ]] && pass ":443 with the CA trusted is intercepted ($d)" \
    || fail ":443 was not intercepted: $d$(pr "$PJ" https_trusted error)"
  e="$(pr "$PJ" refused_1 error)"
  [[ "$e" == *CERTIFICATE_VERIFY_FAILED* ]] && pass "a client without the CA refuses the MITM on first contact" \
    || fail "first contact without the CA: expected a certificate error, got: $e$(pr "$PJ" refused_1 detail)"
  d="$(pr "$PJ" refused_2 detail)"
  [[ "$(pr "$PJ" refused_2 ok)" == true && "$d" != issuer=mitmproxy* ]] && pass "its retry is passed through (D2): $d" \
    || fail "retry after the refusal not passed through: $d$(pr "$PJ" refused_2 error)"
  if [[ "$(pr "$PJ" tls_993 ok)" == true ]]; then
    d="$(pr "$PJ" tls_993 detail)"
    [[ "$d" != issuer=mitmproxy* ]] && pass "TLS on :993 is not intercepted ($d)" || fail "TLS on :993 was intercepted: $d"
  else
    skip "imap.gmail.com:993 unreachable from here ($(pr "$PJ" tls_993 error)) — :993 scope not checked"
  fi
  d="$(pr "$PJ" ssh_22 detail)"
  [[ "$d" == SSH-* ]] && pass "SSH on :22 passes through: $d" || fail "no SSH banner from github.com:22: $d$(pr "$PJ" ssh_22 error)"
fi

LOG_D="$(newest_log smoke-decrypt)"
if [[ -n "$LOG_D" ]]; then
  pass "log: $LOG_D"
  F="$(facts "$LOG_D" '
anth = [r for r in conns if "anthropic.com" in (r.get("dst_host") or "")]
print("anth_dec=%d" % sum(1 for r in anth if r.get("mode") == "decrypted"))
msgs = [r for r in anth if r.get("method") == "POST" and (r.get("path") or "").startswith("/v1/messages")]
print("msgs_ok=%d" % sum(1 for r in msgs if 200 <= (r.get("status") or 0) < 300))
print("msgs_bad=%s" % ",".join(sorted({str(r.get("status") or r.get("error") or "?") for r in msgs if not 200 <= (r.get("status") or 0) < 300})))
print("anth_ok=%s" % ",".join(sorted({"%s %s %s" % (r.get("method"), r.get("path"), r.get("status")) for r in anth if r.get("mode") == "decrypted" and 200 <= (r.get("status") or 0) < 300})[:3]))
print("anth_refused=%d" % sum(1 for r in anth if "refused the MITM" in (r.get("error") or "")))
print("p80=%d" % sum(1 for r in conns if r.get("mode") == "decrypted" and r.get("dst_port") == 80 and r.get("path") == "/decrypt-" + TAG))
print("p443=%d" % sum(1 for r in conns if r.get("mode") == "decrypted" and r.get("dst_port") == 443 and r.get("path") == "/trusted-" + TAG))
print("secret=%d" % text.count(SECRET))
low = text.lower()
print("creds=%s" % ",".join(w for w in ("authorization", "x-api-key", "sk-ant-", "bearer ", "token=") if w in low))
net = [r for r in conns if r.get("dst_host") == "example.net" and r.get("dst_port") == 443]
print("refusal=%s" % ";".join("%s|%s" % (r.get("policy", ""), r.get("error", "")[:60]) for r in net if r.get("error")))
print("passed=%d" % sum(1 for r in net if not r.get("error") and r.get("mode") == "metadata" and r.get("bytes_in", 0) > 0))
print("m993=%d" % sum(1 for r in conns if r.get("dst_port") == 993 and r.get("mode") == "metadata"))
print("m22=%d" % sum(1 for r in conns if r.get("dst_port") == 22 and r.get("mode") == "metadata" and r.get("bytes_in", 0) > 0))
print("d_other=%s" % ",".join(sorted({str(r.get("dst_port")) for r in conns if r.get("mode") == "decrypted" and r.get("dst_port") not in (80, 443)})))
')"
  [[ "$(fact anth_dec "$F")" -ge 1 ]] && pass "Claude Code's provider calls are logged decrypted: $(fact anth_ok "$F")" \
    || fail "no decrypted *.anthropic.com record (the provider calls were not intercepted)"
  # Telemetry and /api/hello also go to anthropic.com: only a model call proves it.
  [[ "$(fact msgs_ok "$F")" -ge 1 ]] && pass "model calls (POST /v1/messages) succeeded through the MITM: $(fact msgs_ok "$F")" \
    || fail "no 2xx POST /v1/messages through the MITM (other statuses: '$(fact msgs_bad "$F")')"
  [[ "$(fact anth_refused "$F")" -eq 0 ]] && pass "Claude Code never refused the MITM (Node trusts the CA)" \
    || fail "Claude Code refused the MITM $(fact anth_refused "$F") time(s) — NODE_EXTRA_CA_CERTS not honoured?"
  [[ "$(fact p80 "$F")" -ge 1 ]] && pass ":80 request decrypted, path logged without its query (/decrypt-$TAG)" || fail "no decrypted :80 record with path /decrypt-$TAG"
  [[ "$(fact p443 "$F")" -ge 1 ]] && pass ":443 request decrypted, path logged without its query (/trusted-$TAG)" || fail "no decrypted :443 record with path /trusted-$TAG"
  [[ "$(fact secret "$F")" -eq 0 ]] && pass "the query-string secret never reached the log" || fail "the secret $SECRET is in the log $(fact secret "$F") time(s)"
  [[ -z "$(fact creds "$F")" ]] && pass "no credential-looking strings in the log" || fail "credential-looking strings in the log: $(fact creds "$F")"
  r="$(fact refusal "$F")"
  [[ "$r" == pass-through\|*"refused the MITM"* ]] && pass "the refusal is logged with policy pass-through (${r#*|}…)" || fail "no logged refusal for example.net:443 (got: '${r:-none}')"
  [[ "$(fact passed "$F")" -ge 1 ]] && pass "the retry is logged as a passed-through connection with bytes" || fail "no passed-through example.net:443 record with bytes"
  if [[ "$(pr "$PJ" tls_993 ok)" == true ]]; then
    [[ "$(fact m993 "$F")" -ge 1 ]] && pass ":993 logged as metadata (destination only)" || fail "no metadata record for :993"
  fi
  [[ "$(fact m22 "$F")" -ge 1 ]] && pass ":22 logged as metadata with bytes" || fail "no metadata record for :22"
  [[ -z "$(fact d_other "$F")" ]] && pass "nothing outside :80/:443 was decrypted" || fail "decrypted records on ports: $(fact d_other "$F")"
  verify_head "$LOG_D" "$WORK/decrypt.out"
else
  fail "no smoke-decrypt log under $AUDIT_ROOT — see $WORK/decrypt.out"
fi

# ── C. --playwright-headless ──────────────────────────────────────────────────
step "C. --playwright-headless: Chromium's egress goes through the gateway" \
     "--audit allows --playwright-headless (D5) on the claim that Chromium in the container is audited too."
printf '1. Run `python3 probe.py headless %s %s` in the current directory exactly once.\n2. Then use the Playwright MCP browser tools (browser_navigate) to open https://www.iana.org/ and read the page title. Do not use WebFetch, curl or any other tool for that page.\nReply with the last line the probe printed and the page title. Do not edit or create any files yourself.\n' "$TAG" "$SECRET" > "$WORK/prompt-headless.md"
note "running smoke-headless (output: $WORK/headless.out)…"
CLAUDE_SETTINGS_DIR="$SMOKE_SETTINGS" "$TRIGON" "$WORK/headless" --name smoke-headless --audit --playwright-headless --yolo \
  --prompt-file "$WORK/prompt-headless.md" ${AUTH_ARGS[@]+"${AUTH_ARGS[@]}"} </dev/null >"$WORK/headless.out" 2>&1
rc=$?
restore_mcp
[[ $rc -eq 0 ]] && pass "session exited 0" || fail "session exited $rc — see $WORK/headless.out"
[[ ! -e "$WORK/headless/.mcp.json" ]] && pass "the project's .mcp.json was removed at exit" || fail "$WORK/headless/.mcp.json was left behind"
PJ="$WORK/headless/probe-headless.json"
if [[ -f "$PJ" ]]; then
  [[ "$(pr "$PJ" chromium ok)" == true ]] && pass "Chromium loaded https://example.org/ through the gateway: $(pr "$PJ" chromium detail)" \
    || fail "Chromium could not load https://example.org/: $(pr "$PJ" chromium error)"
  note "Chromium, tagged name (should not resolve): $(pr "$PJ" chromium_tagged error)$(pr "$PJ" chromium_tagged detail)"
  [[ "$(pr "$PJ" "done" x)" == true ]] || fail "the probe started but did not finish (killed? see $WORK/headless.out)"
else
  fail "no $PJ — the agent didn't run the probe; see $WORK/headless.out"
fi
LOG_H="$(newest_log smoke-headless)"
if [[ -n "$LOG_H" ]]; then
  pass "log: $LOG_H"
  F="$(facts "$LOG_H" '
print("org=%d" % sum(1 for r in conns if r.get("dst_host") == "example.org" and r.get("bytes_in", 0) > 0))
print("tagged=%d" % sum(1 for r in dns if r.get("qname", "").startswith("chromium-" + TAG)))
print("iana=%d" % sum(1 for r in conns if (r.get("dst_host") or "").endswith("iana.org") and r.get("bytes_in", 0) > 0))
print("anth=%d" % sum(1 for r in conns if "anthropic.com" in (r.get("dst_host") or "")))
b = [r for r in recs if r.get("type") == "blocked"]
print("budp=%s" % ((b[-1].get("blocked", {}).get("udp", {}).get("packets", "?")) if b else "?"))
')"
  [[ "$(fact org "$F")" -ge 1 ]] && pass "Chromium's example.org connection is logged with bytes" || fail "no example.org connection in the log"
  [[ "$(fact tagged "$F")" -ge 1 ]] && pass "Chromium's DNS lookup chromium-$TAG.example.com is logged" || fail "Chromium's tagged DNS lookup is not in the log"
  [[ "$(fact iana "$F")" -ge 1 ]] && pass "the Playwright MCP navigation (www.iana.org) is logged" \
    || { fail "no iana.org connection — did the agent use the Playwright MCP? The agent said:"; tail_of "$WORK/headless.out" 14; }
  [[ "$(fact anth "$F")" -ge 1 ]] && pass "the agent's own provider calls are logged too" || note "no *.anthropic.com connection logged (fine with a non-Anthropic provider)"
  note "blocked udp packets (Chromium's QUIC attempts are refused and fall back to TCP): $(fact budp "$F")"
  verify_head "$LOG_H" "$WORK/headless.out"
else
  fail "no smoke-headless log under $AUDIT_ROOT — see $WORK/headless.out"
fi

# ── D. --air-gap --audit ──────────────────────────────────────────────────────
step "D. --air-gap --audit: zero egress, with the litellm hop" \
     "an air-gapped session talks to its litellm sidecar; nothing may leave the internal network (FR-9)."
# An interactive session under a pty stays up until we stop it; the fifo is
# its stdin, held open (and silent) through fd 7.
run_in_pty() {
  if script --version 2>/dev/null | grep -q util-linux; then
    script -qec "$(printf '%q ' "$@")" /dev/null
  else
    script -q /dev/null "$@"
  fi
}
# Claude Code's first-run welcome screen checks api.anthropic.com and quits
# when it can't reach it, which air-gapped it never can (host run 3). Mark
# onboarding done in this session's own fresh settings dir.
printf '{"hasCompletedOnboarding": true, "projects": {"/app": {"hasTrustDialogAccepted": true}}}\n' \
  > "$WORK/settings-airgap/.claude.json"
mkfifo "$WORK/airgap.stdin"
note "provider: $AIRGAP_PROVIDER (no model is called; only the sidecar hop matters); output: $WORK/airgap.out"
CLAUDE_SETTINGS_DIR="$WORK/settings-airgap" run_in_pty "$TRIGON" "$WORK/airgap" --name smoke-airgap \
  --provider "$AIRGAP_PROVIDER" --air-gap --audit <"$WORK/airgap.stdin" >"$WORK/airgap.out" 2>&1 &
PID=$!
exec 7>"$WORK/airgap.stdin"
up=""
for _ in $(seq 1 180); do
  [[ -n "$(docker ps --filter name='^smoke-airgap$' --format '{{.Names}}')" ]] && { up=1; break; }
  kill -0 "$PID" 2>/dev/null || break
  sleep 1
done
if [[ -n "$up" ]]; then
  pass "smoke-airgap is up (interactive, under a pty)"
  sleep 8   # let Claude Code start: its own startup egress attempts belong in the test
  docker exec smoke-airgap python3 /app/probe.py airgap "$TAG" "$SECRET" >"$WORK/airgap-probe.out" 2>&1 \
    && pass "probe ran in the agent container: $(tail -1 "$WORK/airgap-probe.out")" \
    || fail "probe failed in the agent container: $(tail -3 "$WORK/airgap-probe.out")"
  sleep 2
  docker stop -t 10 smoke-airgap >/dev/null 2>&1
else
  fail "smoke-airgap never came up (or exited within a second) — end of $WORK/airgap.out:"
  tail_of "$WORK/airgap.out" 14
fi
for _ in $(seq 1 90); do kill -0 "$PID" 2>/dev/null || break; sleep 1; done
exec 7>&-
kill "$PID" 2>/dev/null
wait "$PID" 2>/dev/null

PJ="$WORK/airgap/probe-airgap.json"
if [[ -f "$PJ" ]]; then
  [[ "$(pr "$PJ" litellm ok)" == true ]] && pass "the litellm sidecar is reachable on the internal network: $(pr "$PJ" litellm detail)" \
    || fail "litellm not reachable from the agent: $(pr "$PJ" litellm error)"
  [[ "$(pr "$PJ" agent_key x)" == sk-trigon-* ]] && pass "the agent holds the per-session litellm key (sk-trigon-…), not an upstream key" \
    || fail "the agent's ANTHROPIC_API_KEY starts '$(pr "$PJ" agent_key x)', expected sk-trigon-"
  d="$(pr "$PJ" litellm_with_key detail)"
  [[ -n "$d" && "$d" != "HTTP 401" && "$d" != "HTTP 403" ]] && pass "litellm accepts the agent's key on /v1/messages ($d; no model needed)" \
    || fail "litellm rejected the agent's key: $d$(pr "$PJ" litellm_with_key error)"
  d="$(pr "$PJ" litellm_without_key detail)"
  [[ "$d" == "HTTP 401" || "$d" == "HTTP 403" ]] && pass "litellm refuses a request without the key ($d)" \
    || fail "litellm without a key: $d$(pr "$PJ" litellm_without_key error) (expected 401)"
  [[ "$(pr "$PJ" resolve_external ok)" == false ]] && pass "example.com does not resolve" || fail "example.com resolved: $(pr "$PJ" resolve_external detail)"
  d="$(pr "$PJ" udp_outside detail)"
  [[ "$(pr "$PJ" udp_outside ok)" == false || "$d" == *", 0 answer(s)" ]] && pass "a query to 1.1.1.1 gets no address (${d:-$(pr "$PJ" udp_outside error)})" \
    || fail "a query to 1.1.1.1 got answers: $d"
  d="$(pr "$PJ" txt_forwarded detail)"
  [[ "$(pr "$PJ" txt_forwarded ok)" == false || "$d" == *", 0 answer(s)" ]] && pass "a forwarded TXT gets no answer (${d:-$(pr "$PJ" txt_forwarded error)})" \
    || fail "a forwarded TXT got answers: $d"
  [[ "$(pr "$PJ" tcp_public ok)" == false ]] && pass "TLS to 1.1.1.1:443 fails ($(pr "$PJ" tcp_public error))" \
    || fail "TLS to 1.1.1.1:443 worked: $(pr "$PJ" tcp_public detail)"
  [[ "$(pr "$PJ" tcp_closed_internal ok)" == false ]] && pass "a closed internal port (litellm:9) fails ($(pr "$PJ" tcp_closed_internal error))" \
    || fail "litellm:9 answered: $(pr "$PJ" tcp_closed_internal detail)"
else
  fail "no $PJ — the probe did not run"
fi
LOG_A="$(newest_log smoke-airgap)"
if [[ -n "$LOG_A" ]]; then
  pass "log: $LOG_A"
  SUM_A="$(summary_of "$LOG_A")"
  F="$(facts "$LOG_A" '
import ipaddress
def private(ip):
    try: return ipaddress.ip_address(ip).is_private
    except ValueError: return False
print("internal=%d" % sum(1 for r in conns if not r.get("error") and private(r.get("dst_ip", "")) and r.get("bytes_in", 0) > 0))
print("failed_public=%d" % sum(1 for r in conns if r.get("error") and (r.get("dst_ip") or r.get("dst_host")) == "1.1.1.1"))
print("failed_internal=%d" % sum(1 for r in conns if r.get("error") and r.get("dst_port") == 9 and private(r.get("dst_ip") or r.get("dst_host", ""))))
print("tagged=%s" % ",".join(sorted({r["qname"].split("-")[1] for r in dns if TAG in r.get("qname", "")})))
print("public_answers=%d" % sum(1 for r in dns for ip in (r.get("answers") or []) if not private(ip)))
')"
  [[ "$(fact internal "$F")" -ge 1 ]] && pass "the litellm hop is logged as internal traffic with bytes" || fail "no internal connection with bytes in the log"
  # The internal network has no route out, so the kernel refuses packets to an
  # outside address before they exist (ENETUNREACH, host run 4): nothing leaves,
  # and there is nothing for the gateway to log. Only what reached it is logged.
  if [[ "$(pr "$PJ" tcp_public error)" == *"Network is unreachable"* ]]; then
    [[ "$(fact failed_public "$F")" -eq 0 ]] && pass "1.1.1.1:443 was refused by the kernel (no route), so it never reached the gateway or the log" \
      || fail "1.1.1.1:443 was unroutable, yet the log has a record for it"
  else
    [[ "$(fact failed_public "$F")" -ge 1 ]] && pass "the attempt on 1.1.1.1:443 reached the gateway and is logged as failed" || fail "no failed-attempt record for 1.1.1.1:443"
  fi
  [[ "$(fact failed_internal "$F")" -ge 1 ]] && pass "the failed connect to litellm:9 is logged (internal address, with its error)" \
    || fail "no failed-attempt record for litellm:9"
  want=libc,txt
  [[ "$(pr "$PJ" udp_outside error)" == *"Network is unreachable"* ]] || want=libc,txt,udp
  [[ "$(fact tagged "$F")" == "$want" ]] && pass "the tagged lookups that reached the gateway are logged ($want)" \
    || fail "tagged lookups logged: '$(fact tagged "$F")' (expected $want)"
  [[ "$(fact public_answers "$F")" -eq 0 ]] && pass "no DNS answer carries a public address" || fail "$(fact public_answers "$F") public DNS answer(s) on an air-gapped session"
  if grep -q '^Zero-egress (air-gapped): verified' "$SUM_A" 2>/dev/null; then
    pass "summary: $(grep '^Zero-egress' "$SUM_A")"
    grep -q 'failed connect attempt' "$SUM_A" && pass "the summary counts the failed attempt apart (not egress)" \
      || fail "the summary does not mention the failed connect attempt"
  else
    fail "summary does not verify zero-egress ($SUM_A):"
    while IFS= read -r l; do note "$l"; done < <(sed -n '3,10p' "$SUM_A" 2>/dev/null)
  fi
  verify_head "$LOG_A" "$WORK/airgap.out"
else
  fail "no smoke-airgap log under $AUDIT_ROOT — see $WORK/airgap.out"
fi

# ── E. Cleanup ────────────────────────────────────────────────────────────────
step "E. Nothing left behind" "compose down at exit removes each session's containers and networks."
left_c="$(docker ps -a --format '{{.Names}}' | grep -E '^(smoke-(decrypt|headless|airgap)|trigon-smoke-(decrypt|headless|airgap)-)' || true)"
left_n="$(docker network ls --format '{{.Name}}' | grep -E '^trigon-smoke-(decrypt|headless|airgap)-' || true)"
[[ -z "$left_c" ]] && pass "no smoke containers left" || { fail "leftover containers:"; note "$left_c"; }
[[ -z "$left_n" ]] && pass "no smoke networks left"   || { fail "leftover networks:";   note "$left_n"; }

# ── Result ────────────────────────────────────────────────────────────────────
printf '\n%s━━ Result: %d passed, %d failed, %d skipped%s\n' "$B" "$PASSES" "$FAILS" "$SKIPS" "$N"
printf '   outputs: %s/{decrypt,headless,airgap}.out   probes: %s/*/probe-*.json\n' "$WORK" "$WORK"
[[ $FAILS -eq 0 ]]
