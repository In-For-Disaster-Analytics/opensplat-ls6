#!/usr/bin/env bash
#SBATCH -J nodesplat-verify-tap_
#SBATCH -p gpu-a100-dev
#SBATCH -N 1
#SBATCH -n 16
#SBATCH -t 01:30:00
#SBATCH -o /scratch/06659/wmobley/nodesplat-verify/%j.out
#SBATCH -A BCS26030
#
# Hand-driven acceptance of the NodeSplat runtime on an LS6 GPU node, without ClusterODX or WebODM:
#   1. the cached (or digest-pinned) image runs: GPU, Node.js, OpenSplat
#   2. a TAP reverse tunnel publishes a node port on ls6.tacc.utexas.edu (check it from the ClusterODX host
#      while this job runs: the port is printed as TUNNEL_PORT=...)
#   3. the launcher inside the image prepares and trains a real WebODM staging snapshot the way the
#      NodeSplat worker would (same environment as NodeSplat/libs/opensplatRunner.js)
# Submit: sbatch [-A <alloc>] tests/verify-nodesplat-runtime.sbatch
# Knobs: NODESPLAT_IMAGE (docker:// ref; default = production tag), VERIFY_INPUT (staging input dir),
#        VERIFY_ITERATIONS (default 50), VERIFY_SKIP_TRAINING=1 (image + tunnel checks only).
set -euo pipefail

say() { echo "[verify $(date -u +%H:%M:%S)] $*"; }
fail() { say "FAIL: $*"; exit 1; }

