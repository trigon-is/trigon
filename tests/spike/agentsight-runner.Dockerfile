# Runner for the AgentSight release binary on hosts whose glibc is too old
# (the release needs 2.39; its probes 2.38; Ubuntu 22.04 has 2.35). The pinned
# binary itself is bind-mounted read-only at run time, not baked in, so the
# sha256 check on the host copy stays meaningful. Used by agentsight-spike.sh
# and agentsight-watch.sh:
#
#   docker build -t trigon-spike-agentsight-runner:v1.0.36 - < tests/spike/agentsight-runner.Dockerfile
#
# ubuntu:24.04 index digest pinned 2026-12-15; libelf for the embedded probes;
# the docker CLI so AgentSight's docker://<name> lookup works inside.
ARG DOCKER_CLI=docker:27-cli
FROM ${DOCKER_CLI} AS cli
FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391
RUN apt-get update && apt-get install -y --no-install-recommends libelf1t64 zlib1g ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY --from=cli /usr/local/bin/docker /usr/local/bin/docker
