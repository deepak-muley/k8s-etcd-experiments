#!/usr/bin/env bash
# Run Kine (etcd API on SQLite) and probe which maintenance RPCs exist.
# This does not modify the kind cluster.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

require_cmd docker python3
docker info >/dev/null 2>&1 || die "docker is not running"

KINE_IMAGE="${KINE_IMAGE:-rancher/kine:latest}"
ETCD_IMAGE="${ETCD_IMAGE:-registry.k8s.io/etcd:3.5.21-0}"
net="etcd-lab-kine"
cname="etcd-lab-kine"

cleanup() {
  docker rm -f "$cname" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker rm -f "$cname" >/dev/null 2>&1 || true
docker network rm "$net" >/dev/null 2>&1 || true
docker network create "$net" >/dev/null

say "start ${KINE_IMAGE}"
docker run -d --name "$cname" --network "$net" --network-alias kine "$KINE_IMAGE" >/dev/null

# Kine binds 127.0.0.1 inside its container. Share that network namespace
# so etcdctl hits the listener; a Docker network alias would not.
ready=0
for _ in $(seq 1 40); do
  if docker run --rm --network "container:${cname}" --entrypoint etcdctl "$ETCD_IMAGE" \
    --endpoints="http://127.0.0.1:2379" endpoint status >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 1
done
if [[ "$ready" != "1" ]]; then
  docker logs "$cname" || true
  die "kine did not become reachable"
fi

kinectl() {
  docker run --rm --network "container:${cname}" --entrypoint etcdctl "$ETCD_IMAGE" \
    --endpoints="http://127.0.0.1:2379" "$@"
}

probe() {
  local title="$1"
  shift
  say "$title"
  if out="$("$@" 2>&1)"; then
    printf '%s\n' "$out"
  else
    printf 'RPC FAILED\n%s\n' "$out"
  fi
}

probe "endpoint status" kinectl endpoint status -w table
probe "member list" kinectl member list -w table
probe "put/get" kinectl put /lab/kine hello
probe "get" kinectl get /lab/kine
probe "compact" kinectl compact 1
probe "alarm list" kinectl alarm list
probe "defrag" kinectl defrag
probe "snapshot save" kinectl snapshot save /tmp/kine.snap

say "kine logs (startup datastore)"
docker logs "$cname" 2>&1 | tail -n 40

echo
echo "Kine serves the etcd v3 calls kube-apiserver needs (KV, txn, watch, lease grant, compact, status)."
echo "Defrag, snapshots, and NOSPACE are etcd/bbolt behavior. A failed RPC above is the difference."
echo "SQLite disk growth is reclaimed with VACUUM, not etcdctl defrag."
