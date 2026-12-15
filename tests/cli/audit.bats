#!/usr/bin/env bats
#
# --audit network audit log: flag wiring and guards in trigon-up.sh. All exercised
# via --dry-run (no Docker): assert on the echoed audit messages, the injected
# env/mounts, an extra compose fragment, and the launch-time refusals.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TRIGON="$REPO/trigon-up.sh"
  PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ"
  export CLAUDE_SETTINGS_DIR="$BATS_TEST_TMPDIR/settings"
  # Keep audit logs out of the real ~/.local/state.
  export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
  unset TRIGON_AUDIT_DIR
}

@test "--audit enables the enforced gateway (destination-only by default)" {
  run "$TRIGON" "$PROJ" --audit --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"Audit: enforced gateway enabled"* ]]
  [[ "$output" == *"depth: destination-only"* ]]
  # a second compose fragment beyond base.yml is mounted for the gateway
  [[ "$output" == *"-f /app/compose/base.yml -f "* ]] || [[ "$output" == *".yml -f "* ]]
  # default depth injects no CA into the agent
  [[ "$output" != *"NODE_EXTRA_CA_CERTS"* ]]
}

@test "--audit and --playwright are incompatible" {
  run "$TRIGON" "$PROJ" --audit --playwright --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"--audit and --playwright are incompatible"* ]]
}

@test "--audit and --root are incompatible (uid-0 agent would bypass the gateway)" {
  run "$TRIGON" "$PROJ" --audit --root --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"--audit and --root are incompatible"* ]]
  [[ "$output" == *"threat-model G6"* ]]
  [[ "$output" != *"[dry-run] would run:"* ]]
}

@test "--audit is refused when the host user is root (uid 0)" {
  # Shadow `id` so the launcher sees uid 0 without the test running as root.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/id" <<'EOF'
#!/bin/sh
case "$1" in -u|-g) echo 0 ;; *) exec /usr/bin/id "$@" ;; esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/id"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"host user is root"* ]]
  [[ "$output" == *"threat-model G6"* ]]
  [[ "$output" != *"[dry-run] would run:"* ]]
}

@test "a root host user without --audit is not affected by the audit uid guard" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/id" <<'EOF'
#!/bin/sh
case "$1" in -u|-g) echo 0 ;; *) exec /usr/bin/id "$@" ;; esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/id"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --dry-run
  [ "$status" -eq 0 ]
}

@test "--audit-decrypt requires --audit" {
  run "$TRIGON" "$PROJ" --audit-decrypt --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"require --audit"* ]]
}

@test "--audit-decrypt-fail-closed requires --audit-decrypt" {
  run "$TRIGON" "$PROJ" --audit --audit-decrypt-fail-closed --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"--audit-decrypt-fail-closed requires --audit-decrypt"* ]]
}

@test "--audit-decrypt injects the session CA and reports pass-through-SNI" {
  run "$TRIGON" "$PROJ" --audit --audit-decrypt --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"depth: decrypt (pass-through-SNI)"* ]]
  [[ "$output" == *"NODE_EXTRA_CA_CERTS=/audit-ca/mitmproxy-ca-cert.pem"* ]]
  [[ "$output" == *"/audit-ca:ro"* ]]
}

@test "--audit-decrypt-fail-closed selects the strict decrypt-failure policy" {
  run "$TRIGON" "$PROJ" --audit --audit-decrypt --audit-decrypt-fail-closed --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"depth: decrypt (fail-closed)"* ]]
}

@test "--audit-allow-degraded announces fail-open" {
  run "$TRIGON" "$PROJ" --audit --audit-allow-degraded --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"fail-open"* ]]
}

@test "--air-gap --audit compose without a network_mode conflict" {
  run "$TRIGON" "$PROJ" --provider ollama --air-gap --audit --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"Air-gap: agent container isolated"* ]]
  [[ "$output" == *"Audit: enforced gateway enabled"* ]]
}

@test "--audit scopes the gateway to a per-session compose project" {
  run "$TRIGON" "$PROJ" --audit --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" =~ " -p trigon-claude-code-"[0-9a-f]{6}" -f " ]]
}

