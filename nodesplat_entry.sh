#!/usr/bin/env bash
# Tapis ZIP entry point for the NodeSplat app. ClusterODX injects the per-job NODESPLAT_* values; everything
# here is derived from the Tapis job or from operator-set variables, never from user input.
#
# NODESPLAT_RUN_MODE=container (default): like NodeODX, run the worker INSIDE one image that holds Node.js,
#   Python/PDAL and OpenSplat. The host only needs bash + apptainer. The image is pulled once and cached.
# NODESPLAT_RUN_MODE=host: run the worker from this ZIP with a Node.js >= 22 binary on the host
#   (NODESPLAT_NODE_BIN); the launcher then starts its own Apptainer containers.
set -euo pipefail
umask 077

ROOT=$(cd "$(dirname "$0")" && pwd)
fail() { echo "[nodesplat] ERROR: $*" >&2; exit 1; }
: "${_tapisJobUUID:?_tapisJobUUID is required}"
: "${_tapisJobWorkingDir:?_tapisJobWorkingDir is required}"
: "${NODESPLAT_PORT:?NODESPLAT_PORT is required}"

export NODESPLAT_TAPIS_JOB_ID="$_tapisJobUUID"
export NODESPLAT_WORK_ROOT="${NODESPLAT_WORK_ROOT:-$_tapisJobWorkingDir/nodesplat-work}"
mkdir -p "$NODESPLAT_WORK_ROOT"

# Progress lines also go to the run's console file, which WebODM shows, so a long first image pull is
# visible before the worker (the usual source of console output) is running. Best effort only.
CONSOLE=""
if [[ "${NODESPLAT_RUN_ID:-}" =~ ^[0-9a-f-]{36}$ && -n "${NODESPLAT_OUTPUT_ROOT:-}" ]]; then
  CONSOLE="$NODESPLAT_OUTPUT_ROOT/$NODESPLAT_RUN_ID/console.txt"
  mkdir -p "$(dirname "$CONSOLE")" 2>/dev/null || CONSOLE=""
fi
say() { echo "[nodesplat] $*"; [[ -z "$CONSOLE" ]] || echo "[nodesplat] $*" >> "$CONSOLE" 2>/dev/null || true; }
say "Tapis job $_tapisJobUUID starting on $(hostname) (SLURM job ${SLURM_JOB_ID:-none})"

