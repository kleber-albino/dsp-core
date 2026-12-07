#!/usr/bin/env bash
# Ponto único para a fonte JDBC fake Brasil: menu interativo e atalhos.
# Scripts de tarefa ficam em bin/ (uso direto em CI ou automação).
set -euo pipefail

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"

MENU_BIN="$FAKE_SOURCE_BIN_DIR"

info() { echo "[INFO] $*"; }
warn() { echo "[AVISO] $*" >&2; }

pause_enter() {
  read -r -p "Enter para voltar ao menu..."
}

show_status() {
  echo ""
  echo "=== Status da fonte fake ==="
  echo "Container: $CONTAINER_NAME"
  if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    echo "  Postgres: rodando"
    echo "  JDBC (host): $(pg_connection_string)"
    if docker exec "$CONTAINER_NAME" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
      psql_exec -t -A -c "
        SELECT 'geo.municipio: ' || count(*)::text FROM geo.municipio
        UNION ALL SELECT 'geo.limite_imovel: ' || count(*)::text FROM geo.limite_imovel
      " 2>/dev/null || warn "Schemas ainda vazios ou malhas não carregadas."
    fi
  else
    echo "  Postgres: parado (opção 1 — malhas IBGE)"
  fi
  echo ""
}

aoi_menu() {
  "$MENU_BIN/generate-fake-aoi.sh" --guided
}

inject_menu() {
  local answer seed
  echo ""
  echo "Perfis: 1 smoke-aoi  2 smoke-car  3 smoke-territory  4 demo-misto"
  read -e -r -p "Perfil [1]: " answer || return 0
  local profile
  case "${answer:-1}" in
    1) profile=smoke-aoi ;;
    2) profile=smoke-car ;;
    3) profile=smoke-territory ;;
    4) profile=demo-misto ;;
    *) warn "Perfil inválido."; return 1 ;;
  esac
  read -e -r -p "Semente [${FAKE_SOURCE_SEED}]: " seed || return 0
  seed="${seed:-$FAKE_SOURCE_SEED}"
  "$MENU_BIN/inject-fake-defects.sh" --profile "$profile" --seed "$seed"
}

teardown_menu() {
  local answer
  echo ""
  echo "Para o container Docker da fonte fake (compose em config/db/fake-source/)."
  echo "Não apaga a rede dsp_network nem o cache/ do IBGE no disco."
  echo ""
  echo "  1 — Parar container (mantém volume Postgres)"
  echo "  2 — Parar e apagar volume (banco zerado)"
  echo "  0 — Voltar"
  read -e -r -p "Escolha [0]: " answer || return 0
  case "${answer:-0}" in
    1) "$MENU_BIN/teardown-fake-source.sh" ;;
    2) "$MENU_BIN/teardown-fake-source.sh" --volumes ;;
    0) return 0 ;;
    *) warn "Opção inválida."; return 1 ;;
  esac
}

usage_cli() {
  cat <<EOF
Uso: $(basename "$0")              menu interativo (padrão)
     $(basename "$0") status       status do container e contagens
     $(basename "$0") malhas       baixar malhas IBGE e subir Postgres
     $(basename "$0") down         parar containers (ver bin/teardown-fake-source.sh --help)
     $(basename "$0") help         esta ajuda

Automação: use scripts em $MENU_BIN/ (flags documentadas em config/db/fake-source/README.md).
EOF
}

run_cli() {
  case "${1:-}" in
    status) show_status; exit 0 ;;
    malhas|"malhas-ibge")
      exec "$MENU_BIN/generate-fake-source.sh"
      ;;
    down|parar|stop)
      shift
      exec "$MENU_BIN/teardown-fake-source.sh" "$@"
      ;;
    help|-h|--help) usage_cli; exit 0 ;;
    "") ;;
    *) fail "Comando desconhecido: $1. Rode sem argumentos para o menu ou: help" ;;
  esac
}

main_menu() {
  [[ -t 0 ]] || fail "Menu interativo exige TTY. Use: $0 help ou chame bin/*.sh diretamente."
  while true; do
    echo ""
    echo "╔══════════════════════════════════════════════╗"
    echo "║  Fonte JDBC fake — Brasil (dsp-source-fake)  ║"
    echo "╚══════════════════════════════════════════════╝"
    echo "  1 — Malhas IBGE + subir Postgres (primeira vez)"
    echo "  2 — Carga de imóveis (geo.limite_imovel / AOI)"
    echo "  3 — Injetar defeitos (perfil de teste)"
    echo "  4 — Status e conexão JDBC"
    echo "  5 — Parar / remover Docker (compose fake-source)"
    echo "  0 — Sair"
    echo ""
    local choice
    if ! read -e -r -p "Opção: " choice; then
      echo ""
      exit 0
    fi
    case "$choice" in
      1) "$MENU_BIN/generate-fake-source.sh"; pause_enter ;;
      2) aoi_menu; pause_enter ;;
      3) inject_menu; pause_enter ;;
      4) show_status; pause_enter ;;
      5) teardown_menu; pause_enter ;;
      0|q|Q) echo "Até logo."; exit 0 ;;
      *) warn "Opção inválida." ;;
    esac
  done
}

if [[ $# -gt 0 ]]; then
  run_cli "$@"
else
  main_menu
fi