# A stub `docker` that logs every call and makes `compose run` fail, so the
# post-session path (finalize + teardown) runs without a real Docker. On `run`
# it plays the gateway: it finds the sidecar's /audit-log bind in the generated
# fragment and writes a two-record hash-chained log there with the real addon.
stub_docker() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<'EOF2'
#!/bin/sh
echo "$*" >> "$DOCKER_LOG"
case "$*" in
  *" run --rm "*)
    for a in "$@"; do
      case "$a" in *.yml)
        w="$(sed -n 's#^ *- \(.*\):/audit-log$#\1#p' "$a")"
        [ -n "$w" ] && python3 - "$STUB_REPO" "$w/session.jsonl" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1] + "/compose/audit")
import audit_addon as a
prev = a.GENESIS
# STUB_AIRGAP: what an air-gapped session logs (litellm on the internal net);
# STUB_AIRGAP=public adds a connection that got out.
hosts = [("api.anthropic.com", ""), ("github.com", "")]
if os.environ.get("STUB_AIRGAP"):
    hosts = [("172.18.0.3", "172.18.0.3")] * 2
    if os.environ["STUB_AIRGAP"] == "public":
        hosts.append(("api.anthropic.com", "160.79.104.10"))
with open(sys.argv[2], "w") as fh:
    for host, ip in hosts:
        line = a.chain_line({"mode": "metadata", "dst_host": host, "dst_ip": ip, "dst_port": 443,
                             "bytes_out": 1, "bytes_in": 2}, prev)
        fh.write(line + "\n")
        prev = a.line_hash(line)
    if os.environ.get("STUB_DNS"):       # a dns record, as dns_request writes it
        line = a.chain_line({"type": "dns", "transport": "udp", "qname": "c2VjcmV0.evil.example",
                             "qtype": "A", "rcode": "NXDOMAIN", "answers": [], "bytes_out": 41}, prev)
        fh.write(line + "\n")
        prev = a.line_hash(line)
    if os.environ.get("STUB_BLOCKED"):   # what done() appends at shutdown
        fh.write(a.chain_line({"type": "blocked", "blocked": {
            "udp": {"packets": 12, "bytes": 840}, "icmp": {"packets": 3, "bytes": 252}}}, prev) + "\n")
PY
      ;; esac
    done
    exit 3 ;;
esac
exit 0
EOF2
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  export DOCKER_LOG="$BATS_TEST_TMPDIR/docker.log" STUB_REPO="$REPO"
}

@test "a failed --audit session still exports the log and tears down only its project" {
  stub_docker
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 3 ]                       # the session's exit status is passed on
  [[ "$output" == *"Audit: log + summary written"* ]]
  proj="$(grep -o -- '-p trigon-[a-z0-9_-]*' "$DOCKER_LOG" | head -1)"
  [ -n "$proj" ]
  # finalize stops this session's gateway, then the whole project is taken down
  grep -q -- "compose $proj .* rm --stop --force -v audit-gw" "$DOCKER_LOG"
  grep -q -- "compose $proj .* down -v --remove-orphans" "$DOCKER_LOG"
  [ "$(grep -n 'audit-gw$' "$DOCKER_LOG" | cut -d: -f1)" -lt "$(grep -n 'down -v' "$DOCKER_LOG" | cut -d: -f1)" ]
  # every compose call is scoped to the same project
  [ "$(grep ' compose ' "$DOCKER_LOG" | grep -v ' compose version' | grep -vc -- "$proj")" -eq 0 ]
}

# ── Batch 2: coverage (all TCP redirected, the rest rejected, IPv6 off) ───────
# --dry-run removes the generated fragment on exit, so these read it through a
# stub `docker` that copies every compose file out at `run` time.
capture_fragments() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<'EOF2'
#!/bin/sh
case "$*" in
  *" run --rm "*) for a in "$@"; do case "$a" in *.yml) cat "$a" >> "$FRAGS" ;; esac; done ;;
esac
exit 0
EOF2
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  export FRAGS="$BATS_TEST_TMPDIR/fragments.yml"
}

