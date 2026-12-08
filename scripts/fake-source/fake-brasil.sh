#!/usr/bin/env bash
# Ponto único para a fonte JDBC fake Brasil: menu interativo e atalhos.
# Scripts de tarefa ficam em bin/ (uso direto em CI ou automação).
set -euo pipefail

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"
# shellcheck source=lib/fake-source-ui.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-ui.sh"

export FAKE_SOURCE_UI=1
MENU_BIN="$FAKE_SOURCE_BIN_DIR"

warn() { echo "[AVISO] $*" >&2; }

ui_hint() {
  echo "  $1"
}

show_status() {
  ui_subheader "Consultar status"
  if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    echo "  Container ............... rodando (${CONTAINER_NAME})"
    echo "  JDBC .................. $(pg_connection_string)"
    if docker exec "$CONTAINER_NAME" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
      local mun imo
      mun="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.municipio" 2>/dev/null || echo "?")"
      imo="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.limite_imovel" 2>/dev/null || echo "?")"
      echo ""
      ui_divider
      printf "  %-42s %10s\n" "Municípios" "$(ui_fmt_int "$mun")"
      printf "  %-42s %10s\n" "Imóveis (AOI)" "$(ui_fmt_int "$imo")"
      ui_divider
    fi
  else
    echo "  Container ............... parado"
    echo "  Use [1] Inicializar ambiente."
  fi
  echo ""
}

run_init() {
  ui_subheader "Inicializar ambiente"
  ui_log_header
  "$MENU_BIN/generate-fake-source.sh"
}

aoi_menu() {
  "$MENU_BIN/generate-fake-aoi.sh" --guided
}

inject_menu() {
  local answer seed profile_desc profile default_cases cases_hint
  ui_subheader "Injetar defeitos"
  echo "  Aplica dados inválidos ou inconsistentes na fonte JDBC (laboratório)."
  echo "  Use após uma carga AOI limpa."
  echo ""
  echo "  Perfis disponíveis:"
  echo ""
  echo "  [1] smoke-aoi"
  echo "      Imóveis sorteados (semente; quantidade na pergunta seguinte): mix"
  echo "      2 sem geometria, 1 polígono vazio, 1 geometria inválida (bowtie),"
  echo "      1 município inexistente (9999999) e 1 data invertida — mesma proporção."
  echo ""
  echo "  [2] smoke-car"
  echo "      Exige feições na carga AOI: feição órfã sem pai, remove vegetação"
  echo "      nativa de um imóvel e desloca área consolidada para fora do limite."
  echo ""
  echo "  [3] smoke-territory"
  echo "      Um município com ≥3 imóveis ganha geometria inválida (bowtie)."
  echo "      Para desfazer, reinicialize o ambiente (malhas IBGE), não só a AOI."
  echo ""
  echo "  [4] demo-misto"
  echo "      Combina smoke-aoi, smoke-car e smoke-territory numa única execução."
  echo ""
  ui_read_tty answer "Perfil" "1" || return 0
  case "${answer:-1}" in
    1)
      profile=smoke-aoi
      profile_desc="smoke-aoi — geometria, município ou data ruins em imóveis sorteados"
      default_cases=6
      cases_hint="Total de imóveis afetados (padrão do perfil: 6)."
      ;;
    2)
      profile=smoke-car
      profile_desc="smoke-car — inconsistências em feições CAR"
      default_cases=3
      cases_hint="Total de casos CAR (padrão: 3 — órfã, vegetação, fora do limite)."
      ;;
    3)
      profile=smoke-territory
      profile_desc="smoke-territory — municípios com geometria inválida"
      default_cases=1
      cases_hint="Quantidade de municípios afetados (padrão: 1; exige ≥3 imóveis por município)."
      ;;
    4)
      profile=demo-misto
      profile_desc="demo-misto — todos os defeitos dos perfis acima"
      default_cases=10
      cases_hint="Total de casos somados no mix (padrão: 10)."
      ;;
    *) warn "Perfil inválido."; return 1 ;;
  esac
  echo ""
  echo "  Selecionado: ${profile_desc}"
  echo "  ${cases_hint}"
  echo "  A distribuição entre tipos de defeito mantém a proporção do perfil."
  echo ""
  while true; do
    ui_read_tty answer "Quantidade de casos" "$default_cases" || return 0
    if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer > 0 )); then
      break
    fi
    echo "  Informe um inteiro maior que zero."
  done
  echo ""
  echo "  Mesma semente e perfil → mesmos registros no manifest (defect_apply_log)."
  echo ""
  ui_read_tty seed "Semente" "${FAKE_SOURCE_SEED}" || return 0
  ui_log_header
  "$MENU_BIN/inject-fake-defects.sh" --profile "$profile" --seed "$seed" --cases "$answer"
}

