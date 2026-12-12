# etcd extremes on Kubernetes

A kind lab and an operator's map of etcd limits: one object that is too big, a database file that is too big, fragmentation, snapshots, and what Kine and the managed platforms do instead.

The scripts talk only to a kind cluster named `etcd-lab`. They edit that cluster's etcd static pod and, in the quota run, they make the API read-only for a minute. They do not use your current kubectl context.

```bash
make bootstrap
make inspect
make objects
make defrag
make defrag-schedule   # CronJob on the kind cluster only; not part of make all
make snapshot
make quota-warning
make quota-alarm
make kine
CONFIRM=restore make restore   # stops etcd on the kind node
make teardown
```

`make all` runs everything except restore. Needs Docker, kind, and Python 3.9 or newer. kind v0.31 starts Kubernetes 1.35; if `kubectl` on `PATH` is older, the scripts download v1.35.0 into `.tools/` and use that. The Python 3.7 binary at `/usr/local/bin/python3` is skipped when it cannot start.

`01-inspect.sh` prints the etcd version kind actually started. The numbers below are from etcd 3.6–3.8 and Kubernetes v1.37 docs, checked December 2026. Re-read the versioned pages for the release you run.

## Answers

### An object bigger than the max

Three limits apply to different layers. The [object-size experiment](experiments/02-object-size.sh) submits both sides of each boundary and prints the live error.

| What you send | Ceiling | What you get |
| --- | --- | --- |
| ConfigMap or Secret data | 1 MiB (1048576 bytes) is accepted; 1 MiB + 1 (1048577) is not (`MaxSecretSize`) | API error `Too long: may not be more than 1048576 bytes` |
| Annotations on any object | 256 KiB (262144 bytes) for the whole annotation map is accepted; 256 KiB + 1 (262145) is not | `metadata.annotations: Too long: may not be more than 262144 bytes` |
| `kubectl apply` of an object over 256 KiB | the same annotation budget | apply stores the object in `kubectl.kubernetes.io/last-applied-configuration`, so a 300 KiB ConfigMap that `kubectl create` accepts is rejected |
| Custom resource whose stored form exceeds etcd's request limit | 1.5 MiB (`--max-request-bytes` default 1572864) | `etcdserver: request is too large` |
| Stored request bigger than the etcd client's send cap | 2 MiB (2097152 bytes, etcd client default max send) | `trying to send message larger than max (... vs. 2097152)` |
| HTTP body of a write | 3 MiB (3145728 bytes, `MaxRequestBodyBytes`) | `Request entity too large: limit is 3145728` |

Measured on the kind cluster this repo started (Kubernetes 1.35.0, etcd 3.6.6): a custom resource with a 1400 KiB string was stored, 1600 KiB returned `etcdserver: request is too large`, a 2 MiB string hit the 2 MiB (2097152-byte) client send cap, and a body over 3 MiB (3145728 bytes) returned 413. ConfigMap and Secret errors fire before any of those. Protobuf does not shrink an opaque string, so the JSON size and the etcd request size stay close. `make objects` prints the live errors.

Raising `--max-request-bytes` does not raise the ConfigMap and Secret check, and it does not raise the 3 MiB body limit. Large objects make lists and watches expensive. Upstream's guidance is to keep values small and put bulk data in a volume.

### How to tell that defrag is required

Compaction drops old revisions. It does not shrink the file. Defrag rewrites the file and gives the free pages back to the filesystem.

Compare the file with the live data:

```bash
etcdctl endpoint status -w table
```

On etcd 3.4 and later the JSON fields are `dbSize` and `dbSizeInUse`. etcd 3.6's table also prints `IN USE`, `PERCENTAGE NOT IN USE`, and `QUOTA` (the quota column is decimal GB, so the 2 GiB default renders as `2.1 GB`; the metric is the exact byte count `2147483648`). The same numbers are scraped from each member:

```text
etcd_mvcc_db_total_size_in_bytes
etcd_mvcc_db_total_size_in_use_in_bytes
```

```text
(etcd_mvcc_db_total_size_in_bytes - etcd_mvcc_db_total_size_in_use_in_bytes)
```

That difference is fragmented space. It still counts against the quota, because the quota checks backend file size (`backend.Size()`), not the in-use size.

OpenShift's operator defrags a member when fragmentation is at least 100 MiB and at least 45% of the file, one member at a time. kubeadm does not. The same thresholds are the rule in the [CronJob sample](experiments/manifests/etcd-defrag-cronjob.yaml). `make defrag` is the one-shot lab. `make defrag-schedule` installs that CronJob on the kind cluster only, and it is not part of `make all`.

### How to raise the 2 GiB default

`--quota-backend-bytes=0` means 2 GiB (`2147483648`). Set the flag and restart that member. In an HA cluster, restart one member at a time.

