#!/usr/bin/env bash
# Rebuild only the router image from .upstream/kthena and load it into the cluster.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/e2e_env.sh"
cd "$root/.upstream/kthena"
docker build -q -t ghcr.io/volcano-sh/kthena-router:latest -f docker/Dockerfile.kthena-router .
kind load docker-image ghcr.io/volcano-sh/kthena-router:latest --name "$E2E_CLUSTER"
