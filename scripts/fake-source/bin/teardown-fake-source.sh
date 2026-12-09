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
warn() { echo "[AVISO] $*" >&2; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [--volumes] [--yes]

Stops ${CONTAINER_NAME} (config/db/fake-source/docker-compose.yml, port ${HOST_PORT}).

  --volumes  Also remove named Postgres volume (${MAIN_VOLUME_NAME})
  --yes      Skip confirmation

cache/ under fake-source is never deleted. Rede dsp_network is not removed.
Recreate from scratch: opção 1 do menu ou generate-fake-source.sh after --volumes.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --volumes|-v) WITH_VOLUMES=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --main|--all|--repro)
      warn "Flag obsoleta ($1): reprodutibilidade removida; ignorada."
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
  echo "Parar ${CONTAINER_NAME}."
  if [[ $WITH_VOLUMES -eq 1 ]]; then
    echo "O volume Postgres sera apagado; malhas e AOI precisam da opcao 1 de novo."
  else
    echo "Volume Postgres e mantido; subir de novo preserva os dados."
  fi
  answer=""
  if [[ -r /dev/tty ]]; then
    IFS= read -r -p "Continuar? [n]: " answer </dev/tty || exit 0
  elif [[ -t 0 ]]; then
    IFS= read -r -p "Continuar? [n]: " answer || exit 0
  else
    fail "Confirmacao interativa necessaria. Use --yes."
  fi
  case "${answer:-n}" in
    s|S|y|Y|sim|yes) ;;
    *) info "Cancelled."; exit 0 ;;
  esac
fi

compose_down

if [[ $WITH_VOLUMES -eq 1 ]]; then
  ok "Container parado; volume ${MAIN_VOLUME_NAME} removido se existia."
else
  ok "Container parado; volume mantido. Cache IBGE ainda em ${CACHE_DIR}/."
fi