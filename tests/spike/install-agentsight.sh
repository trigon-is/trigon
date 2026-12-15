#!/usr/bin/env bash
# Installs the AgentSight release pinned for the spike (agentsight-spike.sh) to
# /usr/local/bin/agentsight, root-owned: the spike runs it under sudo, so a
# copy the user could write would be a route to root. Refuses a download
# whose sha256 doesn't match the pin. Run as your normal user:
#
#   tests/spike/install-agentsight.sh
set -euo pipefail

VERSION="v1.0.36"
case "$(uname -m)" in
  x86_64) ASSET=agentsight-x86_64; SHA=d501f5626ac3c132e7071533cc8991e0d07af78554a2b46d0e6d907fed5c831e ;;
  aarch64|arm64) ASSET=agentsight-aarch64; SHA=95e0c853494d9cbfb6a276ecd398f1b864e5784fe60e1f22be500e2009a2bede ;;
  *) echo "no AgentSight release for $(uname -m)" >&2; exit 1 ;;
esac

TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
echo "Downloading AgentSight $VERSION ($ASSET)…"
curl -fL --retry 3 -o "$TMP" "https://github.com/eunomia-bpf/agentsight/releases/download/$VERSION/$ASSET"

GOT="$(sha256sum "$TMP" | cut -d' ' -f1)"
if [[ "$GOT" != "$SHA" ]]; then
  echo "sha256 mismatch — not installing." >&2
  echo "  expected $SHA" >&2
  echo "  got      $GOT" >&2
  exit 1
fi
echo "sha256 ok ($SHA)"

echo "Installing to /usr/local/bin/agentsight (sudo asks for your password)…"
sudo install -m 0755 -o root -g root "$TMP" /usr/local/bin/agentsight
if v="$(/usr/local/bin/agentsight --version 2>&1)"; then
  echo "Installed: $(head -1 <<<"$v")"
elif grep -q GLIBC <<<"$v"; then
  echo "Installed. This host's glibc is older than the binary needs (2.39), so it can't"
  echo "run directly here; tests/spike/agentsight-spike.sh runs it in an Ubuntu 24.04"
  echo "container instead. Nothing else to do."
else
  echo "Installed, but it does not run:" >&2; echo "$v" >&2; exit 1
fi
