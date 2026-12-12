#!/usr/bin/env bash
# Find which layer rejects an oversized object: API validation, 3 MiB body, or etcd 1.5 MiB.
# Writes fixtures under out/object-size and deletes the lab namespace and CRD when it finishes.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

ns="etcd-size-lab"
fix="$OUT/object-size"
rm -rf "$fix"
mkdir -p "$fix"

say "generating fixtures"
python3 - "$fix" <<'PY'
import json, os, sys
out = sys.argv[1]

def cm(name, total):
    key = "p"
    value = "a" * (total - len(key))
    body = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {"name": name, "namespace": "etcd-size-lab"},
        "data": {key: value},
    }
    path = os.path.join(out, name + ".json")
    with open(path, "w") as fh:
        json.dump(body, fh)
    return path

def secret(name, total):
    key = "p"
    value = "a" * (total - len(key))
    body = {
        "apiVersion": "v1",
        "kind": "Secret",
        "metadata": {"name": name, "namespace": "etcd-size-lab"},
        "type": "Opaque",
        "stringData": {key: value},
    }
    path = os.path.join(out, name + ".json")
    with open(path, "w") as fh:
        json.dump(body, fh)
    return path

def annotated(name, total):
    key = "etcdlab.io/blob"
    value = "b" * (total - len(key))
    body = {
        "apiVersion": "v1",
        "kind": "ConfigMap",
        "metadata": {
            "name": name,
            "namespace": "etcd-size-lab",
            "annotations": {key: value},
        },
        "data": {"ok": "1"},
    }
    path = os.path.join(out, name + ".json")
    with open(path, "w") as fh:
        json.dump(body, fh)
    return path

def blob(name, nbytes):
    body = {
        "apiVersion": "etcdlab.example.com/v1",
        "kind": "Blob",
        "metadata": {"name": name, "namespace": "etcd-size-lab"},
        "spec": {"payload": "c" * nbytes},
    }
    path = os.path.join(out, name + ".json")
    with open(path, "w") as fh:
        json.dump(body, fh)
    print(f"{name} payload_bytes={nbytes} file_bytes={os.path.getsize(path)}")
    return path

# 1 MiB = 1048576. API docs say Secret/ConfigMap data must stay under MaxSecretSize.
# Size the value itself. The 1 MiB check counts data bytes, and 1048576 is accepted.
cm("cm-300kib", 300 * 1024)
cm("cm-value-1048576", 1048576 + len("p"))
cm("cm-value-1048577", 1048577 + len("p"))
secret("secret-value-1048576", 1048576 + len("p"))
secret("secret-value-1048577", 1048577 + len("p"))
# Annotation budget is 256 KiB (262144 bytes) for the whole annotation map.
annotated("ann-at-256kib", 262144)
annotated("ann-over-256kib", 262145)
for name, n in [
    ("blob-512kib", 512 * 1024),
    ("blob-1mib", 1024 * 1024),
    ("blob-1400kib", 1400 * 1024),
    ("blob-1600kib", 1600 * 1024),
    ("blob-2mib", 2 * 1024 * 1024),
    ("blob-3mib", 3 * 1024 * 1024),
    ("blob-over-3mib", 3 * 1024 * 1024 + 65536),  # 3 MiB + 64 KiB, over MaxRequestBodyBytes
]:
    blob(name, n)
PY

say "namespace ${ns}"
k delete ns "$ns" --ignore-not-found --wait=true >/dev/null
k delete crd blobs.etcdlab.example.com --ignore-not-found --wait=true >/dev/null || true
k create ns "$ns" >/dev/null

submit_one() {
  local verb="$1" file="$2"
  local base err
  base="$(basename "$file" .json)"
  if err="$(k "$verb" -f "$file" 2>&1)"; then
    printf '%-7s %-24s %s\n' "$(echo "$verb" | tr '[:lower:]' '[:upper:]')" "$base" "$(printf '%s' "$err" | head -n 1)"
  else
    printf 'REJECT  %-7s %-24s\n' "$verb" "$base"
    printf '%s\n' "$err" | sed 's/^/        /'
  fi
  echo
}

say "kubectl apply stores the whole object in last-applied-configuration"
submit_one create "$fix/cm-300kib.json"
submit_one apply "$fix/cm-300kib.json"

say "ConfigMap and Secret API limits (kubectl create, no last-applied annotation)"
submit_one create "$fix/cm-value-1048576.json"
submit_one create "$fix/cm-value-1048577.json"
submit_one create "$fix/secret-value-1048576.json"
submit_one create "$fix/secret-value-1048577.json"

say "annotation size limit"
submit_one create "$fix/ann-at-256kib.json"
submit_one create "$fix/ann-over-256kib.json"

say "custom resource stored size versus etcd and the 3 MiB body limit"
cat >"$fix/crd.yaml" <<'EOF'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: blobs.etcdlab.example.com
spec:
  group: etcdlab.example.com
  scope: Namespaced
  names:
    plural: blobs
    singular: blob
    kind: Blob
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                payload:
                  type: string
EOF
k apply -f "$fix/crd.yaml" >/dev/null
k wait --for=condition=Established "crd/blobs.etcdlab.example.com" --timeout=90s

for f in blob-512kib blob-1mib blob-1400kib blob-1600kib blob-2mib blob-3mib blob-over-3mib; do
  submit_one create "$fix/${f}.json"
done

say "cleanup"
k delete ns "$ns" --wait=false >/dev/null || true
k delete crd blobs.etcdlab.example.com --wait=false >/dev/null || true
echo "fixtures left in ${fix} for inspection"
