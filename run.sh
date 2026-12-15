#!/usr/bin/env bash
# Launch Qwen4-35B-A3B in Gyro Engine using the published Docker image, with
# vision enabled, and wait until the model has finished loading.
#
# The published Docker image (0.1.0-beta.19) does not run Qwen4 Q8_0 files and
# predates Qwen4 DFlash2 support, so this script installs the closest supported
# file, Qwen4-35B-A3B AP-Q4_K_XL, which uses the built-in MTP drafter.
#
# Each file is looked up in this order:
#   1. ~/github/gyro-engine/models/<file>            (writable local models dir)
#   2. ~/qwen4/models/<file>                         (read-only, never modified)
#   3. downloaded from Hugging Face via `uvx ... hf` into ~/github/gyro-engine/models
#
# Environment:
#   BIND            listen address passed as GYRO_LISTEN (default 0.0.0.0)
#   CTX             context length used when loading the model (default 262144)
#   LOAD_TIMEOUT    seconds to wait for the model to load (default 300)
#   CONTAINER_NAME  Docker container name (default gyro-engine)
#   GYRO_API_KEY    optional API key for /v1 requests
#   HF_TOKEN        optional Hugging Face token for downloads
#
# Stop the container with: docker stop gyro-engine

set -euo pipefail

CONTAINER_NAME="${CONTAINER_NAME:-gyro-engine}"
BIND="${BIND:-192.168.1.191}"
CTX="${CTX:-262144}"
LOAD_TIMEOUT="${LOAD_TIMEOUT:-300}"
IMAGE="ghcr.io/agentionai/gyro-engine:0.1.0-beta.19"

ENGINE_URL="http://127.0.0.1:8090"
MODEL_ID="qwen4-35b-a3b-ap-q4_k_xl"

# Entries from the image's catalog (catalog/models.json, id qwen4-35b-a3b-ap-q4_k_xl).
MODEL_REPO="agentionai/Qwen4-35B-A3B-AP-GGUF"
MODEL_REVISION="09d02f7f347ceea19b544373b2d43925309095f1"
MODEL_FILE="Qwen4-35B-A3B-AP-Q4_K_XL.gguf"
MODEL_SIZE=44860190976
MODEL_SHA256="0db052aae438f23bb869ee29d8bf53b7aeca0f72c696ab4b0364336b8bf6d18f"

MMPROJ_FILE="mmproj-F16.gguf"
MMPROJ_SIZE=899283392
MMPROJ_SHA256="7877eb149bd44a16ee7b789ffde4fb4d5445b171a825674b4c2fd8502016bd93"

LOCAL_MODELS="${HOME}/github/gyro-engine/models"
DATA_MODELS="${HOME}/.local/share/gyro-engine/models"

log() { printf '[run.sh] %s\n' "$*"; }
die() { printf '[run.sh] error: %s\n' "$*" >&2; exit 1; }

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

file_size() {
    stat -c '%s' -- "$1" 2>/dev/null || printf '0\n'
}

# Find or download one model artifact. Sets ARTIFACT_PATH and ARTIFACT_SOURCE
ensure_artifact() {
    local label="$1" file="$2" size="$3" sha="$4"
    local local_file="${LOCAL_MODELS}/${file}"
    local actual_size actual_sha

    ARTIFACT_PATH=""
    ARTIFACT_SOURCE=""

    # 1. Already downloaded in the local models directory.
    if [[ -f "$local_file" ]]; then
        actual_size="$(file_size "$local_file")"
        if [[ "$actual_size" -eq "$size" ]]; then
            ARTIFACT_PATH="$local_file"
            ARTIFACT_SOURCE="local"
            log "using existing ${label}: ${ARTIFACT_PATH}"
            return 0
        fi
        die "existing ${label} file ${local_file} is ${actual_size} bytes, expected ${size}; remove it and rerun"
    fi

    # 2. Download into ~/github/gyro-engine/models.
    need_cmd uvx
    mkdir -p "$LOCAL_MODELS"
    log "downloading ${label} ${file} (${size} bytes) into ${LOCAL_MODELS}"
    uvx --from huggingface_hub hf download \
        "$MODEL_REPO" "$file" \
        --revision "$MODEL_REVISION" \
        --local-dir "$LOCAL_MODELS"

    [[ -f "$local_file" ]] || die "download finished but ${local_file} is missing"
    actual_size="$(file_size "$local_file")"
    [[ "$actual_size" -eq "$size" ]] || die "downloaded ${label} is ${actual_size} bytes, expected ${size}"

    log "verifying SHA-256 for ${file} (this can take a minute)..."
    actual_sha="$(sha256sum -- "$local_file" | awk '{print $1}')"
    [[ "$actual_sha" == "$sha" ]] || die "SHA-256 mismatch for ${local_file}"

    ARTIFACT_PATH="$local_file"
    ARTIFACT_SOURCE="local"
}

