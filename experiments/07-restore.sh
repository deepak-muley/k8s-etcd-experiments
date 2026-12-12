#!/usr/bin/env bash
# Single-node kind restore. Stops etcd and the API server, replaces the data dir, starts them again.
# Proves the snapshot by creating a ConfigMap after the snapshot and checking that it is gone after restore.
#
#   CONFIRM=restore ./experiments/07-restore.sh
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

[[ "${CONFIRM:-}" == "restore" ]] || die "refusing to restore without CONFIRM=restore"

node="$(primary_node)"
count="$(control_plane_nodes | wc -l | tr -d ' ')"
[[ "$count" == "1" ]] || die "this restore script is single-member only"

hold="/tmp/etcd-lab-hold"
snap="/var/lib/lab-snapshot.db"
stamp="$(date +%s)"
before="restore-before-${stamp}"
after="restore-after-${stamp}"

say "marker objects"
k delete configmap "$before" --ignore-not-found >/dev/null || true
k create configmap "$before" --from-literal=when=before >/dev/null

say "snapshot"
etcdctl_node "$node" snapshot save /var/lib/etcd/lab-snapshot.db
docker exec "$node" cp /var/lib/etcd/lab-snapshot.db "$snap"
docker exec "$node" rm -f /var/lib/etcd/lab-snapshot.db

k create configmap "$after" --from-literal=when=after >/dev/null

tmp="$(mktemp)"
docker exec "$node" cat /etc/kubernetes/manifests/etcd.yaml >"$tmp"
# shellcheck disable=SC2046
eval "$(python3 "$LAB" manifest-fields "$tmp")"
rm -f "$tmp"
[[ -n "$etcd_name" && -n "$etcd_peer" && -n "$etcd_image" ]] || die "could not parse etcd name, peer URL, or image"

say "stop kube-apiserver and etcd"
docker exec "$node" mkdir -p "$hold"
docker exec "$node" sh -c "mv /etc/kubernetes/manifests/kube-apiserver.yaml ${hold}/ 2>/dev/null || true"
docker exec "$node" sh -c "mv /etc/kubernetes/manifests/etcd.yaml ${hold}/"
for _ in $(seq 1 60); do
  if ! etcd_cid "$node" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
etcd_cid "$node" >/dev/null 2>&1 && die "etcd container is still running"

rolled=0
rollback() {
  [[ "$rolled" == "1" ]] && return
  rolled=1
  echo "rollback: put the previous data dir and manifests back" >&2
  docker exec "$node" sh -c "
    if [ -d /var/lib/etcd.before-restore ]; then
      rm -rf /var/lib/etcd
      mv /var/lib/etcd.before-restore /var/lib/etcd
    fi
    mv ${hold}/*.yaml /etc/kubernetes/manifests/ 2>/dev/null || true
  " || true
}

say "replace data dir from snapshot"
docker exec "$node" sh -c 'rm -rf /var/lib/etcd.before-restore /var/lib/etcd-restore; mv /var/lib/etcd /var/lib/etcd.before-restore; mkdir -p /var/lib/etcd-restore'
restore_with() {
  local bin="$1" id="$2"
  shift 2
  # Passing the binary as the process args replaces the image entrypoint.
  # This ctr build has no --entrypoint flag.
  docker exec "$node" ctr -n k8s.io run --rm \
    --mount "type=bind,src=${snap},dst=${snap},options=rbind:ro" \
    --mount "type=bind,src=/var/lib/etcd-restore,dst=/var/lib/etcd-restore,options=rbind:rw" \
    "$etcd_image" "$id" \
    "$bin" snapshot restore "$snap" \
    --data-dir=/var/lib/etcd-restore \
    --name="$etcd_name" \
    --initial-cluster="${etcd_name}=${etcd_peer}" \
    --initial-advertise-peer-urls="$etcd_peer" \
    ${etcd_token:+--initial-cluster-token="$etcd_token"}
}

if ! restore_with /usr/local/bin/etcdutl etcdlabrestore1; then
  echo "etcdutl restore failed; trying etcdctl snapshot restore" >&2
  if ! restore_with /usr/local/bin/etcdctl etcdlabrestore2; then
    rollback
    die "snapshot restore command failed"
  fi
fi

docker exec "$node" sh -c 'rm -rf /var/lib/etcd; mv /var/lib/etcd-restore /var/lib/etcd'
say "start control plane"
docker exec "$node" sh -c "mv ${hold}/*.yaml /etc/kubernetes/manifests/"

say "wait for API"
ok=0
for _ in $(seq 1 90); do
  if k get configmap "$before" >/dev/null 2>&1; then
    ok=1
    break
  fi
  sleep 2
done
[[ "$ok" == "1" ]] || {
  rollback
  die "API did not return the pre-snapshot ConfigMap"
}

if k get configmap "$after" >/dev/null 2>&1; then
  echo "FAIL  ${after} still exists; restore did not roll the keyspace back"
  exit 1
fi
echo "PASS  ${before} survived and ${after} is gone"
k delete configmap "$before" --ignore-not-found >/dev/null || true
docker exec "$node" rm -rf /var/lib/etcd.before-restore "$snap" || true
rolled=1
