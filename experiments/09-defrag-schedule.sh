#!/usr/bin/env bash
# Install the periodic defrag CronJob on the kind lab. Does not defrag now.
# The rule skips a member under 100 MiB of free space or under 45% fragmented,
# which is the usual state of this lab. make defrag is the one-shot proof.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
require_kind_cluster

manifest="$ROOT/experiments/manifests/etcd-defrag-cronjob.yaml"
say "applying etcd-defrag CronJob on kind-${CLUSTER_NAME} (not your current kubectl context)"
k apply -f "$manifest"
k get cronjob -n kube-system etcd-defrag

echo
echo "The CronJob waits for its schedule. To run one pass now, on this kind cluster:"
echo "  ${LAB_KUBECTL} --kuberc=/dev/null --context kind-${CLUSTER_NAME} create job --from=cronjob/etcd-defrag -n kube-system etcd-defrag-once"
echo "  ${LAB_KUBECTL} --kuberc=/dev/null --context kind-${CLUSTER_NAME} logs -n kube-system job/etcd-defrag-once"
echo "A small database logs 'Evaluation result is false' and exits 0. That skip is success."
echo "make defrag is the experiment that builds a gap and defrags it immediately."
