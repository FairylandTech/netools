#!/usr/bin/env bash
# Deploy netools (API + Redis) from the published image into a work directory.
#
# The work directory holds everything the deployment owns:
#   compose.yaml, .env, config/*.json (credentials) and data/redis (Redis AOF).
# Re-running the script is safe: it keeps .env, credentials and Redis data,
# fills in new .env keys from the template, then pulls and restarts.
set -euo pipefail

readonly REDIS_IMAGE="redis:7.4-alpine"
readonly DEFAULT_PROJECT="netools-deploy"

usage() {
    cat <<'EOF'
Usage: bash deploy.sh [options]

Options:
  -d, --dir DIR      Deploy work directory (default: $NETOOLS_HOME, else $HOME/netools)
  -i, --image IMAGE  Set NETOOLS_IMAGE in .env before deploying (e.g. fairylandfuture/netools:0.3.0)
      --no-pull      Do not pull images (for locally built image tags)
  -h, --help         Show this help

First run creates DIR/.env (with a generated SERVICE_API_TOKEN) and credential
templates, then stops so you can fill config/scamalytics-keys.json (and
config/ipregistry-keys.json, or leave it as [] to disable ipregistry).
EOF
}

log() { printf '[deploy] %s\n' "$*"; }
warn() { printf '[deploy] WARN: %s\n' "$*" >&2; }
die() {
    printf '[deploy] ERROR: %s\n' "$1" >&2
    exit "${2:-1}"
}

work_dir="${NETOOLS_HOME:-$HOME/netools}"
image=""
pull=1

while (($#)); do
    case "$1" in
    -d | --dir)
        [[ $# -ge 2 && -n "$2" ]] || die "$1 requires a directory" 2
        work_dir="$2"
        shift 2
        ;;
    --dir=*)
        work_dir="${1#*=}"
        shift
        ;;
    -i | --image)
        [[ $# -ge 2 && -n "$2" ]] || die "$1 requires an image reference" 2
        image="$2"
        shift 2
        ;;
    --image=*)
        image="${1#*=}"
        shift
        ;;
    --no-pull)
        pull=0
        shift
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        die "unknown argument: $1" 2
        ;;
    esac
done

if [[ -n "$image" && ! "$image" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]]; then
    die "invalid image reference" 2
fi

# ---------------------------------------------------------------------------
# .env helpers: parse KEY=VALUE lines without sourcing the file.
# ---------------------------------------------------------------------------
env_get() {
    local key="$1" file="$2" value
    value="$(sed -n "s/^${key}=//p" "$file" | tail -n 1)"
    value="${value%$'\r'}"
    value="${value#\"}"
    value="${value%\"}"
    value="${value#\'}"
    value="${value%\'}"
    printf '%s' "$value"
}

env_set() {
    local key="$1" value="$2" file="$3" tmp
    tmp="$(mktemp "${file}.XXXXXX")"
    awk -v k="$key" -v v="$value" '
        BEGIN { done = 0 }
        index($0, k "=") == 1 { if (!done) { print k "=" v; done = 1 }; next }
        { print }
        END { if (!done) print k "=" v }
    ' "$file" >"$tmp"
    # Rewrite in place so the file keeps its mode (600) and owner.
    cat "$tmp" >"$file"
    rm -f "$tmp"
}

# Append keys present in the template but missing from .env, keeping user values.
env_merge_missing() {
    local template="$1" file="$2" line key added=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^([A-Z][A-Z0-9_]*)= ]] || continue
        key="${BASH_REMATCH[1]}"
        if ! grep -q "^${key}=" "$file"; then
            if ((added == 0)); then
                printf '\n# Added by deploy.sh on %s from .env.example\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$file"
            fi
            printf '%s\n' "$line" >>"$file"
            log ".env: added missing $key with template default"
            added=1
        fi
    done <"$template"
}

generate_token() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 32
    else
        od -An -tx1 -N32 /dev/urandom | tr -d ' \n'
    fi
}

abs_dir() { (cd -P -- "$1" && pwd); }

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || die "docker is not installed"
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is required (docker compose)"
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon (is it running, and may this user use it?)"

script_dir="$(abs_dir "$(dirname -- "${BASH_SOURCE[0]}")")"
for template in compose.yaml .env.example config/scamalytics-keys.example.json config/ipregistry-keys.example.json; do
    [[ -f "$script_dir/$template" ]] || die "template missing next to deploy.sh: $template"
done

umask 077
mkdir -p -- "$work_dir/config"
work_dir="$(abs_dir "$work_dir")"
log "work directory: $work_dir"

# ---------------------------------------------------------------------------
# Templates: compose.yaml, .env.example, credential examples and this script.
# ---------------------------------------------------------------------------
install_template() {
    local rel="$1" mode="$2" src="$script_dir/$1" dst="$work_dir/$1"
    if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
        return
    fi
    if [[ -f "$dst" && "$rel" == compose.yaml ]]; then
        local backup
        backup="$dst.bak.$(date -u +%Y%m%d%H%M%S)"
        cp -p -- "$dst" "$backup"
        log "compose.yaml changed; previous copy saved as $(basename -- "$backup")"
    fi
    cp -- "$src" "$dst"
    chmod "$mode" "$dst"
}

if [[ "$script_dir" != "$work_dir" ]]; then
    install_template compose.yaml 644
    install_template .env.example 644
    install_template config/scamalytics-keys.example.json 644
    install_template config/ipregistry-keys.example.json 644
    install_template deploy.sh 755
fi
chmod 700 "$work_dir/config"

