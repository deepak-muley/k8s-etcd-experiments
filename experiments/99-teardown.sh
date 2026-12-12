#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_cmd kind
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  kind delete cluster --name "$CLUSTER_NAME"
else
  echo "no kind cluster named ${CLUSTER_NAME}"
fi
docker rm -f etcd-lab-kine >/dev/null 2>&1 || true
docker network rm etcd-lab-kine >/dev/null 2>&1 || true
