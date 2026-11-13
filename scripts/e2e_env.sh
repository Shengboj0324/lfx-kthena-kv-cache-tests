# Settings shared by the e2e scripts. Each can be overridden from the environment.
# shellcheck shell=bash
E2E_CLUSTER="${E2E_CLUSTER:-kthena-e2e}"
export KUBECONFIG="${E2E_KUBECONFIG:-$root/.upstream/kubeconfig-$E2E_CLUSTER}"
# kind's node image, pinned by digest (the default of kind v0.30.0; also runs under v0.31.0).
KIND_NODE_IMAGE="${KIND_NODE_IMAGE:-kindest/node:v1.34.0@sha256:7416a61b42b1662ca6ca89f02028ac133a309a2a30ba309614e8ec94d976dc5a}"
# Upstream's setup.sh installs Volcano from master; this is master on 2026-11-13.
VOLCANO_REF="${VOLCANO_REF:-9cca912a5e90fad0f05cf8f72c9d2b8cd0cdf133}"