# The sysctls block of the audit-gw service, one entry per line.
gw_sysctls() {
  awk '/^  audit-gw:/{gw=1;next} /^  [^ ]/{gw=0} gw&&/^    sysctls:/{s=1;next} gw&&s&&/^      - /{print $2;next} {s=0}' "$FRAGS"
}

@test "--audit turns IPv6 off and sets route_localnet on the gateway via sysctls" {
  capture_fragments
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 0 ]
  sysctls="$(gw_sysctls)"
  [[ "$sysctls" == *"net.ipv6.conf.all.disable_ipv6=1"* ]]
  [[ "$sysctls" == *"net.ipv6.conf.default.disable_ipv6=1"* ]]
  [[ "$sysctls" == *"net.ipv4.conf.all.route_localnet=1"* ]]
}

@test "--audit sets the sysctls on the gateway only, never on the agent" {
  # The agent shares the gateway's netns; docker rejects sysctls there.
  capture_fragments
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 0 ]
  [ "$(awk '/^  [^ ]/{svc=$1} /^    sysctls:/{print svc}' "$FRAGS")" = "audit-gw:" ]
}

@test "--air-gap --audit keeps the gateway sysctls" {
  capture_fragments
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --provider ollama --air-gap --audit
  [ "$status" -eq 0 ]
  [[ "$(gw_sysctls)" == *"net.ipv6.conf.all.disable_ipv6=1"* ]]
}

@test "without --audit no sysctls are added" {
  capture_fragments
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ"
  [ "$status" -eq 0 ]
  ! grep -q "sysctls\|disable_ipv6\|route_localnet" "$FRAGS"
}

@test "the gateway entrypoint redirects all TCP and rejects other egress" {
  ep="$REPO/compose/audit/entrypoint.sh"
  # no port filter on the redirect any more (Batch 1 had :80/:443 only)
  grep -q -- '-t nat -A TRIGON_AUDIT -p tcp -j REDIRECT' "$ep"
  ! grep -q -- '--dport 443' "$ep"
  # lo and uid 0 are exempt before the redirect / the rejects
  [ "$(grep -n 'TRIGON_AUDIT -o lo -j RETURN' "$ep" | cut -d: -f1)" -lt "$(grep -n 'TRIGON_AUDIT -p tcp -j REDIRECT' "$ep" | cut -d: -f1)" ]
  [ "$(grep -n '^iptables -A TRIGON_EGRESS -o lo -j ACCEPT' "$ep" | cut -d: -f1)" -lt "$(grep -n 'trigon-blocked:udp' "$ep" | cut -d: -f1)" ]
  # DNS is redirected and logged now, not accepted (Batch 3)
  ! grep -q -- '--dport 53 -j ACCEPT' "$ep"
  grep -q -- 'trigon-blocked:other -j REJECT' "$ep"
  grep -q -- '^ip6tables -A TRIGON_EGRESS -m comment --comment trigon-blocked:ipv6 -j REJECT' "$ep"
  # REJECT, never DROP: clients must fall back to TCP at once
  ! grep -q -- '-j DROP' "$ep"
  # the old silent sysctl -w is gone (it moved into the compose fragment)
  ! grep -q '^[^#]*sysctl -w' "$ep"
}

# Run the real entrypoint under /bin/sh with iptables, ip6tables and mitmdump
# replaced by loggers (gw_fakes). `cat` is shadowed only for the disable_ipv6
# file, so the IPv6 check sees $IPV6_OFF instead of this machine's setting.
gw_fakes() {
  mkdir -p "$BATS_TEST_TMPDIR/gw"
  for t in iptables ip6tables mitmdump; do
    printf '#!/bin/sh\necho "%s $*" >> "$GW_LOG"\n' "$t" > "$BATS_TEST_TMPDIR/gw/$t"
  done
  cat > "$BATS_TEST_TMPDIR/gw/cat" <<'EOF2'
#!/bin/sh
[ "$1" = /proc/sys/net/ipv6/conf/all/disable_ipv6 ] && { echo "$IPV6_OFF"; exit 0; }
exec /bin/cat "$@"
EOF2
  chmod +x "$BATS_TEST_TMPDIR/gw/"*
  export GW_LOG="$BATS_TEST_TMPDIR/gw.log"
  : > "$GW_LOG"
}

