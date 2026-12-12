# Object size and the backend quota

These limits fail differently. Match the error before changing flags.

## One request

Constants from etcd `server/storage/quota.go`, etcd's system-limits page, the etcd client's default max send, and kube-apiserver `MaxRequestBodyBytes`:

| Limit | Bytes | Readable | Who enforces it |
| --- | --- | --- | --- |
| Annotation map | 262144 | 256 KiB | API validation |
| ConfigMap and Secret data | 1048576 (`MaxSecretSize`) | 1 MiB | API validation. The Secret API text says "less than MaxSecretSize". On 1.35 the validator accepts 1048576 and rejects 1048577 (`may not be more than 1048576 bytes`). |
| etcd request | 1572864 (`--max-request-bytes`) | 1.5 MiB | etcd, on the stored request |
| etcd client send | 2097152 | 2 MiB | etcd client default max gRPC message. Sits between the server limit and the apiserver body limit. |
| apiserver write body | 3145728 | 3 MiB | kube-apiserver. No flag. Library users of the apiserver can wire one. |
| Backend file | 2147483648 by default (`--quota-backend-bytes=0`) | 2 GiB | etcd quota, cluster-wide alarm |
| Suggested max quota | 8589934592 | 8 GiB | startup warning above this, alarm at whatever you configured |

The readable column is binary and exact: 1 KiB is 1024 bytes, 1 MiB is 1048576, 1 GiB is 1073741824. etcd's `endpoint status` quota column is decimal GB, so the 2 GiB default prints as `2.1 GB`.

`make objects` uses `kubectl create` so the client does not inject an annotation, then prints `CREATE` or `REJECT`. On Kubernetes 1.35.0 with etcd 3.6.6 the boundaries were:

| Request | Result |
| --- | --- |
| ConfigMap data value of 1 MiB (1048576 bytes) | created |
| ConfigMap data value of 1 MiB + 1 (1048577 bytes) | `[]: Too long: may not be more than 1048576 bytes` |
| Secret data value of 1 MiB / 1 MiB + 1 (1048577 bytes) | created / `data: Too long: may not be more than 1048576 bytes` |
| Annotation map of 256 KiB / 256 KiB + 1 (262145 bytes) | created / `metadata.annotations: Too long` |
| `kubectl create` of a 300 KiB ConfigMap | created |
| `kubectl apply` of that same ConfigMap | rejected. apply writes the body into `kubectl.kubernetes.io/last-applied-configuration`, and that annotation exceeds 256 KiB (262144 bytes) |
| Custom resource string payload 1400 KiB | created |
| Custom resource string payload 1600 KiB | `etcdserver: request is too large` |
| Custom resource string payload 2 MiB | `trying to send message larger than max (2097534 vs. 2097152)`. 2097152 is 2 MiB; 2097534 is the message that crossed it. |
| HTTP body over 3 MiB (3145728 bytes) | `Request entity too large: limit is 3145728` |

The 2 MiB (2097152-byte) failure is the etcd client's default max gRPC send size, which sits between etcd's 1.5 MiB server limit and the apiserver's 3 MiB body limit. A stored request that fits in 2 MiB and exceeds 1.5 MiB reaches etcd and comes back as `request is too large` (often HTTP 500, [kubernetes#112152](https://github.com/kubernetes/kubernetes/issues/112152)). A body over 3 MiB never gets that far.

`kubectl apply` is its own ceiling. Anything larger than 256 KiB cannot be applied, even when `kubectl create` stores it, because the last-applied annotation is a copy of the object. Controllers that use server-side apply do not add that annotation. Shell loops that `kubectl apply` a big ConfigMap fail for a different reason than etcd.

A custom resource has no 1 MiB validator unless the CRD schema sets `maxLength` or `x-kubernetes-validations`. EndpointSlices exist because a single Endpoints object for a large Service could cross the etcd request limit and the endpoint controller would retry a write etcd will never accept.

Lists multiply the cost. One hundred 100 KiB ConfigMaps are a large etcd range and a large apiserver response. Clients time out on the list even when each object was legal. Prefer pagination, and keep objects small.

## The quota alarm

When `backend.Size()+cost` would reach the quota, etcd refuses the mutating request and raises `NOSPACE` for the whole cluster. The client error is:

```text
etcdserver: mvcc: database space exceeded
```

While the alarm is set:

- Reads work.
- Deletes work. You need those to remove data.
- Compaction, defrag, and `alarm disarm` work.
- Puts, txns that write, and lease grants fail.