STAGING_ROOT=${STAGING_ROOT:-/corral/utexas/BCS26030/webodm/media/splats/staging}
VERIFY_INPUT=${VERIFY_INPUT:-$STAGING_ROOT/9cc9317a-a5a1-4a01-b5ca-b396638e49ae/input}
VERIFY_ITERATIONS=${VERIFY_ITERATIONS:-50}
IMAGE=${NODESPLAT_IMAGE:-docker://ghcr.io/in-for-disaster-analytics/opensplat-ls6:nodesplat}
CACHE=${NODESPLAT_SIF_CACHE_DIR:-$SCRATCH/nodesplat/sifs}
WORK=$SCRATCH/nodesplat-verify/$SLURM_JOB_ID
mkdir -p "$WORK/output" "$CACHE"

set +u; module load tacc-apptainer; set -u
say "host=$(hostname) job=$SLURM_JOB_ID account=${SLURM_JOB_ACCOUNT:-?} partition=${SLURM_JOB_PARTITION:-?}"
nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader

# ---- 1. image -----------------------------------------------------------------------------------
# Same naming and temp-dir rules as nodesplat_entry.sh, so a pull here pre-warms the production cache.
SIF="$CACHE/nodesplat-$(printf '%s' "$IMAGE" | sha256sum | cut -c1-16).sif"
export APPTAINER_CACHEDIR="$CACHE/.apptainer-cache" APPTAINER_TMPDIR="/tmp/nodesplat-verify-$SLURM_JOB_ID"
mkdir -p "$APPTAINER_CACHEDIR" "$APPTAINER_TMPDIR"
if [[ -s "$SIF" ]]; then
  say "image cached: $SIF ($(du -h "$SIF" | cut -f1))"
else
  say "pulling $IMAGE -> $SIF (temp on node-local /tmp)"
  start=$(date +%s)
  apptainer pull --force "$SIF.tmp" "$IMAGE" 2>&1 | grep -E "^(FATAL|ERROR)|Creating SIF" || true
  [[ -s "$SIF.tmp" ]] || fail "pull produced no image"
  mv -f "$SIF.tmp" "$SIF"
  say "pull + conversion took $(( $(date +%s) - start )) s"
fi
rm -rf "$APPTAINER_TMPDIR"
IMAGE_SHA256=$(sha256sum "$SIF" | awk '{print $1}')
say "image sha256 $IMAGE_SHA256"
apptainer exec --nv --cleanenv --containall --no-home "$SIF" /opt/node/bin/node --version
apptainer exec --nv --cleanenv --containall --no-home "$SIF" /opt/opensplat/bin/opensplat --version
apptainer exec --nv --cleanenv --containall --no-home "$SIF" nvidia-smi -L
apptainer exec --cleanenv --containall --no-home "$SIF" bash -c 'test -x /opt/nodesplat/opensplat-ls6/tapisjob_app.sh && python3 -c "import pdal, numpy; print(\"pdal\", pdal.__version__)"'
say "image checks passed"

# ---- 2. TAP reverse tunnel -----------------------------------------------------------------------
PORT=3101
python3 -m http.server --bind 0.0.0.0 "$PORT" --directory "$WORK" >"$WORK/listener.log" 2>&1 &
LISTENER=$!
set +u; source /share/doc/slurm/tap_functions; set -u
LOGIN_PORT=$(tap_get_port)
[[ "$LOGIN_PORT" =~ ^[0-9]+$ ]] || fail "tap_get_port returned '$LOGIN_PORT'"
TUNNEL_PIDS=()
for login_node in login1 login2; do
  ssh -o StrictHostKeyChecking=no -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
      -q -g -N -R "${LOGIN_PORT}:$(hostname):${PORT}" "$login_node" >>"$WORK/tunnel.log" 2>&1 &
  TUNNEL_PIDS+=("$!")
done
sleep 3
for pid in "${TUNNEL_PIDS[@]}"; do kill -0 "$pid" 2>/dev/null || fail "tunnel process exited (see $WORK/tunnel.log)"; done
echo "TUNNEL_PORT=$LOGIN_PORT"
# Compute nodes may not reach the login nodes' public ports; this is informational, the real check is remote.
say "from this node through the login nodes: $(curl -s -o /dev/null --max-time 10 -w '%{http_code}' "http://ls6.tacc.utexas.edu:$LOGIN_PORT/" || echo no-answer)"
say "now check from the ClusterODX host:  curl -s -o /dev/null -w '%{http_code}\\n' http://ls6.tacc.utexas.edu:$LOGIN_PORT/"

# ---- 3. launcher, as the worker runs it ----------------------------------------------------------
if [[ "${VERIFY_SKIP_TRAINING:-0}" == "1" ]]; then
  say "training skipped; keeping the tunnel open for 10 minutes for the remote check"
  sleep 600
else
  [[ -f "$VERIFY_INPUT/webodm-input.json" ]] || fail "no webodm-input.json under $VERIFY_INPUT"
  say "input $VERIFY_INPUT ($(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d["images"]), "images, image_size", d["image_size"])' "$VERIFY_INPUT/webodm-input.json"))"
  # Mirror NodeSplat/libs/opensplatRunner.js environment() for in-container mode.
  export APPTAINERENV_OPENSPLAT_PROFILE=cuda APPTAINERENV_OPENSPLAT_CENTER=0 APPTAINERENV_OPENSPLAT_OUTPUT_FORMAT=ply \
         APPTAINERENV_OPENSPLAT_STREAM_LOG=1 APPTAINERENV_OPENSPLAT_IMPORT_PATH_ROOTS="$STAGING_ROOT" \
         APPTAINERENV_OPENSPLAT_MAX_IMAGES=2000 APPTAINERENV_OPENSPLAT_MAX_INPUT_BYTES=10737418240 \
         APPTAINERENV_OPENSPLAT_APP_ID=nodesplat-ls6 APPTAINERENV_OPENSPLAT_APP_VERSION=0.1.0 \
         APPTAINERENV__tapisJobUUID="verify-$SLURM_JOB_ID" APPTAINERENV__tapisJobWorkingDir="$WORK" \
         APPTAINERENV__tapisExecSystemOutputDir="$WORK/output" APPTAINERENV_OPENSPLAT_IN_CONTAINER=1 \
         APPTAINERENV_NODESPLAT_IMAGE_REF="$IMAGE" APPTAINERENV_NODESPLAT_IMAGE_SHA256="$IMAGE_SHA256" \
         APPTAINERENV_SLURM_JOB_ID="$SLURM_JOB_ID" APPTAINERENV_SLURM_JOB_PARTITION="${SLURM_JOB_PARTITION:-}" \
         APPTAINERENV_SLURM_JOB_ACCOUNT="${SLURM_JOB_ACCOUNT:-}" APPTAINERENV_SCRATCH="$SCRATCH"
  start=$(date +%s)
  say "launcher: preparation + $VERIFY_ITERATIONS iterations"
  set +e
  apptainer exec --nv --cleanenv --containall --no-home \
      --bind "$WORK:$WORK:rw" --bind "$STAGING_ROOT:$STAGING_ROOT:ro" \
      "$SIF" bash /opt/nodesplat/opensplat-ls6/tapisjob_app.sh "$VERIFY_INPUT" "$VERIFY_ITERATIONS" 2>&1 | tee "$WORK/launcher.log"
  rc=${PIPESTATUS[0]}
  set -e
  say "launcher exit $rc after $(( $(date +%s) - start )) s"
  ls -la "$WORK/output" || true
  [[ $rc -eq 0 ]] || fail "launcher failed; see $WORK/launcher.log and $WORK/opensplat_workdir"
  ply=$(ls "$WORK"/output/opensplat-*.ply | head -1)
  say "artifact $(du -h "$ply" | cut -f1) $ply"
  python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print("manifest app", m["app"], "queue", m["queue"], "allocation", m["allocation"], "sha256", m["output"]["sha256"][:16])' "$WORK"/output/opensplat-*.manifest.json
fi

kill "${TUNNEL_PIDS[@]}" "$LISTENER" 2>/dev/null || true
say "PASS"
