#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Delete everything created for the cluster: node groups, cluster stack, and the hand-made
# resources (SGs, launch templates, placement group, EFS, IAM roles) that otherwise block VPC deletion.
#
# Only resources that belong to THIS cluster are touched. Ownership is read from the cluster itself, before it is deleted:
#   - launch templates, placement group and node role: the ones this cluster's node groups use
#   - security groups: looked up by name inside this cluster's VPC only
#   - EFS: the file system named $CLUSTER-efs that has mount targets in this cluster's VPC
#   - EFS CSI role: the one this cluster's Pod Identity association points to
# If the cluster is already gone (a re-run after a partial teardown), nothing that needs that proof is deleted:
# the script lists what is left so you can remove it by hand. The exit status is non-zero if anything failed or was left.
set -uo pipefail
R=${REGION:?set REGION, e.g. export REGION=eu-west-2}; CLUSTER=${CLUSTER:-inference-eks}
NLEFT=0   # plain words, not arrays: macOS bash 3.2 rejects empty arrays under set -u
left() { NLEFT=$((NLEFT+1)); echo "!! $1" >&2; }

VPC=$(aws eks describe-cluster --region $R --name $CLUSTER --query cluster.resourcesVpcConfig.vpcId --output text 2>/dev/null) || VPC=""
if [ -z "$VPC" ]; then
  echo "cluster $CLUSTER not found in $R: skipping everything that needs proof of ownership (VPC-scoped resources, EFS, IAM roles)"
fi

# Collect what this cluster uses, before anything is deleted.
NGS=$(aws eks list-nodegroups --region $R --cluster-name $CLUSTER --query 'nodegroups[]' --output text 2>/dev/null)
LTS=""; NODE_ROLES=""
for ng in $NGS; do
  LTS="$LTS $(aws eks describe-nodegroup --region $R --cluster-name $CLUSTER --nodegroup-name $ng --query nodegroup.launchTemplate.name --output text 2>/dev/null)"
  NODE_ROLES="$NODE_ROLES $(aws eks describe-nodegroup --region $R --cluster-name $CLUSTER --nodegroup-name $ng --query nodegroup.nodeRole --output text 2>/dev/null | sed 's|.*/||')"
done
PGS=""
for lt in $LTS; do
  [ "$lt" != None ] && PGS="$PGS $(aws ec2 describe-launch-template-versions --region $R --launch-template-name $lt --versions 1 --query 'LaunchTemplateVersions[0].LaunchTemplateData.Placement.GroupName' --output text 2>/dev/null)"
done
CSI_ROLES=""
[ -n "$VPC" ] && CSI_ROLES=$(aws eks list-pod-identity-associations --region $R --cluster-name $CLUSTER --namespace kube-system --service-account efs-csi-controller-sa --query 'associations[].associationId' --output text 2>/dev/null | tr '\t' '\n' | while read -r id; do
  [ -n "$id" ] && aws eks describe-pod-identity-association --region $R --cluster-name $CLUSTER --association-id $id --query 'association.roleArn' --output text | sed 's|.*/||'; done)

# Node groups
for ng in $NGS; do
  aws eks delete-nodegroup --region $R --cluster-name $CLUSTER --nodegroup-name $ng >/dev/null || left "delete-nodegroup $ng failed"
done
for ng in $NGS; do
  aws eks wait nodegroup-deleted --region $R --cluster-name $CLUSTER --nodegroup-name $ng || left "node group $ng still exists"
done

# Hand-made EC2 resources first: the EFA SG would otherwise block VPC deletion.
for lt in $LTS; do
  [ "$lt" != None ] && { aws ec2 delete-launch-template --region $R --launch-template-name $lt >/dev/null 2>&1 || left "launch template $lt not deleted"; }
done
for pg in $PGS; do
  [ "$pg" = $CLUSTER-pg ] && { aws ec2 delete-placement-group --region $R --group-name $pg 2>/dev/null || left "placement group $pg not deleted"; }
done
delete_sg() {   # delete the security group named $1 in this cluster's VPC, if there is one
  local id; id=$(aws ec2 describe-security-groups --region $R --filters Name=vpc-id,Values=$VPC Name=group-name,Values=$1 --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)
  [ -z "$id" ] || [ "$id" = None ] || aws ec2 delete-security-group --region $R --group-id $id || left "security group $1 ($id) not deleted"
}
[ -n "$VPC" ] && delete_sg $CLUSTER-efa-sg

# EFS (deletes everything stored on it, e.g. the model cache). Only a file system with mount targets in this cluster's VPC.
# Mount-target ENIs live in the VPC subnets and would block VPC deletion, so they go first.
if [ -n "$VPC" ]; then
  for FS in $(aws efs describe-file-systems --region $R --query "FileSystems[?Name=='$CLUSTER-efs'].FileSystemId" --output text 2>/dev/null); do
    if [ "$(aws efs describe-mount-targets --region $R --file-system-id $FS --query "length(MountTargets[?VpcId=='$VPC'])" --output text 2>/dev/null)" -gt 0 ] 2>/dev/null; then
      for MT in $(aws efs describe-mount-targets --region $R --file-system-id $FS --query 'MountTargets[].MountTargetId' --output text); do
        aws efs delete-mount-target --region $R --mount-target-id $MT || left "EFS mount target $MT not deleted"; done
      for _ in $(seq 60); do   # up to 5 minutes
        [ "$(aws efs describe-mount-targets --region $R --file-system-id $FS --query 'length(MountTargets)' --output text)" = 0 ] && break; sleep 5; done
      aws efs delete-file-system --region $R --file-system-id $FS || left "EFS file system $FS not deleted"
    else
      echo "EFS $FS is named $CLUSTER-efs but has no mount target in $VPC: not touching it"
    fi
  done
  delete_sg $CLUSTER-efs-sg
fi

eksctl delete cluster --name $CLUSTER --region $R --wait || left "cluster $CLUSTER not deleted"

# IAM roles are account-wide: only the ones this cluster was using, and only if the cluster is really gone.
if aws eks describe-cluster --region $R --name $CLUSTER >/dev/null 2>&1; then
  left "cluster $CLUSTER still exists: IAM roles not touched"
else
  for ROLE in $(printf '%s\n' $NODE_ROLES $CSI_ROLES | sort -u); do
    [ "$ROLE" = None ] && continue
    for p in $(aws iam list-attached-role-policies --role-name $ROLE --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null); do
      aws iam detach-role-policy --role-name $ROLE --policy-arn $p || left "policy $p not detached from $ROLE"; done
    aws iam delete-role --role-name $ROLE || left "IAM role $ROLE not deleted"
  done
  [ -z "$VPC" ] && left "no proof of ownership (cluster was already gone): check by hand for IAM roles $CLUSTER-gpu-node-role and $CLUSTER-efs-csi-role, the EFS file system $CLUSTER-efs, the security groups $CLUSTER-efa-sg and $CLUSTER-efs-sg, the launch templates $CLUSTER-*-lt and the placement group $CLUSTER-pg"
fi

if [ $NLEFT -gt 0 ]; then
  echo "INCOMPLETE: $NLEFT item(s) need attention (see the lines above starting with !!)" >&2; exit 1
fi
echo "done. verify: eks clusters / stacks / instances / NAT gateways"
