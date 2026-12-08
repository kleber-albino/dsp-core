#!/usr/bin/env bash
# Writes config/adopter/adopter-config.yaml from the fake Brasil template.
# Does not apply the YAML to sibling repositories; use ./config.sh option 1.
set -euo pipefail

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"
# shellcheck source=../lib/fake-source-ui.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-ui.sh"

TEMPLATE_FILE="$CORE_DIR/config/adopter/fake-brasil-adopter-config.template.yaml"
OUTPUT_FILE="$CORE_DIR/config/adopter/adopter-config.yaml"
RENDER="$FAKE_SOURCE_BIN_DIR/render-fake-brasil-adopter-config.py"

GUIDED=0
SKIP_CONFIRM=0
JDBC=""
LINK_MUN=""
ENVIRONMENTAL=""

usage() {
  cat <<EOF
Uso: $(basename "$0") [opções]

Gera $OUTPUT_FILE para a fonte JDBC fake Brasil.
Não chama apply_adopter_config.py. Depois rode ./config.sh e escolha 1.

  --guided                 perguntas no terminal
  --jdbc docker|host       docker = $CONTAINER_NAME:5432 (padrão)
                           host   = localhost:${HOST_PORT}
  --link-mun               filtrar AOI por cd_mun em geo.municipio (padrão)
  --no-link-mun            todos os imóveis; município deriva da geometria
  --car-layers             etl.layers + KPIs das feições ambientais (padrão)
  --no-car-layers          sem camadas ambientais / theme_count 0
  --yes                    sobrescreve se o arquivo já existir
  -h, --help               esta ajuda
EOF
}

container_running() {
  docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"
}

detect_source_counts() {
  DETECT_AOI=0
  DETECT_LINKED=0
  DETECT_CAR=0
  if ! container_running; then
    return 0
  fi
  local row
  row="$(
    psql_exec -t -A -c "
SELECT
  COALESCE((SELECT count(*)::bigint FROM geo.limite_imovel), 0)::text
  || '|' ||
  COALESCE((
    SELECT count(*)::bigint
    FROM geo.limite_imovel i
    JOIN geo.municipio m ON m.cd_mun = i.cd_mun
  ), 0)::text
  || '|' ||
  CASE
    WHEN to_regclass('geo.area_consolidada') IS NULL THEN 0
    ELSE (SELECT count(*)::bigint FROM geo.area_consolidada)
  END::text
" 2>/dev/null || true
  )"
  row="${row//$'\r'/}"
  [[ -n "$row" ]] || return 0
  DETECT_AOI="${row%%|*}"
  local rest="${row#*|}"
  DETECT_LINKED="${rest%%|*}"
  DETECT_CAR="${rest##*|}"
}

majority_linked() {
  local aoi="${DETECT_AOI:-0}" linked="${DETECT_LINKED:-0}"
  (( aoi > 0 )) && (( linked * 2 >= aoi ))
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --guided) GUIDED=1; shift ;;
      --yes) SKIP_CONFIRM=1; shift ;;
      --jdbc)
        JDBC="${2:-}"
        [[ "$JDBC" == docker || "$JDBC" == host ]] || fail "--jdbc deve ser docker ou host"
        shift 2
        ;;
      --link-mun) LINK_MUN=1; shift ;;
      --no-link-mun) LINK_MUN=0; shift ;;
      --car-layers) ENVIRONMENTAL=1; shift ;;
      --no-car-layers) ENVIRONMENTAL=0; shift ;;
      --environmental-layers)
        ENVIRONMENTAL="${2:-}"
        [[ "$ENVIRONMENTAL" == 0 || "$ENVIRONMENTAL" == 1 ]] || fail "--environmental-layers deve ser 0 ou 1"
        shift 2
        ;;
      -h|--help) usage; exit 0 ;;
      *) fail "Opção desconhecida: $1" ;;
    esac
  done
}

