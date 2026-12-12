# Compaction and defragmentation

Compaction throws away old revisions. Defrag gives the disk back.

```mermaid
flowchart TD
  writes[updates of the same keys] --> history[history in the bbolt file]
  history --> compact[compact to a revision]
  compact --> holes[in-use drops, file size stays]
  holes --> defrag[defrag this member]
  defrag --> small[file size falls toward in-use]
```

`make defrag` writes several revisions of `/lab/defrag/*`, deletes them, compacts to the current revision, prints both sizes, defrags, and prints them again. The line you want is `after-compact`: gap high, file unchanged, then `after-defrag`: file smaller.

## When to defrag

Defrag when the gap is large enough that you care about the quota or the disk.

```text
etcd_mvcc_db_total_size_in_bytes - etcd_mvcc_db_total_size_in_use_in_bytes
```

OpenShift's controller (source: `cluster-etcd-operator` `pkg/operator/defragcontroller`) waits until all of these are true, then defrags one member:

- fragmented bytes at least 100 MiB
- fragmentation at least 45% of the file
- not disabled by the `etcd-disable-defrag` ConfigMap

OpenShift also documents manual defrag when Prometheus says usage stayed above half the quota for 10 minutes, or when in-use stayed under half the file for 10 minutes. Those are OpenShift alert rules, not upstream etcd defaults. Upstream has no defrag controller. You schedule it, or you only defrag when the gap threatens the quota.

A small gap is normal. Defrag rewrites the whole file and blocks the member. Doing it every hour on a 200 MiB file with a 5 MiB gap buys nothing and adds latency.

## How

Compaction once per cluster:

```bash
rev=$(etcdctl endpoint status -w json | jq '.[0].Status.header.revision')
etcdctl compact "$rev"
```

Defrag per member, one at a time, leader last:

```bash
etcdctl defrag --endpoints=https://member:2379
# or, from a kubeadm static pod, etcdctl against https://127.0.0.1:2379
```

`etcdctl defrag --cluster` walks every member. On a large database that can defrag the leader while another member is still down. Prefer an explicit one-by-one loop with a pause. OpenShift's docs say to wait at least a minute between members so leases and elections settle. Their automatic path also waits about 10 seconds after a leader change.

Offline, with the member stopped:

```bash
etcdutl defrag --data-dir /var/lib/etcd
```

Defrag is not replicated. Each member has its own free pages.

## What it costs

The member does not serve reads or writes for the duration. Clients of that member time out. With three members, the cluster still has quorum if the other two are healthy. With one member (this kind lab, or a stacked single control plane), the API stalls until defrag returns.

Duration tracks file size and disk bandwidth. OpenShift's etcd guide gives a planning example: writing a 1 GiB database at 80 Mb/s on a 7200 RPM disk is on the order of a minute and a half, and online defrag takes at least that long because it rewrites the file. On a large file, defrag can exceed client timeouts. The EKS on-call talk (reading list) covers defrag timeouts at fleet scale.

The 2023 etcd blog records a known hazard: a crash in the middle of an online defrag (`etcdctl` or the clientv3 API) has caused data inconsistency. Take a snapshot first. Defrag one member. If you can stop the member, `etcdutl defrag --data-dir` avoids the online path.

## Compaction policy

Two compactors exist. Pick one owner so they do not fight, and so you know who saves you during an incident.

| Compactor | Flag | Default in kubeadm |
| --- | --- | --- |
| kube-apiserver | `--etcd-compaction-interval=5m` | on. Keeps roughly one interval of history. If the compactor fails over, the gap can stretch toward two intervals. |
| etcd | `--auto-compaction-mode=periodic` and `--auto-compaction-retention=1h` (or `revision`) | off, unless you set it |

The apiserver compactor is why a busy cluster does not grow forever from Pod status updates. It is also why `NOSPACE` can get stuck: compaction from the apiserver needs a successful write.

etcd's own periodic mode keeps a time window (the docs suggest `1h` or `30m` for keys that change constantly, and longer for quiet clusters). Revision mode keeps a fixed number of revisions (`--auto-compaction-mode=revision --auto-compaction-retention=1000` compacts to `latest-1000` about every 5 minutes).

Marek Siarkowicz's "Secrets of Running Etcd" talk argues for letting etcd compact and setting the apiserver interval to `0`, because the apiserver's coordination write is wasted overhead and it deadlocks once the quota is exhausted. Many production kubeadm clusters leave the apiserver default in place and never set etcd auto-compaction. Both can be correct. What is not correct is assuming compaction reclaimed disk. It never does. Check `dbSize` against `dbSizeInUse` after it runs.

## After defrag

`dbSize` should move down toward `dbSizeInUse`. If both are still near the quota, the live keyspace is the problem: too many objects, or objects that are individually legal and huge in aggregate. Find the heavy prefixes (`/registry/events`, `/registry/leases`, a chatty CRD) before you only raise the quota.
