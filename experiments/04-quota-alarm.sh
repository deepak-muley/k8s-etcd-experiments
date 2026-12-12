#!/usr/bin/env bash
# Trip NOSPACE with a quota a few MiB above the live db, then show the alarm is sticky
# until `etcdctl alarm disarm`. Recovery always puts the 2 GiB default back.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

node="$(primary_node)"
nodes=()
while IFS= read -r n; do nodes+=("$n"); done < <(control_plane_nodes)
if [[ "${#nodes[@]}" -ne 1 ]]; then
  die "04-quota-alarm.sh expects a single control-plane (TOPOLOGY=single). NOSPACE is cluster-wide; this script's cleanup is written for one member."
fi

cleaned=0
cleanup() {
  [[ "$cleaned" == "1" ]] && return
  cleaned=1
  say "recovery: delete lab keys, restore the default 2 GiB quota, defrag, disarm"
  etcdctl_node "$node" del /lab/quota --prefix >/dev/null 2>&1 || true
  set_quota "$node" default || true
  wait_quota "$node" default || true
  if rev="$(etcdctl_node "$node" endpoint status -w json 2>/dev/null | python3 "$LAB" status | awk -F= '/^revision=/{print $2}')"; then
    etcdctl_node "$node" compact "$rev" >/dev/null 2>&1 || true
  fi
  etcdctl_node "$node" defrag >/dev/null 2>&1 || true
  etcdctl_node "$node" alarm disarm >/dev/null 2>&1 || true
  etcdctl_node "$node" alarm list || true
  print_status "$node" "recovered" || true
}
trap cleanup EXIT

read_status "$node"
base="$dbSize"
# 8 MiB of headroom, then round up to the next 1 MiB (1048576).
target=$(((base + 8 * 1024 * 1024 + 1048575) / 1048576 * 1048576))
if [[ "$target" -gt $((256 * 1024 * 1024)) && "${ALLOW_LARGE:-}" != "yes" ]]; then
  die "refusing quota of ${target} bytes ($((target / 1048576)) MiB) because the db is already large. ALLOW_LARGE=yes overrides this."
fi

say "set quota to ${target} bytes ($((target / 1048576)) MiB); live db is ${base} bytes"
set_quota "$node" "$target"
wait_quota "$node" "$target"
print_status "$node" "quota-armed"

payload="$(python3 -c 'print("q"*200000, end="")')" # 200000 bytes, about 195 KiB
say "writing 200000-byte (~195 KiB) keys until etcd refuses"
i=0
last_err=""
while [[ "$i" -lt 400 ]]; do
  i=$((i + 1))
  if ! last_err="$(printf '%s' "$payload" | etcdctl_node_stdin "$node" put "/lab/quota/${i}" 2>&1)"; then
    break
  fi
  last_err=""
done
[[ -n "$last_err" ]] || die "filled 400 keys without hitting the quota; raise the value size or lower the headroom"
echo "$last_err"
print_status "$node" "at-quota"

say "alarms (expect NOSPACE)"
etcdctl_node "$node" alarm list

say "API read during NOSPACE"
if out="$(k get ns kube-system -o name 2>&1)"; then
  echo "READ OK  $out"
else
  echo "READ FAILED"
  echo "$out"
fi

say "API write during NOSPACE"
if out="$(k create configmap quota-probe --from-literal=a=b 2>&1)"; then
  echo "WRITE UNEXPECTEDLY SUCCEEDED  $out"
  k delete configmap quota-probe --ignore-not-found >/dev/null || true
else
  echo "WRITE REJECTED"
  echo "$out"
fi

read_status "$node"
# 64 MiB above the file, rounded up to the next 1 MiB.
raised=$(((dbSize + 64 * 1024 * 1024 + 1048575) / 1048576 * 1048576))
say "raise quota to ${raised} bytes ($((raised / 1048576)) MiB) without deleting data. The alarm stays until disarm."
set_quota "$node" "$raised"
wait_quota "$node" "$raised"
echo "alarms after restart with a higher quota:"
etcdctl_node "$node" alarm list

say "disarm"
etcdctl_node "$node" alarm disarm
echo "alarms after disarm:"
etcdctl_node "$node" alarm list || true

say "write after disarm"
printf '%s' ok | etcdctl_node_stdin "$node" put /lab/quota/after-disarm >/dev/null
echo "PASS  put succeeded after raising the quota and disarming"
print_status "$node" "after-disarm"

echo
echo "Same mechanism at 2 GiB or 8 GiB: the configured quota is the write stop."
echo "8 GiB is the suggested ceiling, not a second error. See experiments/05-quota-warning.sh."
