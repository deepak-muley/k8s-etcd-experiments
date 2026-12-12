# Reading list

Versions move. When a page exists for a numbered release (etcd 3.5 versus 3.8, OpenShift 4.19 versus 4.22), read the one that matches the cluster. The links below were checked against the current upstream pages in December 2026.

## Official etcd

- [System limits](https://etcd.io/docs/v3.8/dev-guide/limit/) — 1.5 MiB request, 2 GiB default quota, 8 GiB suggested maximum.
- [Maintenance](https://etcd.io/docs/v3.8/op-guide/maintenance/) — compaction, defrag, space quota, snapshots. Includes the 16 MiB quota example used as the pattern for this lab's alarm experiment.
- [FAQ](https://etcd.io/docs/v3.8/faq/) — RAM versus quota, `mvcc: database space exceeded`, `apply entries took too long`.
- [Hardware](https://etcd.io/docs/v3.8/op-guide/hardware/) — IOPS, fsync, CPU, memory, recovery bandwidth.
- [Configuration flags](https://etcd.io/docs/v3.8/op-guide/configuration/) — `--quota-backend-bytes`, `--max-request-bytes`, compaction, bbolt freelist.
- [How to debug large db size issue?](https://etcd.io/blog/2023/how_to_debug_large_db_size_issue/) — Benjamin Wang. The operator's decision tree: compact, defrag, find which keys, then raise the quota only if the size is expected. Notes the crash-during-online-defrag hazard.
- [quota.go](https://github.com/etcd-io/etcd/blob/main/server/storage/quota.go) — `DefaultQuotaBytes` (2 GiB), `MaxQuotaBytes` (8 GiB), the warning `quota exceeds the maximum value`, and the `backend.Size()` check. A negative quota disables the alarm.
- [etcd#15354](https://github.com/etcd-io/etcd/issues/15354) — maintainers stating that 8 GiB is not a hard refusal. Snapshot transfer to a slow follower is the reason they still warn.

## Official Kubernetes

- [Operating etcd clusters for Kubernetes](https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/) — snapshot, restore, HA membership. Use this for a multi-member restore; the kind script is the single-member case.
- [kubeadm control plane flags](https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/control-plane-flags/) and [kubeadm v1beta4](https://kubernetes.io/docs/reference/config-api/kubeadm-config.v1beta4/) — where `--quota-backend-bytes` has to live so upgrade does not drop it.
- [kube-apiserver flags](https://kubernetes.io/docs/reference/command-line-tools-reference/kube-apiserver/) — `--etcd-compaction-interval` (5m), `--etcd-servers-overrides`, `--event-ttl` (1h), `--storage-media-type`.
- [Considerations for large clusters](https://kubernetes.io/docs/setup/best-practices/cluster-large/) — 5,000 nodes, 110 pods per node, 150,000 pods, 300,000 containers, and a separate etcd for Events.
- [Secret API](https://kubernetes.io/docs/reference/kubernetes-api/core/secret-v1/) — data must stay under `MaxSecretSize`.
- [kubernetes#107233](https://github.com/kubernetes/kubernetes/issues/107233) — why a custom resource stops around 3 MiB (the body limit is twice the etcd default so JSON can be re-encoded as protobuf).
- [kubernetes#112152](https://github.com/kubernetes/kubernetes/issues/112152) — `request is too large` and `NOSPACE` often arrive as HTTP 500. The design intent is that the apiserver's limits are tighter than etcd's, so etcd is rarely the component that says no.
- Compactor behavior is commented in [compact.go](https://github.com/kubernetes/apiserver/blob/master/pkg/storage/etcd3/compact.go). The body limit is `MaxRequestBodyBytes` in [config.go](https://github.com/kubernetes/apiserver/blob/master/pkg/server/config.go), and `server_run_options.go` says kube-apiserver intentionally has no flag for it.

## Talks

- [Secrets of Running Etcd](https://www.youtube.com/watch?v=aJVMWcVZOPQ) — Marek Siarkowicz (Google, SIG-etcd). Quota deadlock with the apiserver compactor, why defrag exists, events as a second etcd. The best single hour on failure modes.
- [Lessons Learned from Operating ETCD](https://www.youtube.com/watch?v=IrJyrGQ_R9c) — Pierre Zemb, KubeCon EU 2021. Metrics, disk, compaction, and what OVHcloud changed after production incidents.
- Tales from on-Call: Fun with Operating Etcd at Scale — Geeta Gharpure and Chao Chen, Amazon EKS, KubeCon EU 2023. OOM, quota, revision divergence, defrag timeouts. [Sched page](https://kccnceu2023.sched.com/event/1HyXn/tales-from-on-call-fun-with-operating-etcd-at-scale-geeta-gharpure-chao-chen-amazon) and the recording on the CNCF YouTube channel under that title.
- On the Hunt for Etcd Data Inconsistencies — Marek Siarkowicz, KubeCon EU 2023. Pairs with the defrag crash note in the 2023 etcd blog. Recording is on the CNCF channel.
- Kubernetes & etcd: Common Pitfalls and How to Avoid Them — Arka Saha and Nabarun Pal, KubeCon NA 2025. [Slides](https://static.sched.com/hosted_files/kccncna2025/5a/KC%2BCNC%20NA25%20-%20Kubernetes%20%26%20etcd_%20Common%20Pitfalls%20and%20How%20to%20Avoid%20Them.pptx.pdf). Quota, compaction, defrag, and the hardware floor (50 / 500 sequential IOPS).
- Setting up Etcd with Kubernetes to Host Clusters with Thousands of Nodes — M. Zięba and L. Bernaille, KubeCon EU 2023. CNCF channel. Control-plane shape at a few thousand nodes.

SIG-etcd lives at [github.com/kubernetes/community/tree/master/sig-etcd](https://github.com/kubernetes/community/tree/master/sig-etcd).

## Kine and lightweight control planes

- [kine](https://github.com/k3s-io/kine)
- [k3s datastore](https://docs.k3s.io/datastore) — SQLite, embedded etcd, external SQL, the revision=`+1` rule
- [RKE2 embedded datastore](https://docs.rke2.io/datastore/embedded) and [RKE2 backup](https://docs.rke2.io/datastore/backup_restore)
- [SQLite to etcd, a compaction postmortem](https://wostal.eu/blog/homelab-grows-up-sqlite-to-etcd/) — lease churn, WAL growth, why `VACUUM` is Kine's defrag
- [k0s backup](https://github.com/k0sproject/k0s/blob/main/docs/backup.md)

## Platforms

- [OpenShift 4.22 etcd](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html-single/etcd/index) — defrag, `backendQuotaGiB`, backup script
- OpenShift defrag controller: [defragcontroller.go](https://github.com/openshift/cluster-etcd-operator/blob/main/pkg/operator/defragcontroller/defragcontroller.go)
- OpenShift runbook [etcdDatabaseQuotaLowSpace](https://github.com/openshift/runbooks/blob/master/alerts/cluster-etcd-operator/etcdDatabaseQuotaLowSpace.md)
- [AKS support policies](https://learn.microsoft.com/en-us/azure/aks/support-policies) — 30-minute etcd backups, not customer-visible
- [AKS backup architecture](https://learn.microsoft.com/en-us/azure/architecture/operator-guides/aks/aks-backup-and-recovery)
- [Backup for GKE quotas](https://cloud.google.com/kubernetes-engine/docs/add-on/backup-for-gke/concepts/quotas-and-limits)
- [talos-backup](https://github.com/siderolabs/talos-backup)

## Tools

- [auger](https://github.com/jpbetz/auger) — decode protobuf values stored under `/registry`
- etcd's own `etcdutl` and `etcdctl` — status, snapshot, defrag, alarm. Prefer these over a dashboard when the API is already failing, because they talk to etcd directly.
- [etcd-defrag](https://github.com/ahrtr/etcd-defrag) — CronJob the Kubernetes etcd ops page points at. v0.49.0 (9 Dec 2026). The sample in this repo pins that tag and tightens the rule, the client timeout, and the pause between members. The yaml inside the upstream tag still says `v0.18.0`.
- [etcd#20115](https://github.com/etcd-io/etcd/issues/20115) — request for `--auto-defrag`, closed. Defrag stays outside the server. `--bootstrap-defrag-threshold-megabytes` runs only at process start.
- Gardener: [`defragmentationSchedule`](https://gardener.github.io/etcd-druid/api-reference/etcd-druid-api.html) on the etcd-druid `Etcd` object, implemented in [etcd-backup-restore](https://github.com/gardener/etcd-backup-restore/blob/v0.45.3/pkg/defragmentor/defrag.go).
- [k0smotron etcd defragJob](https://docs.k0smotron.io/v1.9.0/etcd/#defragmentation) — wraps etcd-defrag. Off until `spec.etcd.defragJob.enabled`.
- [Bitnami etcd chart](https://github.com/bitnami/charts/blob/main/bitnami/etcd/values.yaml) — `defrag.enabled` creates an `etcdctl defrag` CronJob. Off by default.
- [talos#12683](https://github.com/siderolabs/talos/issues/12683) — Talos declined a built-in defrag schedule. `talosctl etcd defrag` stays manual, one node at a time.
