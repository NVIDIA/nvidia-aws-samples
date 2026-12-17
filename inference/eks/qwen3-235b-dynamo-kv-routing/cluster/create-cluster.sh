#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Shared EKS control plane + VPC for the Dynamo and vLLM inference workloads, in any region.
# GPU nodes are created separately by nodegroup.sh because eksctl does not recognize g7e instances
# and would pick a non-NVIDIA AMI; CPU nodes by cpu-nodegroup.sh.
# Usage: REGION=<region> [CLUSTER=inference-eks] [AZ=<az with GPU capacity>] [AZS="<az> <az> <az>"] [K8S_VERSION=1.35] ./create-cluster.sh
#   AZS defaults to the first 3 available AZs of the region; AZ (the GPU AZ from probe-capacity.sh) is added if missing.
#   DRY_RUN=true prints the generated eksctl config without creating anything.
set -euo pipefail
R=${REGION:?set REGION, e.g. export REGION=us-east-1}; CLUSTER=${CLUSTER:-inference-eks}; VER=${K8S_VERSION:-1.35}
AZS=${AZS:-$(aws ec2 describe-availability-zones --region $R --filters Name=state,Values=available Name=zone-type,Values=availability-zone \
  --query 'AvailabilityZones[].ZoneName' --output text | tr '\t' '\n' | sort | head -3 | tr '\n' ' ')}
if [ -n "${AZ:-}" ] && ! echo " $AZS " | grep -q " $AZ "; then AZS="$AZ $AZS"; fi
AZ_LIST=$(for z in $AZS; do printf '"%s", ' "$z"; done | sed 's/, $//')
echo "cluster=$CLUSTER region=$R version=$VER azs=[$AZ_LIST]"

CONFIG=$(cat <<YAML
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: $CLUSTER
  region: $R
  version: "$VER"
availabilityZones: [$AZ_LIST]
iam:
  withOIDC: true
addons:
  - name: vpc-cni
  - name: coredns
  - name: kube-proxy
  - name: eks-pod-identity-agent
YAML
)
if [ "${DRY_RUN:-false}" = true ]; then echo "$CONFIG"; exit 0; fi
echo "$CONFIG" | eksctl create cluster -f -
