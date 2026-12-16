#!/usr/bin/env bash
# Watch one running Trigon session with AgentSight's web UI. Hands-on companion
# to the spike (docs/internal/agentsight-feasibility.md §9); not part of Trigon.
#
#   tests/spike/agentsight-watch.sh [SESSION-NAME]   # default: trigon-claude-code
#   tests/spike/agentsight-watch.sh --serve DB       # browse a saved capture again
#
# Start it before or after the Trigon session (it waits up to 10 min for the
# container named SESSION-NAME, i.e. trigon-up.sh's --name). Then open
# http://127.0.0.1:7395 in a browser on this machine. Ctrl+C stops it; the
# capture is kept in ~/.local/state/trigon/agentsight/.
#
# What to know:
# - It attaches once the agent is running, so it can miss the session's very
#   first request.
# - Watch one session at a time: with two sessions from the same image, each
#   capture also gets the other's traffic (spike step 6).
# - The capture holds prompts and responses in plaintext. It stays in a 0700
#   dir; delete it when done.
# - AgentSight runs as root (sudo, or a privileged container on hosts with
#   glibc < 2.38). The UI listens on 127.0.0.1 only.
set -euo pipefail

AS_VERSION="v1.0.36"
AS_SHA256_x86_64="d501f5626ac3c132e7071533cc8991e0d07af78554a2b46d0e6d907fed5c831e"
AS_SHA256_aarch64="95e0c853494d9cbfb6a276ecd398f1b864e5784fe60e1f22be500e2009a2bede"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AS="${AGENTSIGHT:-/usr/local/bin/agentsight}"
RUNNER="trigon-spike-agentsight-runner:$AS_VERSION"
PORT="${AGENTSIGHT_PORT:-7395}"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/trigon/agentsight"
DOCKER_SOCK="${DOCKER_HOST:-unix:///var/run/docker.sock}"; DOCKER_SOCK="${DOCKER_SOCK#unix://}"

die() { echo "Error: $*" >&2; exit 1; }
[[ "$(id -u)" -ne 0 ]] || die "run this as your normal user (it uses sudo itself)"

# ── Pinned binary and how to run it ───────────────────────────────────────────
case "$(uname -m)" in
  x86_64) SHA="$AS_SHA256_x86_64" ;; aarch64|arm64) SHA="$AS_SHA256_aarch64" ;;
  *) die "no AgentSight release for $(uname -m)" ;;
esac
[[ -x "$AS" ]] || die "$AS not found — install it: $REPO/tests/spike/install-agentsight.sh"
[[ "$(sha256sum "$AS" | cut -d' ' -f1)" == "$SHA" ]] || die "$AS is not the pinned $AS_VERSION — reinstall: $REPO/tests/spike/install-agentsight.sh"
# Any GLIBC message means the unpacked probes won't run here (spike run 1).
if "$AS" --version 2>&1 | grep -q GLIBC; then
  MODE=container
  if ! docker image inspect "$RUNNER" >/dev/null 2>&1; then
    echo "Building the runner image (Ubuntu 24.04; this host's glibc is too old)…"
    docker build -q -t "$RUNNER" - <"$REPO/tests/spike/agentsight-runner.Dockerfile" >/dev/null
  fi
else
  MODE=host
fi
mkdir -p "$STATE" && chmod 0700 "$STATE"

# as_run [--privileged] ARGS… → run agentsight in the foreground (Ctrl+C stops
# it). Privileged runs need root and the host's PID namespace; --network=host
# puts the UI on this machine's 127.0.0.1.
as_run() {
  local priv=0; [[ "$1" == --privileged ]] && { priv=1; shift; }
  if [[ $MODE == host ]]; then
    if [[ $priv -eq 1 ]]; then sudo "$AS" "$@"; else "$AS" "$@"; fi
  elif [[ $priv -eq 1 ]]; then
    local sock=(); [[ -S "$DOCKER_SOCK" ]] && sock=(-v "$DOCKER_SOCK:/var/run/docker.sock")
    docker run --rm -it --name trigon-agentsight-watch --privileged --pid=host --network=host \
      -v /sys:/sys:ro -v "$AS:/usr/local/bin/agentsight:ro" -v "$STATE:$STATE" \
      ${sock[@]+"${sock[@]}"} "$RUNNER" agentsight "$@"
  else
    docker run --rm -it --network=host --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$AS:/usr/local/bin/agentsight:ro" -v "$STATE:$STATE" "$RUNNER" agentsight "$@"
  fi
}

# ── --serve: browse a saved capture ───────────────────────────────────────────
if [[ "${1:-}" == --serve ]]; then
  db="$(cd "$(dirname "${2:?usage: --serve DB}")" && pwd)/$(basename "$2")"
  [[ -f "$db" ]] || die "no such capture: $2"
  [[ "$db" == "$STATE"/* ]] || die "captures are served from $STATE (copy it there first)"
  echo "Serving $db at http://127.0.0.1:$PORT (Ctrl+C to stop)"
  as_run report serve --db "$db" --server-port "$PORT"
  exit 0
fi

# ── Watch a running session ───────────────────────────────────────────────────
NAME="${1:-trigon-claude-code}"
echo "Waiting for the Trigon session '$NAME' (start it with: ./trigon-up.sh <project> --name $NAME)…"
PID=""
for _ in $(seq 1 600); do
  PID="$(docker inspect -f '{{if .State.Running}}{{.State.Pid}}{{end}}' "$NAME" 2>/dev/null || true)"
  [[ -n "$PID" && "$PID" != 0 ]] && break
  sleep 1
done
[[ -n "$PID" && "$PID" != 0 ]] || die "no running container named '$NAME' after 10 min"

DB="$STATE/$NAME-$(date +%Y%m%d-%H%M%S).db"
echo "Found $NAME (agent host PID $PID). AgentSight ($MODE mode) needs root for its eBPF probes."
echo "Open http://127.0.0.1:$PORT in your browser. Ctrl+C here to stop."
echo
[[ $MODE == host ]] && sudo -v
# -p: process events from the agent and its children only; docker://: the TLS
# hook on the agent's own binary (shared by every session from this image).
# Without a Docker socket for AgentSight, point at the binary directly.
TARGET="docker://$NAME"
[[ $MODE == container && ! -S "$DOCKER_SOCK" ]] && TARGET="/proc/$PID/exe"
# Ctrl+C is for AgentSight (it saves and exits); this script carries on after.
trap ':' INT
as_run --privileged record -p "$PID" --binary-path "$TARGET" --db "$DB" --server-port "$PORT" || true
trap - INT
sudo chown "$(id -u):$(id -g)" "$DB"* 2>/dev/null || true
echo
echo "Capture saved: $DB"
echo "Browse it again:  $REPO/tests/spike/agentsight-watch.sh --serve $DB"
echo "Delete it when done (it holds prompts):  rm -f $DB*"
