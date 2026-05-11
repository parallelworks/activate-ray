#!/bin/bash
# start.sh - Ray Cluster Startup Script (runs on compute node)
#
# This script runs on the compute node in STEP 2 of the session_runner job.
# It is submitted via marketplace/job_runner/v4.0 (SLURM/PBS) or runs directly
# on the controller if no scheduler is configured.
#
# It uses resources prepared by setup.sh which runs in STEP 1 on the controller.
#
# Creates coordination files:
#   - HOSTNAME     - Target hostname for dashboard
#   - SESSION_PORT - Dashboard port
#   - job.started  - Signals job has started

set -e

[[ "${DEBUG:-}" == "true" ]] && set -x

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Normalize paths (remove trailing slash, expand ~)
JOB_DIR="${PW_PARENT_JOB_DIR:-$(pwd)}"
JOB_DIR="${JOB_DIR%/}"
RAY_DIR="${RAY_DIR:-${HOME}/pw/activate-ray}"
RAY_DIR="${RAY_DIR/#\~/$HOME}"

echo "=========================================="
echo "Ray Cluster Starting (Compute Node)"
echo "=========================================="
echo "Script directory: ${SCRIPT_DIR}"
echo "Ray directory: ${RAY_DIR}"
echo "Job directory: ${JOB_DIR}"
echo "Working directory: $(pwd)"

# Ensure we're working from the job directory for coordination files
cd "${JOB_DIR}"

# Source inputs if available
if [ -f inputs.sh ]; then
  source inputs.sh
fi

# Source config from setup.sh
if [ -f "${JOB_DIR}/ray_config.sh" ]; then
  source "${JOB_DIR}/ray_config.sh"
  echo "Loaded ray_config.sh"
fi

# Verify setup completed successfully
if [ -f "${JOB_DIR}/SETUP_COMPLETE" ]; then
  echo "Setup phase completed successfully"
else
  echo "Warning: SETUP_COMPLETE marker not found in ${JOB_DIR}"
fi

# Configuration defaults - venv is in shared RAY_DIR
VENV_DIR="${VENV_DIR:-${RAY_DIR}/ray_venv}"
RAY_PORT="${RAY_PORT:-6379}"
DASHBOARD_PORT="${DASHBOARD_PORT:-8265}"
NUM_CPUS="${NUM_CPUS:-}"
NUM_GPUS="${NUM_GPUS:-}"

# Activate virtual environment
source "${VENV_DIR}/bin/activate"

# GPU debugging
echo "GPU Environment:"
echo "  CUDA_VISIBLE_DEVICES: ${CUDA_VISIBLE_DEVICES:-not set}"
echo "  SLURM_GPUS: ${SLURM_GPUS:-not set}"
echo "  SLURM_GPUS_ON_NODE: ${SLURM_GPUS_ON_NODE:-not set}"
nvidia-smi -L 2>/dev/null || echo "  nvidia-smi not available or no GPUs"

# Build resource args - only override if explicitly set
RESOURCE_ARGS=""
[ -n "${NUM_CPUS}" ] && [ "${NUM_CPUS}" != "0" ] && RESOURCE_ARGS="${RESOURCE_ARGS} --num-cpus=${NUM_CPUS}"
[ -n "${NUM_GPUS}" ] && [ "${NUM_GPUS}" != "0" ] && RESOURCE_ARGS="${RESOURCE_ARGS} --num-gpus=${NUM_GPUS}"

# =============================================================================
# Detect execution mode and get node information
# =============================================================================
if [ -n "${SLURM_JOB_NODELIST}" ]; then
    echo "Detected SLURM environment"
    NODELIST=$(scontrol show hostnames ${SLURM_JOB_NODELIST})
    HEAD_NODE=$(echo "${NODELIST}" | head -n 1)
    # Get the real network IP (not loopback) - try multiple methods
    HEAD_NODE_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    if [ -z "${HEAD_NODE_IP}" ] || [[ "${HEAD_NODE_IP}" == 127.* ]]; then
        HEAD_NODE_IP=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | grep -v '^127\.' | head -n 1)
    fi
    if [ -z "${HEAD_NODE_IP}" ] || [[ "${HEAD_NODE_IP}" == 127.* ]]; then
        HEAD_NODE_IP=$(getent hosts ${HEAD_NODE} | awk '{ print $1 }' | grep -v '^127\.' | head -n 1)
    fi
    [ -z "${HEAD_NODE_IP}" ] && HEAD_NODE_IP=${HEAD_NODE}
    NUM_NODES=${SLURM_JOB_NUM_NODES}