# Read model state from the engine's catalog listing. Prints
# "<loaded|unloaded|not-installed|missing>:<vision|no-vision>".
model_status() {
    python3 -c '
import json, sys
model_id = sys.argv[1]
data = json.load(sys.stdin)
model = next((m for m in data.get("models", []) if m.get("id") == model_id), None)
if model is None:
    print("missing:no-vision")
    raise SystemExit
vision = "vision" if (model.get("capabilities") or {}).get("vision") else "no-vision"
if not model.get("installed"):
    print("not-installed:" + vision)
elif model.get("loaded"):
    print("loaded:" + vision)
else:
    print("unloaded:" + vision)
' "$MODEL_ID"
}

[[ "$CTX" =~ ^[1-9][0-9]*$ ]] || die "CTX must be a positive integer"
[[ "$LOAD_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "LOAD_TIMEOUT must be a positive integer"

need_cmd docker
need_cmd curl
need_cmd python3
docker info >/dev/null 2>&1 || die "Docker daemon is not reachable"
[[ -e /dev/kfd ]] || die "/dev/kfd not found; this image needs an AMD Strix Halo (gfx1151) GPU"
[[ -d /dev/dri ]] || die "/dev/dri not found"
render_gid="$(getent group render | cut -d: -f3 || true)"
video_gid="$(getent group video | cut -d: -f3 || true)"
[[ -n "$render_gid" ]] || die "group 'render' not found"
[[ -n "$video_gid" ]] || die "group 'video' not found"

ensure_artifact "model" "$MODEL_FILE" "$MODEL_SIZE" "$MODEL_SHA256"
model_path="$ARTIFACT_PATH"
model_source="$ARTIFACT_SOURCE"

ensure_artifact "vision projector" "$MMPROJ_FILE" "$MMPROJ_SIZE" "$MMPROJ_SHA256"
mmproj_path="$ARTIFACT_PATH"
mmproj_source="$ARTIFACT_SOURCE"

# Writable Gyro Engine state, as in the README Docker setup.
mkdir -p \
    "$DATA_MODELS" \
    "${HOME}/.config/gyro-engine" \
    "${HOME}/.cache/gyro-engine"

if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    log "replacing existing container '${CONTAINER_NAME}' (saved data is kept)"
    docker rm -f "$CONTAINER_NAME" >/dev/null
fi

docker_args=(
    run -d
    --name "$CONTAINER_NAME"
    --restart unless-stopped
    --network host
    --user "$(id -u):$(id -g)"
    --device /dev/kfd
    --device /dev/dri
    --group-add "$render_gid"
    --group-add "$video_gid"
    -e HOME="$HOME"
    -e "USER=${USER:-$(id -un)}"
    -e GYRO_LISTEN="$BIND"
    -v "${HOME}/.local/share/gyro-engine:${HOME}/.local/share/gyro-engine"
    -v "${HOME}/.config/gyro-engine:${HOME}/.config/gyro-engine"
    -v "${HOME}/.cache/gyro-engine:${HOME}/.cache/gyro-engine"
)

if [[ -n "${GYRO_API_KEY:-}" ]]; then
    docker_args+=(-e GYRO_API_KEY="$GYRO_API_KEY")
fi

# Present both artifacts at the paths Gyro Engine expects inside its models
# directory, even when they come from different locations. Files from
# ~/qwen4/models are mounted read-only; the source directories are untouched.
touch "${DATA_MODELS}/${MODEL_FILE}" "${DATA_MODELS}/${MMPROJ_FILE}"
if [[ "$model_source" == "shared" ]]; then
    docker_args+=(-v "${model_path}:${DATA_MODELS}/${MODEL_FILE}:ro")
else
    docker_args+=(-v "${model_path}:${DATA_MODELS}/${MODEL_FILE}")
fi
if [[ "$mmproj_source" == "shared" ]]; then
    docker_args+=(-v "${mmproj_path}:${DATA_MODELS}/${MMPROJ_FILE}:ro")
else
    docker_args+=(-v "${mmproj_path}:${DATA_MODELS}/${MMPROJ_FILE}")
fi

docker_args+=("$IMAGE")

log "starting ${IMAGE}"
docker "${docker_args[@]}" >/dev/null

log "waiting for Gyro Engine API at ${ENGINE_URL}..."
api_ready=0
for _ in $(seq 1 60); do
    if curl -fsS --max-time 2 "${ENGINE_URL}/engine/v0/models" >/dev/null 2>&1; then
        api_ready=1
        break
    fi
    if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" != "true" ]]; then
        docker logs "$CONTAINER_NAME" 2>&1 || true
        die "container '${CONTAINER_NAME}' exited during startup"
    fi
    sleep 1
done

if [[ "$api_ready" -ne 1 ]]; then
    docker logs --tail 50 "$CONTAINER_NAME" 2>&1 || true
    die "Gyro Engine API did not become ready at ${ENGINE_URL}; the load API is local-only, so check BIND=${BIND}"
fi

log "waiting for Gyro Engine to print its access URL..."
access_line=""
for _ in $(seq 1 15); do
    access_line="$(docker logs "$CONTAINER_NAME" 2>&1 | grep 'on your network' | tail -n 1 || true)"
    if [[ -n "$access_line" ]]; then
        break
    fi
    sleep 1
done

if [[ -n "$access_line" ]]; then
    printf '%s\n' "$access_line"
else
    log "container is running but has not printed its URL yet; check: docker logs ${CONTAINER_NAME}"
fi

catalog_json="$(curl -fsS --max-time 5 "${ENGINE_URL}/engine/v0/models")"
status="$(printf '%s' "$catalog_json" | model_status)"
case "$status" in
    unloaded:vision)
        load_payload="$(printf '{"model":"%s","ctx":%s,"vision":true,"draft":true}' "$MODEL_ID" "$CTX")"
        if ! load_raw="$(curl -sS --max-time 30 -w $'\n%{http_code}' -X POST \
            "${ENGINE_URL}/engine/v0/models/load" \
            -H 'Content-Type: application/json' \
            -d "$load_payload")"; then
            die "failed to call the model load API at ${ENGINE_URL}"
        fi
        load_http="${load_raw##*$'\n'}"
        load_body="${load_raw%$'\n'*}"
        if [[ ! "$load_http" =~ ^2[0-9][0-9]$ ]]; then
            die "model load request failed (HTTP ${load_http}): ${load_body}"
        fi
        log "loading ${MODEL_ID} (ctx=${CTX}, vision=on, draft=on)..."
        ;;
    loaded:vision)
        log "model ${MODEL_ID} is already loaded with vision enabled"
        ;;
    *:no-vision)
        die "Gyro Engine does not report vision support for ${MODEL_ID}; expected ${MMPROJ_FILE} beside the model"
        ;;
    *)
        die "model ${MODEL_ID} is not available in Gyro Engine (status: ${status})"
        ;;
