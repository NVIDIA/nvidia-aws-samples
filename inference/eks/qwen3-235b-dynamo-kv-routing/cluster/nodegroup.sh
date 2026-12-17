#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Create a GPU managed node group on the EKS-optimized NVIDIA AMI (AL2023), with an EFA interface.
# Usage (env vars): REGION and AZ are required; the rest are optional.
#   REGION=<region> AZ=<az, from probe-capacity.sh> [COUNT=2] [ITYPE=g7e.24xlarge] [NG=gpu-<az suffix>] [PLACEMENT=true] [EFA=true] ./nodegroup.sh
# PLACEMENT=true puts nodes in a cluster placement group (same AZ only) for best EFA performance.
# Note: only g7e.8xlarge and larger support EFA; for 2xlarge/4xlarge set EFA=false.
# With EFA=true, one EFA interface is attached per network card the instance type supports (1 on g7e.8xlarge, 4 on g7e.48xlarge).
set -euo pipefail
R=${REGION:?set REGION, e.g. export REGION=eu-west-2}; CLUSTER=${CLUSTER:-inference-eks}
AZ=${AZ:?set AZ to an AZ with capacity, e.g. AZ=eu-west-2c (see probe-capacity.sh)}; NG=${NG:-gpu-${AZ##*-}}; COUNT=${COUNT:-2}
ITYPE=${ITYPE:-g7e.24xlarge}; PLACEMENT=${PLACEMENT:-true}; EFA=${EFA:-true}; DISK=${DISK:-500}
ROLE=$CLUSTER-gpu-node-role; PG=$CLUSTER-pg; SGN=$CLUSTER-efa-sg; LT=$CLUSTER-$NG-lt
TMP=$(mktemp -d)

VPC=$(aws eks describe-cluster --region $R --name $CLUSTER --query cluster.resourcesVpcConfig.vpcId --output text)
CSG=$(aws eks describe-cluster --region $R --name $CLUSTER --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)
SUBNET=$(aws ec2 describe-subnets --region $R --filters Name=vpc-id,Values=$VPC Name=availability-zone,Values=$AZ \
  Name=tag:Name,Values='*SubnetPrivate*' --query 'Subnets[0].SubnetId' --output text)
echo "cluster=$CLUSTER az=$AZ subnet=$SUBNET type=$ITYPE count=$COUNT efa=$EFA placement=$PLACEMENT"

# Node IAM role (shared across node groups)
if ! aws iam get-role --role-name $ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $ROLE --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  for p in AmazonEKSWorkerNodePolicy AmazonEC2ContainerRegistryReadOnly AmazonEKS_CNI_Policy AmazonSSMManagedInstanceCore service-role/AmazonEBSCSIDriverPolicy; do
    aws iam attach-role-policy --role-name $ROLE --policy-arn arn:aws:iam::aws:policy/$p; done
  sleep 10
fi
ROLE_ARN=$(aws iam get-role --role-name $ROLE --query Role.Arn --output text)

# Security group: all traffic to/from itself (required by EFA)
SG=$(aws ec2 describe-security-groups --region $R --filters Name=vpc-id,Values=$VPC Name=group-name,Values=$SGN --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = None ]; then
  SG=$(aws ec2 create-security-group --region $R --vpc-id $VPC --group-name $SGN --description "EFA intra-group traffic" --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --region $R --group-id $SG --ip-permissions "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$SG}]" >/dev/null
  aws ec2 authorize-security-group-egress  --region $R --group-id $SG --ip-permissions "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$SG}]" >/dev/null
fi

PLACEMENT_JSON=""
if [ "$PLACEMENT" = true ]; then
  aws ec2 describe-placement-groups --region $R --group-names $PG >/dev/null 2>&1 || aws ec2 create-placement-group --region $R --group-name $PG --strategy cluster >/dev/null
  PLACEMENT_JSON=",\"Placement\":{\"GroupName\":\"$PG\"}"
fi
if [ "$EFA" = true ]; then
  NEFA=$(aws ec2 describe-instance-types --region $R --instance-types $ITYPE --query 'InstanceTypes[0].NetworkInfo.EfaInfo.MaximumEfaInterfaces' --output text)
  NI="[{\"DeviceIndex\":0,\"NetworkCardIndex\":0,\"InterfaceType\":\"efa\",\"Groups\":[\"$SG\",\"$CSG\"],\"DeleteOnTermination\":true}"
  for ((i=1; i<NEFA; i++)); do   # extra network cards: EFA-only interfaces (no IP address used from the subnet)
    NI="$NI,{\"DeviceIndex\":1,\"NetworkCardIndex\":$i,\"InterfaceType\":\"efa-only\",\"Groups\":[\"$SG\",\"$CSG\"],\"DeleteOnTermination\":true}"; done
  NI="$NI]"; echo "efa interfaces=$NEFA"
else NI="[{\"DeviceIndex\":0,\"Groups\":[\"$CSG\"],\"DeleteOnTermination\":true}]"; fi

# Launch template: add other EC2 launch settings here (e.g. UserData, CapacityReservationSpecification, InstanceMarketOptions).
cat > $TMP/lt.json <<JSON
{"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"VolumeSize":$DISK,"VolumeType":"gp3","Iops":6000,"Throughput":500,"DeleteOnTermination":true}}],
 "NetworkInterfaces":$NI$PLACEMENT_JSON,
 "MetadataOptions":{"HttpTokens":"required","HttpPutResponseHopLimit":2}}
JSON
aws ec2 create-launch-template --region $R --launch-template-name $LT --launch-template-data file://$TMP/lt.json >/dev/null

aws eks create-nodegroup --region $R --cluster-name $CLUSTER --nodegroup-name $NG \
  --node-role $ROLE_ARN --subnets $SUBNET --instance-types $ITYPE --ami-type AL2023_x86_64_NVIDIA \
  --scaling-config minSize=$COUNT,maxSize=$COUNT,desiredSize=$COUNT --launch-template name=$LT,version=1 \
  --labels nvidia.com/gpu.present=true,workload=inference-gpu \
  --taints key=nvidia.com/gpu,value=true,effect=NO_SCHEDULE \
  --query 'nodegroup.[nodegroupName,status]' --output text
