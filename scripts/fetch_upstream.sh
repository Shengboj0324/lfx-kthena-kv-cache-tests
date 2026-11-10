#!/usr/bin/env bash
# Clone volcano-sh/kthena at the pinned commit into .upstream/kthena (read-only use).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
sha="$(cat "$root/UPSTREAM_SHA")"
dir="$root/.upstream/kthena"

if [ ! -d "$dir/.git" ]; then
  git clone --filter=blob:none https://github.com/volcano-sh/kthena.git "$dir"
fi
git -C "$dir" fetch --quiet origin "$sha"
git -C "$dir" checkout --quiet --detach "$sha"
echo "volcano-sh/kthena at $(git -C "$dir" rev-parse --short HEAD)"
