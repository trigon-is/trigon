#!/usr/bin/env bash
# Diagnostics after a failing tests/smoke/audit-batch4.sh run: prints the end
# of each session's output, every record of each session's audit log and the
# agent image's Claude Code version, then starts the litellm sidecar image
# alone with the config the launcher writes, at mode 0600 and 0644. (Run 2 used
# a plain session without --audit here, which showed the smoke login was fine.)
# Run on the host after audit-batch4.sh:
#
#   tests/smoke/audit-batch4-diag.sh
set -uo pipefail

WORK="${SMOKE_WORK:-/tmp/trigon-smoke4}"
AUDIT_ROOT="${TRIGON_AUDIT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/trigon/audit}"
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; R=$'\e[31m'; N=$'\e[0m'; else B=; G=; R=; N=; fi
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

hdr "litellm sidecar: does it start with the config the launcher writes?"
# Host run 3: under --air-gap the litellm sidecar exited 1 ("dependency failed
# to start"). The launcher writes its config with mktemp (mode 0600, your uid);
# an image that runs as another uid can't read that. Same config, both modes.
LITELLM_IMAGE="ghcr.io/berriai/litellm:main-stable"
docker image inspect --format 'image: {{.Id}}  created {{.Created}}  user "{{.Config.User}}"' "$LITELLM_IMAGE" 2>&1
for mode in 600 644; do
  cfg="$WORK/litellm-$mode.yaml"
  printf 'model_list:\n  - model_name: qwen2.5-coder:7b\n    litellm_params:\n      model: ollama/qwen2.5-coder:7b\n      api_base: http://host.docker.internal:11434\nlitellm_settings:\n  drop_params: true\n' > "$cfg"
  chmod "$mode" "$cfg"
  name="smoke-litellm-diag-$mode"
  docker rm -f "$name" >/dev/null 2>&1
  docker run -d --name "$name" -v "$cfg:/app/config.yaml:ro" "$LITELLM_IMAGE" \
    --config /app/config.yaml --port 4000 >/dev/null 2>&1
  ok=""
  for _ in $(seq 1 40); do
    state="$(docker inspect --format '{{.State.Status}}' "$name" 2>/dev/null)"
    [[ "$state" != running ]] && break
    docker exec "$name" python3 -c "import urllib.request; urllib.request.urlopen('http://localhost:4000/health/liveliness')" >/dev/null 2>&1 && { ok=1; break; }
    sleep 1
  done
  if [[ -n "$ok" ]]; then
    printf '   %sPASS%s config mode %s: litellm starts and answers /health/liveliness\n' "$G" "$N" "$mode"
  else
    printf '   %sFAIL%s config mode %s: litellm %s (exit %s); its last log lines:\n' "$R" "$N" "$mode" \
      "${state:-?}" "$(docker inspect --format '{{.State.ExitCode}}' "$name" 2>/dev/null)"
    docker logs "$name" 2>&1 | tail -15 | sed 's/^/        /'
  fi
  docker rm -f "$name" >/dev/null 2>&1
done
