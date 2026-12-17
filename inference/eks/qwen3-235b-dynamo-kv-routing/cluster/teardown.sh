#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Delete everything created for the cluster: node groups, cluster stack, and the hand-made
# resources (SG, launch templates, placement group, node role) that otherwise block VPC deletion.
set -uo pipefail
R=${REGION:?set REGION, e.g. export REGION=eu-west-2}; CLUSTER=${CLUSTER:-inference-eks}

for ng in $(aws eks list-nodegroups --region $R --cluster-name $CLUSTER --query 'nodegroups[]' --output text 2>/dev/null); do
  aws eks delete-nodegroup --region $R --cluster-name $CLUSTER --nodegroup-name $ng >/dev/null
done
for ng in $(aws eks list-nodegroups --region $R --cluster-name $CLUSTER --query 'nodegroups[]' --output text 2>/dev/null); do
  aws eks wait nodegroup-deleted --region $R --cluster-name $CLUSTER --nodegroup-name $ng
done

# Hand-made resources first: the EFA SG would otherwise block VPC deletion.
for lt in $(aws ec2 describe-launch-templates --region $R --query "LaunchTemplates[?starts_with(LaunchTemplateName,'$CLUSTER-')].LaunchTemplateName" --output text); do
  aws ec2 delete-launch-template --region $R --launch-template-name $lt >/dev/null; done
SG=$(aws ec2 describe-security-groups --region $R --filters Name=group-name,Values=$CLUSTER-efa-sg --query 'SecurityGroups[0].GroupId' --output text)
[ "$SG" != None ] && aws ec2 delete-security-group --region $R --group-id $SG
aws ec2 delete-placement-group --region $R --group-name $CLUSTER-pg 2>/dev/null

# EFS (deletes everything stored on it, e.g. the model cache). Mount-target ENIs live in the VPC subnets
# and would block VPC deletion, so they must go first; the file system can only be deleted once they are gone.
FS=$(aws efs describe-file-systems --region $R --query "FileSystems[?Name=='$CLUSTER-efs'].FileSystemId | [0]" --output text 2>/dev/null)
if [ -n "$FS" ] && [ "$FS" != None ]; then
  for MT in $(aws efs describe-mount-targets --region $R --file-system-id $FS --query 'MountTargets[].MountTargetId' --output text); do
    aws efs delete-mount-target --region $R --mount-target-id $MT; done
  while [ "$(aws efs describe-mount-targets --region $R --file-system-id $FS --query 'length(MountTargets)' --output text)" != 0 ]; do sleep 5; done
  aws efs delete-file-system --region $R --file-system-id $FS
fi
EFSSG=$(aws ec2 describe-security-groups --region $R --filters Name=group-name,Values=$CLUSTER-efs-sg --query 'SecurityGroups[0].GroupId' --output text)
[ "$EFSSG" != None ] && aws ec2 delete-security-group --region $R --group-id $EFSSG

eksctl delete cluster --name $CLUSTER --region $R --wait

for ROLE in $CLUSTER-gpu-node-role $CLUSTER-ebs-csi-role $CLUSTER-efs-csi-role; do
for p in $(aws iam list-attached-role-policies --role-name $ROLE --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
  aws iam detach-role-policy --role-name $ROLE --policy-arn $p; done
aws iam delete-role --role-name $ROLE 2>/dev/null
done
echo "done. verify: eks clusters / stacks / instances / NAT gateways"