# ---------------------------------------------------------------------------
# .env
# ---------------------------------------------------------------------------
env_file="$work_dir/.env"
if [[ ! -f "$env_file" ]]; then
    cp -- "$work_dir/.env.example" "$env_file"
    log "created .env from template"
else
    env_merge_missing "$work_dir/.env.example" "$env_file"
fi
chmod 600 "$env_file"

if [[ -n "$image" ]]; then
    env_set NETOOLS_IMAGE "$image" "$env_file"
    log ".env: NETOOLS_IMAGE=$image"
fi

token="$(env_get SERVICE_API_TOKEN "$env_file")"
if [[ -z "$token" ]]; then
    env_set SERVICE_API_TOKEN "$(generate_token)" "$env_file"
    log ".env: generated SERVICE_API_TOKEN (read it from $env_file)"
elif ((${#token} < 16)); then
    die "SERVICE_API_TOKEN in .env must be at least 16 characters"
fi
unset token

# ---------------------------------------------------------------------------
# Credentials
# ---------------------------------------------------------------------------
scam_file="$work_dir/config/scamalytics-keys.json"
ipreg_file="$work_dir/config/ipregistry-keys.json"
needs_edit=()

if [[ ! -f "$scam_file" ]]; then
    cp -- "$work_dir/config/scamalytics-keys.example.json" "$scam_file"
    log "created config/scamalytics-keys.json from template"
fi
if cmp -s "$scam_file" "$work_dir/config/scamalytics-keys.example.json"; then
    needs_edit+=("config/scamalytics-keys.json (Scamalytics username / key / node)")
fi

if [[ ! -f "$ipreg_file" ]]; then
    printf '[]\n' >"$ipreg_file"
    log "created config/ipregistry-keys.json as [] (ipregistry disabled)"
fi
if cmp -s "$ipreg_file" "$work_dir/config/ipregistry-keys.example.json"; then
    needs_edit+=("config/ipregistry-keys.json (real key and account_id, or [] to disable)")
fi

# The container runs as UID 10001 and reads the mounted files; config/ itself stays 700.
chmod 644 "$scam_file" "$ipreg_file"

if ((${#needs_edit[@]})); then
    printf '[deploy] Fill in the following file(s), then run this script again:\n' >&2
    for item in "${needs_edit[@]}"; do
        printf '  - %s/%s\n' "$work_dir" "$item" >&2
    done
    exit 3
fi

# ---------------------------------------------------------------------------
# Redis data directory (bind mount inside the work directory by default)
# ---------------------------------------------------------------------------
redis_data="$(env_get REDIS_DATA_DIR "$env_file")"
redis_data="${redis_data:-./data/redis}"
case "$redis_data" in
/*) ;;
*) redis_data="$work_dir/${redis_data#./}" ;;
esac
mkdir -p -- "$redis_data"
chmod 755 "$redis_data"
log "redis data directory: $redis_data"

project="${COMPOSE_PROJECT_NAME:-$(env_get COMPOSE_PROJECT_NAME "$env_file")}"
project="${project:-$DEFAULT_PROJECT}"

compose=(docker compose --project-directory "$work_dir" -f "$work_dir/compose.yaml" --env-file "$env_file")

# Earlier templates kept Redis in the named volume <project>_redis-data. Copy it
# once into the new directory so the quota ledgers survive the switch.
legacy_volume="$(docker volume ls -q \
    --filter "label=com.docker.compose.project=$project" \
    --filter "label=com.docker.compose.volume=redis-data" | head -n 1)"
if [[ -n "$legacy_volume" ]]; then
    if [[ -z "$(ls -A -- "$redis_data")" ]]; then
        log "migrating Redis data from legacy volume $legacy_volume"
        "${compose[@]}" stop >/dev/null 2>&1 || true
        docker run --rm \
            -v "$legacy_volume:/from:ro" \
            -v "$redis_data:/to" \
            "$REDIS_IMAGE" sh -c 'cp -a /from/. /to/'
        log "migration done; legacy volume kept. Remove it after verifying: docker volume rm $legacy_volume"
    else
        warn "legacy volume $legacy_volume exists but $redis_data is not empty; using the directory"
    fi
fi

# ---------------------------------------------------------------------------
# Deploy
# ---------------------------------------------------------------------------
"${compose[@]}" config --quiet
if ((pull)); then
    log "pulling images"
    "${compose[@]}" pull
fi

log "starting services"
if ! "${compose[@]}" up -d --remove-orphans --wait --wait-timeout 180; then
    "${compose[@]}" ps >&2 || true
    "${compose[@]}" logs --tail=50 netools >&2 || true
    die "services did not become healthy"
fi
"${compose[@]}" ps

bind_host="$(env_get API_BIND_HOST "$env_file")"
api_port="$(env_get API_PORT "$env_file")"
case "${bind_host:-127.0.0.1}" in
0.0.0.0 | 127.0.0.1) probe_host="127.0.0.1" ;;
:: | ::1 | "[::]" | "[::1]") probe_host="[::1]" ;;
*) probe_host="$bind_host" ;;
esac
probe_url="http://$probe_host:${api_port:-8000}/readyz"

if command -v curl >/dev/null 2>&1; then
    if curl -fsS --max-time 5 "$probe_url" >/dev/null; then
        log "ready: $probe_url"
    else
        die "containers are healthy but $probe_url did not answer"
    fi
fi

log "deployed. Docs: http://$probe_host:${api_port:-8000}/docs (token: SERVICE_API_TOKEN in $env_file)"