run_entrypoint() {
  PATH="$BATS_TEST_TMPDIR/gw:$PATH" run /bin/sh "$REPO/compose/audit/entrypoint.sh"
}

@test "the gateway entrypoint installs its rules, then starts mitmdump" {
  gw_fakes
  IPV6_OFF=1 run_entrypoint
  [ "$status" -eq 0 ]
  # all nat + filter rules go in before mitmdump starts
  [ "$(tail -1 "$GW_LOG" | cut -d' ' -f1)" = "mitmdump" ]
  grep -qx 'iptables -t nat -A TRIGON_AUDIT -p tcp -j REDIRECT --to-port 8080' "$GW_LOG"
  grep -qx 'iptables -t nat -A OUTPUT -p tcp -j TRIGON_AUDIT' "$GW_LOG"
  grep -qx 'iptables -A OUTPUT -j TRIGON_EGRESS' "$GW_LOG"
  grep -qx 'ip6tables -A OUTPUT -j TRIGON_EGRESS' "$GW_LOG"
  # each chain is filled before it is hooked into OUTPUT
  [ "$(grep -n 'trigon-blocked:other' "$GW_LOG" | cut -d: -f1)" -lt "$(grep -n '^iptables -A OUTPUT' "$GW_LOG" | cut -d: -f1)" ]
  [ "$(grep -n 'trigon-blocked:ipv6' "$GW_LOG" | cut -d: -f1)" -lt "$(grep -n '^ip6tables -A OUTPUT' "$GW_LOG" | cut -d: -f1)" ]
  [ "$(grep -c 'REJECT' "$GW_LOG")" -eq 5 ]
}

# ── Batch 3: DNS through the gateway's DNS listener ──────────────────────────

@test "the gateway entrypoint redirects agent DNS ahead of Docker's resolver rule" {
  gw_fakes
  IPV6_OFF=1 run_entrypoint
  [ "$status" -eq 0 ]
  # udp and tcp :53, any destination, INSERTED at the top of nat OUTPUT (Docker's
  # `-d 127.0.0.11 -j DOCKER_OUTPUT` is already there), never appended
  grep -qx 'iptables -t nat -I OUTPUT 1 -p udp --dport 53 -j TRIGON_DNS' "$GW_LOG"
  grep -qx 'iptables -t nat -I OUTPUT 1 -p tcp --dport 53 -j TRIGON_DNS' "$GW_LOG"
  ! grep -q -- '-A OUTPUT .*--dport 53' "$GW_LOG"
  grep -qx 'iptables -t nat -A TRIGON_DNS -p udp -j REDIRECT --to-port 5353' "$GW_LOG"
  grep -qx 'iptables -t nat -A TRIGON_DNS -p tcp -j REDIRECT --to-port 5353' "$GW_LOG"
  line() { grep -n -- "$1" "$GW_LOG" | head -1 | cut -d: -f1; }
  # mitmproxy's own lookups (uid 0) are exempt; loopback is NOT (127.0.0.11 is on lo)
  [ "$(line 'TRIGON_DNS -m owner --uid-owner 0 -j RETURN')" -lt "$(line 'TRIGON_DNS -p udp -j REDIRECT')" ]
  ! grep -q 'TRIGON_DNS -o lo' "$GW_LOG"
  # the chain is filled before anything jumps to it
  [ "$(line 'TRIGON_DNS -p tcp -j REDIRECT')" -lt "$(line 'nat -I OUTPUT 1')" ]
}

