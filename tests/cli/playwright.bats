#!/usr/bin/env bats
#
# --playwright-headless: the Playwright MCP config written into the project for
# the session (and removed after it). A stub `docker` copies it while the
# session "runs".

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TRIGON="$REPO/trigon-up.sh"
  PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ" "$BATS_TEST_TMPDIR/bin"
  export CLAUDE_SETTINGS_DIR="$BATS_TEST_TMPDIR/settings"
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/bin/sh
case "$*" in *" run --rm "*) cp "$PROJECT_ROOT/.mcp.json" "$BATS_TEST_TMPDIR/mcp-during-run.json" ;; esac
exit 0
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  echo hi > "$BATS_TEST_TMPDIR/p.md"
}

@test "--playwright-headless runs the MCP with an isolated (in-memory) browser profile" {
  # A profile on disk keeps a stale SingletonLock across containers and the
  # next session's browser refuses to start.
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" --playwright-headless --prompt-file "$BATS_TEST_TMPDIR/p.md"
  [ "$status" -eq 0 ]
  python3 - "$BATS_TEST_TMPDIR/mcp-during-run.json" <<'PY'
import json, sys
args = json.load(open(sys.argv[1]))["mcpServers"]["playwright"]["args"]
assert "--isolated" in args and "--headless" in args, args
PY
  [ ! -e "$PROJ/.mcp.json" ]      # removed again at exit
}
