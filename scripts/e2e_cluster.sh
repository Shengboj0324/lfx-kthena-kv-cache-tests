#!/usr/bin/env bash
# Create the kind cluster for the router e2e suite from the current state of
# .upstream/kthena (patched or not). Mirrors `TEST_CATEGORY=router test/e2e/setup.sh`
# but builds the images directly: `make docker-build-*` first runs `make generate`,
# which needs `sponge` (apt/yum only) and is not needed for committed sources.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/.upstream/kthena"
bin="$root/.upstream/bin"
source "$root/scripts/e2e_env.sh"
export GOTOOLCHAIN=auto PATH="$bin:$PATH"
hub=ghcr.io/volcano-sh tag=latest cluster="$E2E_CLUSTER"

mkdir -p "$bin"
command -v helm >/dev/null || GOBIN="$bin" go install helm.sh/helm/v3/cmd/helm@v3.19.0
cd "$dir"

kind get clusters | grep -qx "$cluster" || kind create cluster --name "$cluster" --image "$KIND_NODE_IMAGE"
kind get kubeconfig --name "$cluster" > "$KUBECONFIG"
kubectl wait --for=condition=Ready nodes --all --timeout=300s

docker build -q -t "$hub/kthena-router:$tag" -f docker/Dockerfile.kthena-router .
docker build -q -t "$hub/kthena-controller-manager:$tag" -f docker/Dockerfile.kthena-controller-manager .
docker build -q -t "$hub/downloader:$tag" --target downloader -f python/Dockerfile python
docker build -q -t "$hub/runtime:$tag" --target runtime -f python/Dockerfile python
docker build -q -t "$hub/kthena-external-provider-mock:$tag" -f test/e2e/external-provider-mock/Dockerfile .
for img in kthena-router kthena-controller-manager downloader runtime kthena-external-provider-mock; do
  kind load docker-image "$hub/$img:$tag" --name "$cluster"
done

helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version v1.18.2 --namespace cert-manager --create-namespace \
  --set crds.enabled=true --set startupapicheck.enabled=false
GOBIN="$bin" go install github.com/cert-manager/cmctl/v2@v2.2.0
"$bin/cmctl" check api --wait=5m
curl -fsSL --retry 5 "https://raw.githubusercontent.com/volcano-sh/volcano/$VOLCANO_REF/installer/volcano-development.yaml" \
  | kubectl apply -f -
echo "cluster $cluster ready"