@test "the gateway filter refuses DNS that bypassed the listener and no longer accepts udp/53" {
  gw_fakes
  IPV6_OFF=1 run_entrypoint
  [ "$status" -eq 0 ]
  ! grep -q -- '--dport 53 -j ACCEPT' "$GW_LOG"
  grep -qx 'iptables -A TRIGON_EGRESS -d 127.0.0.11 -m comment --comment trigon-blocked:dns -j REJECT --reject-with icmp-port-unreachable' "$GW_LOG"
  line() { grep -n -- "$1" "$GW_LOG" | head -1 | cut -d: -f1; }
  # after the uid-0 accept (mitmproxy's own lookups), before the lo accept
  [ "$(line 'TRIGON_EGRESS -m owner --uid-owner 0 -j ACCEPT')" -lt "$(line 'trigon-blocked:dns')" ]
  [ "$(line 'trigon-blocked:dns')" -lt "$(line 'TRIGON_EGRESS -o lo -j ACCEPT')" ]
  # UDP redirected from an outside resolver still has eth0 as its output
  # interface, so it needs its own ACCEPT by rewritten destination, before
  # the UDP REJECT (host smoke run 2026-11-17: refused with EPERM without it)
  grep -qx 'iptables -A TRIGON_EGRESS -d 127.0.0.1 -p udp --dport 5353 -j ACCEPT' "$GW_LOG"
  [ "$(line 'trigon-blocked:dns')" -lt "$(line '127.0.0.1 -p udp --dport 5353 -j ACCEPT')" ]
  [ "$(line '127.0.0.1 -p udp --dport 5353 -j ACCEPT')" -lt "$(line 'trigon-blocked:udp')" ]
  # and it follows DNS_PORT
  gw_fakes
  DNS_PORT=5454 IPV6_OFF=1 run_entrypoint
  grep -qx 'iptables -A TRIGON_EGRESS -d 127.0.0.1 -p udp --dport 5454 -j ACCEPT' "$GW_LOG"
}

@test "mitmdump runs a DNS listener on the redirect port, bound to loopback" {
  gw_fakes
  IPV6_OFF=1 run_entrypoint
  [ "$status" -eq 0 ]
  cmd="$(grep '^mitmdump ' "$GW_LOG")"
  [[ "$cmd" == *"--mode transparent --mode dns@127.0.0.1:5353 "* ]]
  [[ "$cmd" == *"--listen-port 8080 "* ]]
  [[ "$cmd" == *"-s /opt/audit/audit_addon.py"* ]]
  # one setting moves the redirect and the listener together
  gw_fakes
  DNS_PORT=5454 IPV6_OFF=1 run_entrypoint
  [ "$status" -eq 0 ]
  grep -qx 'iptables -t nat -A TRIGON_DNS -p udp -j REDIRECT --to-port 5454' "$GW_LOG"
  grep -q -- '--mode dns@127.0.0.1:5454 ' "$GW_LOG"
}

@test "the gateway healthcheck runs the bind-mounted healthcheck.py" {
  capture_fragments
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 0 ]
  grep -q '^      - .*/compose/audit/healthcheck.py:/opt/audit/healthcheck.py:ro$' "$FRAGS"
  grep -qF '      test: ["CMD", "python3", "/opt/audit/healthcheck.py"]' "$FRAGS"
  ! grep -q 'create_connection' "$FRAGS"    # the TCP-only check is gone
  grep -q 'condition: service_healthy' "$FRAGS"
}

# Fake gateway listeners for healthcheck.py: a TCP listener plus a UDP DNS
# responder that answers like the addon (marker), like a plain resolver
# (NXDOMAIN, no marker), or not at all.
fake_listeners() {
  python3 - "$1" "$2" "$3" <<'PY' &
import socket, struct, sys, threading
tcp_port, dns_port, how = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
t = socket.socket()
t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
t.bind(("127.0.0.1", tcp_port))
t.listen(5)
def accept():
    while True:
        t.accept()[0].close()
threading.Thread(target=accept, daemon=True).start()
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
u.bind(("127.0.0.1", dns_port))
while True:
    q, peer = u.recvfrom(512)
    if how == "silent":
        continue
    if how == "addon":
        txt = b"trigon-audit-ok"
        ans = b"\xc0\x0c" + struct.pack("!HHIH", 16, 1, 0, len(txt) + 1) + bytes([len(txt)]) + txt
        u.sendto(q[:2] + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0) + q[12:] + ans, peer)
    else:
        u.sendto(q[:2] + struct.pack("!HHHHH", 0x8183, 1, 0, 0, 0) + q[12:], peer)
PY
  FAKE_PID=$!
  sleep 0.5
}

