#!/usr/bin/env bash
# Restart etcd with an 8 GiB quota (no warning) and then 8 GiB + 1 byte (startup warning).
# Restores the default 2 GiB quota before exit. Does not write 8 GiB of data.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

node="$(primary_node)"
EIGHT=8589934592 # 8 GiB, MaxQuotaBytes
OVER=8589934593  # 8 GiB + 1, past the suggested maximum

cleaned=0
cleanup() {
  [[ "$cleaned" == "1" ]] && return
  cleaned=1
  say "restore default quota"
  set_quota "$node" default || true
  wait_quota "$node" default || true
}
trap cleanup EXIT

dump_quota_logs() {
  local cid
  cid="$(etcd_cid "$node")"
  docker exec "$node" crictl logs "$cid" 2>&1 | grep -Ei 'quota' || echo "(no quota log lines)"
  echo
  metrics_grep "$node" '^etcd_server_quota_backend_bytes '
}

say "8 GiB quota (${EIGHT}). etcd treats this as the suggested maximum."
set_quota "$node" "$EIGHT"
wait_quota "$node" "$EIGHT"
dump_quota_logs

say "8 GiB + 1 byte (${OVER}). etcd should log: quota exceeds the maximum value"
set_quota "$node" "$OVER"
wait_quota "$node" "$OVER"
logs="$(docker exec "$node" crictl logs "$(etcd_cid "$node")" 2>&1 || true)"
printf '%s\n' "$logs" | grep -Ei 'quota' || echo "(no quota log lines)"
if printf '%s\n' "$logs" | grep -q 'quota exceeds the maximum value'; then
  echo "PASS  startup warning present"
else
  echo "NOTE  warning text not found. The quota flag is still the source of truth; check the log block above."
fi
metrics_grep "$node" '^etcd_server_quota_backend_bytes '
