# install-zymtrace-profiler — Reference

Detailed material the SKILL.md links to but does not inline. Read on demand.

---

## Other install methods

### kubectl manifest (no Helm)

Quickest path for k8s clusters without Helm. CPU profiling out of the box; GPU profiling has fewer configuration options.

```bash
kubectl create namespace zymtrace
kubectl apply -n zymtrace -f https://helm.zystem.io/k8s-manifests/profiler/deploy.yaml
```

To change the `-collection-agent` target, download first and edit:
```bash
curl -O https://helm.zystem.io/k8s-manifests/profiler/deploy.yaml
# edit deploy.yaml — find the args list, set -collection-agent=<host>:<port>
kubectl apply -n zymtrace -f deploy.yaml
```

For GPU profiling, use Helm instead — the manifest path doesn't expose `gpuProfiler.enabled`.

### Docker (single host)

Canonical command (CPU + GPU profiling, includes the host-path mount that lets workloads pick up the CUDA profiler library):

```bash
docker run --cgroupns=host --pid=host --privileged --net=host \
  -v /etc/machine-id:/etc/machine-id:ro \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /sys/kernel/debug:/sys/kernel/debug:ro \
  -v /var/lib/zymtrace/profiler:/opt/zymtrace-cuda-profiler \
  --rm -d --name zymtrace-profiler \
  ghcr.io/zystem-io/zymtrace-pub-profiler:<VERSION> \
  --disable-tls \
  --collection-agent <gateway-host>:<port> \
  --enable-gpu-metrics \
  --nvml-auto-scan
```

