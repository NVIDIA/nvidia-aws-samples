#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Opens a shell in the AIPerf runner pod with the deployed setting detected from the cluster:
#   INFERENCE_URL  the endpoint to send load to
#   MODEL_NAME     the model id that endpoint serves (/v1/models)
#   LABEL          names the setting; it becomes the results folder
#
# Detected settings (exactly one should be deployed):
#   Dynamo (a DynamoGraphDeployment)   url: its frontend Service
#                                      label: <dgd>-<shape>-<router>, e.g. qwen3-235b-agg-4x-rr, qwen3-235b-agg-4x-kv, qwen3-235b-disagg-2p2d-kv
#   vLLM (manifests/vllm)              url: the vllm-router-<model> Service
#                                      label: <model>-vllm-<shape>-<policy>, e.g. qwen3-235b-vllm-4x-rr, qwen3-235b-vllm-4x-cache, qwen3-235b-vllm-2p2d-rr
#   shape: <N>x for aggregated workers, <P>p<D>d for prefill/decode.
#
# Usage: ./runner-shell.sh [--print] [--label NAME] [--url URL]
#   --print       show the detected values and exit
#   --label NAME  use NAME instead of the detected label (the LABEL env var is deliberately ignored, so a stale export cannot override detection)
#   --url URL     use any OpenAI-compatible endpoint; skips detection and requires --label
# Optional env: NS (default dynamo-system), DGD (required only if several Dynamo graphs are deployed).
set -euo pipefail
NS=${NS:-dynamo-system}
PRINT=0; OVERRIDE=; URL=
while [[ $# -gt 0 ]]; do case $1 in
  --print) PRINT=1;;
  --label) OVERRIDE=${2:?--label needs a name}; shift;;
  --url) URL=${2:?--url needs a URL}; shift;;
  *) echo "unknown option: $1" >&2; exit 1;; esac; shift; done

if [[ -n $URL ]]; then
  [[ -n $OVERRIDE ]] || { echo "--url needs --label (nothing to detect the setting from)" >&2; exit 1; }
  LABEL=$OVERRIDE; WHAT="endpoint"
else
  DGDS=${DGD:-$(kubectl get dgd -n "$NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)}
  ROUTERS=$(kubectl get deploy -n "$NS" -o name 2>/dev/null | sed 's#.*/##' | grep -E '^vllm-router-' || true)
  WORKERS=$(kubectl get deploy -n "$NS" -o name 2>/dev/null | sed 's#.*/##' | grep -E '^vllm-' | grep -vE '^vllm-router-|-(prefill|decode)$' || true)
  if [[ -n $DGDS && ( -n $ROUTERS || -n $WORKERS ) ]]; then
    echo "both Dynamo ('${DGDS}') and vLLM ('${ROUTERS}${WORKERS}') are deployed in $NS; delete one (they would share the GPUs) or use --url/--label" >&2; exit 1
  fi
  if [[ -n $DGDS ]]; then
    [[ $DGDS != *" "* ]] || { echo "several DynamoGraphDeployments in $NS ($DGDS); set DGD=<name>" >&2; exit 1; }
    DGD=$DGDS; WHAT="dynamo graph=$DGD"
    SPEC=$(kubectl get dgd "$DGD" -n "$NS" -o json)
    SHAPE=$(jq -r '[.spec.components[]] as $c
      | ([$c[]|select(.type=="prefill")|.replicas//1]|add) as $p
      | ([$c[]|select(.type=="decode")|.replicas//1]|add) as $d
      | ([$c[]|select(.type=="worker")|.replicas//1]|add) as $w
      | if $p then "\($p)p\($d//0)d" else "\($w//0)x" end' <<<"$SPEC")
    ROUTER=$(jq -r '[.spec.components[]|select(.type=="frontend")|.podTemplate.spec.containers[].args[]?]
      | join(" ") | capture("--router-mode[ =](?<m>[a-z-]+)").m // "rr"' <<<"$SPEC")
    BASE=$DGD; [[ $ROUTER != rr ]] && BASE=${DGD%-$ROUTER}      # a graph named ...-kv is labeled ...-<shape>-kv, not ...-kv-<shape>-kv
    LABEL=${OVERRIDE:-$BASE-$SHAPE-$ROUTER}
    URL=http://$DGD-frontend.$NS.svc:8000
  elif [[ -n $ROUTERS || -n $WORKERS ]]; then
    reps() { kubectl get deploy "$1" -n "$NS" -o jsonpath='{.spec.replicas}'; }
    [[ -n $ROUTERS ]] || { echo "vLLM workers are deployed without a router ($WORKERS); apply manifests/vllm/router-rr.yaml or router-cache.yaml, or use --url/--label" >&2; exit 1; }
    [[ $ROUTERS != *$'\n'* ]] || { echo "several vLLM routers in $NS ($ROUTERS); delete the extra ones" >&2; exit 1; }
    MODEL=${ROUTERS#vllm-router-}
    ARGS=$(kubectl get deploy "$ROUTERS" -n "$NS" -o jsonpath='{.spec.template.spec.containers[0].args[0]}')
    POL=$(grep -oE -- '--policy [a-z_]+' <<<"$ARGS" | awk '{print $2}')
    case $POL in round_robin) POL=rr;; cache_aware) POL=cache;; kv_aware) POL=kv;; power_of_two) POL=p2;; consistent_hash) POL=hash;; esac
    URL=http://$ROUTERS.$NS.svc:8000
    if grep -q -- '--vllm-pd-disaggregation' <<<"$ARGS"; then SHAPE="$(reps vllm-$MODEL-prefill)p$(reps vllm-$MODEL-decode)d"
    else SHAPE="$(reps vllm-$MODEL)x"; fi
    LABEL=${OVERRIDE:-$MODEL-vllm-$SHAPE-$POL}; WHAT="vllm setup=$MODEL"
  else
    echo "nothing deployed in $NS: no DynamoGraphDeployment and no vllm-* Deployment (use --url URL --label NAME for another endpoint)" >&2; exit 1
  fi
fi

echo "$WHAT  url=$URL  label=$LABEL"
(( PRINT )) && exit 0
exec kubectl exec -n "$NS" -it aiperf-runner -- env INFERENCE_URL="$URL" LABEL="$LABEL" RESULTS_DIR=/results \
  bash -c 'export MODEL_NAME=$(curl -s $INFERENCE_URL/v1/models | jq -r ".data[0].id"); echo "$MODEL_NAME @ $INFERENCE_URL -> /results/$LABEL"; exec bash'
