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

OpenShift also documents manual defrag when Prometheus says usage stayed above half the quota for 10 minutes, or when in-use stayed under half the file for 10 minutes. Those are OpenShift alert rules, not upstream etcd defaults. kubeadm does not defrag on its own. The [schedule](#on-a-schedule) below is the in-cluster replacement for typing `etcdctl defrag`. Defrag when the gap threatens the quota, and otherwise leave the member alone.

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

## On a schedule

etcd will not defrag on a timer. `--auto-compaction-mode` and `--auto-compaction-retention` only drop revisions. The one server flag that defrags is `--bootstrap-defrag-threshold-megabytes`: when the process starts, if a defrag would free at least that many megabytes, etcd defrags before it serves traffic. `0` leaves the flag off. A restart or an upgrade can use it. A member that stays up never hits it. Maintainers have declined an `--auto-defrag` interval ([etcd#20115](https://github.com/etcd-io/etcd/issues/20115)); a defrag blocks the member, so it stays an operation you schedule.

There is no etcd-io operator, and the archived CoreOS etcd-operator does not attach to kubeadm static pods. A flag exists only when some other operator already owns the etcd process:

| Who runs etcd | What you set |
| --- | --- |
| kubeadm, kind, stacked or external | A CronJob. Kubernetes documents [etcd-defrag](https://github.com/ahrtr/etcd-defrag) (Benjamin Wang) for this. Sample: [etcd-defrag-cronjob.yaml](../experiments/manifests/etcd-defrag-cronjob.yaml). `make defrag-schedule` applies it to the kind cluster named `etcd-lab` only. |
| OpenShift `cluster-etcd-operator` | Already on for HA topologies. Thresholds are 100 MiB and 45%, one member at a time, leader last. Disable with the `etcd-disable-defrag` ConfigMap. There is no cron field. |
| Gardener etcd-druid | `spec.etcd.defragmentationSchedule` (standard cron) on the `Etcd` object. Optional `spec.etcd.etcdDefragTimeout`. The sidecar skips the run when the file and the free space are both under its thresholds, and it waits until every member is healthy. |
| k0smotron | `spec.etcd.defragJob.enabled` (off by default). `schedule` defaults to `0 12 * * *`, `rule` defaults to etcd-defrag's quota-or-200MiB expression. The job is etcd-defrag. |
| Bitnami etcd chart | `defrag.enabled` (off by default) creates a CronJob, `defrag.cronjob.schedule` default `0 0 * * *`, and the container runs `etcdctl defrag`. There is no fragmentation rule unless you override the args. |
| Talos | `talosctl -n <node> etcd defrag`, one node at a time. Talos has no machine-config schedule; maintainers closed that request ([talos#12683](https://github.com/siderolabs/talos/issues/12683)) because a node should not block itself on a timer. |
| AKS, GKE, EKS | The provider. You cannot add the CronJob. |

The kubeadm sample is one CronJob for the whole cluster, weekdays at 09:14. It uses `ghcr.io/ahrtr/etcd-defrag:v0.49.0` (released 9 Dec 2026). The CronJob file inside that tag still says `v0.18.0`; pin the release you pulled. etcd-defrag 0.49 supports etcd 3.4 through 3.7.

```bash
kubectl apply -f experiments/manifests/etcd-defrag-cronjob.yaml
kubectl create job --from=cronjob/etcd-defrag -n kube-system etcd-defrag-once
kubectl logs -n kube-system job/etcd-defrag-once
```

`make defrag` is still the lab proof: it builds a gap and defrags immediately. The CronJob's rule skips a member unless free space is at least 100 MiB and at least 45% of the file, the same pair OpenShift uses. A skip logs `Evaluation result is false` and exits 0. Checked on this lab's etcd 3.6.6: an 8.4 MB file that was 88% free (about 7 MB of gap) took that path. The percentage was high and the gap was still too small to rewrite the member for.

The rule published with etcd-defrag is `dbQuotaUsage > 0.8 || dbSize - dbSizeInUse > 200*1024*1024`. The OR fires when the file is mostly live data (defrag cannot shrink that) and when free space crosses 200 MiB on a file that is otherwise fine. The sample requires both halves. `dbSize`, `dbSizeInUse`, `dbSizeFree`, `dbQuota`, and `dbQuotaUsage` are the variables the tool evaluates. If a rule reads `dbQuota` or `dbQuotaUsage`, set `--etcd-storage-quota-bytes` to the same integer as `--quota-backend-bytes`. The sample rule does not read the quota, so that flag stays at the tool's 2 GiB default and still does the right thing on an 8 GiB quota.

Four other choices differ from the upstream manifest, for the reasons in this doc:

- `--command-timeout=10m`. The tool default is 30s. The client then gives up while the member is still rewriting the file, and a restarted Job can issue a second defrag on top of the first. `backoffLimit: 0` and `restartPolicy: Never` so a timeout is not retried. Raise the timeout with the file size; the active deadline on the Job is 45 minutes.
- `--cluster` plus the tool's own ordering, which puts the leader last. `--move-leader` transfers leadership before the leader is defragged (a no-op when the cluster has one member). `--wait-between-defrags=1m` is the pause OpenShift documents between members. `concurrencyPolicy: Forbid` so a slow run is not overlapped by the next morning. `--cluster` then dials each member's advertised client URL. On this lab that was `https://172.31.0.9:2379`, so the control-plane node must be able to open those addresses, not only `127.0.0.1`.
- `--compaction=true`, the tool default. It compacts once to the current revision before it evaluates the rule, then defrags members that match. A run that skips defrag has still moved the compaction revision to head. That is the same order as `make defrag`. `--etcd-compaction-interval` on the apiserver stays the retention policy.
- Host path mounts of `ca.crt`, `apiserver-etcd-client.crt`, and `apiserver-etcd-client.key`, `hostNetwork: true`, and a `node-role.kubernetes.io/control-plane` node. Those files are mode 600, so the container runs as root. It does not need a ServiceAccount token. This reaches stacked etcd at `https://127.0.0.1:2379`, including the kind node in this lab. Point `--endpoints` at a voting member. A learner endpoint is the wrong place to discover the cluster from. Clusters that still use the `master` label need that key on the affinity and the toleration.

External etcd is the same image and the same flags, with the client certs from a Secret and the endpoints of the etcd hosts. Drop `hostNetwork` when `127.0.0.1` is not a member.

On a single control plane the CronJob still runs, and the API stalls until that member returns. OpenShift refuses its controller unless the topology is HA. For one member, run defrag in a window you are watching, or leave the CronJob off.

`--auto-disalarm` is left off. The tool can clear a `NOSPACE` alarm after a successful defrag when every member's file is under `--etcd-storage-quota-bytes` times `--disalarm-threshold` (default 0.9). A wrong quota disarms too early, or never. Disarm by hand after `endpoint status` shows every member under the real quota, which is what `make quota-alarm` walks through.

The CronJob does not take a snapshot. Keep the snapshot schedule on a different hour. A crash during an online defrag is the hazard in [What it costs](#what-it-costs).

A bootstrap defrag on kubeadm, in addition to the CronJob, is an extra arg on the static pod. It runs only when kubelet restarts etcd:

```yaml
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
etcd:
  local:
    extraArgs:
      - name: bootstrap-defrag-threshold-megabytes
        value: "100"
```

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