guided_flow() {
  local answer
  ui_subheader "Gerar configuração DSP"
  echo "  Monta config/adopter/adopter-config.yaml para a fonte fake Brasil."
  echo "  Depois rode ./config.sh e escolha 1 para propagar aos repositórios irmãos."
  echo ""

  detect_source_counts

  ui_section_open "01" "JDBC"
  ui_section_hint "[1] Rede Docker — jobs ETL na dsp_network (recomendado)"
  ui_section_hint "[2] Host local — localhost:${HOST_PORT} (DataGrip / processos fora do Docker)"
  echo ""
  ui_read_tty answer "JDBC" "1" || exit 0
  case "${answer:-1}" in
    1) JDBC=docker ;;
    2) JDBC=host ;;
    *) fail "Opção JDBC inválida." ;;
  esac
  echo ""

  ui_section_open "02" "MUNICÍPIOS NA AOI"
  ui_section_hint "Com filtro: só imóveis cujo cd_mun existe em geo.municipio."
  ui_section_hint "Sem filtro: o ETL traz todos os imóveis; o município no mapa vem da geometria."
  if container_running; then
    echo "      Imóveis: ${DETECT_AOI}  com município IBGE: ${DETECT_LINKED}"
  else
    echo "      Container parado — sem evidência de vinculação municipal."
  fi
  echo ""
  if majority_linked; then
    if ui_yes_no_default_s "Filtrar imóveis por município (cd_mun real)"; then
      LINK_MUN=1
    else
      LINK_MUN=0
    fi
  else
    if ui_yes_no_default_n "Filtrar imóveis por município (cd_mun real)"; then
      LINK_MUN=1
    else
      LINK_MUN=0
    fi
  fi
  echo ""

  ui_section_open "03" "FEIÇÕES AMBIENTAIS"
  ui_section_hint "Área consolidada, vegetação nativa e rio (etl.layers e KPIs)."
  if container_running; then
    echo "      Feições em geo.area_consolidada: ${DETECT_CAR}"
  else
    echo "      Container parado — sem evidência de feições CAR."
  fi
  echo ""
  if [[ "${DETECT_CAR:-0}" -gt 0 ]]; then
    if ui_yes_no_default_s "Incluir feições ambientais"; then
      ENVIRONMENTAL=1
    else
      ENVIRONMENTAL=0
    fi
  else
    echo "      Carga AOI sem CAR — YAML sem etl.layers se confirmar Não."
    if ui_yes_no_default_n "Incluir feições ambientais"; then
      ENVIRONMENTAL=1
    else
      ENVIRONMENTAL=0
    fi
  fi
  echo ""

  confirm_and_write
}

jdbc_label() {
  if [[ "$JDBC" == host ]]; then
    echo "host (localhost:${HOST_PORT})"
  else
    echo "docker (${CONTAINER_NAME}:5432)"
  fi
}

confirm_and_write() {
  JDBC="${JDBC:-docker}"
  LINK_MUN="${LINK_MUN:-1}"
  ENVIRONMENTAL="${ENVIRONMENTAL:-1}"

  ui_subheader "Confirmar geração"
  ui_summary_line "JDBC" "$(jdbc_label)"
  ui_summary_line "Filtro municipal" "$([[ "$LINK_MUN" == 1 ]] && echo Sim || echo Nao)"
  ui_summary_line "Feicoes ambientais" "$([[ "$ENVIRONMENTAL" == 1 ]] && echo Sim || echo Nao)"
  ui_summary_line "Arquivo" "$OUTPUT_FILE"
  echo ""

  if [[ -f "$OUTPUT_FILE" ]]; then
    echo "  O arquivo já existe e será sobrescrito."
    echo ""
    if [[ "$SKIP_CONFIRM" != 1 ]]; then
      if ! ui_yes_no_default_s "Sobrescrever"; then
        echo "  Cancelado."
        exit 0
      fi
    fi
  elif [[ "$GUIDED" == 1 && "$SKIP_CONFIRM" != 1 ]]; then
    if ! ui_yes_no_default_s "Gerar arquivo"; then
      echo "  Cancelado."
      exit 0
    fi
  fi

  run_render
}

run_render() {
  [[ -f "$TEMPLATE_FILE" ]] || fail "Template não encontrado: $TEMPLATE_FILE"
  ui_log_header
  python3 "$RENDER" \
    --template "$TEMPLATE_FILE" \
    --output "$OUTPUT_FILE" \
    --jdbc "$JDBC" \
    --link-mun "$LINK_MUN" \
    --environmental-layers "$ENVIRONMENTAL" \
    --host-port "$HOST_PORT" \
    --db-name "$DB_NAME" \
    --container "$CONTAINER_NAME" \
    --db-user "$DB_USER" \
    --db-password "$DB_PASSWORD"
  echo ""
  echo "  Arquivo gravado: $OUTPUT_FILE"
  echo "  Rode ./config.sh e opção 1 para propagar aos repositórios irmãos."
}

parse_args "$@"
[[ -f "$TEMPLATE_FILE" ]] || fail "Template não encontrado: $TEMPLATE_FILE"

if [[ "$GUIDED" == 1 ]]; then
  [[ -t 0 ]] || fail "Modo --guided exige TTY."
  guided_flow
  exit 0
fi

JDBC="${JDBC:-docker}"
LINK_MUN="${LINK_MUN:-1}"
ENVIRONMENTAL="${ENVIRONMENTAL:-1}"
confirm_and_write
