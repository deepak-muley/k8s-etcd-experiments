#!/usr/bin/env bash
# Online snapshot of the kind etcd member. Does not restore.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

node="$(primary_node)"
remote="/var/lib/etcd/lab-snapshot.db"
local="$OUT/lab-snapshot.db"

say "snapshot save ${remote}"
etcdctl_node "$node" snapshot save "$remote"
docker cp "$node:$remote" "$local" >/dev/null
ls -lh "$local"

cid="$(etcd_cid "$node")"
say "snapshot status"
if ! docker exec "$node" crictl exec "$cid" etcdutl snapshot status "$remote" -w table; then
  echo "etcdutl failed; trying etcdctl snapshot status"
  etcdctl_node "$node" snapshot status "$remote" -w table
fi

docker exec "$node" rm -f "$remote"
echo "copied to ${local}"
echo "restore with CONFIRM=restore ./experiments/07-restore.sh"