run_healthcheck() {
  MITM_PORT="$1" DNS_PORT="$2" run python3 "$REPO/compose/audit/healthcheck.py"
}

@test "healthcheck: healthy when the DNS answer comes from the addon" {
  fake_listeners 28080 25353 addon
  run_healthcheck 28080 25353
  kill "$FAKE_PID"
  [ "$status" -eq 0 ]
}

@test "healthcheck fails closed: a resolver without the addon is not healthy" {
  fake_listeners 28081 25354 resolver
  run_healthcheck 28081 25354
  kill "$FAKE_PID"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not with the audit addon's marker"* ]]
}

@test "healthcheck fails closed: no DNS answer, or no listener at all" {
  fake_listeners 28082 25355 silent
  run_healthcheck 28082 25355
  kill "$FAKE_PID"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DNS listener 127.0.0.1:25355"* ]]
  wait "$FAKE_PID" 2>/dev/null || true
  run_healthcheck 28082 25355               # nothing listening on either port now
  [ "$status" -eq 1 ]
  [[ "$output" == *"transparent listener :28082"* ]]
}

@test "the gateway entrypoint refuses to start while IPv6 is on" {
  gw_fakes
  IPV6_OFF=0 run_entrypoint
  [ "$status" -eq 1 ]
  [[ "$output" == *"IPv6 is not disabled"* ]]
  [ ! -s "$GW_LOG" ]                         # no rules, no mitmdump
}

@test "the gateway entrypoint fails closed when a rule can't be installed" {
  gw_fakes
  printf '#!/bin/sh\nexit 4\n' > "$BATS_TEST_TMPDIR/gw/ip6tables"   # e.g. the kernel refuses the rule
  IPV6_OFF=1 run_entrypoint
  [ "$status" -ne 0 ]
  ! grep -q '^mitmdump' "$GW_LOG"
}

# ── D7: log location, permissions, hash chain ────────────────────────────────

@test "--audit logs to the XDG state dir, not into the project" {
  run "$TRIGON" "$PROJ" --audit --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" =~ "Audit: log will be written to $XDG_STATE_HOME/trigon/audit/proj-"[0-9]+/ ]]
  [[ "$output" != *"$PROJ/audit-log"* ]]
  [ ! -e "$PROJ/audit-log" ]
  [ ! -e "$XDG_STATE_HOME/trigon" ]          # dry-run creates nothing
}

@test "TRIGON_AUDIT_DIR overrides the audit log root" {
  TRIGON_AUDIT_DIR="$BATS_TEST_TMPDIR/elsewhere" run "$TRIGON" "$PROJ" --audit --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"Audit: log will be written to $BATS_TEST_TMPDIR/elsewhere/proj-"* ]]
}

@test "same-named projects in different places get different log dirs" {
  mkdir -p "$BATS_TEST_TMPDIR/a/proj" "$BATS_TEST_TMPDIR/b/proj"
  run "$TRIGON" "$BATS_TEST_TMPDIR/a/proj" --audit --dry-run
  d1="$(grep -o 'written to .*' <<<"$output")"
  run "$TRIGON" "$BATS_TEST_TMPDIR/b/proj" --audit --dry-run
  d2="$(grep -o 'written to .*' <<<"$output")"
  [ -n "$d1" ]
  [ "$d1" != "$d2" ]
}

@test "mounting the audit log dir, a subdir or a parent of it is refused (G1)" {
  mkdir -p "$XDG_STATE_HOME/trigon/audit/proj-1"
  for p in "$XDG_STATE_HOME/trigon/audit" "$XDG_STATE_HOME/trigon/audit/proj-1" "$XDG_STATE_HOME"; do
    run "$TRIGON" "$p" --dry-run              # refused with or without --audit
    [ "$status" -eq 1 ]
    [[ "$output" == *"refusing to mount"* ]]
    [[ "$output" == *"audit log directory"* ]]
  done
  # ...also as an extra project path, and when reached through a symlink
  ln -s "$XDG_STATE_HOME/trigon" "$BATS_TEST_TMPDIR/link"
  run "$TRIGON" "$PROJ" "$BATS_TEST_TMPDIR/link" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"audit log directory"* ]]
}