There is a narrow race documented in the etcd 3.6 maintenance notes: a request can be rejected with the space error and still be applied, because the quota is checked again at apply time and that path raises the alarm without rolling the write back. Treat the alarm, not a single client error, as the source of truth. `etcdctl alarm list` and the `ERRORS` column of `endpoint status`. `endpoint health` fails for the whole member while the alarm is set, which makes a naive readiness loop look like etcd is down. `endpoint status` still returns, and reads through the API still succeed.

### What the cluster feels like

Running pods keep running. kubelet already has the pod spec. These writes start failing:

- Pod create, bind, and status updates. New work does not schedule.
- Node leases. After the lease TTL, nodes can look `NotReady` while the kubelet is healthy.
- Controller leader election. kube-controller-manager, schedulers, and operators restart.
- Events and EndpointSlice updates.

Restarting the apiserver or the etcd pod does not clear `NOSPACE`. The file is still over the quota. The API server's own compactor also needs a write, so it will not save you. An operator has to compact, usually defrag, and disarm.

`make quota-alarm` sets the quota a few MiB above the current file, writes 200000-byte values (~195 KiB) until etcd refuses, shows an API read and a failed API write, raises the quota, and shows the alarm still present until `alarm disarm`. On the way out it restores the 2 GiB default. The same sequence is what you would do at 2 GiB or 8 GiB. Only the byte count changes.

## Raising the default

8 GiB:

```text
--quota-backend-bytes=8589934592
```

8589934592 is 8 GiB. One byte more, 8589934593, is what `make quota-warning` uses to produce the startup warning.

kubeadm v1beta4 (Kubernetes 1.31 and later) stores extra args as a list. v1beta3 used a map. Both are in [experiments/kind/kubeadm-quota-8gib.yaml](../experiments/kind/kubeadm-quota-8gib.yaml).

On a live kubeadm or kind node the static pod is `/etc/kubernetes/manifests/etcd.yaml`. kubelet restarts etcd when the file changes. Roll one member at a time. Confirm with:

```text
etcd_server_quota_backend_bytes
```

and with the process args. `make quota-warning` sets 8 GiB, then 8 GiB + 1. The second startup logs:

```text
quota exceeds the maximum value
```

That string is the zap message in `NewBackendQuota` when the flag is greater than `MaxQuotaBytes` (8 GiB). The process still runs, and the alarm threshold is the larger number.

OpenShift does not use this flag directly. See [platforms](07-platforms.md). `backendQuotaGiB` is 8 by default, 8–32 allowed, and it cannot be lowered.

Managed clouds do not accept the flag. Shrink the keyspace (fewer objects, shorter event TTL, a separate events etcd on a distribution that allows `--etcd-servers-overrides`) or ask the provider to expand the control plane.

### Disarm after you raise it

The alarm is sticky. A restart with a larger quota leaves `NOSPACE` set if it was set before. `etcdctl alarm disarm` clears it. If the file is still over the new quota, the next write raises it again. Defrag first when fragmentation, rather than live data, is what pushed the file over.

### Where the setting has to live

kind and a hand-edited manifest: the lab's approach. Lost on `kubeadm upgrade` if `ClusterConfiguration` in the `kube-system` ConfigMap `kubeadm-config` does not also contain the flag.

kubeadm upgrade replays `ClusterConfiguration`. Put the flag there, or in a patch directory (`InitConfiguration.patches.directory`, files named like `etcd+json.yaml`).

k3s embedded etcd: `--etcd-arg=quota-backend-bytes=8589934592` (8 GiB).

A negative value turns the quota off. Prefer a large explicit quota over a disabled one so a runaway controller trips `NOSPACE` while deletes still work.

## Recovery order

1. `etcdctl alarm list` and `endpoint status -w table` on every member.
2. If the live data is junk (old revisions), `etcdctl compact <current revision>`.
3. If `dbSize` is still near the quota and `dbSizeInUse` is much smaller, `etcdctl defrag` on each member, leader last.
4. If the live data itself is over the quota, delete objects or raise `--quota-backend-bytes`, then restart that member.
5. `etcdctl alarm disarm`.
6. Watch `etcd_server_quota_backend_bytes` and the db size metrics. A new write that crosses the quota brings the alarm back.

The etcd maintenance doc and the FAQ "mvcc: database space exceeded" section use this order. The 2023 post [How to debug large db size issue?](https://etcd.io/blog/2023/how_to_debug_large_db_size_issue/) is the field version: decide whether the size is expected before you only raise the quota.