# ---- the address ClusterODX connects back to ------------------------------------------------
# LS6 compute nodes are not routable from the ClusterODX host. Like NodeODX, publish the worker's
# port through TACC's TAP reverse tunnel: tap_get_port reserves a port on the login nodes and
# ssh -R forwards it to this node. The tunnels live in the job's process group, so SLURM ends
# them with the job. An explicit NODESPLAT_PUBLIC_URL (operator override) skips all of this.
TAP_FUNCTIONS=${NODESPLAT_TAP_FUNCTIONS:-/share/doc/slurm/tap_functions}
EXTERNAL_HOST=${NODESPLAT_EXTERNAL_HOST:-ls6.tacc.utexas.edu}
if [[ -z "${NODESPLAT_PUBLIC_URL:-}" ]]; then
  if [[ -n "${SLURM_JOB_ID:-}" && -r "$TAP_FUNCTIONS" ]]; then
    # TACC's helper scripts are not nounset-safe.
    set +u; # shellcheck disable=SC1090
    source "$TAP_FUNCTIONS"; set -u
    TUNNEL_LOG="$NODESPLAT_WORK_ROOT/tunnel.log"
    # Forward one login-node port from both login nodes to this node. ssh's own diagnostics go to
    # tunnel.log; with ExitOnForwardFailure a port that is already bound on a login node (the usual
    # intermittent failure) makes that ssh exit within the settle delay. Returns 1 if either died.
    open_tunnel() {
      local port=$1 login_node pid
      TUNNEL_PIDS=()
      for login_node in login1 login2; do
        ssh -o StrictHostKeyChecking=no -o ExitOnForwardFailure=yes \
            -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
            -g -N -R "${port}:$(hostname):${NODESPLAT_PORT}" "$login_node" >>"$TUNNEL_LOG" 2>&1 &
        TUNNEL_PIDS+=("$!")
      done
      sleep "${NODESPLAT_TUNNEL_SETTLE_SECONDS:-3}"
      for pid in "${TUNNEL_PIDS[@]}"; do
        if ! kill -0 "$pid" 2>/dev/null; then
          kill "${TUNNEL_PIDS[@]}" 2>/dev/null || true
          return 1
        fi
      done
    }
    TUNNEL_ATTEMPTS=${NODESPLAT_TUNNEL_ATTEMPTS:-3}
    LOGIN_PORT=""
    for (( attempt = 1; attempt <= TUNNEL_ATTEMPTS; attempt++ )); do
      port=$(tap_get_port)
      [[ "$port" =~ ^[0-9]{1,5}$ ]] || { say "ERROR: tap_get_port did not return a port"; fail "tap_get_port did not return a port"; }
      echo "--- attempt $attempt of $TUNNEL_ATTEMPTS: login-node port $port ($(date -u +%Y-%m-%dT%H:%M:%SZ))" >>"$TUNNEL_LOG"
      if open_tunnel "$port"; then LOGIN_PORT=$port; break; fi
      say "reverse tunnel on login-node port $port failed (attempt $attempt of $TUNNEL_ATTEMPTS): $(grep -v '^---' "$TUNNEL_LOG" | tail -n1)"
      # Hand the port back to TAP so the next request is not the same one.
      if declare -F tap_release_port >/dev/null; then tap_release_port "$port" >/dev/null 2>&1 || true; fi
    done
    [[ -n "$LOGIN_PORT" ]] || { say "ERROR: reverse tunnel to the login nodes failed after $TUNNEL_ATTEMPTS attempts (see tunnel.log)"; fail "reverse tunnel to the login nodes failed"; }
    NODESPLAT_PUBLIC_URL="http://${EXTERNAL_HOST}:${LOGIN_PORT}"
    say "worker published at $NODESPLAT_PUBLIC_URL through a TAP reverse tunnel to port $NODESPLAT_PORT"
  else
    NODESPLAT_PUBLIC_URL="http://$(hostname -f):$NODESPLAT_PORT"
    say "no TAP tunnel (not a SLURM job or $TAP_FUNCTIONS missing); advertising $NODESPLAT_PUBLIC_URL directly"
  fi
fi
export NODESPLAT_PUBLIC_URL

MODE=${NODESPLAT_RUN_MODE:-container}
case "$MODE" in container|host) ;; *) fail "NODESPLAT_RUN_MODE must be container or host" ;; esac

if [[ "$MODE" == "host" ]]; then
  NODE_BIN=${NODESPLAT_NODE_BIN:-node}
  command -v "$NODE_BIN" >/dev/null 2>&1 || fail "Node.js >= 22 not found; set NODESPLAT_NODE_BIN or use NODESPLAT_RUN_MODE=container"
  # In the ZIP the batch launcher lives under opensplat-ls6/.
  export NODESPLAT_LAUNCHER="$ROOT/opensplat-ls6/tapisjob_app.sh"
  cd "$ROOT"
  exec "$NODE_BIN" "$ROOT/NodeSplat/index.js"
fi

# ---- container mode --------------------------------------------------------------------------
if ! command -v apptainer >/dev/null 2>&1 && command -v module >/dev/null 2>&1; then
  module load tacc-apptainer || true
fi
command -v apptainer >/dev/null 2>&1 || fail "apptainer not found"
command -v sha256sum >/dev/null 2>&1 || fail "sha256sum not found"