```yaml
# kubeadm v1beta4
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
etcd:
  local:
    extraArgs:
      - name: quota-backend-bytes
        value: "8589934592"   # 8 GiB
```

kind has no quota field. `experiments/05-quota-warning.sh` writes the flag into `/etc/kubernetes/manifests/etcd.yaml` inside the node and waits for kubelet to restart the static pod. A hand edit of that file is lost on the next `kubeadm upgrade` unless the same value is in the `kubeadm-config` ConfigMap or a kubeadm patch.

k3s passes the same flag with `--etcd-arg=quota-backend-bytes=8589934592` (8 GiB) when it is running embedded etcd. OpenShift uses a different knob: `oc patch etcd/cluster --type=merge -p '{"spec":{"backendQuotaGiB":16}}'`. Allowed values are integers 8 through 32, the default is 8, and the value cannot be decreased.

AKS, GKE, and EKS do not give you this flag.

If a `NOSPACE` alarm is already firing, a larger quota does not clear it. Writes stay disabled until `etcdctl alarm disarm`. `make quota-alarm` shows that.

A negative quota disables the check (`passthroughQuota` in etcd's `quota.go`). That removes the safety alarm. The disk can fill, which is a worse failure than `NOSPACE`.

### More than 2 GiB, and more than 8 GiB

Those are the same alarm at different thresholds.

| | 2 GiB | 8 GiB | Above 8 GiB |
| --- | --- | --- | --- |
| What it is | Default quota when the flag is 0 | Suggested maximum (`MaxQuotaBytes`) | A quota etcd will still enforce |
| Startup | info log, default quota | info log, no "exceeds" warning | warn: `quota exceeds the maximum value` |
| When the file crosses it | cluster-wide `NOSPACE` | same | same, at the number you set |
| Write error | `etcdserver: mvcc: database space exceeded` | same | same |
| Reads and deletes | still served | still served | still served |

There is no second hard stop at 8 GiB. The 8 GiB figure is a performance suggestion: bbolt memory-maps the file, so plan on at least as much RAM as the quota; snapshots, defrag, and member catch-up get slower as the file grows. etcd maintainers have said the bolt file itself is not what makes 8 GiB special; snapshot transfer to a slow follower is the open concern. OpenShift allows 8–32 GiB and documents a 1 GiB defrag taking on the order of a minute on a slow disk, because the member serves nothing while defrag rewrites the file.

Filling the disk is a different failure. `NOSPACE` is a controlled maintenance mode. A full filesystem is an I/O error and can corrupt a member.

The lab does not write 2 GiB. `make quota-alarm` sets the quota a few MiB above the live file and fills it with 200000-byte values (~195 KiB), which is the same code path.

### Backup, snapshot, restore, defrag

```bash
etcdctl snapshot save snap.db          # online, consistent, one member is enough
etcdutl snapshot status snap.db        # etcdctl snapshot status still works on older binaries
etcdctl compact <revision>             # cluster-wide, once
etcdctl defrag                         # one member, blocking, not replicated
etcdctl alarm disarm                   # after the file is under the quota
etcdutl snapshot restore snap.db ...   # offline, builds a new data dir
```

A snapshot is the keyspace only. It does not include node disks, PersistentVolume contents, or the PKI. Restore gives every object back at that revision, including objects you deleted after the snapshot. Details in [backup and restore](docs/04-backup-restore.md). `make snapshot` saves `out/lab-snapshot.db`. `CONFIRM=restore make restore` rolls this kind node back and checks the result with two ConfigMaps.

## Doc map

| Doc | What it covers |
| --- | --- |
| [How Kubernetes uses etcd](docs/01-architecture.md) | write path, key layout, MVCC, what is not in etcd |
| [Object size and quota](docs/02-size-and-quota.md) | the ceilings above, raising the quota, workload impact of `NOSPACE` |
| [Compaction and defrag](docs/03-defrag.md) | when the file lies about usage, procedure, the CronJob, hazards |
| [Backup and restore](docs/04-backup-restore.md) | snapshot, restore, what you still need Velero for |
| [Scale](docs/05-scale.md) | hardware, 5,000-node envelope, events etcd, churn |
| [Kine and other datastores](docs/06-kine.md) | SQLite, SQL, NATS, dqlite |
| [Platforms](docs/07-platforms.md) | kubeadm, kind, OpenShift, Rancher, k3s, RKE2, Talos, k0s, AKS, GKE, EKS |
| [Reading list](docs/08-reading-list.md) | docs, talks, blogs, source |

## Cluster name

`CLUSTER_NAME` defaults to `etcd-lab`. `TOPOLOGY=ha make bootstrap` starts three control-plane nodes. The quota, warning, and restore scripts are written for one member; defrag and inspect work on the primary node and print the member list so you can repeat defrag per member.
