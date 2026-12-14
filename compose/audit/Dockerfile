# Trigon `--audit` gateway image.
#
# The stock mitmproxy image ships mitmdump but NOT the tooling the transparent
# gateway needs, so the sidecar's entrypoint (which sets iptables REDIRECT rules)
# exits 127. This image layers that tooling on:
#   - iptables : REDIRECT of the agent's TCP and DNS to mitmproxy, REJECT of the rest
#   - procps   : pgrep / sysctl used by the entrypoint + healthcheck
#
# Build:  ./build.sh --audit-gateway   →   trigon-audit-gw:latest
#
# Supply chain (NFR-6 / SECURITY-13, design D4): the base is pinned by DIGEST, so
# a re-pushed tag can't change what we build on. The digest is the multi-arch
# index of mitmproxy/mitmproxy:11.1.3 (amd64 + arm64; Docker Hub, last pushed
# 2025-02-17); the tag is kept for readers and ignored when pulling. To bump:
#   docker buildx imagetools inspect mitmproxy/mitmproxy:<version>
# then update both here, re-check the addon against that version and rebuild.
ARG MITMPROXY_BASE=mitmproxy/mitmproxy:11.1.3@sha256:e0deb0df7edf9f909053f274a067cd1cacb90f5c17d74459e1693179c0b98d8f
FROM ${MITMPROXY_BASE}

USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends iptables procps \
 && rm -rf /var/lib/apt/lists/*

# No ENTRYPOINT/CMD: the generated compose fragment sets the entrypoint to
# compose/audit/entrypoint.sh (mounted read-only) and runs as uid 0.
