#!/bin/bash
set -e # Exit on error within the remote script

# --- SAFETY GUARD ---
# Ensure we strictly have a target job name so we don't affect other jobs.
if [[ -z "${SLURM_JOB_NAME}" ]]; then
    echo "❌ ERROR: SLURM_JOB_NAME is not set. Aborting to protect other jobs."
    exit 1
fi

echo "🔎 Checking for existing '${SLURM_JOB_NAME}' jobs..."

# Get list of old job IDs strictly matching the specific Job Name
OLD_JOBS=$(squeue -u "${HPC_USER}" -h -o "%A" -n "${SLURM_JOB_NAME}")

if [[ -n "$OLD_JOBS" ]]; then
    for JOB_ID in $OLD_JOBS; do
        # 1. Kill lingering VS Code procs on the node THROUGH SLURM (no SSH).
        #    'srun --overlap' launches a step inside the existing allocation, so
        #    we never SSH onto a compute node. Non-fatal if --overlap is
        #    unsupported (SLURM < 20.11): scancel + the in-job EXIT trap still clean up.
        echo "   -> 🧹 Killing orphaned VS Code processes for job $JOB_ID via SLURM..."
        srun --jobid="$JOB_ID" --overlap --quiet bash -c '
            pkill -u $(whoami) -f "[v]scode-server" || true
            pkill -u $(whoami) -f "[v]scode-ipc"    || true
            pkill -u $(whoami) -x "code"            || true' 2>/dev/null || true

        # 2. Cancel the job (its EXIT trap performs a final cleanup on the node).
        echo "   -> 🚫 Cancelling old tunnel job $JOB_ID..."
        scancel "$JOB_ID"
    done

    echo "   -> 💤 Waiting for scheduler to process cancellations..."
    sleep 2
else
    echo "   -> No old tunnel jobs found."
fi

# --- Shared Filesystem Cleanup ---
# Removes specific lock files that block reconnection
echo "🧹 Cleaning up stale lock files in ~/.vscode-server..."
sleep 2
find ~/.vscode-server -maxdepth 2 -name "*lock*" -delete 2>/dev/null || true

# The VS Code tunnel lock can block reconnection if left behind. Check for it
# explicitly and notify the user before removing it (it lives on the shared
# home filesystem, so clearing it once here covers every compute node).
TUNNEL_LOCK="${HOME}/.vscode/cli/tunnel-stable.lock"
if [[ -e "$TUNNEL_LOCK" ]]; then
    echo "   -> 🔓 Found stale VS Code tunnel lock; removing $TUNNEL_LOCK"
    rm -f "$TUNNEL_LOCK"
else
    echo "   -> No stale VS Code tunnel lock found."
fi

echo "🚀 Submitting new tunnel job to Slurm..."

# --- Submit New Job with Timeout Safety ---
JOB_ID=$(sbatch --parsable \
    --job-name="${SLURM_JOB_NAME}" \
    --nodes=1 \
    --ntasks-per-node=1 \
    --cpus-per-task=2 \
    --mem-per-cpu=4G \
    --partition="${PARTITION}" \
    --time=10:00:00 \
    --signal=B:SIGUSR1@90 \
    --output="${LOG_OUTPUT_PATH}" \
    << 'SBATCH_SCRIPT'
#!/bin/bash
echo "Tunnel job starting on node $(hostname)..."

# 1. Local Pre-flight Cleanup (cleans /tmp on the new node)
echo "Running pre-flight cleanup on $(hostname)..."
pkill -u $(whoami) -f "vscode-server" || true
pkill -u $(whoami) -x "code" || true
rm -rf /tmp/vscode-ipc* 2>/dev/null || true

# 2. Define Self-Destruct Handler. Runs on ANY exit path (see traps below),
#    so it reaps the node's VS Code processes on timeout, cancel, or normal exit.
cleanup_handler() {
    echo "🧹 cleanup_handler running on $(hostname): reaping VS Code processes..."
    if [[ -n "$SSHD_PID" ]]; then
        kill "$SSHD_PID" 2>/dev/null || true
    fi
    # Aggressive cleanup of all VS Code related processes
    pkill -u $(whoami) -f "vscode-server" || true
    pkill -u $(whoami) -f "vscode-ipc" || true
    pkill -u $(whoami) -x "code" || true

    # Clear locks (both the remote server and the tunnel CLI dir)
    find ~/.vscode-server -maxdepth 2 -name "*lock*" -delete 2>/dev/null || true
    find ~/.vscode/cli -maxdepth 2 -name "*lock*" -delete 2>/dev/null || true
}

# 3. Trap every exit path. Signals re-exit so the EXIT trap does the cleanup once.
trap 'cleanup_handler' EXIT
trap 'exit 143' SIGUSR1 SIGTERM SIGINT

echo "Starting SSHD on port ${TUNNEL_PORT}..."

# 4. Start SSHD in Background & Wait
/usr/sbin/sshd -D -p ${TUNNEL_PORT} -f /dev/null -h ${CLUSTER_SSH_KEY} &
SSHD_PID=$!
echo "SSHD running (PID $SSHD_PID). Waiting..."
wait "$SSHD_PID"
SBATCH_SCRIPT
)

echo "✅ Job submitted with ID: $JOB_ID"

# --- Wait for Start ---
echo "⏳ Waiting for job to start..."
while true; do
    JOB_STATE=$(squeue -h -j "$JOB_ID" -o %T)
    if [[ "$JOB_STATE" == "RUNNING" ]]; then
        NODE=$(squeue -h -j "$JOB_ID" -o %N)
        echo "✅ Job $JOB_ID is now running on node: $NODE"
        break
    elif [[ "$JOB_STATE" == "" || "$JOB_STATE" == "COMPLETED" || "$JOB_STATE" == "FAILED" || "$JOB_STATE" == "CANCELLED" ]]; then
        echo "❌ Job failed to start (State: $JOB_STATE). Check logs."
        exit 1
    fi
    sleep 1
done

echo "🔗 Tunnel is active."