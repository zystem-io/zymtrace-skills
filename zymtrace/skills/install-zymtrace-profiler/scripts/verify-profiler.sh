#!/usr/bin/env bash
#
# verify-profiler.sh — sanity-check a zymtrace profiler DaemonSet install.
#
# Uses only standard kubectl + helm commands. No jq.
#
# Usage:
#   ./verify-profiler.sh [namespace] [release-name]
#
# Defaults: namespace=zymtrace, release-name=profiler
# Honors PREFIX env var if global.namePrefix is overridden.

set -uo pipefail

NS="${1:-zymtrace}"
RELEASE="${2:-profiler}"
PREFIX="${PREFIX:-zymtrace}"

section() { printf '\n\033[1m=== %s ===\033[0m\n' "$*"; }
note()    { printf '  %s\n' "$*"; }

# ---------------------------------------------------------------------------
section "Helm release: $RELEASE (namespace: $NS)"
helm status "$RELEASE" -n "$NS" 2>/dev/null | head -8 \
  || { note "release '$RELEASE' not found in '$NS'"; exit 1; }

# ---------------------------------------------------------------------------
section "DaemonSet"
kubectl get ds -n "$NS" "${PREFIX}-profiler" -o wide 2>&1

# Desired / Ready counts
desired=$(kubectl get ds -n "$NS" "${PREFIX}-profiler" -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null)
ready=$(kubectl get ds -n "$NS" "${PREFIX}-profiler" -o jsonpath='{.status.numberReady}' 2>/dev/null)
desired=${desired:-0}
ready=${ready:-0}

# ---------------------------------------------------------------------------
section "Pods"
kubectl get pods -n "$NS" -l component=profiler -o wide 2>&1 \
  || kubectl get pods -n "$NS" -l app=zymtrace -o wide 2>&1

# ---------------------------------------------------------------------------
section "Sample pod logs (last 30 lines)"
first_pod=$(kubectl get pods -n "$NS" -l component=profiler -o name 2>/dev/null | head -1)
[ -z "$first_pod" ] && first_pod=$(kubectl get pods -n "$NS" -l app=zymtrace -o name 2>/dev/null | head -1)
if [ -n "$first_pod" ]; then
  note "from $first_pod"
  kubectl logs -n "$NS" "$first_pod" --tail=30 2>&1
else
  note "no profiler pods found"
fi

# ---------------------------------------------------------------------------
section "Backend connection evidence"
# "Enabling features from license" is logged once the backend accepted the agent;
# "Connecting to ingest at" while it is still trying to reach the gateway.
accepted=0
connecting=0
errors=""

for pod in $(kubectl get pods -n "$NS" -l component=profiler -o name 2>/dev/null \
            || kubectl get pods -n "$NS" -l app=zymtrace -o name 2>/dev/null); do
  logs=$(kubectl logs -n "$NS" "$pod" --tail=500 2>/dev/null)
  if echo "$logs" | grep -q 'Enabling features from license'; then
    accepted=1
  fi
  if echo "$logs" | grep -q 'Connecting to ingest at'; then
    connecting=1
  fi
  # Common failure patterns. "hmac doesn't match" = profiler newer than the backend;
  # "not allowed to start" = the backend's license check rejected the agent.
  pod_errs=$(echo "$logs" | grep -iE "connection refused|dns lookup failed|no such host|forbidden|unauthorized|invalid.*license|license.*expired|hmac doesn't match|not allowed to start" | head -3)
  [ -n "$pod_errs" ] && errors="${errors}${pod}:\n${pod_errs}\n"
done

if [ "$accepted" = "1" ]; then
  note "backend accepted the agent (Enabling features from license) ✓"
elif [ "$connecting" = "1" ]; then
  note "connecting to the gateway, not accepted yet — wait 30s and re-run; if it stays here, check the errors below"
else
  note "no connection signal in logs yet — agents may still be starting (wait 30s and re-run)"
fi
if [ -n "$errors" ]; then
  note "errors detected:"
  printf '%b' "$errors" | sed 's/^/      /'
fi