@test "a session's log lands in the state dir, read-only, with a verifying chain" {
  stub_docker
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 3 ]
  [ ! -e "$PROJ/audit-log" ]
  dir="$(echo "$XDG_STATE_HOME"/trigon/audit/proj-*)"
  [ -d "$dir" ]
  [[ "$(ls -ld "$dir")" == drwx------* ]]
  [[ "$(ls -ld "$XDG_STATE_HOME/trigon/audit")" == drwx------* ]]
  log="$(echo "$dir"/session-trigon-claude-code-*.jsonl)"
  sum="$(echo "$dir"/summary-trigon-claude-code-*.txt)"
  [[ "$(ls -l "$log")" == -r--r--r--* ]]
  [[ "$(ls -l "$sum")" == -r--r--r--* ]]
  # the head hash is printed at session end and matches the log
  [[ "$output" == *"Audit: hash chain verified — 2 records, head sha256:"* ]]
  head="$(grep -o 'head sha256:[0-9a-f]*' <<<"$output" | cut -d: -f2)"
  [ "${#head}" -eq 64 ]
  grep -q "verified — 2 records, head sha256:$head" "$sum"
  run python3 "$REPO/lib/audit_summary.py" --verify "$log" "$head"
  [ "$status" -eq 0 ]
}

@test "the gateway's blocked record is chained and reported in the summary" {
  stub_docker
  STUB_BLOCKED=1 PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 3 ]
  [[ "$output" == *"Audit: hash chain verified — 3 records"* ]]
  sum="$(echo "$XDG_STATE_HOME"/trigon/audit/proj-*/summary-trigon-claude-code-*.txt)"
  grep -q "Total requests:      2" "$sum"      # the blocked record is not a request
  grep -q "Blocked (packets):   icmp 3, udp 12" "$sum"
}

@test "a dns record is chained, counted apart from connections and named in the summary" {
  stub_docker
  STUB_DNS=1 STUB_BLOCKED=1 PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 3 ]
  [[ "$output" == *"Audit: hash chain verified — 4 records"* ]]
  sum="$(echo "$XDG_STATE_HOME"/trigon/audit/proj-*/summary-trigon-claude-code-*.txt)"
  grep -q "Total requests:      2" "$sum"      # dns and blocked records are not requests
  grep -q "DNS queries:         1 (1 unique names)" "$sum"
  grep -q "c2VjcmV0.evil.example" "$sum"
}

@test "--air-gap --audit: a session that only talked to internal peers is zero-egress" {
  stub_docker
  STUB_AIRGAP=1 STUB_DNS=1 PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
    run "$TRIGON" "$PROJ" --provider ollama --air-gap --audit
  [ "$status" -eq 3 ]
  [[ "$output" == *"Audit: hash chain verified — 3 records"* ]]
  sum="$(echo "$XDG_STATE_HOME"/trigon/audit/proj-*/summary-trigon-claude-code-*.txt)"
  grep -q "Zero-egress (air-gapped): verified — 2 connections, all to internal addresses; 1 DNS query, none answered with a public address." "$sum"
}

@test "--air-gap --audit: a connection to a public address is reported, not called zero-egress" {
  stub_docker
  STUB_AIRGAP=public PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
    run "$TRIGON" "$PROJ" --provider ollama --air-gap --audit
  [ "$status" -eq 3 ]
  sum="$(echo "$XDG_STATE_HOME"/trigon/audit/proj-*/summary-trigon-claude-code-*.txt)"
  grep -q "Zero-egress (air-gapped): NOT verified — 1 connection to a public or unrecorded address" "$sum"
  grep -Eq "connection +api.anthropic.com +1" "$sum"
}

@test "without --air-gap the summary makes no air-gap claim" {
  stub_docker
  STUB_AIRGAP=1 PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --audit
  [ "$status" -eq 3 ]
  sum="$(echo "$XDG_STATE_HOME"/trigon/audit/proj-*/summary-trigon-claude-code-*.txt)"
  ! grep -qi "zero-egress" "$sum"
}
