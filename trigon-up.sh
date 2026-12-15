#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROVIDERS_DIR="${SCRIPT_DIR}/providers"
COMPOSE_DIR="${SCRIPT_DIR}/compose"
LIB_DIR="${SCRIPT_DIR}/lib"

# LiteLLM sidecar image, pinned by digest (threat-model G9): `main-stable` is a
# moving tag, and its 2026-12-13 rebuild (uid 65532, mandatory master key)
# broke every tier-2 provider without warning. This is the multi-arch index of
# that build (upstream revision 029fbcb9). Override: TRIGON_LITELLM_IMAGE.
# To bump: see "Pinned images" in CLAUDE.md.
LITELLM_IMAGE_DEFAULT="ghcr.io/berriai/litellm:main-stable@sha256:81d3e9bd0f7f2009b8da0fcf2c047f8b83b1dabbd040e62db613cb43ea597bed"

# Portable mktemp with a .yml suffix: BSD mktemp (macOS) only randomizes a
# trailing XXXXXX, unlike GNU mktemp's --suffix flag.
mktemp_yml() {
  local f
  f="$(mktemp "${TMPDIR:-/tmp}/trigon.XXXXXX")"
  mv "$f" "$f.yml"
  echo "$f.yml"
}

# Symlink-resolves a path that may not exist yet: the deepest existing ancestor
# goes through pwd -P and the missing remainder is appended unchanged.
resolve_path() {
  local p="$1" rest=""
  [[ "$p" != /* ]] && p="$PWD/$p"
  while [[ ! -d "$p" ]]; do
    rest="/$(basename "$p")$rest"
    p="$(dirname "$p")"
  done
  echo "$(cd "$p" && pwd -P)$rest" | sed 's#^//#/#'
}

# ── Audit log root (decision D7) ──────────────────────────────────────────────
# Finished --audit logs live here, one subdirectory per project — outside every
# path the agent can mount (it is on the deny-list below), so no later session
# can rewrite a past session's trail. Resolved up front because the deny-list
# applies to every launch, audited or not.
AUDIT_ROOT="$(resolve_path "${TRIGON_AUDIT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/trigon/audit}")"

# ── Mount deny-list (docs/threat-model.md G1) ─────────────────────────────────
# Prints why a path must not be bind-mounted and returns 0, or returns 1 if the
# path is fine. Paths arrive here already symlink-resolved (pwd -P), so a
# symlink inside an allowed directory cannot dodge the check.
mount_denied_reason() {
  local p="$1"
  local home=""
  [[ -d "${HOME:-}" ]] && home="$(cd "$HOME" && pwd -P)"

  [[ "$p" == "/" ]] && { echo "the filesystem root"; return 0; }
  [[ "$p" == "/home" || "$p" == "/Users" ]] && { echo "the parent of all home directories"; return 0; }
  [[ -n "$home" && "$p" == "$home" ]] && { echo "your home directory"; return 0; }

  local d
  for d in /etc /root /boot /sys /proc /dev /run /var/run /var/lib; do
    [[ "$p" == "$d" || "$p" == "$d"/* ]] && { echo "system directory $d"; return 0; }
  done

  if [[ -n "$home" ]]; then
    for d in .ssh .aws .gnupg .kube .docker .azure .claude .config/gh .config/gcloud; do
      [[ "$p" == "$home/$d" || "$p" == "$home/$d"/* ]] && { echo "credential directory ~/$d"; return 0; }
    done
    [[ "$p" == "$home"/.trigon-settings* ]] && { echo "a Trigon settings directory (holds OAuth tokens)"; return 0; }
  fi

  # The audit log root, anything under it, and any directory containing it
  # (e.g. ~/.local): an agent that can reach past logs can rewrite them.
  if [[ "$p" == "$AUDIT_ROOT" || "$p" == "$AUDIT_ROOT"/* || "$AUDIT_ROOT" == "$p"/* ]]; then
    echo "the Trigon audit log directory $AUDIT_ROOT (or a parent of it)"; return 0
  fi
  return 1
}

usage() {
  cat <<'USAGE'
Usage: trigon-up.sh [PROJECT_PATH ...] [FLAGS]

Project paths:
  One or more directories to mount. First → /app, subsequent → /app_2, /app_3, ...
  Defaults to the current directory. Maximum 32.

Provider:
  --provider NAME       anthropic (default), deepseek[:MODEL], openrouter/MODEL,
                        ollama:MODEL, openai/MODEL, bedrock/MODEL,
                        litellm:CONFIG_FILE. See providers/*.yml.

Agent:
  --agent NAME          claude-code (default), opencode

Mode:
  --mode NAME           dev (default), security
  --security            Alias for --mode security (backward compat)

Session:
  --name NAME           Container name; also keys the settings dir
                        ~/.trigon-settings-<name> (default: trigon-<agent>)
  --yolo                Skip agent permission prompts (claude-code only)
  --root                Run container as root

Network / browser:
  --playwright          Playwright MCP via host Chrome on localhost:9222
                        (switches container to host networking)
  --playwright-headless Playwright MCP with headless Chromium inside the container
  --mcp NAME=URL        Attach an external HTTP MCP server (repeatable). Adds a
                        host-gateway route so a server on the host is reachable at
                        host.docker.internal (e.g.
                        --mcp palladium-gm=http://host.docker.internal:8000/mcp/).
                        NOTE: servers mounted under a Starlette/FastMCP sub-path
                        (e.g. mounted at "/mcp") require a TRAILING SLASH on the URL
                        — without it the request can fall through to the parent app.
                        Merges into the project .mcp.json (restored on exit). May be
                        combined with --playwright/--playwright-headless (servers are
                        merged). Under --playwright (host networking) reach the host as
                        127.0.0.1, not host.docker.internal.
  --mcp-key VALUE       Bearer token for --mcp servers; sent as
                        "Authorization: Bearer VALUE". Passed via env so the secret
                        is not written into .mcp.json.
  --air-gap             Block outbound internet from the agent container
                        (requires a local provider, e.g. --provider ollama:MODEL)

Audit (network egress log):
  --audit               Send the agent's egress through an enforced audit gateway
                        (mitmproxy sidecar) that the agent cannot bypass, even
                        if hostile. Every outbound TCP connection, on any port,
                        is logged by destination; UDP (incl. QUIC), ICMP, IPv6
                        and other protocols are refused and counted. Every DNS
                        query, to any resolver, is answered by the gateway and
                        logged by name. Log:
                        ${XDG_STATE_HOME:-~/.local/state}/trigon/audit/<project>/
                        (root overridable via TRIGON_AUDIT_DIR) — outside every
                        agent mount. Records are hash-chained; the chain head is
                        printed at session end (keep it to detect later edits).
                        Destination-only depth by default (no decryption).
                        Opt-in; incompatible with --playwright (host netns) and
                        --root, and refused when run as root (uid 0 is exempt
                        from interception).
  --audit-decrypt       Additionally MITM-decrypt flows whose TLS client trusts
                        the injected session CA (honest flows) to capture method/
                        path/status (redacted). Not an anti-exfil control — a
                        client that refuses the CA (pinned/hostile) is logged by
                        destination; that host:port is passed through opaque from
                        then on, so a retry works. Requires --audit.
  --audit-decrypt-fail-closed
                        On decrypt refusal (cert pinning), keep refusing that
                        host (each attempt logged) instead of passing it through
                        opaque (default is pass-through-SNI, which keeps the
                        agent working). Requires --audit-decrypt.
  --audit-allow-degraded
                        Fail-open: launch even if the audit gateway is unhealthy
                        (default is fail-closed — no unaudited launch). Requires
                        --audit.

API / billing:
  --api                 Inject API key for the selected provider (env var from
                        provider YAML, falling back to ~/.{provider}_api_key)
  --max-budget USD      Cap API spend (pipeline runs, claude-code only)

Pipeline:
  --prompt-file PATH    Non-interactive: run the prompt, exit on completion

Safety (see docs/threat-model.md):
  --allow-unsafe-mount  Override the mount deny-list (/, $HOME, /etc, credential
                        directories like ~/.ssh, the audit log directory, ...)
                        and mount anyway (G1)
  --allow-metadata      Proceed with --playwright even when the cloud metadata
                        service (169.254.169.254) is reachable from this host (G3)

Help:
  --dry-run             Resolve provider, assemble compose files and env, print
                        the command that would run, then exit — no container is
                        started. Useful for debugging and tests.
  -h, --help            Show this help and exit
USAGE
  exit 0
}

# ── Argument collection ───────────────────────────────────────────────────────
# Positional args before the first flag are project paths.
PROJECT_PATHS=()
FLAGS=()
for arg in "$@"; do
  case "$arg" in
    -h|--help) usage ;;
    --*) FLAGS+=("$arg") ;;
    *)   [[ ${#FLAGS[@]} -eq 0 ]] && PROJECT_PATHS+=("$arg") || FLAGS+=("$arg") ;;
  esac
done

[[ ${#PROJECT_PATHS[@]} -eq 0 ]] && PROJECT_PATHS+=("$(pwd)")
MAX_PROJECT_PATHS=32
if [[ ${#PROJECT_PATHS[@]} -gt $MAX_PROJECT_PATHS ]]; then
  echo "Error: Maximum $MAX_PROJECT_PATHS project directories supported" >&2; exit 1
fi

for i in "${!PROJECT_PATHS[@]}"; do
  path="${PROJECT_PATHS[$i]}"
  [[ ! -d "$path" ]] && { echo "Error: Directory not found: $path" >&2; exit 1; }
  # -P resolves symlinks so the mount deny-list below sees the real target.
  abs="$(cd "$path" && pwd -P)"
  [[ "$abs" == *$'\n'* ]] && { echo "Error: project path contains a newline: $path" >&2; exit 1; }
  PROJECT_PATHS[$i]="$abs"
  [[ $i -eq 0 ]] && export PROJECT_ROOT="$abs"
done

# ── Defaults ──────────────────────────────────────────────────────────────────
PROVIDER="anthropic"
AGENT="claude-code"
MODE="dev"
NAME=""
YOLO=0
ROOT_MODE=0
PLAYWRIGHT=0
PLAYWRIGHT_HEADLESS=0
USE_API_KEY=0
AIR_GAP=0
PROMPT_FILE=""
MAX_BUDGET_USD=""
MCP_SERVERS=()
MCP_KEY=""
DRY_RUN=0
ALLOW_UNSAFE_MOUNT=0
ALLOW_METADATA=0
AUDIT=0
AUDIT_DECRYPT=0
AUDIT_DECRYPT_FAIL_CLOSED=0
AUDIT_ALLOW_DEGRADED=0

# ── Flag parsing ──────────────────────────────────────────────────────────────
i=0
while [[ $i -lt ${#FLAGS[@]} ]]; do
  arg="${FLAGS[$i]}"
  case "$arg" in
    --provider=*) PROVIDER="${arg#--provider=}" ;;
    --provider)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --provider requires a value" >&2; exit 1; }
      PROVIDER="${FLAGS[$i]}" ;;
    --agent=*)    AGENT="${arg#--agent=}" ;;
    --agent)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --agent requires a value" >&2; exit 1; }
      AGENT="${FLAGS[$i]}" ;;
    --mode=*)     MODE="${arg#--mode=}" ;;
    --mode)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --mode requires a value" >&2; exit 1; }
      MODE="${FLAGS[$i]}" ;;
    --name=*)     NAME="${arg#--name=}" ;;
    --name)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --name requires a value" >&2; exit 1; }
      NAME="${FLAGS[$i]}" ;;
    --prompt-file=*) PROMPT_FILE="${arg#--prompt-file=}" ;;
    --prompt-file)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --prompt-file requires a value" >&2; exit 1; }
      PROMPT_FILE="${FLAGS[$i]}" ;;
    --max-budget=*)  MAX_BUDGET_USD="${arg#--max-budget=}" ;;
    --max-budget)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --max-budget requires a value" >&2; exit 1; }
      MAX_BUDGET_USD="${FLAGS[$i]}" ;;
    --yolo)        YOLO=1 ;;
    --root)        ROOT_MODE=1 ;;
    --playwright|--playwrite) PLAYWRIGHT=1 ;;
    --playwright-headless)    PLAYWRIGHT_HEADLESS=1 ;;
    --mcp=*)      MCP_SERVERS+=("${arg#--mcp=}") ;;
    --mcp)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --mcp requires NAME=URL" >&2; exit 1; }
      MCP_SERVERS+=("${FLAGS[$i]}") ;;
    --mcp-key=*)  MCP_KEY="${arg#--mcp-key=}" ;;
    --mcp-key)
      i=$((i+1)); [[ $i -lt ${#FLAGS[@]} ]] || { echo "Error: --mcp-key requires a value" >&2; exit 1; }
      MCP_KEY="${FLAGS[$i]}" ;;
    --api)         USE_API_KEY=1 ;;
    --air-gap)    AIR_GAP=1 ;;
    --audit)                      AUDIT=1 ;;
    --audit-decrypt)              AUDIT_DECRYPT=1 ;;
    --audit-decrypt-fail-closed)  AUDIT_DECRYPT_FAIL_CLOSED=1 ;;
    --audit-allow-degraded)       AUDIT_ALLOW_DEGRADED=1 ;;
    --allow-unsafe-mount) ALLOW_UNSAFE_MOUNT=1 ;;
    --allow-metadata)     ALLOW_METADATA=1 ;;
    --dry-run)    DRY_RUN=1 ;;
    --security)    MODE="security" ;;  # backward compat alias for --mode security
    *)             echo "Warning: unknown flag '$arg'" >&2 ;;
  esac
  i=$((i+1))
done

# ── Mount safety (threat model G1) ────────────────────────────────────────────
for p in "${PROJECT_PATHS[@]}"; do
  if reason="$(mount_denied_reason "$p")"; then
    if [[ $ALLOW_UNSAFE_MOUNT -eq 1 ]]; then
      echo "Warning: mounting $p — $reason (--allow-unsafe-mount)." >&2
    else
      echo "Error: refusing to mount $p — $reason." >&2
      echo "  The agent would get your read/write access to that entire tree" >&2
      echo "  (docs/threat-model.md G1). Pass --allow-unsafe-mount to override." >&2
      exit 1
    fi
  fi
done

# ── Validate agent ────────────────────────────────────────────────────────────
case "$AGENT" in
  claude-code) ;;
  opencode)
    if [[ "$MODE" != "dev" ]]; then
      echo "Error: --agent opencode currently only supports --mode dev" >&2; exit 1
    fi
    ;;
  *) echo "Error: unknown agent '${AGENT}'. Valid: claude-code, opencode" >&2; exit 1 ;;
esac

# ── Default container name ────────────────────────────────────────────────────
[[ -z "$NAME" ]] && NAME="trigon-${AGENT}"

# ── Compose project (one per launch) ──────────────────────────────────────────
# Without -p, compose names the project after the compose files' directory
# ("compose"), so every session shares one project: networks, the litellm
# sidecar and the audit gateway (compose-audit-gw-1) collide across concurrent
# runs, and one session's teardown can stop another's gateway. A per-launch
# project isolates them; the random suffix keeps two launches with the same
# --name apart. Compose allows [a-z0-9_-], starting with a letter or digit.
_proj_slug="$(printf '%s' "$NAME" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-')"
_proj_slug="${_proj_slug#trigon-}"
_proj_slug="${_proj_slug:0:40}"
_proj_rand="$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
COMPOSE_PROJECT="trigon-${_proj_slug:+${_proj_slug}-}${_proj_rand}"

# ── Provider flag parsing ─────────────────────────────────────────────────────
# Slash-prefix forms: openrouter/org/model  bedrock/model  openai/model
# Colon forms:        deepseek:smart  ollama:qwen2.5:7b  litellm:/path/config.yaml
PROVIDER_NAME=""
MODEL_SPEC=""
MODEL_SPECIFIED=0

case "$PROVIDER" in
  openrouter/*) PROVIDER_NAME="openrouter"; MODEL_SPEC="${PROVIDER#openrouter/}"; MODEL_SPECIFIED=1 ;;
  bedrock/*)    PROVIDER_NAME="bedrock";    MODEL_SPEC="${PROVIDER#bedrock/}";    MODEL_SPECIFIED=1 ;;
  openai/*)     PROVIDER_NAME="openai";     MODEL_SPEC="${PROVIDER#openai/}";     MODEL_SPECIFIED=1 ;;
  litellm:*)    PROVIDER_NAME="litellm";    MODEL_SPEC="${PROVIDER#litellm:}";    MODEL_SPECIFIED=0 ;;
  *:*)          PROVIDER_NAME="${PROVIDER%%:*}"; MODEL_SPEC="${PROVIDER#*:}";     MODEL_SPECIFIED=1 ;;
  *)            PROVIDER_NAME="$PROVIDER";  MODEL_SPEC="" ;;
esac

# ── Provider YAML loading (embedded Python3, no external YAML dep) ────────────
PROVIDER_TYPE=""
PROVIDER_BASE_URL=""
PROVIDER_MODEL=""
PROVIDER_API_KEY_ENV=""
PROVIDER_LITELLM_PREFIX=""
PROVIDER_LITELLM_API_BASE=""
PROVIDER_REQUIRES=""
PROVIDER_NOTES=""
PROVIDER_SUPPORTS_THINKING=""
LITELLM_USER_CONFIG=""

if [[ "$PROVIDER_NAME" == "litellm" ]]; then
  PROVIDER_TYPE="litellm-proxy"
  LITELLM_USER_CONFIG="$MODEL_SPEC"
  [[ ! -f "$LITELLM_USER_CONFIG" ]] && { echo "Error: litellm config not found: $LITELLM_USER_CONFIG" >&2; exit 1; }
else
  PROVIDER_FILE="${PROVIDERS_DIR}/${PROVIDER_NAME}.yml"
  if [[ ! -f "$PROVIDER_FILE" ]]; then
    echo "Error: Unknown provider '${PROVIDER_NAME}'. No file: ${PROVIDER_FILE}" >&2
    AVAILABLE=""
    for f in "${PROVIDERS_DIR}"/*.yml; do
      [[ -e "$f" ]] || continue
      AVAILABLE+="$(basename "$f" .yml) "
    done
    echo "Available: ${AVAILABLE}" >&2
    exit 1
  fi

  # Parse the provider YAML (see lib/parse_provider.py) into PROVIDER_* vars.
  PROVIDER_VARS="$(python3 "${LIB_DIR}/parse_provider.py" "$PROVIDER_FILE" "$MODEL_SPEC")"
  eval "$PROVIDER_VARS"
fi

# ── Validate required env vars ────────────────────────────────────────────────
for req_var in $PROVIDER_REQUIRES; do
  if [[ -z "${!req_var:-}" ]]; then
    echo "Error: provider '${PROVIDER_NAME}' requires \$$req_var to be set on the host." >&2
    exit 1
  fi
done

echo "Provider: ${PROVIDER_NAME} (${PROVIDER_TYPE}), model: ${PROVIDER_MODEL:-default}"
[[ -n "${PROVIDER_NOTES:-}" ]] && echo "Note: $PROVIDER_NOTES"

# ── User/group ────────────────────────────────────────────────────────────────
if [[ $ROOT_MODE -eq 1 ]]; then
  export LOCAL_UID=0
  export LOCAL_GID=0
else
  LOCAL_UID="$(id -u)"
  LOCAL_GID="$(id -g)"
  export LOCAL_UID LOCAL_GID
fi

# ── Runtime hardening defaults (threat model G7) ──────────────────────────────
# compose/base.yml drops all capabilities, sets no-new-privileges, and applies
# these resource limits. Override per run via environment, e.g.
# TRIGON_MEM_LIMIT=16g TRIGON_CPUS=8 ./trigon-up.sh ...
export TRIGON_PIDS_LIMIT="${TRIGON_PIDS_LIMIT:-4096}"
export TRIGON_MEM_LIMIT="${TRIGON_MEM_LIMIT:-8g}"
if [[ -z "${TRIGON_CPUS:-}" ]]; then
  # Default the CPU cap to all host cores: bounded, but no effective throttle.
  TRIGON_CPUS="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
fi
export TRIGON_CPUS

# ── Settings directory (persisted across runs, keyed by container name) ───────
CLAUDE_SETTINGS_DIR="${CLAUDE_SETTINGS_DIR:-$HOME/.trigon-settings${NAME:+-$NAME}}"
mkdir -p "$CLAUDE_SETTINGS_DIR"
export CLAUDE_SETTINGS_DIR

# ── Compose file assembly ─────────────────────────────────────────────────────
SERVICE_NAME="trigon"
COMPOSE_FILES=("-f" "${COMPOSE_DIR}/base.yml")

# ── Image selection ───────────────────────────────────────────────────────────
export TRIGON_IMAGE="${AGENT}-${MODE}:latest"

# ── Mode setup ────────────────────────────────────────────────────────────────
if [[ "$MODE" == "security" ]]; then
  SECURITY_RESULTS_DIR="${SECURITY_RESULTS_DIR:-$PWD/security-results}"
  WORDLISTS_DIR="${WORDLISTS_DIR:-$PWD/wordlists}"
  mkdir -p "$SECURITY_RESULTS_DIR" "$WORDLISTS_DIR"
  export SECURITY_RESULTS_DIR WORDLISTS_DIR
  COMPOSE_FILES+=("-f" "${COMPOSE_DIR}/security.yml")
  echo "Mode: security | Results: $SECURITY_RESULTS_DIR"
fi

# ── Temp file registry ────────────────────────────────────────────────────────
# MCP_CONFIG_WRITTEN: set when a Playwright flag writes .mcp.json into the
# project root, so we can restore/remove it on exit instead of leaving litter.
TEMP_FILES=()
MCP_CONFIG_WRITTEN=""
AUDIT_WORK_DIR=""   # sidecar-only audit log dir (--audit); removed after finalize
SESSION_LAUNCHED=0  # set by run_compose once a real (non-dry-run) session starts
CLEANED_UP=0
# shellcheck disable=SC2329  # invoked via the EXIT trap
cleanup() {
  [[ $CLEANED_UP -eq 1 ]] && return
  CLEANED_UP=1
  if [[ $SESSION_LAUNCHED -eq 1 ]]; then
    # Export the audit log before anything below deletes the work dir — also
    # when the session exited non-zero or the launcher was interrupted.
    [[ $AUDIT -eq 1 ]] && audit_finalize
    # Tear down this session's project (sidecars + per-session networks) so
    # they don't pile up. Needs the generated fragments, so runs before they
    # are removed.
    "${COMPOSE_CMD[@]}" "${COMPOSE_FILES[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  for f in "${TEMP_FILES[@]:-}"; do [[ -f "${f:-}" ]] && rm -f "$f"; done
  [[ -n "$AUDIT_WORK_DIR" && -d "$AUDIT_WORK_DIR" ]] && rm -rf "$AUDIT_WORK_DIR"
  if [[ -n "$MCP_CONFIG_WRITTEN" ]]; then
    if [[ -f "${MCP_CONFIG_WRITTEN}.backup" ]]; then
      mv "${MCP_CONFIG_WRITTEN}.backup" "$MCP_CONFIG_WRITTEN"
    else
      rm -f "$MCP_CONFIG_WRITTEN"
    fi
  fi
}
# INT/TERM exit (and so run cleanup once, via EXIT) instead of resuming the
# script after cleanup has already removed the fragments.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ── Extra project mounts ──────────────────────────────────────────────────────
# base.yml mounts only the first path (/app). Paths 2..N get /app_2../app_N from a
# generated fragment, so there are exactly as many mounts as paths — no empty
# placeholder mounts. Sources are YAML single-quoted ('' escapes ') and $ is
# doubled because compose interpolates $ in values.
if [[ ${#PROJECT_PATHS[@]} -gt 1 ]]; then
  MOUNTS_COMPOSE="$(mktemp_yml)"
  TEMP_FILES+=("$MOUNTS_COMPOSE")
  {
    echo "services:"
    echo "  ${SERVICE_NAME}:"
    echo "    volumes:"
    for ((i = 1; i < ${#PROJECT_PATHS[@]}; i++)); do
      src="${PROJECT_PATHS[$i]//\'/\'\'}"
      src="${src//\$/\$\$}"
      echo "      - type: bind"
      echo "        source: '${src}'"
      echo "        target: /app_$((i+1))"
    done
  } > "$MOUNTS_COMPOSE"
  COMPOSE_FILES+=("-f" "$MOUNTS_COMPOSE")
fi

# ── --root: restore baseline capabilities (threat model G7) ───────────────────
# base.yml drops ALL capabilities. The non-root default user needs none of them
# back, but root mode exists largely to install packages, and dpkg/apt/npm need
# the classic file-ownership/uid capabilities. Still far below Docker's default set.
if [[ $ROOT_MODE -eq 1 ]]; then
  ROOT_COMPOSE="$(mktemp_yml)"
  TEMP_FILES+=("$ROOT_COMPOSE")
  cat > "$ROOT_COMPOSE" <<COMPOSE_EOF
services:
  ${SERVICE_NAME}:
    cap_add:
      - CHOWN
      - DAC_OVERRIDE
      - FOWNER
      - FSETID
      - KILL
      - SETGID
      - SETUID
      - SETPCAP
COMPOSE_EOF
  COMPOSE_FILES+=("-f" "$ROOT_COMPOSE")
  echo "Root: running as root — baseline file/uid capabilities restored (threat-model G7)"
fi

# ── Tier-2: LiteLLM sidecar ──────────────────────────────────────────────────
if [[ "$PROVIDER_TYPE" == "litellm-proxy" ]]; then
  if [[ $PLAYWRIGHT -eq 1 ]]; then
    echo "Error: --playwright and a tier-2 provider (LiteLLM sidecar) cannot be combined." >&2
    echo "  Playwright needs network_mode=host; LiteLLM needs a shared compose network." >&2
    exit 1
  fi

  # The LiteLLM image runs as uid 65532 (since its 2026-12-13 build), so the
  # config must be readable by others: it never holds a secret. The generated
  # one is written after API key resolution (write_litellm_config, below).
  if [[ -n "$LITELLM_USER_CONFIG" ]]; then
    LITELLM_CONFIG="$LITELLM_USER_CONFIG"
    if [[ -z "$(find "$LITELLM_CONFIG" -perm -0004 2>/dev/null)" ]]; then
      echo "Warning: ${LITELLM_CONFIG} is not readable by other users; the LiteLLM" >&2
      echo "  image runs as uid 65532 and will fail to read it (chmod o+r, keep keys out" >&2
      echo "  of it: api_key: os.environ/VAR)." >&2
    fi
  else
    LITELLM_CONFIG="$(mktemp_yml)"
    TEMP_FILES+=("$LITELLM_CONFIG")
  fi
  export LITELLM_CONFIG

  LITELLM_IMAGE="${TRIGON_LITELLM_IMAGE:-$LITELLM_IMAGE_DEFAULT}"

  # Per-session master key: LiteLLM refuses to start without one, and it is the
  # only key the agent gets — the upstream provider key stays in the sidecar
  # (threat-model G2). Both reach litellm by name only, from this environment,
  # so neither is written to a file.
  LITELLM_MASTER_KEY="sk-trigon-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  export LITELLM_MASTER_KEY
  export TRIGON_UPSTREAM_API_KEY=""

  # Generate compose fragment for the sidecar
  LITELLM_COMPOSE="$(mktemp_yml)"
  TEMP_FILES+=("$LITELLM_COMPOSE")
  cat > "$LITELLM_COMPOSE" <<COMPOSE_EOF
services:
  ${SERVICE_NAME}:
    depends_on:
      litellm:
        condition: service_healthy

  litellm:
    image: ${LITELLM_IMAGE}
    volumes:
      - ${LITELLM_CONFIG}:/app/config.yaml:ro
    command: ["--config", "/app/config.yaml", "--port", "4000"]
    extra_hosts:
      - "host.docker.internal:host-gateway"
    environment:
      - AWS_ACCESS_KEY_ID=${AWS_ACCESS_KEY_ID:-}
      - AWS_SECRET_ACCESS_KEY=${AWS_SECRET_ACCESS_KEY:-}
      - AWS_REGION=${AWS_REGION:-us-east-1}
      - LITELLM_MASTER_KEY
      - TRIGON_UPSTREAM_API_KEY
    healthcheck:
      test: ["CMD-SHELL", "python3 -c \"import urllib.request; urllib.request.urlopen('http://localhost:4000/health/liveliness')\" 2>/dev/null || exit 1"]
      interval: 3s
      timeout: 5s
      retries: 20
      start_period: 15s
COMPOSE_EOF
  COMPOSE_FILES+=("-f" "$LITELLM_COMPOSE")
fi

# ── API key resolution ────────────────────────────────────────────────────────
EXTRA_ARGS=()
API_KEY_VALUE=""

if [[ -n "$PROVIDER_API_KEY_ENV" ]]; then
  if [[ -n "${!PROVIDER_API_KEY_ENV:-}" ]]; then
    # Already in environment
    API_KEY_VALUE="${!PROVIDER_API_KEY_ENV}"
  elif [[ $USE_API_KEY -eq 1 ]]; then
    # --api: try ~/.{provider}_api_key
    KEY_FILE="${HOME}/.${PROVIDER_NAME}_api_key"
    if [[ ! -f "$KEY_FILE" ]]; then
      echo "Error: --api set but \$$PROVIDER_API_KEY_ENV is not set and $KEY_FILE not found." >&2
      exit 1
    fi
    API_KEY_VALUE="$(cat "$KEY_FILE")"
  elif [[ "$PROVIDER_TYPE" != "direct" ]]; then
    echo "Warning: provider '${PROVIDER_NAME}' requires \$$PROVIDER_API_KEY_ENV. Set it or use --api." >&2
  fi
elif [[ $USE_API_KEY -eq 1 ]] && [[ "$PROVIDER_TYPE" == "direct" ]]; then
  # Anthropic direct with --api flag
  if [[ -n "${ANTHROPIC_API_KEY:-}" ]]; then
    API_KEY_VALUE="$ANTHROPIC_API_KEY"
  else
    KEY_FILE="${HOME}/.anthropic_api_key"
    [[ ! -f "$KEY_FILE" ]] && { echo "Error: --api set but ANTHROPIC_API_KEY not set and $KEY_FILE not found." >&2; exit 1; }
    API_KEY_VALUE="$(cat "$KEY_FILE")"
  fi
fi

# Inject key into the right place
if [[ -n "$API_KEY_VALUE" ]]; then
  case "$PROVIDER_TYPE" in
    direct|anthropic-compat)
      EXTRA_ARGS+=(-e "ANTHROPIC_API_KEY=${API_KEY_VALUE}")
      echo "API key loaded (\$$PROVIDER_API_KEY_ENV) — API billing active."
      ;;
    litellm-proxy)
      # The sidecar reads it from its environment (os.environ/ in the config).
      TRIGON_UPSTREAM_API_KEY="$API_KEY_VALUE"
      ;;
  esac
fi

# Generated LiteLLM config: references the upstream key by env var name only,
# so the file holds no secret and can be world-readable (uid 65532 reads it).
if [[ "$PROVIDER_TYPE" == "litellm-proxy" && -z "$LITELLM_USER_CONFIG" ]]; then
  {
    printf 'model_list:\n'
    printf '  - model_name: %s\n' "$PROVIDER_MODEL"
    printf '    litellm_params:\n'
    printf '      model: %s\n' "${PROVIDER_LITELLM_PREFIX}${PROVIDER_MODEL}"
    [[ -n "$PROVIDER_LITELLM_API_BASE" ]] && printf '      api_base: %s\n' "$PROVIDER_LITELLM_API_BASE"
    [[ -n "$TRIGON_UPSTREAM_API_KEY" ]] && printf '      api_key: os.environ/TRIGON_UPSTREAM_API_KEY\n'
    if [[ "${PROVIDER_SUPPORTS_THINKING:-}" == "false" ]]; then
      printf '    model_info:\n'
      printf '      supports_thinking: false\n'
    fi
    printf 'litellm_settings:\n'
    printf '  drop_params: true\n'
  } > "$LITELLM_CONFIG"
  chmod 644 "$LITELLM_CONFIG"
fi

# ── Provider env var injection ────────────────────────────────────────────────
case "$PROVIDER_TYPE" in
  direct)
    # Only override model if user explicitly specified one
    [[ $MODEL_SPECIFIED -eq 1 ]] && EXTRA_ARGS+=(-e "ANTHROPIC_MODEL=${PROVIDER_MODEL}")
    ;;
  anthropic-compat)
    EXTRA_ARGS+=(-e "ANTHROPIC_BASE_URL=${PROVIDER_BASE_URL}")
    EXTRA_ARGS+=(-e "ANTHROPIC_MODEL=${PROVIDER_MODEL}")
    ;;
  litellm-proxy)
    EXTRA_ARGS+=(-e "ANTHROPIC_BASE_URL=http://litellm:4000")
    EXTRA_ARGS+=(-e "ANTHROPIC_MODEL=${PROVIDER_MODEL}")
    # The agent authenticates to the sidecar with the per-session master key;
    # it never sees the upstream provider key (G2).
    EXTRA_ARGS+=(-e "ANTHROPIC_API_KEY=${LITELLM_MASTER_KEY}")
    ;;
esac

# Expose provider type and model to agent wrappers (used by opencode wrapper.sh
# to generate the correct native provider config)
EXTRA_ARGS+=(-e "TRIGON_PROVIDER_TYPE=${PROVIDER_TYPE}")
EXTRA_ARGS+=(-e "TRIGON_PROVIDER_MODEL=${PROVIDER_MODEL}")

# ── Prompt file ───────────────────────────────────────────────────────────────
if [[ -n "$PROMPT_FILE" ]]; then
  PROMPT_FILE="$(cd "$(dirname "$PROMPT_FILE")" && pwd)/$(basename "$PROMPT_FILE")"
  [[ ! -f "$PROMPT_FILE" ]] && { echo "Error: prompt file not found: $PROMPT_FILE" >&2; exit 1; }
  EXTRA_ARGS+=(-v "${PROMPT_FILE}:/prompt/input.md:ro")
  echo "Prompt file: $PROMPT_FILE (non-interactive mode)"
fi

# ── Playwright MCP ────────────────────────────────────────────────────────────
if [[ $PLAYWRIGHT -eq 1 ]]; then
  MCP_CONFIG="${PROJECT_ROOT}/.mcp.json"
  [[ -f "$MCP_CONFIG" ]] && cp "$MCP_CONFIG" "${MCP_CONFIG}.backup"
  cp "${COMPOSE_DIR}/mcp-config-template.json" "$MCP_CONFIG"
  MCP_CONFIG_WRITTEN="$MCP_CONFIG"
  mkdir -p "$CLAUDE_SETTINGS_DIR/config"
  cp "$MCP_CONFIG" "$CLAUDE_SETTINGS_DIR/config/mcp.json"
  echo "Playwright MCP: config written — connecting to host Chrome on localhost:9222"
  echo "Make sure Chrome is running with: google-chrome --remote-debugging-port=9222"
  echo "WARNING: --playwright switches the container to HOST networking — the agent" >&2
  echo "  shares the host's network namespace (localhost services, LAN, cloud metadata)." >&2
  echo "  Prefer --playwright-headless where possible. See docs/threat-model.md G3." >&2

  PLAYWRIGHT_COMPOSE="$(mktemp_yml)"
  TEMP_FILES+=("$PLAYWRIGHT_COMPOSE")
  cat > "$PLAYWRIGHT_COMPOSE" <<COMPOSE_EOF
services:
  ${SERVICE_NAME}:
    network_mode: "host"
COMPOSE_EOF
  COMPOSE_FILES+=("-f" "$PLAYWRIGHT_COMPOSE")
  export PLAYWRIGHT_ENABLED=1
else
  export PLAYWRIGHT_ENABLED=0
fi

# ── --playwright-headless ────────────────────────────────────────────────────
if [[ $PLAYWRIGHT_HEADLESS -eq 1 ]]; then
  if [[ $PLAYWRIGHT -eq 1 ]]; then
    echo "Error: --playwright and --playwright-headless cannot both be specified." >&2; exit 1
  fi

  # mcp-config-headless.json runs the MCP with --isolated (an in-memory browser
  # profile). A profile on disk lives in the settings dir and keeps Chrome's
  # SingletonLock when the container stops; the lock names the old container's
  # hostname, so every later session's browser refused to start ("Browser is
  # already in use"). Isolation also keeps no browser state across sessions.
  MCP_CONFIG="${PROJECT_ROOT}/.mcp.json"
  [[ -f "$MCP_CONFIG" ]] && cp "$MCP_CONFIG" "${MCP_CONFIG}.backup"
  cp "${COMPOSE_DIR}/mcp-config-headless.json" "$MCP_CONFIG"
  MCP_CONFIG_WRITTEN="$MCP_CONFIG"
  mkdir -p "$CLAUDE_SETTINGS_DIR/config"
  cp "$MCP_CONFIG" "$CLAUDE_SETTINGS_DIR/config/mcp.json"
  echo "Playwright MCP (headless): config written — Chromium runs inside the container"

  PLAYWRIGHT_HEADLESS_COMPOSE="$(mktemp_yml)"
  TEMP_FILES+=("$PLAYWRIGHT_HEADLESS_COMPOSE")
  cat > "$PLAYWRIGHT_HEADLESS_COMPOSE" <<COMPOSE_EOF
services:
  ${SERVICE_NAME}:
    ipc: host
    cap_add:
      - SYS_PTRACE
    environment:
      - PLAYWRIGHT_HEADLESS_ENABLED=1
      - PLAYWRIGHT_BROWSERS_PATH=/usr/local/playwright-browsers
COMPOSE_EOF
  COMPOSE_FILES+=("-f" "$PLAYWRIGHT_HEADLESS_COMPOSE")
  export PLAYWRIGHT_ENABLED=1
fi

# ── --mcp: attach external HTTP MCP server(s) ────────────────────────────────
# Merges http MCP servers into the project .mcp.json (which mounts to /app and is read by
# the agent as project-scoped MCP config). On bridge networking it adds a host-gateway route
# so a server on the host is reachable at host.docker.internal — the same mechanism the
# litellm sidecar uses to reach host Ollama. The Bearer key, if given, is injected via env
# (TRIGON_MCP_KEY) and referenced by ${TRIGON_MCP_KEY} expansion in the header, so the secret
# never lands in the file. Coexists with --playwright/--playwright-headless: the .mcp.json
# merge preserves the Playwright server, and we adapt the networking (see MCP_HOST_NET below).
if [[ ${#MCP_SERVERS[@]} -gt 0 ]]; then
  if [[ $AIR_GAP -eq 1 ]]; then
    echo "Error: --mcp cannot be combined with --air-gap (host access is blocked)." >&2
    exit 1
  fi

  # --playwright switches the container to network_mode: host (incompatible with extra_hosts).
  # In that mode the host is reachable directly as 127.0.0.1, so skip the host-gateway route
  # and the URL should use 127.0.0.1 (not host.docker.internal). --playwright-headless and
  # plain --mcp stay on bridge networking, where extra_hosts is both needed and compatible.
  MCP_HOST_NET=0
  [[ $PLAYWRIGHT -eq 1 ]] && MCP_HOST_NET=1

  MCP_CONFIG="${PROJECT_ROOT}/.mcp.json"
  # Back up the user's original .mcp.json only if no earlier flag (e.g. --playwright) already
  # did — otherwise we'd clobber that backup with a generated config and lose the original.
  if [[ -z "$MCP_CONFIG_WRITTEN" && -f "$MCP_CONFIG" ]]; then
    cp "$MCP_CONFIG" "${MCP_CONFIG}.backup"
  fi

  # Merge the --mcp servers into .mcp.json (see lib/merge_mcp.py).
  python3 "${LIB_DIR}/merge_mcp.py" "$MCP_CONFIG" "$MCP_KEY" "${MCP_SERVERS[@]}"

  MCP_CONFIG_WRITTEN="$MCP_CONFIG"
  mkdir -p "$CLAUDE_SETTINGS_DIR/config"
  cp "$MCP_CONFIG" "$CLAUDE_SETTINGS_DIR/config/mcp.json"

  [[ -n "$MCP_KEY" ]] && EXTRA_ARGS+=(-e "TRIGON_MCP_KEY=${MCP_KEY}")

  if [[ $MCP_HOST_NET -eq 0 ]]; then
    MCP_COMPOSE="$(mktemp_yml)"
    TEMP_FILES+=("$MCP_COMPOSE")
    cat > "$MCP_COMPOSE" <<COMPOSE_EOF
services:
  ${SERVICE_NAME}:
    extra_hosts:
      - "host.docker.internal:host-gateway"
COMPOSE_EOF
    COMPOSE_FILES+=("-f" "$MCP_COMPOSE")
  fi

  if [[ $MCP_HOST_NET -eq 1 ]]; then
    echo "MCP: attached ${#MCP_SERVERS[@]} HTTP server(s) — host networking (--playwright); reach the host as 127.0.0.1"
  else
    echo "MCP: attached ${#MCP_SERVERS[@]} HTTP server(s) — host reachable at host.docker.internal"
  fi
  for spec in "${MCP_SERVERS[@]}"; do echo "  - ${spec%%=*} → ${spec#*=}"; done
  [[ -n "$MCP_KEY" ]] && echo "  auth: Authorization: Bearer <key from --mcp-key> (via \$TRIGON_MCP_KEY)"
  if [[ $MCP_HOST_NET -eq 1 ]]; then
    for spec in "${MCP_SERVERS[@]}"; do
      case "${spec#*=}" in
        *host.docker.internal*)
          echo "  WARN: host networking is active — use 127.0.0.1 in the URL, not host.docker.internal" >&2 ;;
      esac
    done
  fi
fi

# ── --air-gap ─────────────────────────────────────────────────────────────────
if [[ $AIR_GAP -eq 1 ]]; then
  if [[ $PLAYWRIGHT -eq 1 ]]; then
    echo "Error: --air-gap and --playwright are incompatible." >&2
    echo "  --playwright uses network_mode=host, which cannot be isolated." >&2
    exit 1
  fi
  if [[ "$PROVIDER_TYPE" == "direct" || "$PROVIDER_TYPE" == "anthropic-compat" ]]; then
    echo "Error: --air-gap requires a local provider (e.g. --provider ollama:MODEL)." >&2
    echo "  '${PROVIDER_NAME}' (${PROVIDER_TYPE}) needs outbound internet to reach its API." >&2
    exit 1
  fi
  if [[ $PLAYWRIGHT_HEADLESS -eq 1 ]]; then
    echo "Warning: --air-gap with --playwright-headless: Chromium inside the container" >&2
    echo "  cannot reach external URLs. Intranet and local targets only." >&2
  fi

  AIR_GAP_COMPOSE="$(mktemp_yml)"
  TEMP_FILES+=("$AIR_GAP_COMPOSE")

  # With --audit the agent shares the audit gateway's network namespace
  # (network_mode: service:audit-gw), so it has no `networks:` of its own —
  # isolating audit-gw is what severs the agent's egress. Without --audit we
  # isolate the agent (trigon) service directly.
  AIRGAP_TARGET="${SERVICE_NAME}"
  [[ $AUDIT -eq 1 ]] && AIRGAP_TARGET="audit-gw"

  if [[ "$PROVIDER_TYPE" == "litellm-proxy" ]]; then
    # Egress owner: air_gap only (no internet). LiteLLM: air_gap + default (needs host for Ollama).
    cat > "$AIR_GAP_COMPOSE" <<COMPOSE_EOF
networks:
  air_gap:
    driver: bridge
    internal: true

services:
  ${AIRGAP_TARGET}:
    networks:
      - air_gap
  litellm:
    networks:
      - air_gap
      - default
COMPOSE_EOF
  else
    cat > "$AIR_GAP_COMPOSE" <<COMPOSE_EOF
networks:
  air_gap:
    driver: bridge
    internal: true

services:
  ${AIRGAP_TARGET}:
    networks:
      - air_gap
COMPOSE_EOF
  fi

  COMPOSE_FILES+=("-f" "$AIR_GAP_COMPOSE")
  echo "Air-gap: agent container isolated — no outbound internet."
fi

# ── --audit (network audit log) ───────────────────────────────────────────────
# Enforced egress gateway: the agent shares the audit-gw netns
# (network_mode: service:audit-gw) and cannot route around it. Every outbound
# TCP connection is transparently redirected to mitmproxy in the sidecar and
# logged; every DNS query (udp/tcp :53, any resolver) goes to mitmproxy's DNS
# listener and is logged by name; everything else (UDP incl. QUIC, ICMP, IPv6)
# is rejected and counted (compose/audit/entrypoint.sh, G6). Default depth is
# destination-only (SNI + bytes);
# --audit-decrypt adds TLS interception for CA-accepting (honest) flows. See
# docs/audit-design.md. NET_ADMIN is scoped to the sidecar (NFR-9); the log lives
# in a sidecar-only dir the agent cannot reach (NFR-4).

# The decrypt/degraded knobs are meaningless without --audit.
if [[ $AUDIT -eq 0 ]] && \
   { [[ $AUDIT_DECRYPT -eq 1 ]] || [[ $AUDIT_DECRYPT_FAIL_CLOSED -eq 1 ]] || [[ $AUDIT_ALLOW_DEGRADED -eq 1 ]]; }; then
  echo "Error: --audit-decrypt / --audit-decrypt-fail-closed / --audit-allow-degraded require --audit." >&2
  exit 1
fi
if [[ $AUDIT_DECRYPT_FAIL_CLOSED -eq 1 && $AUDIT_DECRYPT -eq 0 ]]; then
  echo "Error: --audit-decrypt-fail-closed requires --audit-decrypt." >&2
  exit 1
fi

if [[ $AUDIT -eq 1 ]]; then
  # FR-7: a host-netns (--playwright) container's traffic cannot be observed by a
  # compose-level gateway. Refuse rather than silently miss egress.
  if [[ $PLAYWRIGHT -eq 1 ]]; then
    echo "Error: --audit and --playwright are incompatible." >&2
    echo "  --playwright uses network_mode=host, whose egress the audit gateway cannot see." >&2
    echo "  Use --playwright-headless (stays namespaced, routed through the gateway) instead." >&2
    exit 1
  fi

  # The gateway exempts uid 0 from the REDIRECT so mitmproxy's own upstream isn't
  # looped back (compose/audit/entrypoint.sh). A uid-0 agent would match that
  # exemption and egress unlogged (threat-model G6). Running mitmdump under a
  # dedicated uid wouldn't help: --root restores SETUID, so the agent could
  # switch to it. Refuse instead of auditing partially (NFR-3, NFR-5).
  if [[ $ROOT_MODE -eq 1 ]]; then
    echo "Error: --audit and --root are incompatible." >&2
    echo "  A root agent shares uid 0 with the audit gateway, which is exempt from" >&2
    echo "  interception — none of its egress would be logged (threat-model G6)." >&2
    exit 1
  fi
  if [[ "$LOCAL_UID" -eq 0 ]]; then
    echo "Error: --audit cannot run when the host user is root (uid 0, e.g. CI)." >&2
    echo "  The agent runs as your uid, and uid 0 is the audit gateway's own uid, which" >&2
    echo "  is exempt from interception — none of its egress would be logged" >&2
    echo "  (threat-model G6). Launch as an unprivileged user." >&2
    exit 1
  fi

  # Custom image = mitmproxy + iptables (the stock mitmproxy image lacks iptables,
  # which the transparent gateway needs). Build with ./build.sh --audit-gateway.
  AUDIT_IMAGE="${TRIGON_AUDIT_IMAGE:-trigon-audit-gw:latest}"

  # Sidecar-only log dir: NOT under the agent's project mount, so the agent
  # cannot rewrite its own audit trail while it runs (NFR-4). Copied to
  # AUDIT_LOG_DEST after the session (see audit_finalize near launch).
  AUDIT_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/trigon-audit.XXXXXX")"
  mkdir -p "${AUDIT_WORK_DIR}/.mitmproxy"   # bind target for the CA (decrypt path)
  export AUDIT_WORK_DIR
  # Final home (D7): per project under AUDIT_ROOT, never inside the project —
  # a later session's agent could otherwise edit it. The slug is the project's
  # basename plus a checksum of its full path, so same-named projects in
  # different places don't share a directory.
  _audit_slug="$(basename "$PROJECT_ROOT")"
  _audit_slug="$(printf '%s' "$_audit_slug" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._-' '-')"
  _audit_slug="${_audit_slug:0:40}-$(printf '%s' "$PROJECT_ROOT" | cksum | cut -d' ' -f1)"
  AUDIT_LOG_DEST="${AUDIT_ROOT}/${_audit_slug}"

  AUDIT_DEPENDS="service_healthy"
  [[ $AUDIT_ALLOW_DEGRADED -eq 1 ]] && AUDIT_DEPENDS="service_started"

  AUDIT_COMPOSE="$(mktemp_yml)"
  TEMP_FILES+=("$AUDIT_COMPOSE")
  {
    echo "services:"
    echo "  ${SERVICE_NAME}:"
    echo "    network_mode: \"service:audit-gw\""
    echo "    depends_on:"
    echo "      audit-gw:"
    echo "        condition: ${AUDIT_DEPENDS}"
    echo "  audit-gw:"
    echo "    image: ${AUDIT_IMAGE}"
    echo "    user: \"0:0\""
    echo "    cap_drop:"
    echo "      - ALL"
    echo "    cap_add:"
    echo "      - NET_ADMIN"     # iptables REDIRECT for transparent interception
    echo "      - DAC_OVERRIDE"  # root writes log/CA into the host-owned bind mount
    # Set here, not in the entrypoint: /proc/sys is read-only inside the
    # container. The agent shares this netns, so these apply to it too. IPv6
    # off: the gateway's rules cover IPv4, and v6 must not be a way around them
    # (G6; entrypoint.sh refuses to start if it is still on). route_localnet
    # lets the kernel deliver REDIRECTed packets to the local listener.
    echo "    sysctls:"
    echo "      - net.ipv6.conf.all.disable_ipv6=1"
    echo "      - net.ipv6.conf.default.disable_ipv6=1"
    echo "      - net.ipv4.conf.all.route_localnet=1"
    echo "    entrypoint: [\"/bin/sh\", \"/opt/audit/entrypoint.sh\"]"
    echo "    environment:"
    echo "      - AUDIT_DECRYPT=${AUDIT_DECRYPT}"
    echo "      - AUDIT_DECRYPT_FAIL_CLOSED=${AUDIT_DECRYPT_FAIL_CLOSED}"
    echo "      - AUDIT_LOG_FILE=/audit-log/session.jsonl"
    echo "    volumes:"
    echo "      - ${COMPOSE_DIR}/audit/entrypoint.sh:/opt/audit/entrypoint.sh:ro"
    echo "      - ${COMPOSE_DIR}/audit/audit_addon.py:/opt/audit/audit_addon.py:ro"
    echo "      - ${COMPOSE_DIR}/audit/healthcheck.py:/opt/audit/healthcheck.py:ro"
    echo "      - ${AUDIT_WORK_DIR}:/audit-log"
    # --air-gap makes the air-gap fragment place audit-gw on the internal net
    # (no egress); otherwise it needs host reachability for host-gateway routes.
    if [[ $AIR_GAP -ne 1 ]]; then
      echo "    extra_hosts:"
      echo "      - \"host.docker.internal:host-gateway\""
    fi
    # Healthy = the TCP listener accepts AND the DNS listener answers through
    # the addon, so the agent never starts with DNS unaudited (NFR-5).
    echo "    healthcheck:"
    echo "      test: [\"CMD\", \"python3\", \"/opt/audit/healthcheck.py\"]"
    echo "      interval: 2s"
    echo "      timeout: 3s"
    echo "      retries: 30"
    echo "      start_period: 4s"
  } > "$AUDIT_COMPOSE"
  COMPOSE_FILES+=("-f" "$AUDIT_COMPOSE")

  # Decrypt path: trust the per-session CA in the agent (Node/Claude Code reads
  # NODE_EXTRA_CA_CERTS). The CA dir is mounted read-only; the agent still cannot
  # see the log itself (that stays in AUDIT_WORK_DIR, not the .mitmproxy subdir).
  if [[ $AUDIT_DECRYPT -eq 1 ]]; then
    EXTRA_ARGS+=(-v "${AUDIT_WORK_DIR}/.mitmproxy:/audit-ca:ro")
    EXTRA_ARGS+=(-e "NODE_EXTRA_CA_CERTS=/audit-ca/mitmproxy-ca-cert.pem")
  fi

  _audit_depth="destination-only"
  if [[ $AUDIT_DECRYPT -eq 1 ]]; then
    if [[ $AUDIT_DECRYPT_FAIL_CLOSED -eq 1 ]]; then
      _audit_depth="decrypt (fail-closed)"
    else
      _audit_depth="decrypt (pass-through-SNI)"
    fi
  fi
  echo "Audit: enforced gateway enabled — depth: ${_audit_depth}; NET_ADMIN scoped to audit-gw."
  echo "Audit: log will be written to ${AUDIT_LOG_DEST}/"
  [[ $AUDIT_ALLOW_DEGRADED -eq 1 ]] && echo "Audit: --audit-allow-degraded — will launch even if the gateway is unhealthy (fail-open)."
  [[ "$PROVIDER_TYPE" == "litellm-proxy" ]] && echo "Audit: note — the agent's egress is audited; the litellm→provider hop is a documented coverage gap (see docs/audit-design.md §3.2)."
fi

# ── Auth conflict guard (claude-code only) ────────────────────────────────────
# litellm-proxy always injects an ANTHROPIC_API_KEY (its per-session key); a pre-existing
# claude.ai OAuth session in the settings dir will conflict with it.
if [[ "$AGENT" == "claude-code" ]]; then
  _will_inject_key=0
  [[ "$PROVIDER_TYPE" == "litellm-proxy" ]] && _will_inject_key=1
  [[ -n "${API_KEY_VALUE:-}" ]] && _will_inject_key=1
  if [[ $_will_inject_key -eq 1 ]] && [[ -f "${CLAUDE_SETTINGS_DIR}/.claude.json" ]]; then
    echo "Warning: '${NAME}' settings dir has an existing claude.ai session." >&2
    echo "  Injecting an API key alongside an OAuth token causes an auth conflict in Claude Code." >&2
    echo "  Use --name <new-name> to start with a clean settings dir." >&2
  fi
fi

# ── Cloud metadata guard (threat model G3) ────────────────────────────────────
# Host networking (--playwright) shares the host network namespace, so on a
# cloud VM the instance metadata service — and with it instance credentials —
# is one HTTP request away from the agent. We can't firewall a host-netns
# container from here without root, so instead: probe, and refuse to launch if
# metadata is reachable, unless --allow-metadata. Runs after all other guards.
# TRIGON_METADATA_PROBE=reachable|unreachable skips the probe (used by tests,
# or for hosts where the probe is slow).
if [[ $PLAYWRIGHT -eq 1 && $ALLOW_METADATA -eq 0 ]]; then
  META_STATE="${TRIGON_METADATA_PROBE:-auto}"
  if [[ "$META_STATE" == "auto" ]]; then
    META_STATE="unreachable"
    if command -v curl >/dev/null 2>&1; then
      if curl -s -m 1 -o /dev/null "http://169.254.169.254/"; then META_STATE="reachable"; fi
    elif command -v wget >/dev/null 2>&1; then
      if wget -q -T 1 -t 1 -O /dev/null "http://169.254.169.254/"; then META_STATE="reachable"; fi
    fi
  fi
  if [[ "$META_STATE" == "reachable" ]]; then
    echo "Error: the cloud metadata service (169.254.169.254) is reachable from this" >&2
    echo "  host, and --playwright would share the host network with the agent —" >&2
    echo "  instance credentials would be one HTTP request away (threat-model G3)." >&2
    echo "  Prefer --playwright-headless (bridge networking), or block the metadata IP" >&2
    echo "  in the host firewall, or pass --allow-metadata to proceed anyway." >&2
    exit 1
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo "Mounting:"
for i in "${!PROJECT_PATHS[@]}"; do
  [[ $i -eq 0 ]] && echo "  ${PROJECT_PATHS[$i]} → /app" \
                 || echo "  ${PROJECT_PATHS[$i]} → /app_$((i+1))"
done
echo "Agent: ${AGENT} | Provider: ${PROVIDER_NAME} | Mode: ${MODE} | Model: ${PROVIDER_MODEL:-default}"
echo "Container: ${NAME} | Settings: ${CLAUDE_SETTINGS_DIR}"
echo "Compose project: ${COMPOSE_PROJECT}"
[[ $AIR_GAP -eq 1 ]] && echo "Network: air-gapped"
echo "Compose: ${COMPOSE_FILES[*]}"

# ── Docker Compose detection ──────────────────────────────────────────────────
# Done here (just before launch) so all argument/provider validation above can
# run without Docker present — which is what lets the test suite exercise it.
if docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_CMD=(docker-compose)
elif [[ $DRY_RUN -eq 1 ]]; then
  # Dry-run is a config preview; show the intended command even without Docker.
  COMPOSE_CMD=(docker compose)
  echo "Note: Docker Compose not found — dry-run shows the intended command anyway." >&2
else
  echo "Error: Docker Compose not found." >&2; exit 1
fi
# Every compose call below (run, the audit finalize, teardown) goes through
# COMPOSE_CMD, so all of them are scoped to this session's project.
COMPOSE_CMD+=(-p "$COMPOSE_PROJECT")

# ── Audit gateway image preflight (fail closed) ───────────────────────────────
# The audit gateway needs a purpose-built image (mitmproxy + iptables). If it is
# missing, refuse rather than let compose try to pull a nonexistent tag and fail
# mid-launch — and never silently run unaudited (NFR-5).
if [[ $AUDIT -eq 1 && $DRY_RUN -eq 0 ]]; then
  if ! docker image inspect "$AUDIT_IMAGE" >/dev/null 2>&1; then
    echo "Error: audit gateway image '${AUDIT_IMAGE}' not found." >&2
    echo "  Build it first:  ./build.sh --audit-gateway" >&2
    echo "  (or set TRIGON_AUDIT_IMAGE to an image with iptables + mitmdump)." >&2
    exit 1
  fi
fi

# ── --audit finalize: export the sidecar log + write the session summary ──────
# Called from cleanup once a real session has run (never under --dry-run), so
# the log is exported even if the session exits non-zero or the launcher is
# interrupted — cleanup removes the sidecar-only work dir right after. The log
# is copied to AUDIT_LOG_DEST (0700 dir, 0444 files); an absent log means the
# gateway saw no egress (zero-egress proof, FR-9). The chain head is printed so
# the user can keep it outside the log directory: it is what exposes a later
# truncation or wholesale rewrite (docs/audit-design.md §5.4).
# shellcheck disable=SC2329  # invoked from cleanup (EXIT trap)
audit_finalize() {
  # Stop the gateway before reading its log: a graceful stop makes the addon
  # flush connections/attempts still open at session end, and the sidecar must
  # not outlive the session (its log dir is removed in cleanup). COMPOSE_CMD
  # carries -p, so this only ever touches this session's gateway.
  "${COMPOSE_CMD[@]}" "${COMPOSE_FILES[@]}" rm --stop --force -v audit-gw >/dev/null 2>&1 || true
  local ats base jsonl summary chain
  # umask 077: any directory mkdir -p creates here is 0700 from the start.
  if ! (umask 077 && mkdir -p "$AUDIT_LOG_DEST"); then
    # Never lose the log: keep the work dir (cleanup skips an emptied
    # AUDIT_WORK_DIR) and say where it is.
    echo "ERROR: cannot create ${AUDIT_LOG_DEST}; the raw audit log is kept in ${AUDIT_WORK_DIR}" >&2
    AUDIT_WORK_DIR=""
    return 0
  fi
  chmod 700 "$AUDIT_ROOT" "$AUDIT_LOG_DEST" || echo "Warning: could not chmod 700 ${AUDIT_LOG_DEST}" >&2
  ats="$(date -u +%Y%m%dT%H%M%SZ)"
  # The compose project name is sanitized and unique per launch, so concurrent
  # sessions on one project never write the same file.
  base="${COMPOSE_PROJECT}-${ats}"
  jsonl="${AUDIT_LOG_DEST}/session-${base}.jsonl"
  summary="${AUDIT_LOG_DEST}/summary-${base}.txt"
  if [[ -f "${AUDIT_WORK_DIR}/session.jsonl" ]]; then
    cp "${AUDIT_WORK_DIR}/session.jsonl" "$jsonl"
  else
    : > "$jsonl"
  fi
  # Under --air-gap the summary may call a session that only talked to its
  # internal peers (the litellm sidecar) zero-egress (FR-9).
  local airgap_arg=()
  [[ $AIR_GAP -eq 1 ]] && airgap_arg=(--air-gap)
  if chain="$(python3 "${LIB_DIR}/audit_summary.py" ${airgap_arg[@]+"${airgap_arg[@]}"} "$jsonl" "$summary")"; then
    echo "Audit: hash chain ${chain}"
    echo "Audit: keep that head hash outside ${AUDIT_ROOT} — it is what detects a"
    echo "  later truncation or rewrite. Check with:"
    echo "  python3 ${LIB_DIR}/audit_summary.py --verify '${jsonl}' <head>"
  else
    echo "WARNING: audit log hash chain did not verify: ${chain:-summary failed}" >&2
  fi
  chmod 444 "$jsonl" "$summary" 2>/dev/null || true
  echo "Audit: log + summary written to ${AUDIT_LOG_DEST}"
}

# ── Launch ────────────────────────────────────────────────────────────────────
# run_compose runs the assembled command — or, under --dry-run, prints it
# (shell-quoted) and exits before any container starts. A failing session is
# recorded in run_status rather than tripping set -e, so cleanup still exports
# the audit log before the exit status is passed on.
run_status=0
run_compose() {
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '[dry-run] would run:'
    printf ' %q' "$@"
    printf '\n'
    exit 0
  fi
  SESSION_LAUNCHED=1
  "$@" || run_status=$?
}

if [[ "$AGENT" == "opencode" ]]; then
  # OpenCode: wrapper.sh handles pipeline/interactive mode via PROMPT_FILE env var.
  # We never override the CMD — the wrapper always runs and configures the provider.
  if [[ -n "$PROMPT_FILE" ]]; then
    EXTRA_ARGS+=(-e "PROMPT_FILE=/prompt/input.md")
    echo "Prompt file: $PROMPT_FILE (pipeline mode)"
  fi
  [[ $YOLO -eq 1 ]] && echo "Warning: --yolo has no effect for opencode (no equivalent flag)" >&2
  [[ -n "$MAX_BUDGET_USD" ]] && echo "Warning: --max-budget has no effect for opencode" >&2
  run_compose "${COMPOSE_CMD[@]}" "${COMPOSE_FILES[@]}" run --rm --name "$NAME" \
    "${EXTRA_ARGS[@]}" -it "$SERVICE_NAME"

elif [[ -n "$PROMPT_FILE" ]]; then
  CLAUDE_ARGS=(-p "$(cat "$PROMPT_FILE")" --no-session-persistence)
  [[ $YOLO -eq 1 ]] && CLAUDE_ARGS+=(--dangerously-skip-permissions)
  [[ -n "$MAX_BUDGET_USD" ]] && CLAUDE_ARGS+=(--max-budget-usd "$MAX_BUDGET_USD")
  run_compose "${COMPOSE_CMD[@]}" "${COMPOSE_FILES[@]}" run --rm --name "$NAME" \
    "${EXTRA_ARGS[@]}" "$SERVICE_NAME" claude "${CLAUDE_ARGS[@]}"

else
  if [[ $YOLO -eq 1 ]]; then
    echo "YOLO: passing --dangerously-skip-permissions to claude"
    run_compose "${COMPOSE_CMD[@]}" "${COMPOSE_FILES[@]}" run --rm --name "$NAME" \
      "${EXTRA_ARGS[@]}" -it "$SERVICE_NAME" claude --dangerously-skip-permissions
  else
    run_compose "${COMPOSE_CMD[@]}" "${COMPOSE_FILES[@]}" run --rm --name "$NAME" \
      "${EXTRA_ARGS[@]}" -it "$SERVICE_NAME"
  fi
fi

exit $run_status
