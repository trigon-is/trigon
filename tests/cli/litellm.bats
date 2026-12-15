#!/usr/bin/env bats
#
# The LiteLLM sidecar (tier-2 providers). Since its 2026-12-13 image, LiteLLM
# runs as uid 65532 and refuses to start without a master key. So: the config
# must be world-readable and hold no secret, the upstream key reaches the
# sidecar by env var name only, and the agent gets a per-session master key,
# never the upstream key (threat-model G2).
#
# A stub `docker` captures what compose would get: every fragment, the mounted
# LiteLLM config (with its mode), and the two keys from the environment.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  TRIGON="$REPO/trigon-up.sh"
  PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ"
  export CLAUDE_SETTINGS_DIR="$BATS_TEST_TMPDIR/settings"
  CAP="$BATS_TEST_TMPDIR/capture"
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$CAP"
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<'EOF'
#!/bin/sh
echo "$*" >> "$CAP/docker.log"
case "$*" in
  *" run --rm "*)
    for a in "$@"; do
      case "$a" in *.yml)
        cp "$a" "$CAP/"
        cfg="$(sed -n 's#^ *- \(.*\):/app/config.yaml:ro$#\1#p' "$a")"
        [ -n "$cfg" ] && cp -p "$cfg" "$CAP/litellm-config.yaml"
      ;; esac
    done
    printf 'LITELLM_MASTER_KEY=%s\nTRIGON_UPSTREAM_API_KEY=%s\n' \
      "${LITELLM_MASTER_KEY:-}" "${TRIGON_UPSTREAM_API_KEY:-}" > "$CAP/env"
    exit 0 ;;
esac
exit 0
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  export CAP
}

launch() { PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$TRIGON" "$PROJ" "$@" --prompt-file "$PROMPT"; }

prompt() { PROMPT="$BATS_TEST_TMPDIR/p.md"; echo hi > "$PROMPT"; }

@test "a keyed provider's config references the key by name, under litellm_params, world-readable" {
  prompt
  DEEPSEEK_API_KEY=sk-upstream-SECRET launch --provider deepseek
  [ "$status" -eq 0 ]
  cfg="$CAP/litellm-config.yaml"
  [ -f "$cfg" ]
  [[ "$(ls -l "$cfg")" == -rw-r--r--* ]]
  ! grep -q SECRET "$cfg"
  grep -qx '      api_key: os.environ/TRIGON_UPSTREAM_API_KEY' "$cfg"
  # inside the model's litellm_params, not after litellm_settings (the old bug)
  key_line="$(grep -n 'api_key:' "$cfg" | cut -d: -f1)"
  params_line="$(grep -n 'litellm_params:' "$cfg" | cut -d: -f1)"
  settings_line="$(grep -n '^litellm_settings:' "$cfg" | cut -d: -f1)"
  [ "$params_line" -lt "$key_line" ] && [ "$key_line" -lt "$settings_line" ]
}

@test "the upstream key reaches only the sidecar, by environment, never a file or the agent" {
  prompt
  DEEPSEEK_API_KEY=sk-upstream-SECRET launch --provider deepseek
  [ "$status" -eq 0 ]
  grep -qx 'TRIGON_UPSTREAM_API_KEY=sk-upstream-SECRET' "$CAP/env"
  ! grep -q SECRET "$CAP"/*.yml
  ! grep -q SECRET "$CAP/docker.log"          # not on the compose command line either
  frag="$(grep -l '^  litellm:' "$CAP"/*.yml)"
  grep -qx '      - TRIGON_UPSTREAM_API_KEY' "$frag"
  grep -qx '      - LITELLM_MASTER_KEY' "$frag"
}

@test "the agent gets the per-session master key that litellm is started with" {
  prompt
  DEEPSEEK_API_KEY=sk-upstream-SECRET launch --provider deepseek
  [ "$status" -eq 0 ]
  master="$(sed -n 's/^LITELLM_MASTER_KEY=//p' "$CAP/env")"
  [[ "$master" =~ ^sk-trigon-[0-9a-f]{32}$ ]]
  grep -q -- "-e ANTHROPIC_API_KEY=$master " "$CAP/docker.log"
  ! grep -q -- "sk-litellm-passthrough" "$CAP/docker.log"
}

@test "every launch gets a different master key" {
  prompt
  launch --provider ollama
  first="$(sed -n 's/^LITELLM_MASTER_KEY=//p' "$CAP/env")"
  launch --provider ollama
  second="$(sed -n 's/^LITELLM_MASTER_KEY=//p' "$CAP/env")"
  [ -n "$first" ] && [ "$first" != "$second" ]
}

@test "a keyless provider (ollama) gets no api_key line and an empty upstream key" {
  prompt
  launch --provider ollama
  [ "$status" -eq 0 ]
  ! grep -q 'api_key' "$CAP/litellm-config.yaml"
  [[ "$(ls -l "$CAP/litellm-config.yaml")" == -rw-r--r--* ]]
  grep -qx 'TRIGON_UPSTREAM_API_KEY=' "$CAP/env"
}

@test "a user-supplied config that others can't read is warned about" {
  prompt
  cfg="$BATS_TEST_TMPDIR/my.yaml"
  printf 'model_list: []\n' > "$cfg"
  chmod 600 "$cfg"
  launch --provider "litellm:$cfg"
  [[ "$output" == *"not readable by other users"* ]]
  chmod 644 "$cfg"
  launch --provider "litellm:$cfg"
  [[ "$output" != *"not readable by other users"* ]]
}

@test "the sidecar image is pinned by digest, and TRIGON_LITELLM_IMAGE overrides it" {
  prompt
  launch --provider ollama
  frag="$(grep -l '^  litellm:' "$CAP"/*.yml)"
  grep -Eq '^    image: ghcr\.io/berriai/litellm:main-stable@sha256:[0-9a-f]{64}$' "$frag"
  rm -f "$CAP"/*.yml
  TRIGON_LITELLM_IMAGE=example/litellm:test launch --provider ollama
  frag="$(grep -l '^  litellm:' "$CAP"/*.yml)"
  grep -qx '    image: example/litellm:test' "$frag"
}
