# How platforms run etcd

"The" Kubernetes etcd is three (or one) members, a 2 GiB quota, apiserver compaction every 5 minutes, and an operator who snapshots and defrags. Distributions keep the API and change who is allowed to touch the members.

| Platform | Store | Who can run etcdctl | Quota you can set | Defrag | Backup you can invoke |
| --- | --- | --- | --- | --- | --- |
| kubeadm | stacked or external etcd | you | `--quota-backend-bytes` | you; [CronJob sample](../experiments/manifests/etcd-defrag-cronjob.yaml) | `etcdctl snapshot save` |
| kind / k3d / minikube (kubeadm) | usually one stacked member | you, via the node container | same, by editing the manifest | you | same |
| OpenShift | etcd static pods, `cluster-etcd-operator` | `oc rsh` into the etcd pod | `backendQuotaGiB` 8–32, default 8, increase only | automatic, plus manual | `cluster-backup.sh` on one control-plane host |
| k3s | SQLite via Kine, or embedded etcd, or external SQL/etcd | you, on the server | `--etcd-arg` when using etcd | you, if using etcd | distro snapshot / DB backup |
| RKE2 | embedded etcd by default; SQLite experimental | you | etcd args in the server config | you | `rke2 etcd-snapshot`, S3, cron |
| Rancher | the downstream cluster's store (usually RKE2 etcd or k3s) | on the node, or via Rancher for snapshots | downstream's flags | downstream | snapshot schedule and S3 in the cluster spec |
| Talos | etcd | `talosctl etcd`, no SSH required | machine config | `talosctl` maintenance commands | `talosctl etcd snapshot` |
| k0s | Kine/SQLite by default, or etcd | you, on the controller | etcd config when selected | depends on the backend | `k0s backup` (PKI + datastore) |
| MicroK8s | dqlite | not etcd | n/a | n/a | MicroK8s backup |
| AKS | provider-managed etcd or compatible store | Microsoft | no | Microsoft | automatic every 30 min, not downloadable, no on-demand restore |
| GKE | provider-managed etcd | Google | no | Google | Backup for GKE is an API/volume backup, not your etcd file |
| EKS | provider-managed etcd | AWS | no | AWS | provider-internal; your tool is an API backup |

## kubeadm and kind

Stacked etcd is a static pod, `hostNetwork: true`, data in `/var/lib/etcd`, certs in `/etc/kubernetes/pki/etcd`. Metrics on `127.0.0.1:2381`. This lab's scripts use `crictl exec` so they still reach etcd when the API server cannot write.