teardown_menu() {
  local answer
  ui_subheader "Gerenciar infraestrutura"
  echo "  [1] Parar container (mantém volume Postgres)"
  echo "  [2] Parar e apagar volume (banco zerado)"
  echo "  [0] Voltar"
  echo ""
  while true; do
    if ! ui_read_tty answer "Escolha (0=voltar, 1 ou 2)" ""; then
      warn "Entrada cancelada."
      return 0
    fi
    case "$answer" in
      0) return 0 ;;
      1|2) break ;;
      "") echo "  Informe 0, 1 ou 2." ;;
      *) echo "  Opcao invalida: ${answer}" ;;
    esac
  done
  case "$answer" in
    1)
      echo ""
      echo "  O container sera parado; os dados no volume Postgres permanecem."
      ;;
    2)
      echo ""
      echo "  O volume Postgres sera apagado; rode a opcao 1 do menu para recriar o banco."
      ;;
  esac
  if ! ui_yes_no_default_s "Confirmar"; then
    echo "  Cancelado."
    return 0
  fi
  ui_log_header
  if [[ "$answer" == 2 ]]; then
    if ! "$MENU_BIN/teardown-fake-source.sh" --volumes --yes; then
      warn "Falha ao parar o ambiente (veja LOG acima). Container pode ja estar parado."
      return 1
    fi
  else
    if ! "$MENU_BIN/teardown-fake-source.sh" --yes; then
      warn "Falha ao parar o ambiente (veja LOG acima)."
      return 1
    fi
  fi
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
      export FAKE_SOURCE_UI=1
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
    ui_main_header "$CONTAINER_NAME"
    ui_menu_entry 1 "Inicializar ambiente" \
      "Docker, PostgreSQL e malhas territoriais do IBGE"
    ui_menu_entry 2 "Gerenciar imóveis (AOI)" \
      "Criar, acrescentar ou atualizar registros"
    ui_menu_entry 3 "Injetar defeitos" \
      "Aplicar perfis de teste aos dados"
    ui_menu_entry 4 "Consultar status" \
      "Estatísticas e informações de conexão"
    ui_menu_entry 5 "Gerenciar infraestrutura" \
      "Parar ambiente ou remover dados"
    echo "  [0] Sair"
    echo ""
    ui_divider
    local choice
    if ! ui_read_menu_choice choice; then
      echo ""
      exit 0
    fi
    echo ""
    # Submenus podem falhar (docker, validação); não encerrar o shell do terminal.
    set +e
    case "$choice" in
      1) run_init; ui_press_enter ;;
      2) aoi_menu; ui_press_enter ;;
      3) inject_menu; ui_press_enter ;;
      4) show_status; ui_press_enter ;;
      5) teardown_menu; ui_press_enter ;;
      0|q|Q) set -e; echo "Até logo."; exit 0 ;;
      *) warn "Opção inválida."; ui_press_enter "ENTER para continuar..." ;;
    esac
    set -e
  done
}

if [[ $# -gt 0 ]]; then
  run_cli "$@"
else
  main_menu
fi