# ---------------------------------------------------------------------------
section "GPU profiler library (if gpuProfiler enabled)"
gpu_values=$(helm get values "$RELEASE" -n "$NS" 2>/dev/null)
# gpuProfiler covers NVIDIA and AMD (chart 26.12.1+); cudaProfiler is its deprecated predecessor.
gpu_enabled=$(printf '%s\n' "$gpu_values" | grep -A2 'gpuProfiler' | grep -E 'enabled:.*true')
cuda_enabled=$(printf '%s\n' "$gpu_values" | grep -A1 'cudaProfiler' | grep -E 'enabled:.*true')
# The values only say what was asked for. A chart older than 26.12.1 ignores gpuProfiler,
# so check what the DaemonSet actually mounts.
gpu_mount=$(kubectl get ds -n "$NS" "${PREFIX}-profiler" \
  -o jsonpath='{.spec.template.spec.volumes[*].name}' 2>/dev/null | grep -o 'zymtrace-cuda-profiler' | head -1)
gpu_mount_missing=""
if [ -n "$gpu_mount" ]; then
  [ -n "$gpu_enabled" ] && note "gpuProfiler enabled (NVIDIA and AMD)"
  [ -n "$cuda_enabled" ] && note "cudaProfiler enabled (deprecated — use gpuProfiler on chart 26.12.1+)"
  note "DaemonSet mounts the GPU profiler library directory — checking host extraction"
  # The host path is /var/lib/zymtrace/profiler. We can't read it from a regular pod.
  # Three ways to verify, preferring the ones that don't need node-shell access:
  note "expected host path: /var/lib/zymtrace/profiler/"
  note "  NVIDIA: libzymtracecudaprofiler.so   AMD: libzymtracerocmprofiler.so + librocprofiler-sdk.so.1"
  note "verify options (in order of preference):"
  note "  1. kubectl debug node/<node> -it --image=busybox -- ls /host/var/lib/zymtrace/profiler"
  note "     (needs node-debugger RBAC; uses /host as the chroot prefix)"
  note "  2. Ask the user to run on a GPU node: ls -la /var/lib/zymtrace/profiler"
  note "  3. ssh <node> 'ls -la /var/lib/zymtrace/profiler'  # if they have SSH access"
elif [ -n "$gpu_enabled" ] || [ -n "$cuda_enabled" ]; then
  gpu_mount_missing=1
  note "✗ GPU profiling is enabled in the values, but the DaemonSet has no GPU profiler library mount"
  if [ -z "$cuda_enabled" ]; then
    note "  this chart version ignores gpuProfiler.enabled (added in chart 26.12.1) — upgrade the chart,"
    note "  or set cudaProfiler.enabled: true (it covers NVIDIA and AMD on older charts), then re-apply"
  fi
else
  note "gpuProfiler is disabled — skipping GPU library check"
fi

# ---------------------------------------------------------------------------
section "Summary"
helm_status=$(helm status "$RELEASE" -n "$NS" 2>/dev/null | awk -F': ' '/^STATUS:/ {print $2; exit}')
note "helm release: ${helm_status:-NOT FOUND}"
note "DaemonSet:    $ready/$desired pods Ready"
if [ "$accepted" = "1" ]; then note "backend:      accepted the agent ✓"
elif [ "$connecting" = "1" ]; then note "backend:      connecting, not accepted yet"
else note "backend:      no connection signal yet"
fi

echo
if [ "$helm_status" = "deployed" ] && [ "$ready" = "$desired" ] && [ "$ready" -gt 0 ] \
   && [ "$accepted" = "1" ] && [ -z "$errors" ] && [ -z "$gpu_mount_missing" ]; then
  printf '\033[1;32m✓ Profiler is healthy.\033[0m\n'
  printf '  Profiles for every process on every covered node should appear in the UI within ~30s.\n'
  printf '  For GPU profiling, the agent only ships data once workloads load the profiler library:\n'
  printf '  CUDA_INJECTION64_PATH (NVIDIA) or ROCP_TOOL_LIBRARIES + ROCPROFILER_REGISTER_LIBRARY (AMD).\n'
else
  printf '\033[1;31m✗ Issues detected — see sections above.\033[0m\n'
  printf '  Common fixes:\n'
  printf '    - Connection refused / DNS error → wrong -collection-agent target. Check service FQDN.\n'
  printf '    - License invalid / "not allowed to start" → renew via support@zymtrace.com or check secret reference.\n'
  printf "    - \"hmac doesn't match\" → profiler newer than the backend: upgrade the backend to the latest.\\n"
  printf '    - 0/N Ready → nodeSelector mismatch. Run: kubectl get nodes --show-labels\n'
fi
