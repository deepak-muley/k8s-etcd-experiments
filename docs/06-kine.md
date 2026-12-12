# Kine and the other datastores

Kine ("Kine is not etcd") is an etcd v3 API in front of another database. k3s embeds it. Any kube-apiserver can point `--etcd-servers` at a standalone Kine.

Upstream project: [github.com/k3s-io/kine](https://github.com/k3s-io/kine).

```bash
make kine
```

That starts `rancher/kine` and runs `etcdctl` in the same network namespace, because current Kine binds `127.0.0.1:2379`. A run against `rancher/kine:latest` (SQLite) produced:

| Call | Result |
| --- | --- |
| endpoint status | success, with placeholder fields: version `3.5.13`, member id `0`, raft term `0`, db about 37 kB |
| member list | one member named `kine` |
| put / get | success |
| compact | success (`compacted revision 1`) |
| alarm list | `alarm is not supported` |
| defrag | `defragment is not supported` |
| snapshot save | `snapshot is not supported` |

There is no `NOSPACE` alarm to disarm and no bbolt file to defrag. Disk growth on SQLite is a `VACUUM` problem. The script prints whatever the RPCs do on the image you pulled.

## What Kine implements

The README's list of the API kube-apiserver needs:

- Lease grant
- Watch, including progress notifications
- KV put, get, delete, compact, txn
- Member list
- Maintenance status

Backends: SQLite, MySQL/MariaDB, Postgres, an in-memory btree, NATS JetStream, and dqlite-like T4 (standalone or with S3). Confirm the backend list in the version you run; it has grown.

SQLite is one process, one file. It is the right datastore for a short-lived VM, CI, or an edge box with a single server. It is not an HA control plane. Kine will not open one SQLite file from two processes, including two mounts of the same disk.

HA through Kine means an external database: MySQL, MariaDB, Postgres, NATS, or T4. k3s certifies specific versions (see [k3s datastore](https://docs.k3s.io/datastore)). The revision column must increase by exactly 1. Galera and other multi-master setups that set `auto_increment_increment` above 1 break that. PgBouncer has to be in a mode that still allows prepared statements.

## Where it diverges from etcd

| Behavior | etcd | Kine on SQLite |
| --- | --- | --- |
| Consistency | Raft, majority | one writer, or the SQL database's own HA |
| Quota | `--quota-backend-bytes`, `NOSPACE` | no bbolt quota. The disk fills, or the SQL volume does. |
| History | MVCC, compact, then **defrag** to shrink the file | compact deletes old rows. SQLite returns disk only after `VACUUM`. A WAL can grow past the db file. |
| Snapshot | `etcdctl snapshot save` | not the etcd snapshot protocol. Back up the SQLite file or use the distro's backup (`k3s`, `k0s backup`). |
| Defrag | per member, blocking | not applicable. `etcdctl defrag` is the wrong tool. |
| Request size | 1.5 MiB default | kube-apiserver's 1 MiB and 3 MiB limits still apply, because they live in the apiserver |

Compaction in Kine is a SQL delete. On a lease-heavy cluster it can fall behind. Tomasz Wostal's [SQLite to etcd postmortem](https://wostal.eu/blog/homelab-grows-up-sqlite-to-etcd/) is a concrete case: leader-election leases every couple of seconds across many namespaces, about 1.3 million `kine` rows, a 7.5 GiB database and a larger WAL, and a compactor that timed out because the table it was cleaning was already too big. Moving that cluster to embedded etcd dropped the datastore to a few hundred megabytes. The lesson is the workload shape (revisions per second), not a claim that SQLite cannot hold a small cluster.

k3s will switch to embedded etcd when you `--cluster-init` or join an etcd cluster, or when etcd files are already on disk. RKE2's default is embedded etcd. RKE2's SQLite/Kine path is experimental and is not the HA datastore. RKE2's own docs say SQLite cannot be used with multiple servers.

## dqlite

MicroK8s uses dqlite (distributed SQLite with its own raft), not etcd and not Kine. `etcdctl`, `NOSPACE`, and bbolt defrag do not apply. Backups are MicroK8s' db backup, not `etcdctl snapshot save`. Treat it as a third kind of control-plane store when you are comparing platforms.

## When to choose which

| Situation | Datastore |
| --- | --- |
| Laptop, CI, one node, throwaway | Kine + SQLite (k3s default, k0s default) |
| Edge HA without operating a SQL server | k3s or RKE2 embedded etcd |
| You already run Postgres or MySQL and want the control plane there | Kine against that database, after you have tested revision and prepared-statement behavior |
| kubeadm, OpenShift, Talos, kind, most "full" clusters | etcd |
| Managed AKS, GKE, EKS | the provider's etcd. You do not pick Kine. |

Kine does not remove the API object's 1 MiB Secret limit or the 3 MiB body limit. Those are kube-apiserver checks. A Kine cluster still rejects a 2 MiB ConfigMap for the same reason a kind cluster does.
