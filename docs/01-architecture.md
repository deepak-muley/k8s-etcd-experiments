# How Kubernetes uses etcd

etcd is the only store behind the Kubernetes API. kube-apiserver is the client. Controllers, schedulers, and kubectl never open etcd themselves.

```mermaid
flowchart LR
  client[kubectl or controller] --> apiserver[kube-apiserver]
  apiserver --> validate[validation and admission]
  validate --> etcd[(etcd MVCC)]
  etcd --> watch[watch cache]
  watch --> other[other apiservers and clients]
```

A write is admitted, encoded, and sent as an etcd transaction. The default encoding is protobuf (`--storage-media-type=application/vnd.kubernetes.protobuf`). Keys look like:

```text
/registry/pods/default/nginx
/registry/configmaps/kube-system/coredns
/registry/leases/kube-system/kube-controller-manager
/registry/events/default/nginx.17a1
/registry/apiextensions.k8s.io/customresourcedefinitions/blobs.etcdlab.example.com
```

The prefix is `--etcd-prefix`, default `/registry`.

etcd keeps every revision until something compacts. A ConfigMap updated 1000 times is 1000 revisions of that key until compaction. Kubernetes' apiserver compacts on `--etcd-compaction-interval`, default `5m`. The compactor writes a coordination key so several apiservers do not compact at once. That write is an ordinary put. If the quota alarm is already firing, the apiserver cannot compact, and the history that filled the disk stays until an operator runs `etcdctl compact`. Compaction is allowed while `NOSPACE` is set. Puts are not.

After compaction, revisions older than the compaction revision return `required revision has been compacted`. Watches that were far behind have to relist.

## What etcd stores

Intent and status: Pods, Nodes, ConfigMaps, Secrets, CRDs, leases, events, EndpointSlices, ServiceAccount tokens that have not expired.

## What etcd does not store

Container logs, image layers, and PersistentVolume bytes. A snapshot of etcd restores the claim, not the disk. EmptyDir, hostPath, and most CSI volumes need their own backup.

Secrets are in etcd. Encryption at rest (`EncryptionConfiguration`, or OpenShift's AES-GCM / AES-CBC providers) encrypts values before they are written. It adds a small amount of overhead and CPU. It does not change the quota.

## MVCC, the file, and the quota

Two sizes matter:

| Name | Metric | Meaning |
| --- | --- | --- |
| File size | `etcd_mvcc_db_total_size_in_bytes`, `dbSize` | Bytes of the bbolt file. **This is what the quota checks.** |
| In use | `etcd_mvcc_db_total_size_in_use_in_bytes`, `dbSizeInUse` | Bytes still holding live or not-yet-compacted revisions |

bbolt allocates pages and keeps a freelist. Compaction marks revisions dead and returns pages to the freelist. The file stays large until defrag rewrites it. Quota math in `server/storage/quota.go` is `backend.Size() + cost < quota`. Fragmented free pages count.

Each key also has an estimated cost (`kvOverhead` is 256 bytes in that file, plus the value). A huge number of tiny keys can exhaust the quota before the sum of values does.

## Raft

An embedded or stacked etcd is usually 1, 3, or 5 members. Writes need a majority. kind's default lab is one member: losing it loses the control plane. Three members tolerate one failure. Defrag and snapshot-send are per member. `NOSPACE` is cluster-wide, because the alarm is part of the replicated state.

The leader applies the log and fsyncs. A slow disk delays heartbeats and causes elections. See [scale](05-scale.md).

## Useful reads from a running cluster

```bash
./experiments/01-inspect.sh
```

That prints endpoint status, alarms, the quota flag, and a sample of `/registry` keys.

`etcdctl get` returns protobuf for Kubernetes objects. [auger](https://github.com/jpbetz/auger) decodes those values when you need to see which key is large. The etcd blog on large db files shows the same investigation with `etcd-dump-logs` / db inspection tools shipped with etcd.
