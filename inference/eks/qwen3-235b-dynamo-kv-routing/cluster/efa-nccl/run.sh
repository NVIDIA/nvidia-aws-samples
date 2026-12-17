#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Render nccl-tests.yaml for the GPU nodes in the cluster and apply it.
# Usage: [NODES=<n>] [GPUS_PER_NODE=<n>] [EFA_PER_NODE=<n>] [MAX_SIZE=4G] [DRY_RUN=true] ./run.sh
# Defaults are read from the first node labelled workload=inference-gpu: all its GPUs and EFA devices, and every GPU node.
# GPUS_PER_NODE=1 EFA_PER_NODE=1 measures the network alone (one rank per node, no traffic inside a node).
set -euo pipefail
cd "$(dirname "$0")"
SEL=workload=inference-gpu
NODE=$(kubectl get nodes -l $SEL -o jsonpath='{.items[0].metadata.name}')
[ -n "$NODE" ] || { echo "no nodes labelled $SEL"; exit 1; }
alloc(){ kubectl get node "$NODE" -o jsonpath="{.status.allocatable.$1}"; }
NODES=${NODES:-$(kubectl get nodes -l $SEL --no-headers | wc -l | tr -d ' ')}
GPUS=${GPUS_PER_NODE:-$(alloc 'nvidia\.com/gpu')}
EFA=${EFA_PER_NODE:-$(alloc 'vpc\.amazonaws\.com/efa')}
MAX=${MAX_SIZE:-4G}
[ "${GPUS:-0}" -ge 1 ] && [ "${EFA:-0}" -ge 1 ] || { echo "node $NODE reports gpu=${GPUS:-0} efa=${EFA:-0}: is the GPU Operator / EFA device plugin running?"; exit 1; }
# Hugepages: 5 GiB per EFA device, capped at what the node has (libfabric needs them for EFA buffers).
HP_NODE=$(kubectl get node "$NODE" -o jsonpath='{.status.allocatable.hugepages-2Mi}' | sed 's/Mi$//')
case "$HP_NODE" in *Gi) HP_NODE=$(( ${HP_NODE%Gi} * 1024 ));; esac
HP=$(( EFA * 5120 )); [ -n "$HP_NODE" ] && [ "$HP" -gt "$HP_NODE" ] && HP=$HP_NODE
MEM=$(( 16 + 16 * GPUS ))Gi
echo "node=$NODE nodes=$NODES gpus/node=$GPUS efa/node=$EFA ranks=$((NODES*GPUS)) hugepages=${HP}Mi memory=$MEM max=$MAX"
OUT=$(sed -e "s/__NODES__/$NODES/g" -e "s/__GPUS__/$GPUS/g" -e "s/__NP__/$((NODES*GPUS))/g" -e "s/__EFA__/$EFA/g" \
  -e "s/__HUGEPAGES__/${HP}Mi/g" -e "s/__MEMORY__/$MEM/g" -e "s/__MAX__/$MAX/g" nccl-tests.yaml)
if [ "${DRY_RUN:-false}" = true ]; then echo "$OUT"; exit 0; fi
echo "$OUT" | kubectl apply -f -
echo "follow: kubectl logs -f -l training.kubeflow.org/job-role=launcher --tail=-1     clean up: kubectl delete mpijob nccl-tests"
