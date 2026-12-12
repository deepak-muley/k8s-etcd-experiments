#!/usr/bin/env bash
# Shared helpers. Source from experiments/*.sh. Talks only to the named kind cluster.
set -euo pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$LIB_DIR/../.." && pwd)"
LAB="$LIB_DIR/lab.py"
CLUSTER_NAME="${CLUSTER_NAME:-etcd-lab}"
OUT="$ROOT/out"
TOOLS="$ROOT/.tools"
mkdir -p "$OUT"

say() { printf '\n== %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# /usr/local/bin/python3 on some machines is a broken Python 3.7. Prefer 3.9+.
LAB_PYTHON=""
_py_ok() { "$1" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1; }
if [[ -n "${PYTHON:-}" ]] && _py_ok "$PYTHON"; then
  LAB_PYTHON="$PYTHON"
else
  for _c in python3.13 python3.12 python3.11 python3.10 python3; do
    if command -v "$_c" >/dev/null 2>&1 && _py_ok "$_c"; then
      LAB_PYTHON="$(command -v "$_c")"
      break
    fi
  done
fi
[[ -n "$LAB_PYTHON" ]] || die "need Python 3.9+; the python3 on PATH did not run"
python3() { "$LAB_PYTHON" "$@"; }

# kind v0.31 starts Kubernetes 1.35. A kubectl older than 1.32 mis-handles that API.
_kubectl_minor() {
  "$1" version --client -o json 2>/dev/null | "$LAB_PYTHON" -c 'import json,sys
try:
    print(json.load(sys.stdin)["clientVersion"]["minor"].strip("+"))
except Exception:
    print(0)'
}

ensure_kubectl() {
  local minor dest url os arch
  dest="$TOOLS/kubectl"
  mkdir -p "$TOOLS"
  if [[ -x "$dest" ]]; then
    minor="$(_kubectl_minor "$dest" || echo 0)"
    if [[ "${minor:-0}" -ge 32 ]]; then
      LAB_KUBECTL="$dest"
      return
    fi
  fi
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  arch="$(uname -m)"
  case "$arch" in
    x86_64) arch=amd64 ;;
    arm64|aarch64) arch=arm64 ;;
  esac
  url="https://dl.k8s.io/release/v1.35.0/bin/${os}/${arch}/kubectl"
  say "downloading kubectl v1.35.0 into .tools (client on PATH is too old for kind 1.35)"
  curl -fsSL -o "$dest" "$url"
  chmod +x "$dest"
  LAB_KUBECTL="$dest"
}

if [[ -n "${KUBECTL:-}" && -x "${KUBECTL}" ]]; then
  LAB_KUBECTL="$KUBECTL"
else
  ensure_kubectl
fi

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing command: $cmd"
  done
}

k() {
  # Ignore ~/.kube/kuberc so a local alias file cannot change lab commands.
  command "$LAB_KUBECTL" --kuberc=/dev/null --context "kind-${CLUSTER_NAME}" "$@"
}

kind_nodes() {
  kind get nodes --name "$CLUSTER_NAME"
}

control_plane_nodes() {
  local node
  while IFS= read -r node; do
    [[ -z "$node" ]] && continue
    if docker exec "$node" test -f /etc/kubernetes/manifests/etcd.yaml; then
      printf '%s\n' "$node"
    fi
  done < <(kind_nodes)
}

primary_node() {
  local node
  node="$(control_plane_nodes | head -n 1)"
  [[ -n "$node" ]] || die "no kind control-plane node for cluster ${CLUSTER_NAME}"
  printf '%s\n' "$node"
}

require_kind_cluster() {
  require_cmd docker kind kubectl python3
  clusters="$(kind get clusters 2>/dev/null)" || die "kind get clusters failed"
  printf '%s\n' "$clusters" | grep -qx "$CLUSTER_NAME" || die "kind cluster ${CLUSTER_NAME} is not running; run experiments/00-bootstrap.sh"
  docker info >/dev/null 2>&1 || die "docker is not reachable"
  k get nodes >/dev/null
}

etcd_cid() {
  local node="$1" cid
  cid="$(docker exec "$node" crictl ps -q --name etcd --state Running 2>/dev/null | head -n 1 | tr -d '\r')"
  [[ -n "$cid" ]] || return 1
  printf '%s\n' "$cid"
}

# etcdctl inside the etcd container. Does not need the API server, so it still works under NOSPACE.
etcdctl_node() {
  local node="$1"
  shift
  local cid
  cid="$(etcd_cid "$node")" || die "etcd container is not running on ${node}"
  docker exec "$node" crictl exec "$cid" \
    etcdctl \
    --command-timeout=60s \
    --endpoints="https://127.0.0.1:2379" \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key \
    "$@"
}

etcdctl_node_stdin() {
  local node="$1"
  shift
  local cid
  cid="$(etcd_cid "$node")" || die "etcd container is not running on ${node}"
  docker exec -i "$node" crictl exec -i "$cid" \
    etcdctl \
    --command-timeout=60s \
    --endpoints="https://127.0.0.1:2379" \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key \
    "$@"
}

read_status() {
  local node="$1"
  # shellcheck disable=SC2046
  eval "$(etcdctl_node "$node" endpoint status -w json | python3 "$LAB" status)"
}

print_status() {
  local node="$1" label="$2"
  read_status "$node"
  printf '%-18s db=%s in_use=%s gap=%s frag=%s%% rev=%s version=%s errors=%s\n' \
    "$label" "$dbSize" "$dbSizeInUse" "$dbGap" "$fragPct" "$revision" "$version" "$errors"
}

live_quota() {
  local node="$1" cid
  cid="$(etcd_cid "$node")" || die "etcd container is not running on ${node}"
  docker exec "$node" crictl inspect "$cid" | python3 "$LAB" inspect-quota
}

set_quota() {
  local node="$1" quota="$2" tmp
  tmp="$(mktemp)"
  docker exec "$node" cat /etc/kubernetes/manifests/etcd.yaml >"$tmp"
  python3 "$LAB" manifest-quota "$tmp" "$quota"
  docker cp "$tmp" "$node:/etc/kubernetes/manifests/etcd.yaml" >/dev/null
  rm -f "$tmp"
}

wait_quota() {
  local node="$1" expect="$2"
  local i quota=""
  for i in $(seq 1 90); do
    if quota="$(live_quota "$node" 2>/dev/null || true)" && [[ "$quota" == "$expect" ]]; then
      # endpoint health is false while a NOSPACE alarm is set. status still answers.
      if etcdctl_node "$node" endpoint status >/dev/null 2>&1; then
        printf 'quota on %s is %s\n' "$node" "$quota"
        return 0
      fi
    fi
    sleep 2
  done
  die "timed out waiting for quota=${expect} on ${node} (last seen: ${quota:-unknown})"
}

metrics_grep() {
  local node="$1" pattern="$2"
  if docker exec "$node" sh -c 'command -v curl >/dev/null'; then
    docker exec "$node" curl -sf "http://127.0.0.1:2381/metrics" | grep -E "$pattern" || true
  else
    echo "(curl is not in the kind node; metrics port 2381 was not scraped)"
  fi
}
