# Scale

etcd is a small strongly consistent key-value store that Kubernetes uses as a database. It stays healthy when values are small, the working set fits in memory, and the disk can fsync a raft entry before the election timeout.

## The Kubernetes envelope

[Considerations for large clusters](https://kubernetes.io/docs/setup/best-practices/cluster-large/) for v1.37:

- no more than 110 pods per node
- no more than 5,000 nodes
- no more than 150,000 pods
- no more than 300,000 containers

Those are the tested product limits, not etcd's quota. A cluster inside that envelope can still trip `NOSPACE` if events, CRDs, or lease history are allowed to pile up, or if the quota is still 2 GiB on a cluster that needs 8.

The same page's etcd advice for large clusters: run Events in a second etcd, and give the control plane real disks and CPUs. Vertical scale of the control plane comes before a fourth and fifth member. Three and five are the usual sizes. Even-sized clusters waste a failure domain.

## Hardware

From the [etcd hardware guide](https://etcd.io/docs/v3.8/op-guide/hardware/) and the FAQ:

| Resource | Guidance |
| --- | --- |
| Disk | SSD. About 50 sequential IOPS is the floor (a 7200 RPM disk). About 500 sequential IOPS for a heavy cluster. Cloud "IOPS" numbers are often concurrent and can be ~10x the sequential number. Measure with fio. |
| Commit latency | p99 `etcd_disk_backend_commit_duration_seconds` under 25 ms. Apply time is normally under 50 ms. etcd warns when apply exceeds 100 ms (`apply entries took too long`). |
| CPU | 2–4 cores is enough for a modest cluster. Heavy clusters (thousands of clients or tens of thousands of requests per second) need 8–16 dedicated cores. |
| Memory | etcd caches keys and tracks watchers. 8 GiB is a typical starting point. Large watcher and key counts want 16–64 GiB. The FAQ also says: have at least as much RAM as the backend quota, because the file is memory-mapped, and avoid swap. etcd 3.6.6's restore log on this lab set bbolt `InitialMmapSize` to 10 GiB (`10737418240`). That is a map reservation hint in the log, not a measurement of RSS. |
| Network | 1 GbE is enough for many clusters. 10 GbE shortens catch-up after a member is down. |
| Bandwidth for recovery | About 10 MB/s recovers 100 MB in ~15 s. The guide suggests 100 MB/s or more to recover 1 GB in ~15 s. |

Do not share the etcd disk with a log shipper, a package cache, or a workload. Dedicated etcd is the stable setup. Stacked etcd (etcd on the control-plane node, which is what kubeadm and kind do) is normal up to a large size and is also how a noisy neighbor appears: a CPU-starved etcd misses heartbeats and elects a new leader.

kind on a laptop is fine for the alarm and the object-size experiments. It is a poor place to learn disk latency. A Docker Desktop volume is not the disk etcd thinks it has in production.

## Watches, lists, and hot keys

Most clusters are limited by a few key patterns long before they reach 5,000 nodes:

- **Leases.** Every controller renews a leader-election lease on the order of seconds. The key is tiny and the revision rate is not. Compaction has to keep up.
- **Events.** High churn, short value (`--event-ttl` defaults to `1h`). On a large cluster, put them on another etcd so the main raft log is not the event log.
- **EndpointSlices** rather than one giant Endpoints object.
- **Status updates** on pods and on busy CRDs. Each one is a new revision.
- **List of a big collection.** The apiserver reads a prefix and fans it out to every watcher. A 1 MiB object is legal and still painful in a watch.

`--etcd-servers-overrides` sends one resource to another cluster. The flag format is `group/resource#url;url,/other#url`. The official example:

```text
--etcd-servers-overrides=/pods#http://etcd4:2379;http://etcd5:2379,/events#http://etcd6:2379
```

The same client certificate is used for every etcd. All of those clusters must trust it. If the events cluster is down, event writes fail and the apiserver spends time on timeouts; the main etcd is a separate raft group and can still serve pods.

## Metrics that tell you the cluster is getting large

Scrape each member's metrics URL (kubeadm sets `--listen-metrics-urls=http://127.0.0.1:2381`):

| Metric | Read it as |
| --- | --- |
| `etcd_server_quota_backend_bytes` | the ceiling in force |
| `etcd_mvcc_db_total_size_in_bytes` | file, counts toward the ceiling |
| `etcd_mvcc_db_total_size_in_use_in_bytes` | live data plus uncompacted history |
| `etcd_disk_wal_fsync_duration_seconds` | disk health |
| `etcd_disk_backend_commit_duration_seconds` | apply-to-disk |
| `etcd_network_peer_round_trip_time_seconds` | members too far apart |
| `etcd_server_proposals_failed_total` | the leader could not commit |
| `etcd_server_slow_apply_total` | a request was expensive |
| `apiserver_storage_objects` | how many objects of each kind the apiserver sees |

kube-apiserver polls etcd db size on `--etcd-db-metric-poll-interval` (default 30s) and object counts on `--etcd-count-metric-poll-period` (default 1m). On a managed cluster those apiserver metrics are often all you get. They are not a substitute for per-member `dbSize` versus `dbSizeInUse` when you can scrape etcd.

Alarms:

```bash
etcdctl alarm list
```

`NOSPACE` is the quota. `CORRUPT` means a member failed a consistency check; that member needs to be repaired from a snapshot or re-added, not defragged.

## Growing the file on purpose

The quota experiment is the controlled version. Writing real 2 GiB or 8 GiB into a kind node will fill a laptop disk and teach you the same alarm `04-quota-alarm.sh` already raises. If you do run a full-size fill, do it on a VM with a dedicated volume, a quota you chose, a snapshot, and `ALLOW_LARGE=yes` only after you have read the script: that variable only bypasses the 256 MiB safety check in the quota script. It does not make a 2 GiB fill fast or safe on Docker Desktop.

What does change as the file approaches and passes 8 GiB:

- RSS grows with the mapped file.
- Sending a snapshot to a new or restarted member takes longer. A member that cannot catch up before the log is compacted has to be restored from a snapshot anyway.
- Online defrag blocks one member for longer. On a 3-member cluster, plan the blast radius. On a 1-member cluster, the API is down for the whole rewrite.
- Elections during a long fsync look like an outage even though no data was lost.

OpenShift's choice to allow 32 GiB is a distribution policy with those costs written down. etcd will warn and keep going. The warning is the recommendation.

## Request size at scale

A single oversize object is an availability problem, not just a 400. The endpoint controller used to retry an Endpoints object etcd would never accept, and the retry load showed up as apiserver 500s. Keep CRDs that embed status for every node, or a ConfigMap used as a database, off the critical path. Split them, or store the payload outside etcd and keep a reference.

`--max-request-bytes` and the 3 MiB body limit are cluster-wide. Raising them so one team can store a 4 MiB object raises the worst-case list and the worst-case raft entry for everyone.