esac

loaded=0
deadline=$((SECONDS + LOAD_TIMEOUT))
while (( SECONDS < deadline )); do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" != "true" ]]; then
        docker logs --tail 80 "$CONTAINER_NAME" 2>&1 || true
        die "container '${CONTAINER_NAME}' stopped while loading the model"
    fi
    models_json="$(curl -sS --max-time 5 "${ENGINE_URL}/engine/v0/models" 2>/dev/null || true)"
    if [[ -n "$models_json" ]]; then
        status="$(printf '%s' "$models_json" | model_status 2>/dev/null || true)"
        case "$status" in
            loaded:vision)
                loaded=1
                break
                ;;
            loaded:no-vision)
                die "model loaded but Gyro Engine reports vision disabled"
                ;;
        esac
    fi
    sleep 2
done

if [[ "$loaded" -ne 1 ]]; then
    docker logs --tail 80 "$CONTAINER_NAME" 2>&1 || true
    die "timed out after ${LOAD_TIMEOUT}s waiting for ${MODEL_ID} to load"
fi

log "model loaded and ready: ${MODEL_ID} (ctx=${CTX}, vision=on, MTP draft on)"
log "vision projector: ${MMPROJ_FILE}; Q8_0 and DFlash2 are not supported by this image"
log "stop with: docker stop ${CONTAINER_NAME}"
