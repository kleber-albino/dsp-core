#!/usr/bin/env bash
# Stop fake-source Postgres container via docker-compose.yml (same as generate-fake-source.sh).
# Does not remove dsp_network (shared with the DSP stack) or cache/ on disk.
set -euo pipefail

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"

readonly COMPOSE_MAIN="$COMPOSE_DIR/docker-compose.yml"
readonly MAIN_VOLUME_NAME="fake_brasil_source_data"

WITH_VOLUMES=0
ASSUME_YES=0

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }
warn() { echo "[WARN] $*" >&2; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [--volumes] [--yes]

Stops ${CONTAINER_NAME} (config/db/fake-source/docker-compose.yml, port ${HOST_PORT}).

  --volumes  Also remove named Postgres volume (${MAIN_VOLUME_NAME})
  --yes      Skip confirmation

cache/ under fake-source is never deleted. The dsp_network network is not removed.
Recreate from scratch: menu option 1 or generate-fake-source.sh after --volumes.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --volumes|-v) WITH_VOLUMES=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --main|--all|--repro)
      warn "Obsolete flag ($1): reproducibility was removed; ignored."
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1 (see --help)" ;;
  esac
done

compose_down() {
  local -a cmd=(docker compose -f "$COMPOSE_MAIN" down --remove-orphans)
  if [[ $WITH_VOLUMES -eq 1 ]]; then
    cmd+=(-v)
  fi
  info "Running: ${cmd[*]}"
  "${cmd[@]}"
}

if [[ $ASSUME_YES -eq 0 ]]; then
  echo ""
  echo "Stop ${CONTAINER_NAME}."
  if [[ $WITH_VOLUMES -eq 1 ]]; then
    echo "The Postgres volume will be deleted; meshes and AOI need menu option 1 again."
  else
    echo "The Postgres volume is kept; starting again preserves the data."
  fi
  answer=""
  if [[ -r /dev/tty ]]; then
    IFS= read -r -p "Continue? [n]: " answer </dev/tty || exit 0
  elif [[ -t 0 ]]; then
    IFS= read -r -p "Continue? [n]: " answer || exit 0
  else
    fail "Interactive confirmation required. Use --yes."
  fi
  case "${answer:-n}" in
    s|S|y|Y|sim|yes) ;;
    *) info "Cancelled."; exit 0 ;;
  esac
fi

compose_down

if [[ $WITH_VOLUMES -eq 1 ]]; then
  ok "Container stopped; volume ${MAIN_VOLUME_NAME} removed if it existed."
else
  ok "Container stopped; volume kept. IBGE cache still in ${CACHE_DIR}/."
fi