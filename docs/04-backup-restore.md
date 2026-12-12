# Backup, snapshot, and restore

etcd's snapshot is a point-in-time copy of one member's keyspace. Kubernetes objects come back. Disks do not.

| | etcd snapshot | API backup (Velero, Backup for GKE, AKS Backup) |
| --- | --- | --- |
| Captures | every key the apiserver had stored | objects you select, via the API |
| Restore shape | whole cluster state, including things you meant to delete | namespace or resource filters |
| Volume bytes | absent | CSI snapshots or a file backup, if you configured that |
| Works on AKS, GKE, EKS | the provider may snapshot internally; you cannot download it | this is the customer tool |

Take the etcd snapshot when you operate etcd (kubeadm, kind, OpenShift control-plane hosts, RKE2, k3s embedded etcd, Talos, k0s with etcd). Take an API backup when you need one namespace back, or when you cannot see etcd.

## Save

From a member that is up. One healthy member is enough; the snapshot is consistent.

```bash
etcdctl snapshot save /var/lib/etcd/snap.db
etcdutl snapshot status /var/lib/etcd/snap.db -w table
```

`etcdctl snapshot status` remains on older binaries. Newer etcd moves offline operations to `etcdutl`.

kubeadm certs, from inside the static pod:

```text
--cacert=/etc/kubernetes/pki/etcd/ca.crt
--cert=/etc/kubernetes/pki/etcd/server.crt
--key=/etc/kubernetes/pki/etcd/server.key
--endpoints=https://127.0.0.1:2379
```

Copy the file off the node. A snapshot that only exists on the disk etcd is about to lose is not a backup. `make snapshot` writes `out/lab-snapshot.db` and deletes the copy it left on the etcd volume.

Schedule this. RKE2's default is cron `0 */12 * * *`, five local copies, optional S3. AKS documents an automatic control-plane backup every 30 minutes that customers cannot download. Match that idea on kubeadm: at least a few times a day, retained off-node, and a tested restore.

## Restore

Restore is offline. `etcdutl snapshot restore` creates a new data directory and a new member identity. You then start etcd on that directory with the same `--name`, `--initial-cluster`, `--initial-advertise-peer-urls`, and `--initial-cluster-token` the member used.

Single member (the kind script):

1. Save the snapshot and copy it aside.
2. Move `kube-apiserver.yaml` and `etcd.yaml` out of `/etc/kubernetes/manifests/` so kubelet stops them.
3. Move `/var/lib/etcd` aside.
4. `etcdutl snapshot restore` into a new directory.
5. Put that directory at `/var/lib/etcd`.
6. Move the manifests back.

`CONFIRM=restore ./experiments/07-restore.sh` does this on the kind node. Before the snapshot it creates ConfigMap `restore-before-*`. After the snapshot it creates `restore-after-*`. After the API returns, the first object is present and the second is gone. On the etcd 3.6.6 kind node the restore log also showed a new cluster id with the same member id: restore builds a new cluster around the snapshot, it does not reopen the old data directory in place. If the restore command fails, the script moves the old data dir back. The kind node's `ctr` has no `--entrypoint` flag; the script passes `etcdutl` as the process so it replaces the image's `etcd` command.

HA is a different procedure. Follow [Operating etcd clusters for Kubernetes](https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/). In short: restore one member with an explicit initial cluster, start it alone, then rejoin the others with empty data directories (or restore each member with a consistent initial-cluster and start them together). Do not copy one member's data dir onto another member. Do not start a restored member into a cluster that still has the old members voting; you can form a split brain.

PKI is not inside the snapshot. The existing certificates on the node keep working when the member name and peer URLs are unchanged. A restore onto new machines needs the PKI too (kubeadm's `/etc/kubernetes/pki`, or the distribution's backup). OpenShift's `cluster-backup.sh` and k0s's `k0s backup` bundle certs plus the datastore for this reason. A raw `etcdctl snapshot save` does not.

## What a restore overwrites

The cluster becomes the snapshot. Objects created after it disappear. Objects deleted after it come back, including Secrets. Applications that talked to the outside world after the snapshot (a database row, a cloud load balancer) can disagree with the restored objects. That is why namespace-scoped API backups are the better tool for "I deleted one app", and an etcd snapshot is the tool for "the control plane data is corrupt or gone".

Volume data is untouched by etcd restore. A PersistentVolumeClaim comes back. The volume it points at is whatever the storage system still has.

## Defrag is not a backup

Defrag rewrites the live file in place. It is maintenance. Snapshot first, then defrag, especially on a large member, because a crash during online defrag has caused inconsistency. See [defrag](03-defrag.md).

## Practice

Restore onto a throwaway cluster on a schedule. A snapshot you have never restored is a file. The kind script is the smallest version of that practice. Production restore also includes DNS, load balancer addresses for the API, and the PKI, which kind hides inside one container.
