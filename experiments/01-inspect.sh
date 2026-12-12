#!/usr/bin/env bash
# Baseline: version, quota, db size versus in-use, alarms, member list, a few metrics.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

say "nodes"
k get nodes -o wide

node="$(primary_node)"
say "etcd process quota flag on ${node}"
echo "quota=$(live_quota "$node")  (default means the flag is absent, so etcd uses 2 GiB)"

say "endpoint status"
etcdctl_node "$node" endpoint status -w table
print_status "$node" "status"

say "alarms"
etcdctl_node "$node" alarm list || true

say "members"
etcdctl_node "$node" member list -w table

say "health"
etcdctl_node "$node" endpoint health -w table

say "quota and db metrics from :2381"
metrics_grep "$node" 'etcd_server_quota_backend_bytes|etcd_mvcc_db_total_size_in_bytes|etcd_mvcc_db_total_size_in_use_in_bytes'

say "registry key count"
if count="$(etcdctl_node "$node" get /registry --prefix --keys-only --count-only 2>/dev/null || true)" && [[ -n "$count" ]]; then
  echo "$count"
else
  etcdctl_node "$node" get /registry --prefix --keys-only | grep -c '^/' | awk '{print $1 " keys under /registry"}'
fi

say "sample keys"
etcdctl_node "$node" get /registry --prefix --keys-only --limit=15 || true