External etcd is the other kubeadm mode: the apiserver gets `--etcd-servers`, and etcd upgrades are no longer tied to `kubeadm upgrade`. The quota, defrag, and snapshot commands are the same. You just run them on the etcd hosts instead of inside a static pod. Periodic defrag is a CronJob either way. etcd has no timer flag for it, and kubeadm has no operator field. The stacked sample mounts the control-plane PKI and talks to `127.0.0.1:2379`; external etcd uses the same image with certs from a Secret and the etcd endpoints. Details in [compaction and defrag](03-defrag.md#on-a-schedule).

kind adds a nested container. `docker exec <node> crictl ...` is the path. Deleting the kind cluster deletes the only copy of the data unless you copied a snapshot to `out/`.

## OpenShift

Docs: [OpenShift etcd (4.22)](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html-single/etcd/index).

The operator owns the static pods. Compaction is still the apiserver's 5-minute compaction. Defrag is the operator's job: 100 MiB and 45% fragmentation, one member at a time, leader last. A defrag can drop leader election for a controller; OpenShift documents that as a restart of that controller, not as data loss.

Quota:

```bash
oc patch etcd/cluster --type=merge -p '{"spec":{"backendQuotaGiB":16}}'
```

Values below 8 and above 32 are rejected. Decreasing is rejected. The default of 8 GiB is already the upstream suggested maximum, which is why an OpenShift cluster is born at the top of etcd's recommendation and can be moved further with the costs in [scale](05-scale.md).

Useful PromQL from the OpenShift docs and the `etcdDatabaseQuotaLowSpace` runbook (fires when the file exceeds 85% of the quota):

```text
(etcd_mvcc_db_total_size_in_bytes / etcd_server_quota_backend_bytes) * 100
(etcd_mvcc_db_total_size_in_bytes - etcd_mvcc_db_total_size_in_use_in_bytes) / 1024 / 1024
```

Backup is a script on a control-plane host, run once (the members are replicas, so one snapshot is the cluster):

```bash
/usr/local/bin/cluster-backup.sh /home/core/backup
```

It bundles the etcd snapshot and the certificates. There is also a cluster backup operator for recurring jobs. Restore is a documented disaster procedure, not `etcdctl` typed from a laptop.

Encryption at rest is a separate OpenShift API (`AES-CBC` and `AES-GCM` providers). It wraps values in etcd. It is not a backup.

## Rancher, k3s, and RKE2

k3s datastore options are documented at [docs.k3s.io/datastore](https://docs.k3s.io/datastore): SQLite by default, embedded etcd for HA, or an external etcd / MySQL / MariaDB / Postgres through Kine.

RKE2's default is embedded etcd, one member per server, which is the HA path. Embedded SQLite is experimental and single-server ([RKE2 embedded datastore](https://docs.rke2.io/datastore/embedded)).

RKE2 snapshots ([backup and restore](https://docs.rke2.io/datastore/backup_restore)):

- on by default, cron `0 */12 * * *`, five snapshots kept on each server
- on-demand: `rke2 etcd-snapshot save`
- list / prune / delete subcommands
- S3 (or S3-compatible) with retention, optional compression
- restore is a server restart with the snapshot path (`--cluster-reset` and the restore path from that doc)

Those snapshots exist for embedded etcd. A Kine/SQLite cluster is backed up as a database file, and RKE2's snapshot page points that case at the experimental datastore docs.

Rancher's cluster UI and provisioning spec set these RKE2/k3s snapshot fields (schedule, retention, S3) so you are not hand-editing every server. The bytes are still etcd snapshots of the downstream cluster, stored on the nodes and optionally in the bucket you configured.

## Talos and k0s

Talos runs etcd as part of the control plane and exposes it through the Talos API. `talosctl etcd snapshot` writes a snapshot without SSH. Maintenance (members, defrag, alarms) is under `talosctl etcd`. Check `talosctl etcd --help` on the version you run before scripting subcommands. [talos-backup](https://github.com/siderolabs/talos-backup) is a small in-cluster CronJob that snapshots, compresses, encrypts, and uploads to S3; the machine config has to allow that pod to call the etcd backup role.

k0s defaults to Kine/SQLite and can use etcd. `k0s backup` on a controller writes a tar that includes PKI, the etcd snapshot or the Kine database, `k0s.yaml`, and local manifests. It does not include PersistentVolumes. `k0s restore` consumes that archive. Docs: [k0s backup](https://docs.k0sproject.io/stable/backup/). The GitHub copy is [docs/backup.md](https://github.com/k0sproject/k0s/blob/main/docs/backup.md).

## AKS, GKE, EKS

You do not get a shell, a certificate, or `etcdctl`. Quota, compaction, defrag, and member replacement are the provider's control-plane job. You see the symptoms as API latency, `429` / `500`, and support tickets.

AKS states this in the [support policies](https://learn.microsoft.com/en-us/azure/aks/support-policies): Microsoft operates the control plane, including etcd (or a compatible store). Automated backups of etcd run every 30 minutes for Microsoft's disaster recovery. Those backups are not available to you. On-demand rollback is not a customer feature. Your backup product is AKS Backup (cluster state through the API, and Azure disk volumes), described in the [AKS backup architecture guide](https://learn.microsoft.com/en-us/azure/architecture/operator-guides/aks/aks-backup-and-recovery).

GKE runs etcd for you. The public guidance for large GKE clusters is about node pools, API load, and QPS, not `--quota-backend-bytes`. [Backup for GKE](https://cloud.google.com/kubernetes-engine/docs/add-on/backup-for-gke) copies Kubernetes resources and persistent disks, with its own quotas (for example tens of thousands of resources per GroupKind per operation). It is not an etcd snapshot download. How Google thinks about the datastore shows up in SIG-etcd talks from GKE engineers (Marek Siarkowicz, reading list), which is operator experience, not a customer API.

EKS is the same split. The "Tales from on-Call" talk is the EKS etcd team describing OOM, quota, revision divergence, and defrag timeouts on the fleet they run. Customers do not perform those steps. Customer disaster recovery is an API-level backup (Velero or the AWS backup integration for Kubernetes resources), plus volume snapshots.

On all three, a `Request entity too large` or a stuck controller still means the object is too big for the apiserver and for etcd. You fix the object. You cannot raise the etcd request limit, and you cannot defrag the member yourself.

## What to copy from them

- From OpenShift: alert on file/quota and on the fragmentation gap, defrag one member at a time, leader last, and do not decrease the quota casually.
- From RKE2 and AKS: snapshot on a schedule without a human, keep copies off the node, and test restore.
- From the managed clouds: if you cannot see etcd, practice API backup, and keep objects small so you never depend on a provider-side defrag to save a single oversized CRD.
- From k3s: SQLite is a different failure mode (compaction queries and WAL growth), so do not apply bbolt runbooks to a Kine node.
