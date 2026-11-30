#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
umask 027

log() { printf '[opensplat-ls6] %s\n' "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

safe_job_id() {
  local raw=${1:-local-job}
  raw=${raw//[^A-Za-z0-9._-]/_}
  printf '%s' "${raw:0:120}"
}

is_below_root() {
  local path=$1 root=$2
  [[ "$path" == "$root" || "$path" == "$root"/* ]]
}

resolve_allowed_path() {
  local candidate=$1 roots=${OPENSPLAT_IMPORT_PATH_ROOTS:-${SCRATCH:-/scratch}}
  [[ "$candidate" = /* ]] || fail "input_path must be an absolute path"
  [[ -n "$roots" ]] || fail "OPENSPLAT_IMPORT_PATH_ROOTS is empty"

  local canonical
  canonical=$(realpath -e -- "$candidate") || fail "input_path does not exist: $candidate"
  [[ -d "$canonical" ]] || fail "input_path is not a directory: $canonical"

  local root canonical_root
  while IFS= read -r root; do
    [[ -n "$root" ]] || continue
    canonical_root=$(realpath -e -- "$root" 2>/dev/null || true)
    [[ -n "$canonical_root" ]] || continue
    if is_below_root "$canonical" "$canonical_root"; then
      printf '%s' "$canonical"
      return 0
    fi
  done < <(tr ':' '\n' <<< "$roots")
  fail "input_path is outside the configured allowlist"
}

INPUT_PATH=${1:-${OPENSPLAT_INPUT_PATH:-${_tapisExecSystemInputDir:-}}}
NUM_ITERATIONS=${2:-${OPENSPLAT_NUM_ITERATIONS:-2000}}
OUTPUT_FORMAT=${OPENSPLAT_OUTPUT_FORMAT:-ply}
PROFILE=${OPENSPLAT_PROFILE:-cuda}
CENTER=${OPENSPLAT_CENTER:-0}
# Training levers (integers only; WebODM, ClusterODX and NodeSplat validate the same ranges).
SH_DEGREE=${OPENSPLAT_SH_DEGREE:-3}
MAX_GAUSSIANS=${OPENSPLAT_MAX_GAUSSIANS:-5000000}
DENSIFY_UNTIL=${OPENSPLAT_DENSIFY_UNTIL:-0}          # 0 = OpenSplat default (min(15000, half of num-iters))
VALIDATE=${OPENSPLAT_VALIDATE:-0}                    # 1 = withhold one random shot and report its loss
# NodeSplat's all-in-one image already provides Python, PDAL and OpenSplat. Inside it, run them directly
# instead of starting nested Apptainer containers from the host (Apptainer cannot run inside Apptainer).
IN_CONTAINER=${OPENSPLAT_IN_CONTAINER:-0}
[[ "$IN_CONTAINER" == "0" || "$IN_CONTAINER" == "1" ]] || fail "OPENSPLAT_IN_CONTAINER must be 0 or 1"

[[ -n "$INPUT_PATH" ]] || fail "input_path is required"
case "$OUTPUT_FORMAT" in
  ply|splat) ;;
  *) fail "output_format must be ply or splat" ;;
esac
case "$PROFILE" in
  cpu)
    OCI_IMAGE=${OPENSPLAT_CPU_IMAGE:-docker://ghcr.io/in-for-disaster-analytics/opensplat-ls6:cpu}
    SIF_BASENAME=opensplat-cpu.sif
    ;;
  cuda)
    OCI_IMAGE=${OPENSPLAT_CUDA_IMAGE:-docker://ghcr.io/in-for-disaster-analytics/opensplat-ls6:cuda}
    SIF_BASENAME=opensplat-cuda.sif
    ;;
  *) fail "profile must be cpu or cuda" ;;
esac
[[ "$NUM_ITERATIONS" =~ ^[1-9][0-9]{0,5}$ ]] || fail "num_iterations must be an integer from 1 to 999999"
[[ "$CENTER" == "0" || "$CENTER" == "1" ]] || fail "center must be 0 or 1"
[[ "$SH_DEGREE" =~ ^[123]$ ]] || fail "sh_degree must be 1, 2 or 3"
[[ "$MAX_GAUSSIANS" =~ ^(0|[1-9][0-9]{5,7})$ && "$MAX_GAUSSIANS" -le 20000000 ]] || fail "max_gaussians must be 0 or 100000 to 20000000"
[[ "$DENSIFY_UNTIL" =~ ^(0|[1-9][0-9]{2,4})$ && "$DENSIFY_UNTIL" -le 30000 ]] || fail "densify_until must be 0 or 100 to 30000"
[[ "$VALIDATE" == "0" || "$VALIDATE" == "1" ]] || fail "validate must be 0 or 1"
TRAIN_FLAGS=(--sh-degree "$SH_DEGREE" --max-gaussians "$MAX_GAUSSIANS")
if [[ "$DENSIFY_UNTIL" != "0" ]]; then TRAIN_FLAGS+=(--densify-until "$DENSIFY_UNTIL"); fi
if [[ "$VALIDATE" == "1" ]]; then TRAIN_FLAGS+=(--val); fi

require_command realpath
require_command python3
require_command sha256sum
if [[ "$IN_CONTAINER" == "0" ]]; then require_command apptainer; fi

JOB_ID=$(safe_job_id "${_tapisJobUUID:-${SLURM_JOB_ID:-local-job}}")
WORK_ROOT=${_tapisJobWorkingDir:-$PWD}
APP_ID=${OPENSPLAT_APP_ID:-opensplat-ls6}
APP_VERSION=${OPENSPLAT_APP_VERSION:-$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["version"])' "$SCRIPT_DIR/app.json")}
export OPENSPLAT_APP_ID="$APP_ID"
export OPENSPLAT_APP_VERSION="$APP_VERSION"
OUTPUT_DIR=${_tapisExecSystemOutputDir:-$WORK_ROOT/output}
WORK_DIR_BASE="$WORK_ROOT/opensplat_workdir"
RUNTIME_DIR="$WORK_DIR_BASE/runtime"
RUN_DIR="$WORK_DIR_BASE/runs/$JOB_ID"
LOG_DIR="$RUN_DIR/logs"
mkdir -p "$RUN_DIR" "$LOG_DIR" "$RUNTIME_DIR/data" "$RUNTIME_DIR/tmp" "$RUNTIME_DIR/logs" "$OUTPUT_DIR"

SIF_CACHE_DIR=${OPENSPLAT_SIF_CACHE_DIR:-${SCRATCH:-$WORK_ROOT}/opensplat-ls6/sifs}
REFRESH_SIF=${OPENSPLAT_REFRESH_SIF:-1}
SIF_SOURCE="oci:$OCI_IMAGE"

if [[ "$IN_CONTAINER" == "1" ]]; then
  # The running image is the runtime; record it for provenance instead of pulling anything.
  OCI_IMAGE=${NODESPLAT_IMAGE_REF:-in-container}
  SIF_PATH=${APPTAINER_CONTAINER:-in-container}
  SIF_SOURCE="container:$OCI_IMAGE"
elif [[ -n "${OPENSPLAT_SIF_PATH:-}" ]]; then
  SIF_PATH=$OPENSPLAT_SIF_PATH
  SIF_SOURCE="explicit:$SIF_PATH"
else
  mkdir -p "$SIF_CACHE_DIR"
  SIF_PATH="$SIF_CACHE_DIR/$SIF_BASENAME"
  if [[ "$REFRESH_SIF" == "1" || ! -r "$SIF_PATH" ]]; then
    PULL_TMP="$SIF_CACHE_DIR/.${SIF_BASENAME}.${JOB_ID}.tmp.sif"
    log "pulling profile=$PROFILE image=$OCI_IMAGE destination=$SIF_PATH"
    if ! apptainer pull --force "$PULL_TMP" "$OCI_IMAGE"; then
      rm -f -- "$PULL_TMP"
      fail "failed to pull OCI image for profile=$PROFILE: $OCI_IMAGE"
    fi
    [[ -s "$PULL_TMP" ]] || fail "Apptainer pull produced an empty SIF: $PULL_TMP"
    mv -f -- "$PULL_TMP" "$SIF_PATH"
  else
    log "using cached profile=$PROFILE SIF=$SIF_PATH"
  fi
fi

INPUT_CANONICAL=$(resolve_allowed_path "$INPUT_PATH")
PROJECT_ID=${INPUT_CANONICAL##*/}
STAGED_PROJECT="$RUNTIME_DIR/data/$PROJECT_ID"
if [[ "$IN_CONTAINER" == "1" ]]; then
  STAGED_CONTAINER_PROJECT="$STAGED_PROJECT"   # no bind remapping: the real path is valid in the container
else
  STAGED_CONTAINER_PROJECT="/var/www/data/$PROJECT_ID"
  [[ -f "$SIF_PATH" ]] || fail "SIF does not exist: $SIF_PATH"
  [[ -r "$SIF_PATH" ]] || fail "SIF is not readable: $SIF_PATH"
fi

STAGE_JSON="$RUN_DIR/stage.json"
python3 "$SCRIPT_DIR/stage_project.py" \
  --source "$INPUT_CANONICAL" \
  --destination "$STAGED_PROJECT" \
  --container-project "$STAGED_CONTAINER_PROJECT" \
  --max-images "${OPENSPLAT_MAX_IMAGES:-20000}" \
  --max-bytes "${OPENSPLAT_MAX_INPUT_BYTES:-1099511627776}" \
  > "$STAGE_JSON"

PREFLIGHT_JSON="$RUN_DIR/preflight.json"
python3 "$SCRIPT_DIR/validate_project.py" \
  --project "$STAGED_PROJECT" \
  --container-project "$STAGED_CONTAINER_PROJECT" \
  --max-images "${OPENSPLAT_MAX_IMAGES:-20000}" \
  --max-bytes "${OPENSPLAT_MAX_INPUT_BYTES:-1099511627776}" \
  > "$PREFLIGHT_JSON"

PREPARATION_JSON="$RUN_DIR/preparation.json"
if [[ -f "$STAGED_PROJECT/webodm-input.json" ]]; then
  [[ "$CENTER" == "0" ]] || fail "WebODM preparation requires center=0"
  if [[ "$IN_CONTAINER" == "0" ]]; then
    [[ -n "${OPENSPLAT_PREPARE_SIF:-}" && -r "$OPENSPLAT_PREPARE_SIF" ]] || fail "WebODM inputs require OPENSPLAT_PREPARE_SIF"
    [[ "${OPENSPLAT_PREPARE_SHA256:-}" =~ ^[a-f0-9]{64}$ ]] || fail "preparation SIF SHA256 is required"
    [[ "$(sha256sum -- "$OPENSPLAT_PREPARE_SIF" | awk '{print $1}')" == "$OPENSPLAT_PREPARE_SHA256" ]] || fail "preparation SIF checksum mismatch"
  fi
  PREPARE_SECONDS=${OPENSPLAT_PREPARE_SECONDS:-7200}
  [[ "$PREPARE_SECONDS" =~ ^[1-9][0-9]{0,5}$ ]] || fail "invalid preparation timeout"
  PREPARED_PROJECT="$WORK_DIR_BASE/colmap-$JOB_ID"
  mkdir "$PREPARED_PROJECT"
  # Bound output file size; preparation cannot modify source or launcher code.
  if [[ "$IN_CONTAINER" == "1" ]]; then
    (ulimit -f "${OPENSPLAT_MAX_PREPARE_FILE_KIB:-1073741824}"
     # libtorch's LD_LIBRARY_PATH belongs to OpenSplat only; the conda stack uses its own RPATHs.
     env -u LD_LIBRARY_PATH timeout "$PREPARE_SECONDS" python "$SCRIPT_DIR/prepare_webodm.py" \
       --project "$STAGED_PROJECT" --output "$PREPARED_PROJECT") > "$PREPARATION_JSON"
  else
  (ulimit -f "${OPENSPLAT_MAX_PREPARE_FILE_KIB:-1073741824}"
   timeout "$PREPARE_SECONDS" apptainer exec --cleanenv --containall --no-home \
    --bind "$STAGED_PROJECT:/input:ro" \
    --bind "$PREPARED_PROJECT:/prepared:rw" \
    --bind "$SCRIPT_DIR:/app:ro" \
    "$OPENSPLAT_PREPARE_SIF" python /app/prepare_webodm.py \
      --project /input --output /prepared) > "$PREPARATION_JSON"
  fi
  python3 "$SCRIPT_DIR/validate_colmap.py" "$PREPARED_PROJECT" \
    --max-bytes "${OPENSPLAT_MAX_INPUT_BYTES:-1099511627776}"
  if [[ "$IN_CONTAINER" == "1" ]]; then
    export OPENSPLAT_PREPARATION_SIF_SHA256="${NODESPLAT_IMAGE_SHA256:-}"   # preparation ran in this image
  else
    export OPENSPLAT_PREPARATION_SIF_SHA256="$OPENSPLAT_PREPARE_SHA256"
  fi
  # Training reads the exact prepared directory in its own coordinate frame.
  TRAIN_PROJECT="$PREPARED_PROJECT"
else
  TRAIN_PROJECT="$STAGED_PROJECT"
  printf '{}\n' > "$PREPARATION_JSON"
fi
export OPENSPLAT_PREPARATION_JSON="$PREPARATION_JSON"
export OPENSPLAT_STAGE_JSON="$STAGE_JSON"

OUTPUT_TMP="$RUN_DIR/scene.tmp.${OUTPUT_FORMAT}"
OUTPUT_FINAL="$OUTPUT_DIR/opensplat-${JOB_ID}.${OUTPUT_FORMAT}"
PUBLISH_TMP="$OUTPUT_DIR/.opensplat-${JOB_ID}.${OUTPUT_FORMAT}.tmp"
MANIFEST_TMP="$RUN_DIR/manifest.json.tmp"
MANIFEST_FINAL="$OUTPUT_DIR/opensplat-${JOB_ID}.manifest.json"
LOG_FILE="$OUTPUT_DIR/opensplat-${JOB_ID}.log"
VERSION_FILE="$RUN_DIR/opensplat-version.txt"

[[ ! -e "$OUTPUT_FINAL" && ! -e "$MANIFEST_FINAL" ]] || fail "refusing to overwrite existing output for job $JOB_ID"

OPENSPLAT_BIN=${OPENSPLAT_BINARY:-/opt/opensplat/bin/opensplat}
if [[ "$IN_CONTAINER" == "1" ]]; then
  OPEN_SPLAT_CMD=("$OPENSPLAT_BIN" "$TRAIN_PROJECT" --output "$OUTPUT_TMP" --num-iters "$NUM_ITERATIONS" "${TRAIN_FLAGS[@]}")
  VERSION_CMD=("$OPENSPLAT_BIN" --version)
else
APPTAINER_ARGS=(exec --cleanenv --containall --no-home)
if [[ "$PROFILE" == "cuda" ]]; then APPTAINER_ARGS+=(--nv); fi
APPTAINER_ARGS+=(
  --bind "$RUNTIME_DIR:/var/www:ro"
  --bind "$TRAIN_PROJECT:/training:ro"
  --bind "$RUN_DIR:$RUN_DIR:rw"
)

OPEN_SPLAT_CMD=(
  apptainer "${APPTAINER_ARGS[@]}" "$SIF_PATH" "$OPENSPLAT_BIN"
  "/training" --output "$OUTPUT_TMP" --num-iters "$NUM_ITERATIONS" "${TRAIN_FLAGS[@]}"
)
VERSION_CMD=(apptainer "${APPTAINER_ARGS[@]}" "$SIF_PATH" "$OPENSPLAT_BIN" --version)
fi
if [[ "$PROFILE" == "cpu" ]]; then OPEN_SPLAT_CMD+=(--cpu); fi
if [[ "$CENTER" == "1" ]]; then OPEN_SPLAT_CMD+=(--center); fi

{
  printf 'profile=%s\nformat=%s\niterations=%s\nsource_input=%s\nstaged_input=%s\ncontainer_input=%s\noci_image=%s\nsif_source=%s\nsif_cache_dir=%s\n' "$PROFILE" "$OUTPUT_FORMAT" "$NUM_ITERATIONS" "$INPUT_CANONICAL" "$STAGED_PROJECT" "$STAGED_CONTAINER_PROJECT" "$OCI_IMAGE" "$SIF_SOURCE" "$SIF_CACHE_DIR"
  "${VERSION_CMD[@]}"
} > "$VERSION_FILE" 2>&1 || fail "OpenSplat version probe failed; see $VERSION_FILE"

log "starting profile=$PROFILE format=$OUTPUT_FORMAT iterations=$NUM_ITERATIONS sh_degree=$SH_DEGREE max_gaussians=$MAX_GAUSSIANS densify_until=$DENSIFY_UNTIL validate=$VALIDATE"
set +e
if [[ "${OPENSPLAT_STREAM_LOG:-0}" == "1" ]]; then
  # NodeSplat consumes stdout for its authenticated, bounded console. Retain
  # ordinary batch logs and preserve the trainer exit status through tee.
  "${OPEN_SPLAT_CMD[@]}" 2>&1 | tee "$LOG_FILE"
  EXIT_CODE=${PIPESTATUS[0]}
else
  "${OPEN_SPLAT_CMD[@]}" > "$LOG_FILE" 2>&1
  EXIT_CODE=$?
fi
set -e
if [[ "$EXIT_CODE" -ne 0 ]]; then
  log "OpenSplat failed with exit code $EXIT_CODE; log=$LOG_FILE" >&2
  exit "$EXIT_CODE"
fi

python3 "$SCRIPT_DIR/validate_artifact.py" --format "$OUTPUT_FORMAT" --path "$OUTPUT_TMP" > "$RUN_DIR/artifact.json"
cp -- "$OUTPUT_TMP" "$PUBLISH_TMP"
python3 "$SCRIPT_DIR/validate_artifact.py" --format "$OUTPUT_FORMAT" --path "$PUBLISH_TMP" >/dev/null
mv -- "$PUBLISH_TMP" "$OUTPUT_FINAL"

export OPENSPLAT_INPUT_CANONICAL="$INPUT_CANONICAL"
export OPENSPLAT_INPUT_STAGED="$STAGED_PROJECT"
export OPENSPLAT_INPUT_CONTAINER="$STAGED_CONTAINER_PROJECT"
export OPENSPLAT_OCI_IMAGE="$OCI_IMAGE"
export OPENSPLAT_SIF_SOURCE="$SIF_SOURCE"
export OPENSPLAT_SIF_PATH="$SIF_PATH"
if [[ "$IN_CONTAINER" == "1" ]]; then
  export OPENSPLAT_SIF_SHA256="${NODESPLAT_IMAGE_SHA256:-}"   # digest of the image this job ran in
else
  export OPENSPLAT_SIF_SHA256=$(sha256sum -- "$SIF_PATH" | awk '{print $1}')
fi
export OPENSPLAT_TAPIS_JOB_UUID=${_tapisJobUUID:-}
export OPENSPLAT_QUEUE=${SLURM_JOB_PARTITION:-${_tapisExecSystemLogicalQueue:-}}
export OPENSPLAT_ALLOCATION=${SLURM_JOB_ACCOUNT:-${_tapisJobOwner:-}}
export OPENSPLAT_SLURM_JOB_ID=${SLURM_JOB_ID:-}
export OPENSPLAT_SLURM_NODELIST=${SLURM_NODELIST:-}
export OPENSPLAT_TRAINING_JSON="{\"sh_degree\": $SH_DEGREE, \"max_gaussians\": $MAX_GAUSSIANS, \"densify_until\": $DENSIFY_UNTIL, \"validate\": $VALIDATE}"
python3 - "$MANIFEST_TMP" "$OUTPUT_FINAL" "$RUN_DIR/artifact.json" "$PREFLIGHT_JSON" "$VERSION_FILE" "$PROFILE" "$OUTPUT_FORMAT" "$NUM_ITERATIONS" "$CENTER" "$JOB_ID" <<'PY'
import hashlib
import json
import os
import pathlib
import sys

manifest_path, output_path, artifact_path, preflight_path, version_path, profile, output_format, iterations, center, job_id = sys.argv[1:]

def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()

manifest = {
    "job_id": job_id,
    "tapis_job_uuid": os.environ.get("OPENSPLAT_TAPIS_JOB_UUID", ""),
    "app": {
        "id": os.environ.get("OPENSPLAT_APP_ID", "opensplat-ls6"),
        "version": os.environ.get("OPENSPLAT_APP_VERSION", "unknown"),
    },
    "source_commit": os.environ.get("OPENSPLAT_SOURCE_COMMIT", "unknown"),
    "build_metadata": os.environ.get("OPENSPLAT_BUILD_METADATA", "unknown"),
    "profile": profile,
    "output_format": output_format,
    "num_iterations": int(iterations),
    "training": json.loads(os.environ["OPENSPLAT_TRAINING_JSON"]),
    "center": center == "1",
    "input_project": os.environ["OPENSPLAT_INPUT_CANONICAL"],
    "staged_project": os.environ["OPENSPLAT_INPUT_STAGED"],
    "container_project": os.environ["OPENSPLAT_INPUT_CONTAINER"],
    "allocation": os.environ.get("OPENSPLAT_ALLOCATION", ""),
    "queue": os.environ.get("OPENSPLAT_QUEUE", ""),
    "slurm": {
        "job_id": os.environ.get("OPENSPLAT_SLURM_JOB_ID", ""),
        "node_list": os.environ.get("OPENSPLAT_SLURM_NODELIST", ""),
        "account": os.environ.get("OPENSPLAT_ALLOCATION", ""),
    },
    "runtime": {
        "oci_image": os.environ.get("OPENSPLAT_OCI_IMAGE", ""),
        "sif_source": os.environ.get("OPENSPLAT_SIF_SOURCE", ""),
        "sif_path": os.environ.get("OPENSPLAT_SIF_PATH", ""),
        "sif_sha256": os.environ.get("OPENSPLAT_SIF_SHA256", ""),
    },
    "input_snapshot": json.load(open(os.environ["OPENSPLAT_STAGE_JSON"], encoding="utf-8")),
    "preparation": json.load(open(os.environ["OPENSPLAT_PREPARATION_JSON"], encoding="utf-8")),
    "preparation_sif_sha256": os.environ.get("OPENSPLAT_PREPARATION_SIF_SHA256", ""),
    "pins_file": "images/opensplat-pins.env",
    "output": {"path": os.path.abspath(output_path), "bytes": os.path.getsize(output_path), "sha256": sha256(output_path)},
    "artifact_validation": json.load(open(artifact_path, encoding="utf-8")),
    "project_preflight": json.load(open(preflight_path, encoding="utf-8")),
    "runtime_version": pathlib.Path(version_path).read_text(encoding="utf-8"),
    "cleanup": {"status": "preserved", "policy": "retain job-owned opensplat_workdir for diagnostics"},
}
with open(manifest_path, "w", encoding="utf-8") as handle:
    json.dump(manifest, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY

cp -- "$MANIFEST_TMP" "$MANIFEST_FINAL"
cp -- "$PREFLIGHT_JSON" "$OUTPUT_DIR/opensplat-${JOB_ID}.preflight.json"
log "completed output=$OUTPUT_FINAL manifest=$MANIFEST_FINAL log=$LOG_FILE"
