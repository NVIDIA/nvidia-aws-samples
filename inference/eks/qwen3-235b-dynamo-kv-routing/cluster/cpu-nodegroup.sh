#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Small untainted CPU node group for system/control-plane pods (operators, Dynamo frontend, routers, CoreDNS...),
# so the tainted GPU nodes stay reserved for inference workloads.
# Usage: REGION=<region> [COUNT=1] [ITYPE=m5.xlarge] [NG=cpu-system] [WORKLOAD=system] ./cpu-nodegroup.sh
# WORKLOAD sets the node label workload=<value>. Use a second group for a dedicated load-generator node, e.g.
#   NG=loadgen ITYPE=c6i.2xlarge WORKLOAD=loadgen ./cpu-nodegroup.sh
set -euo pipefail
R=${REGION:?set REGION, e.g. export REGION=eu-west-2}; CLUSTER=${CLUSTER:-inference-eks}; NG=${NG:-cpu-system}
COUNT=${COUNT:-1}; ITYPE=${ITYPE:-m5.xlarge}; DISK=${DISK:-100}
ROLE_ARN=$(aws iam get-role --role-name $CLUSTER-gpu-node-role --query Role.Arn --output text)
VPC=$(aws eks describe-cluster --region $R --name $CLUSTER --query cluster.resourcesVpcConfig.vpcId --output text)
SUBNETS=$(aws ec2 describe-subnets --region $R --filters Name=vpc-id,Values=$VPC Name=tag:Name,Values='*SubnetPrivate*' --query 'Subnets[].SubnetId' --output text)
# Launch template: without it EC2 defaults the IMDS hop limit to 1, which blocks pods from IMDS credentials.
TMP=$(mktemp -d); LT=$CLUSTER-$NG-lt
cat > $TMP/lt.json <<JSON
{"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"VolumeSize":$DISK,"VolumeType":"gp3","DeleteOnTermination":true}}],
 "MetadataOptions":{"HttpTokens":"required","HttpPutResponseHopLimit":2}}
JSON
aws ec2 create-launch-template --region $R --launch-template-name $LT --launch-template-data file://$TMP/lt.json >/dev/null
aws eks create-nodegroup --region $R --cluster-name $CLUSTER --nodegroup-name $NG \
  --node-role $ROLE_ARN --subnets $SUBNETS --instance-types $ITYPE --ami-type AL2023_x86_64_STANDARD \
  --scaling-config minSize=$COUNT,maxSize=$COUNT,desiredSize=$COUNT --launch-template name=$LT,version=1 \
  --labels workload=${WORKLOAD:-system} --query 'nodegroup.[nodegroupName,status]' --output text
