#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Check whether N instances of a type can be launched together in each AZ (launches then terminates them).
# Usage: REGION=<region> [AZS="<az> <az>"] [ITYPE=g7e.24xlarge] [COUNT=2] ./probe-capacity.sh   (AZS defaults to every AZ offering ITYPE)
# Uses the default VPC's subnet in each AZ. A pass is a snapshot, not a guarantee.
set -uo pipefail
R=${REGION:?set REGION, e.g. export REGION=eu-west-2}; ITYPE=${ITYPE:-g7e.24xlarge}; COUNT=${COUNT:-2}
AZS=${AZS:-$(aws ec2 describe-instance-type-offerings --region $R --location-type availability-zone \
  --filters Name=instance-type,Values=$ITYPE --query 'InstanceTypeOfferings[].Location' --output text)}
AMI=$(aws ssm get-parameter --region $R --name /aws/service/eks/optimized-ami/1.35/amazon-linux-2023/x86_64/nvidia/recommended/image_id --query Parameter.Value --output text)
for AZ in $AZS; do
  SUBNET=$(aws ec2 describe-subnets --region $R --filters Name=default-for-az,Values=true Name=availability-zone,Values=$AZ --query 'Subnets[0].SubnetId' --output text)
  [ "$SUBNET" = None ] && { echo "$AZ: no default-VPC subnet, skipped"; continue; }
  OUT=$(aws ec2 run-instances --region $R --image-id $AMI --instance-type $ITYPE --subnet-id $SUBNET --count $COUNT \
    --tag-specifications 'ResourceType=instance,Tags=[{Key=capacity-test,Value=true}]' --query 'Instances[].InstanceId' --output text 2>&1 | tail -1)
  case "$OUT" in
    i-*) echo "$AZ: OK x$COUNT"; aws ec2 terminate-instances --region $R --instance-ids $OUT >/dev/null ;;   # $OUT unquoted: IDs are tab-separated
    *)   echo "$AZ: $(echo "$OUT" | grep -oE 'InsufficientInstanceCapacity|Unsupported|VcpuLimitExceeded|InstanceLimitExceeded' | head -1)" ;;
  esac
done
LEFT=$(aws ec2 describe-instances --region $R --filters Name=tag:capacity-test,Values=true Name=instance-state-name,Values=pending,running --query 'Reservations[].Instances[].InstanceId' --output text)
[ -n "$LEFT" ] && echo "WARNING: probe instances still running: $LEFT" || echo "no probe instances left running"
