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
Usage: $(basename "$0") [options]

Writes $OUTPUT_FILE for the fake Brasil JDBC source.
Does not call apply_adopter_config.py. Then run ./config.sh and choose 1.

  --guided                 terminal prompts
  --jdbc docker|host       docker = $CONTAINER_NAME:5432 (default)
                           host   = localhost:${HOST_PORT}
  --link-mun               filter AOI by cd_mun in geo.municipio (default)
  --no-link-mun            all properties; municipality is derived from geometry
  --car-layers             etl.layers + environmental feature KPIs (default)
  --no-car-layers          no environmental layers / theme_count 0
  --yes                    overwrite if the file already exists
  -h, --help               this help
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
        [[ "$JDBC" == docker || "$JDBC" == host ]] || fail "--jdbc must be docker or host"
        shift 2
        ;;
      --link-mun) LINK_MUN=1; shift ;;
      --no-link-mun) LINK_MUN=0; shift ;;
      --car-layers) ENVIRONMENTAL=1; shift ;;
      --no-car-layers) ENVIRONMENTAL=0; shift ;;
      --environmental-layers)
        ENVIRONMENTAL="${2:-}"
        [[ "$ENVIRONMENTAL" == 0 || "$ENVIRONMENTAL" == 1 ]] || fail "--environmental-layers must be 0 or 1"
        shift 2
        ;;
      -h|--help) usage; exit 0 ;;
      *) fail "Unknown option: $1" ;;
    esac
  done
}

guided_flow() {
  local answer
  ui_subheader "Generate DSP configuration"
  echo "  Builds config/adopter/adopter-config.yaml for the fake Brasil source."
  echo "  Then run ./config.sh and choose 1 to propagate to sibling repositories."
  echo ""

  detect_source_counts

  ui_section_open "01" "JDBC"
  ui_section_hint "[1] Docker network — ETL jobs on dsp_network (recommended)"
  ui_section_hint "[2] Host — localhost:${HOST_PORT} (DataGrip / processes outside Docker)"
  echo ""
  ui_read_tty answer "JDBC" "1" || exit 0
  case "${answer:-1}" in
    1) JDBC=docker ;;
    2) JDBC=host ;;
    *) fail "Invalid JDBC option." ;;
  esac
  echo ""

  ui_section_open "02" "MUNICIPALITIES ON THE AOI"
  ui_section_hint "With filter: only properties whose cd_mun exists in geo.municipio."
  ui_section_hint "Without filter: ETL takes every property; municipality on the map comes from geometry."
  if container_running; then
    echo "      Properties: ${DETECT_AOI}  with IBGE municipality: ${DETECT_LINKED}"
  else
    echo "      Container stopped — no evidence of municipality linking."
  fi
  echo ""
  if majority_linked; then
    if ui_yes_no_default_s "Filter properties by municipality (real cd_mun)"; then
      LINK_MUN=1
    else
      LINK_MUN=0
    fi
  else
    if ui_yes_no_default_n "Filter properties by municipality (real cd_mun)"; then
      LINK_MUN=1
    else
      LINK_MUN=0
    fi
  fi
  echo ""

  ui_section_open "03" "ENVIRONMENTAL FEATURES"
  ui_section_hint "Consolidated area, native vegetation, and river (etl.layers and KPIs)."
  if container_running; then
    echo "      Features in geo.area_consolidada: ${DETECT_CAR}"
  else
    echo "      Container stopped — no evidence of CAR features."
  fi
  echo ""
  if [[ "${DETECT_CAR:-0}" -gt 0 ]]; then
    if ui_yes_no_default_s "Include environmental features"; then
      ENVIRONMENTAL=1
    else
      ENVIRONMENTAL=0
    fi
  else
    echo "      AOI load without CAR — YAML with no etl.layers if you confirm No."
    if ui_yes_no_default_n "Include environmental features"; then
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

  ui_subheader "Confirm generation"
  ui_summary_line "JDBC" "$(jdbc_label)"
  ui_summary_line "Municipality filter" "$([[ "$LINK_MUN" == 1 ]] && echo Yes || echo No)"
  ui_summary_line "Environmental features" "$([[ "$ENVIRONMENTAL" == 1 ]] && echo Yes || echo No)"
  ui_summary_line "File" "$OUTPUT_FILE"
  echo ""

  if [[ -f "$OUTPUT_FILE" ]]; then
    echo "  The file already exists and will be overwritten."
    echo ""
    if [[ "$SKIP_CONFIRM" != 1 ]]; then
      if ! ui_yes_no_default_s "Overwrite"; then
        echo "  Cancelled."
        exit 0
      fi
    fi
  elif [[ "$GUIDED" == 1 && "$SKIP_CONFIRM" != 1 ]]; then
    if ! ui_yes_no_default_s "Write file"; then
      echo "  Cancelled."
      exit 0
    fi
  fi

  run_render
}

run_render() {
  [[ -f "$TEMPLATE_FILE" ]] || fail "Template not found: $TEMPLATE_FILE"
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
  echo "  File written: $OUTPUT_FILE"
  echo "  Run ./config.sh and option 1 to propagate to sibling repositories."
}

parse_args "$@"
[[ -f "$TEMPLATE_FILE" ]] || fail "Template not found: $TEMPLATE_FILE"

if [[ "$GUIDED" == 1 ]]; then
  [[ -t 0 ]] || fail "--guided requires a TTY."
  guided_flow
  exit 0
fi

JDBC="${JDBC:-docker}"
LINK_MUN="${LINK_MUN:-1}"
ENVIRONMENTAL="${ENVIRONMENTAL:-1}"
confirm_and_write
