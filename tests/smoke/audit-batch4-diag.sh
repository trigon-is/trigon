#!/usr/bin/env bash
# Diagnostics after a failing tests/smoke/audit-batch4.sh run: prints the end
# of each session's output, every record of each session's audit log and the
# agent image's Claude Code version. (Earlier versions also ran a plain session
# and a standalone LiteLLM start; both causes are fixed, see audit.md.)
# Run on the host after audit-batch4.sh:
#
#   tests/smoke/audit-batch4-diag.sh
set -uo pipefail

WORK="${SMOKE_WORK:-/tmp/trigon-smoke4}"
AUDIT_ROOT="${TRIGON_AUDIT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/trigon/audit}"
if [[ -t 1 ]]; then B=$'\e[1m'; N=$'\e[0m'; else B=; N=; fi
hdr() { printf '\n%s━━ %s%s\n' "$B" "$1" "$N"; }
# Session output without terminal escapes (the air-gap one is a TUI under a pty).
clean() { sed -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' -e 's/\x1b\][^\a]*\a//g' -e 's/\r/\n/g' "$1" | grep -v '^[[:space:]]*$'; }

for s in decrypt headless airgap; do
  hdr "$s.out (last 30 lines)"
  if [[ -f "$WORK/$s.out" ]]; then clean "$WORK/$s.out" | tail -30; else echo "(missing)"; fi
done

for s in decrypt headless airgap; do
  hdr "audit log of smoke-$s (every record)"
  # shellcheck disable=SC2012  # our own paths; newest first is the point
  log="$(ls -t "$AUDIT_ROOT"/*/session-trigon-smoke-"$s"-*.jsonl 2>/dev/null | head -1)"
  [[ -n "$log" ]] || { echo "(no log)"; continue; }
  echo "$log"
  python3 - "$log" <<'PY'
import json, sys
for line in open(sys.argv[1]):
    r = json.loads(line)
    if r.get("type") == "dns":
        print("  dns   %-5s %-45s %s" % (r.get("qtype"), r.get("qname"), r.get("rcode") or r.get("upstream") or r.get("error")))
    elif r.get("type") == "blocked":
        print("  blocked %s %s" % ({k: v.get("packets") for k, v in r.get("blocked", {}).items()}, r.get("error", "")))
    else:
        print("  conn  %-9s %-35s %-15s :%-5s %s %s %s %s" % (
            r.get("mode"), r.get("dst_host"), r.get("dst_ip"), r.get("dst_port"),
            r.get("method", ""), r.get("path", ""), r.get("status", ""),
            ("ERROR " + r["error"]) if r.get("error") else "in=%s" % r.get("bytes_in")))
PY
done

hdr "Claude Code version in the agent image"
docker run --rm --entrypoint claude claude-code-dev:latest --version 2>&1 | tail -2