IMAGE=${NODESPLAT_IMAGE:-docker://ghcr.io/in-for-disaster-analytics/opensplat-ls6:nodesplat}
[[ "$IMAGE" =~ ^docker://[A-Za-z0-9._/@:+-]{1,255}$ ]] || fail "NODESPLAT_IMAGE must be a docker:// reference"

CACHE=${NODESPLAT_SIF_CACHE_DIR:-${SCRATCH:-$_tapisJobWorkingDir}/nodesplat/sifs}
mkdir -p "$CACHE"
# Apptainer's own download cache and temp space default to $HOME, whose quota is small on LS6 and cannot hold a
# multi-GB image. Converting the image unpacks thousands of small files, which took over an hour on scratch
# (Lustre) but about 5 minutes on node-local /tmp, so the temp space goes to the node and only the finished
# SIF lands on scratch. Set APPTAINER_TMPDIR to override.
export APPTAINER_CACHEDIR="${APPTAINER_CACHEDIR:-$CACHE/.apptainer-cache}"
LOCAL_TMP=
if [[ -z "${APPTAINER_TMPDIR:-}" ]]; then
  LOCAL_TMP="${TMPDIR:-/tmp}/nodesplat-apptainer-${USER:-u}-$_tapisJobUUID"
  export APPTAINER_TMPDIR="$LOCAL_TMP"
fi
mkdir -p "$APPTAINER_CACHEDIR" "$APPTAINER_TMPDIR"
SIF="$CACHE/nodesplat-$(printf '%s' "$IMAGE" | sha256sum | cut -c1-16).sif"
# A digest-pinned reference never changes, so a cached copy is always right. A moving tag is re-pulled
# only when asked (NODESPLAT_REFRESH_SIF=1), so routine runs do not pay the multi-GB pull each time.
if [[ ! -s "$SIF" || ( "$IMAGE" != *@sha256:* && "${NODESPLAT_REFRESH_SIF:-0}" == "1" ) ]]; then
  PULL_TMP="$CACHE/.$(basename "$SIF").$_tapisJobUUID.tmp"
  say "pulling the runtime image $IMAGE (first run on this cache; this can take several minutes)"
  # Apptainer prints a line per blob and layer; keep only the lines that explain a failure or mark progress.
  pull_rc=0
  apptainer pull --force "$PULL_TMP" "$IMAGE" 2>&1 | { grep -E "^(FATAL|ERROR)|Creating SIF" || true; } | while IFS= read -r line; do say "$line"; done || pull_rc=${PIPESTATUS[0]}
  [[ $pull_rc -eq 0 ]] || { rm -f -- "$PULL_TMP"; [[ -z "$LOCAL_TMP" ]] || rm -rf -- "$LOCAL_TMP" 2>/dev/null; say "ERROR: failed to pull $IMAGE"; fail "failed to pull $IMAGE"; }
  [[ -s "$PULL_TMP" ]] || { say "ERROR: the pull produced an empty image"; fail "pull produced an empty image"; }
  mv -f -- "$PULL_TMP" "$SIF"
  [[ -z "$LOCAL_TMP" ]] || rm -rf -- "$LOCAL_TMP" 2>/dev/null || true
  say "runtime image ready"
fi
IMAGE_SHA256=$(sha256sum -- "$SIF" | awk '{print $1}')

# --cleanenv drops the host environment, so pass exactly what the worker and launcher need.
PASS=$(compgen -e | grep -E '^(NODESPLAT_|OPENSPLAT_|_tapis|SLURM_JOB_|SCRATCH$|CUDA_VISIBLE_DEVICES$)' || true)
for name in $PASS; do export "APPTAINERENV_$name=${!name}"; done
export APPTAINERENV_NODESPLAT_IN_CONTAINER=1
export APPTAINERENV_NODESPLAT_IMAGE_REF="$IMAGE"
export APPTAINERENV_NODESPLAT_IMAGE_SHA256="$IMAGE_SHA256"

BINDS=(--bind "$_tapisJobWorkingDir:$_tapisJobWorkingDir:rw")
[[ -n "${NODESPLAT_INPUT_ROOT:-}" ]] && BINDS+=(--bind "$NODESPLAT_INPUT_ROOT:$NODESPLAT_INPUT_ROOT:ro")
[[ -n "${NODESPLAT_OUTPUT_ROOT:-}" ]] && BINDS+=(--bind "$NODESPLAT_OUTPUT_ROOT:$NODESPLAT_OUTPUT_ROOT:rw")
case "$NODESPLAT_WORK_ROOT/" in "$_tapisJobWorkingDir"/*) ;; *) BINDS+=(--bind "$NODESPLAT_WORK_ROOT:$NODESPLAT_WORK_ROOT:rw") ;; esac

say "starting the worker in $IMAGE (sha256 ${IMAGE_SHA256:0:12})"
exec apptainer exec --nv --cleanenv --containall --no-home "${BINDS[@]}" "$SIF" /opt/node/bin/node /opt/nodesplat/NodeSplat/index.js