Notes:
- The `-v /var/lib/zymtrace/profiler:/opt/zymtrace-cuda-profiler` mount is **required for GPU profiling** — the container extracts the CUDA and ROCm profiler libraries to this host path, and your GPU workloads later mount the same path and load them (`CUDA_INJECTION64_PATH` on NVIDIA, `ROCP_TOOL_LIBRARIES` + `ROCPROFILER_REGISTER_LIBRARY` on AMD).
- Use `:443` + drop `--disable-tls` when pointing at an HTTPS endpoint (e.g. `--collection-agent zymtrace.example.com:443`).
- For **CPU-only** profiling, drop both `-v /var/lib/zymtrace/profiler:/opt/zymtrace-cuda-profiler` and the `--enable-gpu-metrics --nvml-auto-scan` flags.
- `--nvml-auto-scan` is fine for first install. Switch to `--nvml-path=/path/to/libnvidia-ml.so` once you know the path (saves startup scan).
- For service-token auth (`auth.serviceToken.enabled: true` on the backend), add `--auth-token "$ZYMTRACE_AUTH_TOKEN"`.
- Resolve the image tag `<VERSION>` from the changelog (<https://docs.zymtrace.com/changelog>, newest at the top) — there's no Helm repo to `helm search` on this path. Use the latest release; the backend should run it too.

### Binary (bare-metal)

#### Download + extract
```bash
# AMD64
curl -LO https://dl.zystem.io/zymtrace/<VERSION>/amd64/zymtrace-profiler.tar.gz
# ARM64
# curl -LO https://dl.zystem.io/zymtrace/<VERSION>/arm64/zymtrace-profiler.tar.gz

sudo tar -xzvf zymtrace-profiler.tar.gz -C / --no-same-owner
```

Resolve `<VERSION>` from the changelog (<https://docs.zymtrace.com/changelog>, newest at the top) — no Helm repo to `helm search` here. Use the latest release (the backend should run it too) and tell the user which one you're pinning.

#### Run option A — `nohup` background (quickest for ad-hoc testing)
```bash
sudo nohup /opt/zymtrace/profiler/zymtrace-profiler \
  --collection-agent <gateway-host>:443 \
  --enable-gpu-metrics \
  --nvml-auto-scan \
  --auth-token "$ZYMTRACE_AUTH_TOKEN" \
  > ./zymtrace-profiler.log 2>&1 &
```

Use `:80` + `--disable-tls` if pointing at a NodePort / in-cluster service without TLS. `--auth-token` is needed only when the backend has `auth.serviceToken.enabled: true`.

#### Run option B — systemd (persistent service)

```ini
# /etc/systemd/system/zymtrace.service
[Unit]
Description=zymtrace profiler service
After=network.target

[Service]
Type=simple
ExecStart=/opt/zymtrace/profiler/zymtrace-profiler \
  --collection-agent <gateway-host>:443 \
  --enable-gpu-metrics \
  --nvml-auto-scan
Restart=always
RestartSec=10
WorkingDirectory=/opt/zymtrace/profiler

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now zymtrace
sudo journalctl -u zymtrace -f
```

For CPU-only profiling on bare-metal, drop `--enable-gpu-metrics --nvml-auto-scan` from either form.

For an external HTTPS backend with service-token auth, set `ZYMTRACE_AUTH_TOKEN` in the environment (or `EnvironmentFile=/etc/zymtrace/env` for the systemd unit).

---

## CUDA version requirement

GPU profiling requires **CUDA 12.x or higher**. CUDA 11.x and earlier are not supported — the CUDA profiler library uses CUPTI features that only exist from CUDA 12.0 onward.

Both AMD64/x86_64 and ARM64 architectures are supported (e.g. Grace Hopper).

Check the runtime. The kubectl-label path works from anywhere; the `nvidia-smi` paths assume access this skill usually lacks:

```bash
# Preferred — reads NVIDIA GPU operator labels. Works from any kubectl-authed shell.
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.labels.nvidia\.com/cuda\.runtime-version\.major}{"\n"}{end}' | sort -u

# Fallback A — exec into an existing GPU pod (works if one is already running)
kubectl exec -n <NS> <gpu-pod> -- nvidia-smi | grep "CUDA Version"

# Fallback B — ask the user to run it themselves on a GPU node and report back
#   $ nvidia-smi
#   The "CUDA Version" column reports the maximum runtime the driver supports.
```

The skill typically does **not** have SSH or node-shell access, so don't assume `nvidia-smi` runs in Claude's session. Use the kubectl label or a `kubectl exec` into a workload pod when you can; otherwise hand the command to the user.

If the customer is on CUDA 11.x, recommend either:
1. CPU-only profiling now, upgrade CUDA later.
2. Pause the install until they bump the CUDA toolkit and driver.

### ROCm version requirement (AMD)

AMD GPU profiling requires **ROCm 7.x or higher** on **x86_64**; RCCL straggler detection needs **ROCm 7.1 or higher**. Check the version the workload image ships:

```bash
kubectl exec -n <NS> <amd-gpu-pod> -- cat /opt/rocm/.info/version
```

Older than 7.x → offer CPU-only profiling until the image moves to ROCm 7.x.

---

## NVML library path

The profiler needs to load `libnvidia-ml.so` to collect GPU metrics. Two ways to find it:

| Flag | Behavior |
|------|---------|
| `--nvml-auto-scan` | Scans common paths at startup, prints the one it found. Use **once** to discover; switch to explicit path afterwards. |
| `--nvml-path=/path/to/libnvidia-ml.so` | Explicit path. Faster startup. Recommended for production. |

Common paths by distro:
- Ubuntu/Debian: `/usr/lib/x86_64-linux-gnu/libnvidia-ml.so.1`
- RHEL/CentOS: `/usr/lib64/libnvidia-ml.so.1`
- Container with NVIDIA runtime: `/usr/lib/x86_64-linux-gnu/libnvidia-ml.so.1` (mounted from host)

To find it on a running pod:
```bash
kubectl exec -n <NS> <profiler-pod> -- find / -name 'libnvidia-ml*' 2>/dev/null
```

After auto-scan, the profiler logs the discovered path — grep for it:
```bash
kubectl logs -n <NS> <profiler-pod> | grep -i nvml
```

### AMD SMI library path (AMD GPU metrics)

AMD GPU metrics come from AMD SMI (`libamd_smi.so`), plus `libdrm_amdgpu.so.1` for GPU names, memory metrics and driver info. **There is no auto-scan for AMD.** The agent tries the standard paths, locally and on the host through `/proc/1/root`: `/opt/rocm/lib`, `/opt/rocm/lib64`, `/usr/lib`, `/usr/lib64`.

| Flag | Behavior |
|------|---------|
| `--amdsmi-path=/path/to/libamd_smi.so` | Explicit AMD SMI path, tried before the standard paths. Needed when ROCm is installed outside `/opt/rocm` (e.g. a versioned prefix only). |
| `--libdrm-path=/path/to/libdrm_amdgpu.so.1` | Explicit libdrm path. Without libdrm, activity, power, temperature and clock metrics still work, but GPU names, memory metrics and driver info are missing. |

To find them on the host from the profiler pod:
```bash
kubectl exec -n <NS> <profiler-pod> -- sh -c 'find /proc/1/root/opt /proc/1/root/usr -name "libamd_smi.so*" -o -name "libdrm_amdgpu.so*" 2>/dev/null'
```
Pass the host path without the `/proc/1/root` prefix; the agent also tries it under `/proc/1/root`.

---

## PC sampling

PC sampling is the **deepest GPU profiling mode** zymtrace offers — it captures stall reasons and instruction-level disassembly per kernel (SASS on NVIDIA, AMD ISA on AMD). This is the level you reach for when you need to know *exactly* which instruction is bottlenecked.

It's off by default, and each vendor gates it differently. **NVIDIA** requires the **workload process** to start with elevated privileges. **AMD** requires ROCprofiler's beta gate, which AMD warns can freeze the hardware (see [§ AMD (ROCm)](#amd-rocm)). Either way, enabling it is a per-workload decision, not a profiler-agent setting — the agent's libraries are already installed and ready; turning on PC sampling is something the workload sets.

### How NVIDIA gates it

Per [CVE-2024-0090](https://nvidia.custhelp.com/app/answers/detail/a_id/5551), NVIDIA restricts profiling APIs to admin users by default (`RmProfilingAdminOnly=1` in the driver). PC sampling falls under that restriction, which means the workload must run with either:

- **Kubernetes**: `securityContext.privileged: true` on the workload pod, OR
- **Bare-metal / Docker**: start the process with `sudo` (or run the container `--privileged`).

### Enable on Kubernetes

On the **workload** pod (not the profiler agent):
```yaml
securityContext:
  privileged: true
env:
  - name: CUDA_INJECTION64_PATH
    value: "/opt/zymtrace/profiler/libzymtracecudaprofiler.so"
  - name: ZYMTRACE_CUDAPROFILER__ENABLE_PC_SAMPLING
    value: "true"
```

### Enable on bare-metal / binary

Start the process with `sudo`:
```bash
sudo env RUST_LOG="zymtracecudaprofiler=info" \
  CUDA_INJECTION64_PATH="/opt/zymtrace/profiler/libzymtracecudaprofiler.so" \
  ZYMTRACE_CUDAPROFILER__ENABLE_PC_SAMPLING="true" \
  python -u your_workload.py
```

### Enable host-wide (optional)

If running PC sampling across many workloads, drop the admin-only driver restriction (one-time host config):
```bash
cat /proc/driver/nvidia/params | grep RmProfilingAdminOnly
# If RmProfilingAdminOnly=1, disable the admin-only restriction:
echo "options nvidia NVreg_RestrictProfilingToAdminUsers=0" | sudo tee /etc/modprobe.d/nvidia-pc-sampling.conf
sudo update-initramfs -u && sudo reboot
```
After that, PC sampling works without the `privileged: true` / `sudo` per workload.

### AMD (ROCm)

AMD PC sampling needs a GPU and driver that expose **stochastic PC sampling** through ROCprofiler. Kernel profiling still works where it's unavailable. Set on the **workload**, next to the ROCm library variables, before it starts:

```bash
export ROCPROFILER_PC_SAMPLING_BETA_ENABLED=ON
export ZYMTRACE_ROCMPROFILER__ENABLE_PC_SAMPLING=true
```

- **Hardware risk.** AMD's ROCprofiler-SDK docs warn that PC sampling is a beta feature that can cause **unexpected hardware freezes**, recoverable only by a **cold restart** (power cycle). `ROCPROFILER_PC_SAMPLING_BETA_ENABLED=ON` accepts that risk — it's not a compatibility switch. Enable only where the user can tolerate the disruption, and always with explicit confirmation.
- `ROCPROFILER_PC_SAMPLING_BETA_ENABLED` is ROCprofiler's own gate. If `ZYMTRACE_ROCMPROFILER__ENABLE_PC_SAMPLING` is unset, zymtrace attempts PC sampling when the gate allows it; `false` disables it. If sampling can't be enabled, the profiler logs a warning and keeps profiling kernels.
- **Stays off on some setups (26.12.1+).** zymtrace keeps PC sampling off on ROCm 7.1 and 7.2, and on GPUs with fully host-accessible VRAM such as a bare-metal MI300X, where it crashed or hung the workload. Kernel profiling continues; don't try to force it on there.
- The workload needs `libamd_comgr` for instruction disassembly; without it, samples have no instruction mnemonics. `ZYMTRACE_ROCMPROFILER__ENABLE_PC_OFFSETS=true` adds instruction-offset frames (hidden by default).
- The flamegraph then shows AMD ISA instructions under each kernel (`s_waitcnt`, `buffer_load_*`, `s_barrier`, `v_mfma_*`) and stall reasons below them (`waitcnt`, `arbiter`, `barrier`).

Docs: <https://docs.zymtrace.com/gpu/amd/gpu-metrics#pc-sampling>

### When to use it

Recommend **freely in dev/staging** where the workload pods already run with elevated privs or where convenience trumps least-privilege. In production, enable **on demand** when you need to chase a specific kernel-level bottleneck — flip the workload, capture for a few minutes, flip it back.

---

## Smoke-test GPU profiling (HuggingFace GPU Fryer)

After the agent is running with GPU profiling enabled, run a 500-iteration GPU stress workload to confirm the full path works. Shows up nicely in the UI with cross-language unwinding (CUDA + Rust + Python).

```bash
docker run --gpus all --privileged \
  -v /opt/zymtrace/profiler:/opt/zymtrace/profiler:ro \
  -e RUST_LOG="zymtracecudaprofiler=info" \
  -e ZYMTRACE_CUDAPROFILER__ENABLE_PC_SAMPLING="true" \
  -e CUDA_INJECTION64_PATH="/opt/zymtrace/profiler/libzymtracecudaprofiler.so" \
  --rm -d --name gpu-fryer \
  ghcr.io/huggingface/gpu-fryer:1.1.0 500
```

Within ~30 seconds you should see profiles for `gpu-fryer` in the zymtrace UI with SASS-level disassembly (because PC sampling is on). The `--privileged` flag + `ZYMTRACE_CUDAPROFILER__ENABLE_PC_SAMPLING=true` are the workload-side requirements from § PC sampling.

This is **also useful for customer demos** — short, predictable, no model weights to download.

---

## Profiling real workloads (training and inference)

Installing the profiler agent gets it running on every node — that's the eBPF profiler for CPU code. **GPU profiling additionally requires the GPU profiler library to be loaded into the workload process.** There are two ways to do that: the env vars (recommended), or, on NVIDIA, attaching from the UI.

### Attach without the env var, via the UI (NVIDIA, fallback)

On NVIDIA, the profiler can load the CUDA profiler into matching processes itself — no manifest or env-var changes on the workload. Use it for processes you can't relaunch with `CUDA_INJECTION64_PATH`: the UI marks it **Experimental**, and setting the env var is the recommended, more stable path. In the zymtrace UI: **Settings → Agent Config → CUDA Profiler → Add rule**, set a CEL expression (the same syntax as the query bar, e.g. a container, namespace, or executable), and turn on **Attach (fallback) → Attach without env variable**. Rules apply on the fly; no profiler or workload restart.

The same rule carries the profiler's settings. **GPU profiler config** (tabs **Profiling**, **Sampling**, **Debugging & output**, **Advanced**) takes the `ZYMTRACE_CUDAPROFILER__*` options and applies to **every matching process running the CUDA profiler**, whether it was attached or started with `CUDA_INJECTION64_PATH`. At initial setup, turn on **NCCL collection** and **Model shape** there, or set the env vars ([§ GPU features](#gpu-features-straggler-detection-model-shapes-timeline)).

- **NVTX is not captured when attached this way.** If the user needs NVTX ranges, use the env vars.
- **AMD (ROCm) has no attach or rule-based settings yet** — ROCm workloads must be started with the env vars below.

Docs: <https://docs.zymtrace.com/install/profiler/profiling-gpu-workloads#automatic-profiling>

### Manual profiling via env vars (recommended)

| GPU | Set on the workload | Library (host path the DaemonSet populates: `/var/lib/zymtrace/profiler`; binary install: `/opt/zymtrace/profiler`) |
|---|---|---|
| **NVIDIA (CUDA)** | `CUDA_INJECTION64_PATH` | `libzymtracecudaprofiler.so` |
| **AMD (ROCm)** | `ROCP_TOOL_LIBRARIES` **and** `ROCPROFILER_REGISTER_LIBRARY` | `libzymtracerocmprofiler.so` and `librocprofiler-sdk.so.1` |

The same variables enable profiling for every framework: PyTorch, DDP, FSDP, DeepSpeed, Megatron, JAX, vLLM, SGLang, Dynamo-Triton, TensorRT-LLM, custom CUDA/HIP code. The variation between training and inference is mostly *where* you set them (Slurm prolog, k8s pod spec, Docker `-e`). The ROCm profiler can't attach to an already-running process — restart the workload with the variables set.

**At initial setup, turn on straggler detection and model shapes by default** next to the profiler library variable: `ZYMTRACE_CUDAPROFILER__NCCL=true` and `ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED=true` on NVIDIA, `ZYMTRACE_ROCMPROFILER__MODEL_SHAPE__ENABLED=true` on AMD. The examples below include them. Details and caveats: [§ GPU features](#gpu-features-straggler-detection-model-shapes-timeline).

### Training jobs (the env-var-and-done case)

Training workloads — PyTorch, DDP, FSDP, DeepSpeed, Megatron, custom CUDA — all profile the same way: set `CUDA_INJECTION64_PATH` on the training process, plus the two default feature variables. There's no framework-specific pod spec or launcher tweak needed.

#### Bare-metal / Slurm

The library is at `/opt/zymtrace/profiler/libzymtracecudaprofiler.so` after the binary install.

```bash
# GPU profiling + straggler detection + model shapes (no privileged access required)
env CUDA_INJECTION64_PATH="/opt/zymtrace/profiler/libzymtracecudaprofiler.so" \
    ZYMTRACE_CUDAPROFILER__NCCL="true" \
    ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED="true" \
    python -u train.py
```

```bash
# With PC sampling for deeper SASS-level data (requires sudo — see § PC sampling)
sudo env RUST_LOG="zymtracecudaprofiler=info" \
    CUDA_INJECTION64_PATH="/opt/zymtrace/profiler/libzymtracecudaprofiler.so" \
    ZYMTRACE_CUDAPROFILER__ENABLE_PC_SAMPLING="true" \
    python -u train.py
```

**Set-and-forget pattern**: drop the env vars in `/etc/profile.d/zymtrace.sh` (system-wide) or `~/.bashrc` (per user). Slurm users can put them in the job prolog or sbatch wrapper. Every subsequent Python/PyTorch/etc. launch picks them up automatically.

```bash
# /etc/profile.d/zymtrace.sh
export CUDA_INJECTION64_PATH=/opt/zymtrace/profiler/libzymtracecudaprofiler.so
export ZYMTRACE_CUDAPROFILER__NCCL=true
export ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED=true
```

#### Kubernetes (Job, StatefulSet, multi-node DDP)

Mount the host path that the profiler DaemonSet populates, then set the env var. Same pattern as inference — there's nothing PyTorch-specific.

```yaml
spec:
  template:
    spec:
      volumes:
      - name: zymtrace-profiler
        hostPath:
          path: /var/lib/zymtrace/profiler
          type: Directory
      containers:
      - name: trainer
        env:
        - name: CUDA_INJECTION64_PATH
          value: "/var/lib/zymtrace/profiler/libzymtracecudaprofiler.so"
        - name: ZYMTRACE_CUDAPROFILER__NCCL
          value: "true"
        - name: ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED
          value: "true"
        volumeMounts:
        - name: zymtrace-profiler
          mountPath: /var/lib/zymtrace/profiler
          readOnly: true
```

Multi-node DDP / FSDP / DeepSpeed don't need special treatment — each pod loads the library independently.

### Inference engines (vLLM, SGLang, Dynamo-Triton, TensorRT-LLM)

Inference engines use the same variables. The docs have a tested page per engine, each with Kubernetes, Docker, and binary instructions and a full manifest. **Fetch the engine's page and adapt its manifest** rather than writing one from scratch:

| Engine | NVIDIA | AMD | Docs | Full Kubernetes manifest |
|---|---|---|---|---|
| vLLM | ✓ | ✓ | <https://docs.zymtrace.com/install/profiler/profiling-inference-engines/vllm> | <https://gist.github.com/iogbole/0060415b87d6d8ecff8cdc4b5a3143e4> |
| SGLang | ✓ | ✓ | <https://docs.zymtrace.com/install/profiler/profiling-inference-engines/sglang> | <https://gist.github.com/iogbole/16c39f0915cb4998a7a201c8c0864ba8> |
| NVIDIA Dynamo-Triton | ✓ | — | <https://docs.zymtrace.com/install/profiler/profiling-inference-engines/dynamo-triton> | <https://gist.github.com/iogbole/2fda4ed7e53f70beb2df949d3eb320ef> |
| TensorRT-LLM | ✓ | — | <https://docs.zymtrace.com/install/profiler/profiling-inference-engines/tensorrt-llm> | <https://gist.github.com/iogbole/2cba56573253f0f9e1caf86d1953929e> |

The pod-spec pattern every engine page uses, plus the two default feature variables (NVIDIA shown; for AMD swap `CUDA_INJECTION64_PATH` for the two ROCm variables above, use `ZYMTRACE_ROCMPROFILER__RCCL` and `ZYMTRACE_ROCMPROFILER__MODEL_SHAPE__ENABLED`, and use `amd.com/gpu` as the GPU resource):

```yaml
spec:
  hostIPC: true                     # engines use shared memory for IPC
  containers:
  - name: engine
    env:
    - name: CUDA_INJECTION64_PATH
      value: /opt/zymtrace/profiler/libzymtracecudaprofiler.so
    - name: ZYMTRACE_CUDAPROFILER__NCCL               # straggler detection (tensor-parallel collectives)
      value: "true"
    - name: ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED
      value: "true"
    resources:
      limits:
        nvidia.com/gpu: 1
    volumeMounts:
    - name: zymtrace-profiler
      mountPath: /opt/zymtrace/profiler
      readOnly: true
  volumes:
  - name: zymtrace-profiler
    hostPath:
      path: /var/lib/zymtrace/profiler
      type: Directory
```

Docker equivalent: `-v /var/lib/zymtrace/profiler:/opt/zymtrace/profiler:ro -e CUDA_INJECTION64_PATH=/opt/zymtrace/profiler/libzymtracecudaprofiler.so -e ZYMTRACE_CUDAPROFILER__NCCL=true -e ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED=true --ipc=host`. AMD Docker also needs `--device /dev/kfd --device /dev/dri --group-add video`.

Engine-specific notes:

- **vLLM** — exposes Prometheus metrics by default; zymtrace collects them. Port 8000. ROCm image: `vllm/vllm-openai-rocm`.
- **SGLang** — only exposes metrics when started with **`--enable-metrics`** (SGLang's own flag, needed only if the user wants SGLang metrics in zymtrace). Port 30000.
- **NVIDIA Dynamo-Triton** — NVIDIA only, container image only. Serves a model repository (`--model-repository`); the docs example uses the vLLM backend. Inference on port 8000, metrics on port 8002 (collected by default).
- **TensorRT-LLM** — NVIDIA only. Docker needs NVIDIA's recommended `--ulimit memlock=-1 --ulimit stack=67108864`. zymtrace collects GPU profiles and GPU metrics; there are no TensorRT-LLM framework metrics.
- **CUDA and HIP graphs** are supported out of the box; engines use them by default. Don't disable graphs (e.g. `--enforce-eager`) to make profiling work. On NVIDIA, graph launches are sampled (`ZYMTRACE_CUDAPROFILER__GRAPH_SAMPLING__*`, see the env var table). One exception: full-depth **Model Layer** attribution (model shapes) needs `--enforce-eager` — use it only for a short diagnostic run; it changes performance, so never quote eager timings as production numbers. See § GPU features.
- **PC sampling** is the only reason to add `privileged: true` / `--privileged` to an engine (NVIDIA). On AMD it needs ROCprofiler's beta gate instead, with a hardware-freeze risk. See § PC sampling.
- Kernels are profiled only while the engine is serving requests — send traffic before checking the flamegraph.

**Verify** the library loaded by adding to the engine's environment:
- NVIDIA: `RUST_LOG=zymtracecudaprofiler=info` + `ZYMTRACE_CUDAPROFILER__QUIET=false` → the engine log shows `loaded zymtrace CUDA profiler version ...`.
- AMD: `RUST_LOG=zymtracerocmprofiler=info` + `ZYMTRACE_ROCMPROFILER__QUIET=false` → the engine log shows `zymtracerocmprofiler` lines.

---

## GPU features: straggler detection, model shapes, timeline

All three are **off by default** in the profiler and none is a profiler chart value. **At initial setup, turn on straggler detection and model shapes for every GPU workload** — they cost little (model shapes add about 25 MB per worker process), straggler detection only reports for jobs that run NCCL collectives, and model shapes only for PyTorch processes. Both are **workload** env vars (set on the profiled process, not the agent). High-resolution profiling stays on demand: a short-lived rule, never a default.

| Feature | Switch | Requires |
|---|---|---|
| GPU straggler detection (NCCL / RCCL metrics) | NVIDIA: `ZYMTRACE_CUDAPROFILER__NCCL=true` on **every process of the job**, or a CUDA Profiler rule's **NCCL collection**. AMD: `ZYMTRACE_ROCMPROFILER__RCCL=true` on every process (env var only) | NVIDIA **NCCL 2.27+**, or AMD **RCCL from ROCm 7.1+**; communicators of ≥3 ranks |
| Model shapes (Models page, Model Layer frames) | NVIDIA: `ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED=true`, or a CUDA Profiler rule's **Model shape**. AMD: `ZYMTRACE_ROCMPROFILER__MODEL_SHAPE__ENABLED=true` (env var only). Plus **Settings → Feature Flags → Models** | PyTorch model loaded in a profiled process |
| High-resolution profiling (GPU timeline) | Short-lived Agent Config rule — not an install setting | NVIDIA (UI); see [`analyze-gpu-timeline`](../analyze-gpu-timeline/SKILL.md) |

### Straggler detection (NCCL)

Recommend it for every multi-GPU job. Detection + NCCL metrics work **without** CUDA profiling, but drilling into the CUDA flamegraph needs it — set both. `torchrun` passes env to its workers; `srun` passes it to tasks by default.

Check NCCL version first (must be ≥ 2.27):
```bash
python -c "import torch; print(torch.cuda.nccl.version())"   # tuple, e.g. (2, 29, 2)
```

Kubernetes (workload container):
```yaml
env:
  - name: CUDA_INJECTION64_PATH
    value: "/opt/zymtrace/profiler/libzymtracecudaprofiler.so"
  - name: ZYMTRACE_CUDAPROFILER__NCCL
    value: "true"
```

Docker:
```bash
docker run ... \
  -v /var/lib/zymtrace/profiler:/opt/zymtrace/profiler:ro \
  -e CUDA_INJECTION64_PATH=/opt/zymtrace/profiler/libzymtracecudaprofiler.so \
  -e ZYMTRACE_CUDAPROFILER__NCCL="true" \
  --ipc=host ...
```

Binary / Slurm:
```bash
env CUDA_INJECTION64_PATH=/opt/zymtrace/profiler/libzymtracecudaprofiler.so \
    ZYMTRACE_CUDAPROFILER__NCCL="true" \
    torchrun --nproc-per-node=8 train.py

# Slurm
export CUDA_INJECTION64_PATH=/opt/zymtrace/profiler/libzymtracecudaprofiler.so
export ZYMTRACE_CUDAPROFILER__NCCL="true"
srun python train.py
```

**AMD (RCCL):** set `ZYMTRACE_ROCMPROFILER__RCCL=true` on every process of the job, next to the ROCm library variables, and (re)start it — AMD settings are env vars only. Needs **RCCL from ROCm 7.1 or newer**. Results land on **GPU Stragglers → AMD**. RCCL uses the same `nccl.*` metric keys; the MCP straggler tools take `gpu_vendor: amd`. **Possible causes** are only checked on NVIDIA GPUs so far.

```bash
env ROCP_TOOL_LIBRARIES=/opt/zymtrace/profiler/libzymtracerocmprofiler.so \
    ROCPROFILER_REGISTER_LIBRARY=/opt/zymtrace/profiler/librocprofiler-sdk.so.1 \
    ZYMTRACE_ROCMPROFILER__RCCL="true" \
    torchrun --nproc-per-node=8 train.py
```

**From the UI (NVIDIA):** Settings → Agent Config → CUDA Profiler → **Add rule** → CEL expression → **GPU profiler config → Profiling → NCCL collection** on → **Add rule**. It applies to every matching process running the CUDA profiler, including ones started with `CUDA_INJECTION64_PATH`. For processes without the env var, also turn on **Attach without env variable** in the rule. If a job that was already running still reports no NCCL metrics, the CUDA profiler logs `NCCL is loaded but never initialized the profiler plugin` in the workload — restart that job once.

Results land on the **GPU Stragglers** page. Analysis: [`optimize-gpu-workloads`](../optimize-gpu-workloads/SKILL.md#multi-gpu-jobs-stragglers-and-slow-collectives).

### Model shapes

1. Turn model shapes on for the workload: `ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED=true` next to `CUDA_INJECTION64_PATH` (same pod-spec / Docker / binary pattern as above), or, on NVIDIA, a CUDA Profiler rule's **GPU profiler config → Profiling → Model shape** (with **Model shape poll interval** and **Model shape settle time**), which needs no manifest change. AMD: `ZYMTRACE_ROCMPROFILER__MODEL_SHAPE__ENABLED=true`, env var only.
2. The Models page is shown by default. If it's missing, an administrator turned off **Settings → Feature Flags → Models**; turn it back on. Model Layer frames in the flamegraph don't depend on the flag.

Caveats:
- Keep `MODEL_SHAPE__SETTLE` at its default (2 s) on CUDA-graph workloads. Raising it far (e.g. 150 s on vLLM) made the profiler read the model after CUDA graph capture and layer-frame coverage collapsed (13.6% vs 99.4%). Duplicate model versions (structure changed after load — vLLM weight processing, `resize_token_embeddings`) are cosmetic.
- Under CUDA graph replay the layer frame sits directly above each kernel (names kept, nesting lost). Full depth needs `--enforce-eager` — short diagnostic only.
- vLLM with `HF_HUB_OFFLINE=1`: pass `--served-model-name <HF id>`, otherwise the local snapshot path shows as the model name.
- Overhead: ~25 MB extra in the worker process; throughput/latency within noise.

### High-resolution profiling (GPU timeline)

Not set at install. Enabled on demand with a short-lived rule (auto-expires, 1 s–10 min) — roughly 400 millicores extra CPU on a high-throughput workload. Procedure and analysis: [`analyze-gpu-timeline`](../analyze-gpu-timeline/SKILL.md).

Docs: <https://docs.zymtrace.com/gpu/nvidia/nccl> · <https://docs.zymtrace.com/gpu/models> · <https://docs.zymtrace.com/gpu/nvidia/timeline> · <https://docs.zymtrace.com/profiler-gpu-variables>

---

## Framework metrics

The profiler agent automatically collects framework-specific metrics when the relevant processes are detected on the node. **All enabled by default** — listed here for explicit disable / debugging.

| Framework | Default | Flag | Env var |
|-----------|---------|------|---------|
| vLLM | on | `--enable-vllm-metrics=false` to disable | `ZYMTRACE_ENABLE_VLLM_METRICS=false` |
| SGLang | on | `--enable-sglang-metrics=false` | `ZYMTRACE_ENABLE_SGLANG_METRICS=false` |
| NVIDIA Dynamo-Triton | on | `--enable-triton-metrics=false` | `ZYMTRACE_ENABLE_TRITON_METRICS=false` |
| AWS Neuron | on | `--enable-neuron-metrics=false` | `ZYMTRACE_ENABLE_NEURON_METRICS=false` |
| Host metrics (CPU, mem, disk) | on | `--enable-host-metrics=false` | `ZYMTRACE_ENABLE_CPU_METRICS=false` |
| GPU metrics (NVIDIA and AMD) | on | `--enable-gpu-metrics=false` | `ZYMTRACE_ENABLE_GPU_METRICS=false` |

TensorRT-LLM has no framework metrics; zymtrace collects its GPU profiles and GPU metrics. Disable metrics only if you don't want them in the UI; the overhead is negligible. Every metric and dashboard: <https://docs.zymtrace.com/gpu/metrics-reference>.

---

## Off-CPU profiling

Off by default. Off-CPU profiles show where threads **wait** (locks, I/O, sleeps, waiting for a CPU) rather than where they run — the view to use when a service is slow but its CPU usage is low. It's a **host-wide** setting: rules can target hosts, not individual processes.

Enable it either way:
- **UI (no redeploy):** **Settings → Agent Config → CPU → Add Rule**, a host CEL expression (or empty for all hosts), turn on **Off-CPU profiling**. Applies without restarting the profiler.
- **Profiler flag:** add `--enable-off-cpu` to `profiler.args` (env `ZYMTRACE_ENABLE_OFF_CPU=true`). `--off-cpu-sampling-rate=<Hz>` (default 19) also enables it when non-zero.

Docs: <https://docs.zymtrace.com/features/off-cpu-profiling>

---

## CUDA profiler env vars (advanced)

The CUDA profiler library reads these env vars from the **profiled workload** (not the agent):

| Variable | Purpose |
|---|---|
| `CUDA_INJECTION64_PATH` | Required. Path to `libzymtracecudaprofiler.so`. |
| `NVTX_INJECTION64_PATH` | Optional. Same path enables NVTX range capture. |
| `ZYMTRACE_CUDAPROFILER__COLLECT_PER_GPU` | Aggregate kernels per GPU vs globally. Default: true. |
| `ZYMTRACE_CUDAPROFILER__ENABLE_NVTX` | NVTX support. Requires `NVTX_INJECTION64_PATH`. Default: true. |
| `ZYMTRACE_CUDAPROFILER__ENABLE_PC_SAMPLING` | Enable PC sampling (see above). Default: false. |
| `ZYMTRACE_CUDAPROFILER__PRINT_STATS` | Periodically dump stats to stdout. Default: false. |
| `ZYMTRACE_CUDAPROFILER__QUIET` | Silence all output. Default: true (must set false for PRINT_* to work). |
| `ZYMTRACE_CUDAPROFILER__STACK_TRACE_SAMPLING__ENABLED` | Sample kernels vs profile all. Default: true. |
| `ZYMTRACE_CUDAPROFILER__STACK_TRACE_SAMPLING__TARGET` | Kernels per thread per window. Default: 200. |
| `ZYMTRACE_CUDAPROFILER__STACK_TRACE_SAMPLING__WINDOW_SIZE` | Sampling window. Default: 1s. |
| `ZYMTRACE_CUDAPROFILER__GRAPH_SAMPLING__ENABLED` | Sample CUDA graph launches rather than profiling every launch; a sampled launch profiles every kernel in the graph. Default: true. |
| `ZYMTRACE_CUDAPROFILER__GRAPH_SAMPLING__TARGET` | Graph launches to profile, per OS thread, per second. Default: 20. |
| `ZYMTRACE_CUDAPROFILER__NCCL` | NCCL metrics for GPU straggler detection (NCCL 2.27+). Set on every rank. Default: false. |
| `ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__ENABLED` | Model shape extraction (Models page, Model Layer frames). ROCm: `ZYMTRACE_ROCMPROFILER__MODEL_SHAPE__ENABLED`. Default: false. |
| `ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__POLL_INTERVAL` | How often to look for models. Default: 30s. |
| `ZYMTRACE_CUDAPROFILER__MODEL_SHAPE__SETTLE` | Wait after a model appears before reading it. Default: 2s (min 0.1, never above POLL_INTERVAL). Keep the default on CUDA-graph workloads. |

Full reference: <https://docs.zymtrace.com/profiler-gpu-variables>

### ROCm profiler env vars

Set on the **profiled workload** before it starts (the ROCm profiler can't attach to a running process):

| Variable | Purpose |
|---|---|
| `ROCP_TOOL_LIBRARIES` | Required. Path to `libzymtracerocmprofiler.so`. |
| `ROCPROFILER_REGISTER_LIBRARY` | Required. Path to the bundled `librocprofiler-sdk.so.1`, so the workload loads zymtrace's ROCprofiler SDK. |
| `ROCPROFILER_PC_SAMPLING_BETA_ENABLED` | `ON` makes PC sampling available. Accepts AMD's hardware-freeze risk — see § PC sampling. |
| `ZYMTRACE_ROCMPROFILER__ENABLE_PC_SAMPLING` | `false` turns PC sampling off; unset attempts it when available. Never attempted on ROCm 7.1 / 7.2 or on GPUs with fully host-accessible VRAM (26.12.1+). |
| `ZYMTRACE_ROCMPROFILER__ENABLE_PC_OFFSETS` | Instruction-offset frames. Default: false. |
| `ZYMTRACE_ROCMPROFILER__RCCL` | RCCL metrics for straggler detection (RCCL from ROCm 7.1+). Set on every rank. Default: false. |
| `ZYMTRACE_ROCMPROFILER__MODEL_SHAPE__ENABLED` | Model shape extraction. Default: false. |
| `ZYMTRACE_ROCMPROFILER__QUIET` | Silence output. Set false (with `RUST_LOG=zymtracerocmprofiler=info`) to see the profiler's startup lines. |

Full reference (AMD tab): <https://docs.zymtrace.com/install/profiler/profiler-gpu-variables?gpu-vendor=amd>

---

## Cross-cluster gateway target

Profiling agents in one cluster, backend in another. Three common setups:

### Backend exposed via ALB/NGINX with TLS (recommended)
```yaml
profiler:
  args:
    - "-collection-agent=zymtrace.example.com:443"
    # NO -disable-tls flag — TLS is on
```

### Backend exposed via NodePort
```yaml
profiler:
  args:
    - "-collection-agent=<any-node-ip>:32080"
    - "-disable-tls"
```

### Multiple clusters → one backend
Set `global.ClusterMetadata.cluster_id` per cluster install:
```yaml
global:
  ClusterMetadata:
    cluster_id: "prod-us-west-2"   # cluster A
    # cluster_id: "prod-eu-west-1"  # cluster B
    # cluster_id: "dev-singapore"    # cluster C
```
In the UI you filter profiles by `cluster_id`.

---

## Air-gapped install

The profiler image lives at `ghcr.io/zystem-io/zymtrace-pub-profiler:<VERSION>`. Mirror procedure:

```bash
# Pull from public
docker pull ghcr.io/zystem-io/zymtrace-pub-profiler:<VERSION>

# Tag for your mirror
docker tag ghcr.io/zystem-io/zymtrace-pub-profiler:<VERSION> \
  <your-registry>/zymtrace-pub-profiler:<VERSION>

# Push to mirror
docker push <your-registry>/zymtrace-pub-profiler:<VERSION>
```

Then in your values file:
```yaml
global:
  imageRegistry: "<your-registry>"
  registry:
    requirePullSecret: true       # only if registry needs auth
    username: ""                   # via --set on CLI, not in values file
    password: ""                   # via --set on CLI, not in values file
```

Full doc: <https://docs.zymtrace.com/install/custom-registry>

---

## Resource sizing

The agent runs as a DaemonSet with a single pod per node. Resource usage scales with **GPU kernel launch rate**, not number of GPUs.

| Component | CPU | Memory |
|-----------|-----|--------|
| eBPF profiler (always-on) | <1% of one core | ~256 MB |
| CUDA profiler (per workload) | ~25 µs / kernel launch | ~314 MB heap |
| Per workload, ~10k kernels/s | +0.25 CPU cores | +700 MB host, +300 MB GPU |
| High-resolution profiling (on demand, short windows) | ~400 millicores extra on a high-throughput workload | — |
| Model shapes (per worker process) | within noise | ~25 MB |

Default chart limits (`200m`/`256Mi` requests, `1000m`/`1Gi` limits) work for most workloads. For dense multi-GPU (>4 GPUs/node) or >10k kernels/s sustained, bump `profiler.resources.requests` to `cpu: 500m` / `memory: 512Mi` and `limits` to `cpu: 2000m` / `memory: 2Gi` in the values file.

Full reference: <https://docs.zymtrace.com/install/profiler/profiler-resource-guide>

---

## Multi-project (rarely needed)

The profiler agent supports a `-project=<name>` flag for logical grouping in the UI. **Skip this in install** — the agent creates a default project automatically. Only surface the flag if the customer explicitly asks for multi-project organization (multi-tenant clusters, dev workload separation).

Full env-var reference: <https://docs.zymtrace.com/profiler-configuration>

---

## Sources

- Profiler chart: <https://github.com/zystem-io/zymtrace-charts/tree/main/charts/profiler>
- Live `values.yaml`: <https://raw.githubusercontent.com/zystem-io/zymtrace-charts/main/charts/profiler/values.yaml>
- Install doc: <https://docs.zymtrace.com/install/profiler/install-profiler>
- GPU quick-start: <https://docs.zymtrace.com/install/profiler/gpu-profiler-quick-start>
- GPU workload setup (manual + automatic profiling, ROCm): <https://docs.zymtrace.com/install/profiler/profiling-gpu-workloads>
- Inference engines (vLLM, SGLang, Dynamo-Triton, TensorRT-LLM): <https://docs.zymtrace.com/install/profiler/profiling-inference-engines>
- Off-CPU profiling: <https://docs.zymtrace.com/features/off-cpu-profiling>
- Resource guide: <https://docs.zymtrace.com/install/profiler/profiler-resource-guide>
- CLI args + env: <https://docs.zymtrace.com/profiler-configuration>
- GPU env vars: <https://docs.zymtrace.com/profiler-gpu-variables>
- GPU metrics: <https://docs.zymtrace.com/gpu/gpu-metrics>
- MIG: <https://docs.zymtrace.com/gpu/mig-support>
- Multi-GPU: <https://docs.zymtrace.com/gpu/multi-gpu>
- GPU Straggler Detector (NCCL): <https://docs.zymtrace.com/gpu/nvidia/nccl> · metrics: <https://docs.zymtrace.com/gpu/metrics-reference#nccl>
- Model shapes: <https://docs.zymtrace.com/gpu/models>
- GPU timeline: <https://docs.zymtrace.com/gpu/nvidia/timeline>
- Blogs: <https://zymtrace.com/article/gpu-straggler-detector/> · <https://zymtrace.com/article/model-aware-gpu-profiling/> · <https://zymtrace.com/article/gpu-timeline/>