elif [ -n "${PBS_NODEFILE}" ]; then
    echo "Detected PBS environment"
    NODELIST=$(cat ${PBS_NODEFILE} | sort -u)
    HEAD_NODE=$(echo "${NODELIST}" | head -n 1)
    # Get the real network IP (not loopback) - try multiple methods
    HEAD_NODE_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    if [ -z "${HEAD_NODE_IP}" ] || [[ "${HEAD_NODE_IP}" == 127.* ]]; then
        HEAD_NODE_IP=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | grep -v '^127\.' | head -n 1)
    fi
    if [ -z "${HEAD_NODE_IP}" ] || [[ "${HEAD_NODE_IP}" == 127.* ]]; then
        HEAD_NODE_IP=$(getent hosts ${HEAD_NODE} | awk '{ print $1 }' | grep -v '^127\.' | head -n 1)
    fi
    [ -z "${HEAD_NODE_IP}" ] && HEAD_NODE_IP=${HEAD_NODE}
    NUM_NODES=$(echo "${NODELIST}" | wc -l)

else
    echo "Running in SSH direct mode (single node)"
    HEAD_NODE=$(hostname)
    HEAD_NODE_IP=$(hostname -i 2>/dev/null | awk '{print $1}' || echo "127.0.0.1")
    NODELIST=${HEAD_NODE}
    NUM_NODES=1
fi

echo "=============================================="
echo "  Starting Ray Cluster"
echo "=============================================="
echo "Head Node:    ${HEAD_NODE}"
echo "Head Node IP: ${HEAD_NODE_IP}"
echo "Total Nodes:  ${NUM_NODES}"
echo "Node List:    ${NODELIST}"
echo ""

# =============================================================================
# Write coordination files BEFORE starting Ray
# =============================================================================
echo "${HEAD_NODE_IP}" > HOSTNAME
echo "${DASHBOARD_PORT}" > SESSION_PORT
touch job.started

echo "Coordination files written:"
echo "  - HOSTNAME: $(cat HOSTNAME)"
echo "  - SESSION_PORT: $(cat SESSION_PORT)"

# =============================================================================
# Stop any existing Ray processes and wipe stale state.
# /tmp/ray must be cleared too — leftover GCS/raylet sockets from a previous
# session can resurface as duplicate DEAD nodes on the new dashboard.
# =============================================================================
ray stop --force 2>/dev/null || true
rm -rf /tmp/ray/* 2>/dev/null || true

# =============================================================================
# Start Ray cluster
#
# This script is submitted via sbatch/qsub and runs only on the head node.
# Workers are started exclusively via SSH from here, so each physical worker
# registers with Ray exactly once. Do not add a worker-self-start branch —
# duplicate registrations show up as ghost nodes on the dashboard.
# =============================================================================
CURRENT_HOST_SHORT="$(hostname -s)"
HEAD_NODE_SHORT="${HEAD_NODE%%.*}"

if [[ "${CURRENT_HOST_SHORT}" != "${HEAD_NODE_SHORT}" ]]; then
    echo "ERROR: start.sh is running on $(hostname) but the head node is ${HEAD_NODE}."
    echo "This script must only run on the head node; workers are started via SSH."
    exit 1
fi

echo "Starting Ray HEAD on $(hostname)..."
ray start --head \
    --port=${RAY_PORT} \
    --dashboard-host=0.0.0.0 \
    --dashboard-port=${DASHBOARD_PORT} \
    --node-ip-address=${HEAD_NODE_IP} \
    ${RESOURCE_ARGS}

sleep 5

# Start workers on other nodes if multi-node
if [ ${NUM_NODES} -gt 1 ]; then
    WORKER_NODES=$(echo "${NODELIST}" | tail -n +2)
    for node in ${WORKER_NODES}; do
        echo "Starting Ray WORKER on ${node}..."
        # SSH-launched workers register exactly once. Clean /tmp/ray before
        # start so stale state from a previous session can't surface as a
        # duplicate DEAD node on the dashboard.
        ssh -o StrictHostKeyChecking=no ${node} \
            "export PATH='${PATH}'; \
             export LD_LIBRARY_PATH='${LD_LIBRARY_PATH:-}'; \
             source ${VENV_DIR}/bin/activate && \
             echo 'Worker GPU check:' && nvidia-smi -L 2>/dev/null || echo 'No GPUs visible'; \
             ray stop --force 2>/dev/null || true; \
             rm -rf /tmp/ray/* 2>/dev/null || true; \
             ray start --address=${HEAD_NODE_IP}:${RAY_PORT} ${RESOURCE_ARGS}" &
    done
    wait
    echo "All worker start commands issued"
fi

sleep 5
echo ""
echo "Cluster Status:"
ray status || true

echo ""
echo "=============================================="
echo "  Ray Cluster Ready"
echo "=============================================="
echo "Dashboard: http://${HEAD_NODE_IP}:${DASHBOARD_PORT}"
echo "Ray Address: ray://${HEAD_NODE_IP}:10001"
echo "=============================================="

# =============================================================================
# Keep the script alive while Ray runs
# =============================================================================
echo ""
echo "Cluster running. Cancel workflow to shut down."

while true; do
    sleep 60
    ray status 2>/dev/null || echo "Health check: $(date)"
done
