# Qwen3-235B on Amazon EKS: NVIDIA Dynamo KV-aware routing vs vLLM

Serves [nvidia/Qwen3-235B-A22B-NVFP4](https://huggingface.co/nvidia/Qwen3-235B-A22B-NVFP4) on Amazon EKS with [NVIDIA Dynamo](https://github.com/ai-dynamo/dynamo) and with plain vLLM on the same engine, and measures what Dynamo's KV-aware routing adds on requests that share long prefixes. It doubles as a guide to deploying a large model on Dynamo: aggregated serving with round-robin or KV routing, and disaggregated prefill/decode with KV moved over EFA.

The model is a mixture of experts (235B total, 22B active parameters per token) quantized by NVIDIA to NVFP4: ungated, ~125 GiB of weights. It runs on 2 x `g7e.24xlarge`, each with 4 NVIDIA RTX PRO 6000 Blackwell Server Edition GPUs (96 GB) and 2 EFA devices, 8 GPUs in total. Each vLLM worker uses 2 GPUs (TP=2), so every setting has 4 workers.

## Results: requests that share long prefixes
AIPerf 0.13.0 from an in-cluster runner pod, 3 runs per setting, mean values, zero request errors. Same engine everywhere: `nvcr.io/nvidia/ai-dynamo/vllm-runtime:1.6.2` (vLLM 0.31.0). Changes vs vLLM are shown only where the 95% confidence intervals do not overlap.

Workload (`load-test/long-prefix.yaml`): 128 shared 8192-token prefixes; each request = one of them chosen at random + a unique 256-token question, 128-token answer, concurrency 32. Many requests reusing a few long contexts is common in coding assistants, RAG and agents; this is a synthetic single-turn version of it.

The prefixes total ~1.05M tokens: more than one worker's KV cache (~466k tokens), less than all four (~1.86M). Round robin sends every prefix to every worker, so each worker keeps evicting prefixes it needs again and recomputes them. The KV router sends each prefix to the worker that already caches it, so it is computed once and reused.

| Metric | vLLM | Dynamo, round robin | Dynamo, KV router |
|---|---|---|---|
| Req/s | 4.01 | 4.15 | 9.08 (2.3x) |
| TTFT p50 (ms) | 1,003 | 992 | 110 (-89%) |
| TTFT p99 (ms) | 4,168 | 4,303 | 676 (-84%) |
| ITL avg (ms) | 54.1 | 53.4 | 26.2 (-52%) |

![long-prefix: requests/s, TTFT p50 and inter-token latency per setting](figures/long-prefix-summary.png)

- **2.3x the requests/s and 89% lower median TTFT:** most requests reuse a cached prefix instead of recomputing 8k tokens.
- **Faster streaming too:** fewer long recomputations interrupt the requests that are decoding, so inter-token latency drops by about half.
- **Without the KV router, Dynamo and vLLM perform the same:** the gain comes from the routing, not the serving layer. Dynamo round robin is the control that shows this; the disaggregated settings below are deployment examples and are not part of these results.

## What is in this folder
```
cluster/        scripts: create-cluster.sh, nodegroup.sh, cpu-nodegroup.sh, efs.sh, teardown.sh
  efa-nccl/     NCCL all-reduce test across the GPU nodes to verify EFA
manifests/      model-cache-pvcs.yaml, model-download.yaml, dynamo-platform-values.yaml
  dynamo/       DynamoGraphDeployments: agg.yaml, agg-kv.yaml, disagg.yaml, disagg-3p1d.yaml
  vllm/         plain vLLM: workers.yaml + router-rr.yaml (round robin)
load-test/      long-prefix.yaml (AIPerf config), aiperf-runner.yaml, results-pvc.yaml, runner-shell.sh
results/        AIPerf aggregates behind the table above
figures/        the chart above
```

## Settings
Every setting uses all 8 GPUs: deploy one at a time. The label is what `load-test/runner-shell.sh` detects and names the results folder after. The results above use the first three rows; the two disaggregated settings are deployment examples (they need the EFA check in step 3).

| Label | Setting | Files |
|---|---|---|
| `qwen3-235b-vllm-4x-rr` | vLLM: 4 workers behind the [vLLM Router](https://github.com/vllm-project/router), round robin | `manifests/vllm/workers.yaml` + `manifests/vllm/router-rr.yaml` |
| `qwen3-235b-agg-4x-rr` | Dynamo: 4 workers, round robin | `manifests/dynamo/agg.yaml` |
| `qwen3-235b-agg-4x-kv` | Dynamo: 4 workers, KV router | `manifests/dynamo/agg-kv.yaml` |
| `qwen3-235b-disagg-2p2d-kv` | Dynamo: 2 prefill + 2 decode workers, KV moved over EFA with GPUDirect RDMA | `manifests/dynamo/disagg.yaml` |
| `qwen3-235b-disagg-3p1d-kv` | Dynamo: 3 prefill + 1 decode workers | `manifests/dynamo/disagg-3p1d.yaml` |

The vLLM workers use the same image, engine flags, resources and weights as the Dynamo workers, so only the serving layer differs. A request-level router sits in front of both (Dynamo's frontend, the vLLM Router); a plain Kubernetes Service would balance TCP connections, not requests.

## Prerequisites
- Tools: AWS CLI v2, `eksctl`, `kubectl`, `helm`, and `jq`.
- AWS credentials that can create EKS, EC2, IAM, EFS and CloudFormation resources.
- EC2 On-Demand quota for the G and VT instance family of at least 192 vCPUs (2 x `g7e.24xlarge`) in the target region.
- Outbound internet from the cluster: images from `nvcr.io` and `public.ecr.aws`, weights from Hugging Face, the vLLM Router and AIPerf from PyPI.

All commands run from this folder. Set the environment once:
```
export REGION=us-east-1              # any region that offers g7e.24xlarge
export CLUSTER=inference-eks         # every script reads CLUSTER (default inference-eks)
export NS=dynamo-system
```

## 1. Create the cluster (~30 min)
Pick the Availability Zone for the GPU nodes (one that offers `g7e.24xlarge`; both nodes go in the same zone for EFA):
```
export AZ=us-east-1a
```
Create the control plane and VPC, the GPU node group (EKS NVIDIA AL2023 AMI, one EFA interface per network card, cluster placement group) and a CPU node group for system pods:
```
REGION=$REGION AZ=$AZ ./cluster/create-cluster.sh
REGION=$REGION AZ=$AZ ITYPE=g7e.24xlarge COUNT=2 ./cluster/nodegroup.sh
aws eks wait nodegroup-active --region $REGION --cluster-name $CLUSTER --nodegroup-name gpu-${AZ##*-}
REGION=$REGION ./cluster/cpu-nodegroup.sh
aws eks wait nodegroup-active --region $REGION --cluster-name $CLUSTER --nodegroup-name cpu-system
kubectl get nodes -L workload,node.kubernetes.io/instance-type,topology.kubernetes.io/zone
```
GPU nodes are labeled `workload=inference-gpu` and tainted `nvidia.com/gpu=true:NoSchedule`; the CPU node is labeled `workload=system`. The GPU node group is created with the AWS CLI because `eksctl` does not pick the NVIDIA AMI for `g7e`. To create the nodes without a placement group, add `PLACEMENT=false`.

## 2. GPU Operator, EFA device plugin and EFS (~10 min)
```
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia
helm repo add eks https://aws.github.io/eks-charts
helm repo update
helm install gpu-operator nvidia/gpu-operator -n gpu-operator --create-namespace \
  --set driver.enabled=false --set toolkit.enabled=false --wait
helm install aws-efa-k8s-device-plugin eks/aws-efa-k8s-device-plugin -n kube-system \
  --set 'tolerations[0].key=nvidia.com/gpu' --set 'tolerations[0].operator=Exists' --set 'tolerations[0].effect=NoSchedule'
REGION=$REGION ./cluster/efs.sh
kubectl get nodes -l workload=inference-gpu -o custom-columns='NAME:.metadata.name,GPU:.status.allocatable.nvidia\.com/gpu,EFA:.status.allocatable.vpc\.amazonaws\.com/efa'
```
The AMI ships the driver and container toolkit, so the GPU Operator installs neither; repeat both `--set` flags on any `helm upgrade`. Expect `GPU: 4` and `EFA: 2` on each GPU node. `efs.sh` creates the EFS file system, its mount targets, the EFS CSI driver (Pod Identity) and the `efs-sc` StorageClass that holds the shared model weights.

## 3. Verify EFA with an NCCL test (~10 min, only for the disaggregated settings)
The aggregated settings keep each worker inside one node and never use EFA, so skip this step (and the EFA device plugin in step 2) if you only deploy those. The disaggregated settings move KV cache between nodes over EFA, so check it first. This runs an NCCL all-reduce across the two GPU nodes with the [MPI Operator](https://github.com/kubeflow/mpi-operator), to check that traffic between nodes uses EFA and not TCP. `run.sh` reads the GPU count, EFA devices and hugepages from the GPU nodes and fills in `nccl-tests.yaml`.
```
kubectl apply --server-side -f https://raw.githubusercontent.com/kubeflow/mpi-operator/v0.8.2/deploy/v2beta1/mpi-operator.yaml
kubectl -n mpi-operator rollout status deploy/mpi-operator
GPUS_PER_NODE=1 EFA_PER_NODE=1 ./cluster/efa-nccl/run.sh                  # network only: one rank per node, one EFA device
kubectl logs -f -l training.kubeflow.org/job-role=launcher --tail=-1
kubectl delete mpijob nccl-tests
./cluster/efa-nccl/run.sh                                                 # full node: all 4 GPUs and 2 EFA devices per node
kubectl logs -f -l training.kubeflow.org/job-role=launcher --tail=-1
kubectl delete mpijob nccl-tests
```
Check the launcher logs:
- `NET/OFI Selected provider is efa` on every rank, and no `NET/Socket` (that would mean a fallback to TCP).
- Channel lines ending in `via NET/Libfabric/<n>/GDRDMA`: GPUDirect RDMA, which the disaggregated settings use to move KV cache.
- `Out of bounds values : 0 OK`.
- In the network-only run, bus bandwidth for large messages (512 MB and up) close to one EFA device's line rate: the instance's network bandwidth divided by its number of EFA devices.

`GIN only supports RDMA transport` and `Failed to initialize GDRCopy` are harmless warnings. If a full-node run is well below the network-only run, the limit is the GPU links inside a node, not EFA.

## 4. Download the weights and install the Dynamo platform (~30 min)
```
kubectl create namespace $NS
kubectl apply -n $NS -f manifests/model-cache-pvcs.yaml
kubectl apply -n $NS -f manifests/model-download.yaml
kubectl wait -n $NS --for=condition=complete --timeout=60m -f manifests/model-download.yaml
```
The weights land once in a Hugging Face cache on EFS; every worker mounts it with `HF_HUB_OFFLINE=1`, so no worker downloads anything.
```
helm fetch https://helm.ngc.nvidia.com/nvidia/ai-dynamo/charts/dynamo-platform-1.6.2.tgz
helm install dynamo-platform dynamo-platform-1.6.2.tgz -n $NS -f manifests/dynamo-platform-values.yaml
kubectl get pods -n $NS -o wide       # operator Running on the CPU node
```
The plain vLLM settings need no install.

## 5. Deploy a setting
Dynamo, for example the KV router:
```
kubectl apply -n $NS -f manifests/dynamo/agg-kv.yaml
kubectl get pods -n $NS -o wide -w    # frontend on the CPU node, 4 workers on the GPU nodes
```
vLLM, for example round robin:
```
kubectl apply -n $NS -f manifests/vllm/workers.yaml
kubectl apply -n $NS -f manifests/vllm/router-rr.yaml
```
Workers take about 10 min to become ready (weights from EFS, then compilation and CUDA graph capture). Check that the model is served and answers:
```
SVC=$(kubectl get svc -n $NS -o name | grep -E 'frontend$|vllm-router-' | head -1)
kubectl port-forward -n $NS $SVC 8000:8000 &
curl -s localhost:8000/v1/models | jq -r '.data[].id'      # nvidia/Qwen3-235B-A22B-NVFP4 (empty until the workers register)
curl -s localhost:8000/v1/chat/completions -H 'Content-Type: application/json' -d '{"model":"nvidia/Qwen3-235B-A22B-NVFP4","messages":[{"role":"user","content":"Say hello in five words."}],"max_tokens":64,"chat_template_kwargs":{"enable_thinking":false}}' | jq -r '.choices[0].message.content'
kill %1
```
To switch settings, delete the current one first (`kubectl delete -n $NS -f <file>` for each file applied): every setting holds all 8 GPUs, so a new one stays `Pending` until the old one is gone.

For the disaggregated settings, confirm that KV moves over EFA: a prefill worker's log should contain `Backend LIBFABRIC was instantiated`. A wrong backend does not fail; it falls back to TCP and time to first token rises to many seconds.

## 6. Run the load test and compare the settings
A separate CPU node runs the load generator, so it never competes with the frontend or the router:
```
REGION=$REGION NG=loadgen ITYPE=c6i.2xlarge WORKLOAD=loadgen ./cluster/cpu-nodegroup.sh
aws eks wait nodegroup-active --region $REGION --cluster-name $CLUSTER --nodegroup-name loadgen
kubectl apply -n $NS -f load-test/results-pvc.yaml
kubectl create configmap aiperf-configs -n $NS --from-file=load-test/long-prefix.yaml
kubectl apply -n $NS -f load-test/aiperf-runner.yaml
kubectl wait -n $NS --for=condition=Ready pod/aiperf-runner --timeout=600s
```
With one setting deployed and serving, open a shell in the runner pod. `runner-shell.sh` detects the setting and sets `INFERENCE_URL`, `MODEL_NAME` and `LABEL`:
```
./load-test/runner-shell.sh
```
Inside the pod (10–25 min per setting: 3 runs of 1,000 requests, each after a warmup):
```
aiperf profile --config /configs/long-prefix.yaml
exit
```
Results land in `/results/$LABEL/long-prefix/` on the shared volume. For each other setting you want to compare, deploy it (step 5), then open the runner shell and run AIPerf again; the runner pod stays.

`poolSize` in `long-prefix.yaml` is sized for this hardware. For other GPUs or worker counts, set it so the prefixes together exceed one worker's KV cache but fit in all workers' caches together (vLLM logs `GPU KV cache size: N tokens` at startup).

When every setting has run, copy the aggregates out (this overwrites the files in `results/` for the labels you ran) and print the table:
```
kubectl exec -n $NS aiperf-runner -- bash -c 'cd /results && find . -path "*/long-prefix/aggregate/*" -name profile_export_aiperf_aggregate.json | tar czf /tmp/agg.tgz -T -'
kubectl cp -n $NS aiperf-runner:/tmp/agg.tgz ./agg.tgz && tar xzf agg.tgz -C results && rm agg.tgz
for d in results/*/long-prefix/aggregate; do
  jq -r --arg s "$(basename $(dirname $(dirname $d)))" '.metrics | [$s, (.request_throughput_avg.mean*100|round/100), (.time_to_first_token_p50.mean|round), (.inter_token_latency_avg.mean*10|round/10)] | @tsv' $d/profile_export_aiperf_aggregate.json
done        # setting, req/s, TTFT p50 (ms), ITL avg (ms)
```
Each aggregate holds, per metric, the mean, standard deviation and 95% confidence interval (`ci_low`, `ci_high`) over the 3 runs. Two settings differ for real only if their intervals do not overlap.

### Run your own test
- **Another workload:** copy `load-test/long-prefix.yaml`, change the dataset (`isl`, `osl`, prefix `poolSize` and `length`) or the `concurrency`, load it with `kubectl create configmap aiperf-configs -n $NS --from-file=<your file> --dry-run=client -o yaml | kubectl apply -f -`, and run `aiperf profile --config /configs/<your file>` in the runner shell. Keep `artifacts.dir` ending in `${LABEL}/<name>` so each setting gets its own folder.
- **Your own model:** replace the model name, the weights download (`model-download.yaml`) and the engine flags and GPU counts in the manifests; keep the vLLM and Dynamo workers identical so only the serving layer differs.
- **Another endpoint:** `./load-test/runner-shell.sh --url URL --label NAME`.
- **Other tools:** any OpenAI-compatible load generator works against the same URL.

## Model and tuning notes
- **KV router tuning:** the router scores each worker by uncached prompt blocks x prefill load scale + active decode blocks. With the default scale of 1, an 8k-token cache hit can lose to a small difference in decode load, so the router often picks an uncached worker. `agg-kv.yaml` sets `--router-prefill-load-scale 10`, which made cache hits win (9.08 req/s here; in an earlier run with the default scale, about 5.2).
- **KV events:** the Dynamo workers publish KV cache events (`--kv-events-config`). Without them the router sees no cached blocks and routes on load alone.
- **NVFP4 on RTX PRO 6000:** vLLM selects FlashInfer CUTLASS kernels for the NVFP4 linear and MoE layers and FlashInfer attention; no extra flags are needed. The checkpoint sets an FP8 KV cache.
- **Memory per worker (TP=2):** ~62.6 GiB of weights per GPU and ~20.9 GiB of KV cache per GPU, which vLLM reports as ~466k tokens per worker.
- **Shared memory and compile cache:** each worker mounts a memory-backed `/dev/shm` for NCCL between its 2 GPUs, and a local `emptyDir` compile cache; several workers compiling into one EFS directory fail with `Stale file handle`.
- **Qwen3 thinking:** replies start with a `<think>` block; use a few hundred `max_tokens`, or disable thinking per request with `"chat_template_kwargs":{"enable_thinking":false}`.

## Clean up
Stop GPU billing between sessions by scaling the GPU node group to 0, or delete everything:
```
aws eks update-nodegroup-config --region $REGION --cluster-name $CLUSTER --nodegroup-name gpu-${AZ##*-} --scaling-config minSize=0,maxSize=2,desiredSize=0
REGION=$REGION ./cluster/teardown.sh
```
`teardown.sh` deletes the node groups, launch templates, EFA security group, placement group, the EFS file system (including the cached weights), the cluster and the IAM roles it created. It only touches resources that belong to this cluster (found through its node groups, its VPC and its Pod Identity association, not by name alone), and exits non-zero and lists anything it could not delete or verify. If the cluster is already gone, it skips the IAM roles, EFS and VPC-scoped resources and tells you what to check by hand.
