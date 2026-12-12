#!/usr/bin/env bash
# Write many revisions, delete them, compact, and show that the file stays large until defrag.
# Keys live under /lab/defrag and are removed at the end. Compaction is cluster-wide and keeps
# the current revision, which is the same class of compaction the API server already does.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

node="$(primary_node)"
keys="${DEFRAG_KEYS:-8}"
revs="${DEFRAG_REVISIONS:-12}"
bytes="${DEFRAG_VALUE_BYTES:-262144}" # 256 KiB

cleanup() {
  etcdctl_node "$node" del /lab/defrag --prefix >/dev/null 2>&1 || true
}
trap cleanup EXIT

say "history writes: ${keys} keys x ${revs} revisions x ${bytes} bytes"
print_status "$node" "before"

payload="$(python3 -c "print('d'*${bytes}, end='')")"
# Prove stdin reaches etcdctl before spending time on the loop.
printf '%s' hi | etcdctl_node_stdin "$node" put /lab/defrag/probe >/dev/null
got="$(etcdctl_node "$node" get /lab/defrag/probe --print-value-only)"
[[ "$got" == "hi" ]] || die "etcdctl put did not read the value from stdin (got: ${got})"

k=0
while [[ "$k" -lt "$keys" ]]; do
  r=0
  while [[ "$r" -lt "$revs" ]]; do
    printf '%s' "$payload" | etcdctl_node_stdin "$node" put "/lab/defrag/k${k}" >/dev/null
    r=$((r + 1))
  done
  k=$((k + 1))
  printf '  wrote key %s/%s\n' "$k" "$keys"
done

print_status "$node" "after-writes"
etcdctl_node "$node" del /lab/defrag --prefix >/dev/null
print_status "$node" "after-delete"

read_status "$node"
say "compact to revision ${revision}"
etcdctl_node "$node" compact "$revision" || true
print_status "$node" "after-compact"
gap_before="$dbGap"
size_before="$dbSize"

say "defrag ${node} (blocks this member until it finishes)"
etcdctl_node "$node" defrag
print_status "$node" "after-defrag"

if [[ "$dbSize" -lt "$size_before" ]]; then
  echo "PASS  defrag shrank the db file from ${size_before} to ${dbSize} bytes (gap before defrag was ${gap_before})"
else
  echo "NOTE  db file did not shrink (${size_before} -> ${dbSize}). Gap before defrag was ${gap_before}."
  echo "      A small gap means the free pages were already too few for bbolt to return space."
fi

echo
echo "Defrag signal: db file (dbSize / etcd_mvcc_db_total_size_in_bytes) stays high after compaction,"
echo "while in-use (dbSizeInUse / etcd_mvcc_db_total_size_in_use_in_bytes) drops. The quota counts the file."
