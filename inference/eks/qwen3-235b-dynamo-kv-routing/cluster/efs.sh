#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Shared ReadWriteMany storage for the cluster: EFS file system + mount targets + EFS CSI driver
# (EKS addon, Pod Identity) + StorageClass `efs-sc`. Idempotent: safe to re-run.
set -euo pipefail
R=${REGION:?set REGION, e.g. export REGION=eu-west-2}; CLUSTER=${CLUSTER:-inference-eks}
ROLE=$CLUSTER-efs-csi-role; SGN=$CLUSTER-efs-sg; FSNAME=$CLUSTER-efs
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)

VPC=$(aws eks describe-cluster --region $R --name $CLUSTER --query cluster.resourcesVpcConfig.vpcId --output text)
CIDR=$(aws ec2 describe-vpcs --region $R --vpc-ids $VPC --query 'Vpcs[0].CidrBlock' --output text)

# 1. Security group: NFS (2049) from inside the VPC
SG=$(aws ec2 describe-security-groups --region $R --filters Name=vpc-id,Values=$VPC Name=group-name,Values=$SGN --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = None ]; then
  SG=$(aws ec2 create-security-group --region $R --vpc-id $VPC --group-name $SGN --description "NFS from EKS nodes to EFS" --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --region $R --group-id $SG --protocol tcp --port 2049 --cidr $CIDR >/dev/null
fi

# 2. File system (elastic throughput, encrypted)
FS=$(aws efs describe-file-systems --region $R --query "FileSystems[?Name=='$FSNAME'].FileSystemId | [0]" --output text)
if [ "$FS" = None ]; then
  FS=$(aws efs create-file-system --region $R --performance-mode generalPurpose --throughput-mode elastic --encrypted \
    --tags Key=Name,Value=$FSNAME --query FileSystemId --output text)
fi
until [ "$(aws efs describe-file-systems --region $R --file-system-id $FS --query 'FileSystems[0].LifeCycleState' --output text)" = available ]; do sleep 5; done
echo "efs=$FS sg=$SG"

# 3. One mount target per AZ (private subnets)
for SUBNET in $(aws ec2 describe-subnets --region $R --filters Name=vpc-id,Values=$VPC Name=tag:Name,Values='*SubnetPrivate*' --query 'Subnets[].SubnetId' --output text); do
  aws efs create-mount-target --region $R --file-system-id $FS --subnet-id $SUBNET --security-groups $SG >/dev/null 2>&1 || true
done
until [ "$(aws efs describe-mount-targets --region $R --file-system-id $FS --query 'MountTargets[?LifeCycleState!=`available`] | length(@)' --output text)" = 0 ]; do sleep 5; done
aws efs describe-mount-targets --region $R --file-system-id $FS --query 'MountTargets[].[AvailabilityZoneName,LifeCycleState]' --output text

# 4. EFS CSI controller IAM via Pod Identity (association BEFORE the addon pods start)
if ! aws iam get-role --role-name $ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $ROLE --assume-role-policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"pods.eks.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}' >/dev/null
  aws iam attach-role-policy --role-name $ROLE --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEFSCSIDriverPolicy
  sleep 10
fi
if [ -z "$(aws eks list-pod-identity-associations --region $R --cluster-name $CLUSTER --namespace kube-system --service-account efs-csi-controller-sa --query 'associations[].associationId' --output text)" ]; then
  aws eks create-pod-identity-association --region $R --cluster-name $CLUSTER --namespace kube-system \
    --service-account efs-csi-controller-sa --role-arn arn:aws:iam::$ACCOUNT:role/$ROLE >/dev/null
fi
if ! aws eks describe-addon --region $R --cluster-name $CLUSTER --addon-name aws-efs-csi-driver >/dev/null 2>&1; then
  aws eks create-addon --region $R --cluster-name $CLUSTER --addon-name aws-efs-csi-driver >/dev/null
fi
aws eks wait addon-active --region $R --cluster-name $CLUSTER --addon-name aws-efs-csi-driver

# 5. StorageClass: one access point per PVC, dynamic provisioning
kubectl apply -f - <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata: {name: efs-sc}
provisioner: efs.csi.aws.com
parameters:
  provisioningMode: efs-ap
  fileSystemId: $FS
  directoryPerms: "777"
  uid: "1000"
  gid: "1000"
reclaimPolicy: Delete
volumeBindingMode: Immediate
YAML
echo "done: StorageClass efs-sc -> $FS"
