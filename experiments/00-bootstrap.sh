#!/usr/bin/env bash
# Create the disposable kind cluster used by every other experiment.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

require_cmd docker kind kubectl python3
docker info >/dev/null 2>&1 || die "docker is not running"

topology="${TOPOLOGY:-single}"
case "$topology" in
  single) cfg="$ROOT/experiments/kind/single.yaml" ;;
  ha) cfg="$ROOT/experiments/kind/ha.yaml" ;;
  *) die "TOPOLOGY must be single or ha" ;;
esac

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  if [[ "${RECREATE:-}" == "yes" ]]; then
    say "deleting existing kind cluster ${CLUSTER_NAME}"
    kind delete cluster --name "$CLUSTER_NAME"
  else
    say "kind cluster ${CLUSTER_NAME} already exists (RECREATE=yes to replace it)"
    k cluster-info
    exit 0
  fi
fi

say "creating kind cluster ${CLUSTER_NAME} (${topology})"
kind create cluster --name "$CLUSTER_NAME" --config "$cfg" --wait 180s
k wait --for=condition=Ready nodes --all --timeout=180s
say "cluster is up"
k get nodes -o wide
echo
echo "next: ./experiments/01-inspect.sh"
