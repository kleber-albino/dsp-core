#!/usr/bin/env bash
# Phase B: load geo.limite_imovel. Points fall inside the 500-vertex Brazil ring
# from config/db/seed/quickstart/01_territory_exhibition.sql.
# Default geometry is an unclipped buffer; --complex-pct marks a seeded share as waved polygons.
# --link-mun rewrites cd_mun and the UF letters from the municipality that contains the centroid.
# nm_imovel is terra + bird + adjective + color + two digits, seeded. Repeats are allowed.
# status is a seeded label: 70% ATIVO, 15% PENDENTE, 10% SUSPENSO, 5% CANCELADO.
# --complex-templates N builds N complex molds and moves a copy to each property center.
# --car-layers splits each property into AREA_CONSOLIDADA and VEGETACAO_NATIVA and cuts a 10 m river.
# Guided load: --guided (called by fake-brasil.sh). --count is required when using flags.
set -euo pipefail

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_DIR="$FAKE_SOURCE_ROOT/sql"
# shellcheck source=../lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"

AOI_COUNT=""
BATCH_SIZE="${FAKE_AOI_BATCH_SIZE:-5000}"
GEOM_METHOD="${FAKE_AOI_GEOM_METHOD:-buffer}"
COMPLEX_PCT="${FAKE_AOI_COMPLEX_PCT:-10}"
COMPLEX_MAX_VERTICES="${FAKE_AOI_COMPLEX_MAX_VERTICES:-15000}"
COMPLEX_MIN_VERTICES="${FAKE_AOI_COMPLEX_MIN_VERTICES:-5000}"
LINK_MUN="${FAKE_AOI_LINK_MUN:-1}"
COMPLEX_TEMPLATES="${FAKE_AOI_COMPLEX_TEMPLATES:-100}"
CAR_LAYERS="${FAKE_AOI_CAR_LAYERS:-1}"
AOI_MODE_RAW="${FAKE_AOI_MODE:-create-replace}"
AOI_MODE=""
SEQ_START=1
SEQ_END=0
ROWS_TOUCHED=0
MANIFEST="$CACHE_DIR/run-manifest.json"

normalize_aoi_mode() {
  case "$1" in
    create-replace|replace) echo create-replace ;;
    append) echo append ;;
    update) echo update ;;
    *) return 1 ;;
  esac
}

aoi_mode_label() {
  case "$1" in
    create-replace) echo "Create/Replace" ;;
    append) echo "Append" ;;
    update) echo "Update" ;;
    *) echo "$1" ;;
  esac
}

GUIDED_UI=0

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }

declare -A TIMING_MS=()
TIMING_ORDER=()
now_ms() { date +%s%3N; }
# Wall time since the previous mark. Used for shell stages (helpers, load, indexes).
mark_stage() {
  local name="$1"
  local now ms
  now="$(now_ms)"
  ms=$(( now - STAGE_MARK ))
  STAGE_MARK="$now"
  TIMING_ORDER+=("$name")
  TIMING_MS["$name"]="$ms"
  if [[ "${GUIDED_UI:-0}" != 1 ]]; then
    info "time ${name}: ${ms} ms"
  fi
}

usage() {
  cat <<EOF
Usage: $(basename "$0") --count N [--mode M] [--seed S] [--batch-size N]
       [--complex-pct P] [--complex-min-vertices N] [--complex-max-vertices N]
       [--complex-templates N] [--link-mun | --no-link-mun]
       [--car-layers | --no-car-layers]

--mode: create-replace (default, alias replace) | append | update
  create-replace — Criar/Substituir: truncates geo.limite_imovel and loads --count rows.
  append — Acrescentar: inserts --count new rows after the current max cd_imovel.
  update — Atualizar: picks --count existing rows (seeded), expands geom by 15 m, sets dt_atualizacao.

Interactive prompts: --guided only (use scripts/fake-source/fake-brasil.sh). --count required on the flag path.

P percent of rows (seeded) try a waved polygon; the rest stay buffer.
Invalid waved rows fall back to buffer.
--complex-templates N builds N molds once and copies one to each complex property.
--link-mun assigns each property to the municipality that contains its centroid.
--no-link-mun keeps the synthetic municipality code.
--car-layers adds AREA_CONSOLIDADA, VEGETACAO_NATIVA and a 10 m river.
--no-car-layers skips those tables.
Requires territorio (generate-fake-source.sh) and a running $CONTAINER_NAME.

Environment:
  FAKE_AOI_BATCH_SIZE, FAKE_AOI_GEOM_METHOD, FAKE_SOURCE_SEED (default 112233)
  FAKE_AOI_COMPLEX_PCT (default 10), FAKE_AOI_COMPLEX_MIN_VERTICES (default 5000)
  FAKE_AOI_COMPLEX_MAX_VERTICES (default 15000)
  FAKE_AOI_COMPLEX_TEMPLATES (default 100), FAKE_AOI_LINK_MUN (default 1)
  FAKE_AOI_CAR_LAYERS (default 1), FAKE_AOI_MODE (default create-replace)
EOF
}

show_time_estimate() {
  local seconds
  if [[ "$AOI_MODE" == update ]]; then
    echo "Estimate: no fine calibration yet in Update mode; depends on --count and features."
    return
  fi
  seconds="$(estimate_load_seconds "$AOI_COUNT" "$COMPLEX_PCT")"
  echo "Estimativa: cerca de $(format_duration "$seconds")."
  echo "Inclui 15 s fixos para gerar os 100 moldes, mais uma reta entre o restante medido"
  echo "com 5.000 imóveis (9 s a 0% complexo e 4 min 12 s a 100%), proporcional à quantidade."
  echo "Vale para os padrões: vértices 5.000–15.000, município e feições ligados."
  echo "Mudar moldes, vértices ou etapas ligadas muda o tempo."
}

# Wall-clock anchors for 5,000 properties with the default mix: vertices 5,000–15,000,
# 100 molds, municipality link and property features on. Measured 2026-12-04,
# seed 112233: 24 s at 0% complex, 267 s at 100%. About 15 s of that is fixed
# (generating the 100 complex molds); the rest scales with count and complex_pct.
estimate_load_seconds() {
  awk -v n="$1" -v p="$2" 'BEGIN {
    molds_s = 15
    t5k = 24 - molds_s + (267 - 24) * (p + 0) / 100
    printf "%.0f", molds_s + t5k * (n + 0) / 5000
  }'
}

# Post-load projection: a fixed part plus a part proportional to the count (like estimate_load_seconds),
# calibrated with this run's TIMING_MS and options (link_mun, car_layers, and so on).
projection_fixed_ms() {
  echo $(( ${TIMING_MS[helpers]:-0} + ${TIMING_MS[truncate]:-0} + ${TIMING_MS[indexes]:-0} + ${TIMING_MS[report]:-0} ))
}

projection_variable_ms() {
  local ms=0
  ms=$(( ms + ${TIMING_MS[load]:-0} ))
  if [[ "$LINK_MUN" == 1 ]]; then
    ms=$(( ms + ${TIMING_MS[link_mun]:-0} ))
  fi
  if [[ "$CAR_LAYERS" == 1 ]]; then
    ms=$(( ms + ${TIMING_MS[car_layers]:-0} ))
  fi
  echo "$ms"
}

project_pipeline_seconds() {
  local target_n="$1"
  local n_actual="${ROWS_TOUCHED:-0}"
  if [[ ! "$n_actual" =~ ^[0-9]+$ ]] || (( n_actual <= 0 )); then
    n_actual="$AOI_COUNT"
  fi
  if [[ ! "$n_actual" =~ ^[0-9]+$ ]] || (( n_actual <= 0 )); then
    estimate_load_seconds "$target_n" "$COMPLEX_PCT"
    return
  fi
  local fixed_ms var_ms
  fixed_ms="$(projection_fixed_ms)"
  var_ms="$(projection_variable_ms)"
  if (( var_ms <= 0 )); then
    estimate_load_seconds "$target_n" "$COMPLEX_PCT"
    return
  fi
  LC_NUMERIC=C awk -v fixed="$fixed_ms" -v var="$var_ms" -v n0="$n_actual" -v n="$target_n" 'BEGIN {
    printf "%.0f", fixed / 1000.0 + (var / 1000.0) * (n / n0)
  }'
}

compute_scale_projections() {
  local n_actual="${ROWS_TOUCHED:-0}"
  if [[ ! "$n_actual" =~ ^[0-9]+$ ]] || (( n_actual <= 0 )); then
    n_actual="$AOI_COUNT"
  fi
  if [[ "$n_actual" =~ ^[0-9]+$ ]] && (( n_actual > 0 )); then
    PER_ROW_MS="$(LC_NUMERIC=C awk -v var="$(projection_variable_ms)" -v n="$n_actual" \
      'BEGIN { printf "%.1f", var / n }')"
  else
    PER_ROW_MS=0
  fi
  EST_100K="$(project_pipeline_seconds 100000)"
  EST_1M="$(project_pipeline_seconds 1000000)"
  EST_10M="$(project_pipeline_seconds 10000000)"
}

format_duration() {
  local seconds="$1"
  if (( seconds < 60 )); then
    echo "${seconds} s"
  elif (( seconds < 3600 )); then
    echo "$((seconds / 60)) min $((seconds % 60)) s"
  else
    echo "$((seconds / 3600)) h $(((seconds % 3600) / 60)) min"
  fi
}

read_yes_no() {
  local prompt="$1"
  local default="$2"
  local answer
  while true; do
    if ! read -e -r -p "${prompt} [${default}]: " answer; then
      echo "Load cancelled."
      exit 0
    fi
    case "${answer:-$default}" in
      s|S|y|Y|sim|yes) return 0 ;;
      n|N|nao|não|no) return 1 ;;
      *) echo "Answer y or n." >&2 ;;
    esac
  done
}

guided_estimate_seconds() {
  if [[ "$AOI_MODE" == update ]]; then
    echo ""
    return
  fi
  estimate_load_seconds "$AOI_COUNT" "$COMPLEX_PCT"
}

guided_print_estimate_disclaimer() {
  if [[ "$AOI_MODE" == update ]]; then
    return
  fi
  cat <<'EOF'
  * Estimated time: extrapolation of developer measurements.
    The curve uses the count and complex percent you entered; other
    reference parameters: vertices 5,000-15,000, municipality linking
    and complementary features on.
    Molds, vertices, disabled stages, disk/CPU, and Docker load can
    change wall time a lot — treat this as an order of magnitude.
EOF
}

print_guided_aoi_report() {
  local vert_min vert_avg vert_max
  local -a status_rows=()
  local st n row total="${ROW_COUNT:-0}"
  local simple=$(( BUFFER_N + 0 ))
  local molds_ok="${COMPLEX_TEMPLATES}"
  (( COMPLEX_TEMPLATES <= 0 )) && molds_ok="—"

  read -r vert_min vert_avg vert_max <<<"$(psql_exec -t -A -F ' ' -c \
    "SELECT coalesce(min(ST_NPoints(geom)),0), coalesce(round(avg(ST_NPoints(geom)))::int,0), coalesce(max(ST_NPoints(geom)),0) FROM geo.limite_imovel")"

  while IFS=$'\t' read -r st n; do
    [[ -n "$st" ]] && status_rows+=("$st" "$n")
  done < <(psql_exec -t -A -F $'\t' -c \
    "SELECT status, count(*)::text FROM geo.limite_imovel GROUP BY status ORDER BY status")

  ui_success_stamp "LOAD COMPLETED SUCCESSFULLY"
  echo "  PROPERTIES SIMPLE    COMPLEX      FALLBACKS"
  printf "  %7s    %7s    %9s    %9s\n" \
    "$(ui_fmt_int "$total")" "$(ui_fmt_int "$simple")" \
    "$(ui_fmt_int "$COMPLEX_N")" "$(ui_fmt_int "$FALLBACK_N")"
  echo ""

  echo "  GEOMETRY MIX"
  ui_divider
  ui_bar_line "Simple" "$simple" "$total"
  ui_bar_line "Complex" "$COMPLEX_N" "$total"
  echo ""

  echo "  VERTEX STATS"
  ui_divider
  ui_kv_line "Minimum" "$(ui_fmt_int "$vert_min")"
  ui_kv_line "Average" "$(ui_fmt_int "$vert_avg")"
  ui_kv_line "Maximum" "$(ui_fmt_int "$vert_max")"
  if [[ "$COMPLEX_TEMPLATES" -gt 0 ]]; then
    ui_kv_line "Valid molds" "${molds_ok}/${COMPLEX_TEMPLATES}"
  fi
  echo ""

  if ((${#status_rows[@]} > 0)); then
    echo "  PROPERTY STATUS"
    ui_divider
    local i
    for (( i = 0; i < ${#status_rows[@]}; i += 2 )); do
      ui_bar_line "${status_rows[i]}" "${status_rows[i+1]}" "$total"
    done
    echo ""
  fi

  if [[ "$LINK_MUN" == 1 ]]; then
    echo "  MUNICIPALITY LINK"
    ui_divider
    ui_kv_line "Linked" "$(ui_fmt_int "${LINKED_N:-0}")"
    ui_kv_line "Not linked" "$(ui_fmt_int "$(( total - ${LINKED_N:-0} ))")"
    echo ""
  fi

  if [[ "$CAR_LAYERS" == 1 ]]; then
    echo "  COMPLEMENTARY FEATURES"
    ui_divider
    ui_kv_line "Consolidated area" "$(ui_fmt_int "${CAR_AC_N:-0}")"
    ui_kv_line "Native vegetation" "$(ui_fmt_int "${CAR_VN_N:-0}")"
    ui_kv_line "Rivers" "$(ui_fmt_int "${CAR_RIO_N:-0}")"
    echo ""
  fi

  echo "  TIME PER STAGE"
  ui_divider
  ui_timing_line "Helper functions" "${TIMING_MS[helpers]:-0}"
  ui_timing_line "Clear existing rows" "${TIMING_MS[truncate]:-0}"
  ui_timing_line "Property generation" "${TIMING_MS[load]:-0}"
  ui_timing_line "Municipality link" "${TIMING_MS[link_mun]:-0}"
  ui_timing_line "Complementary features" "${TIMING_MS[car_layers]:-0}"
  ui_timing_line "Spatial indexes" "${TIMING_MS[indexes]:-0}"
  ui_timing_line "Report" "${TIMING_MS[report]:-0}"
  echo ""

  if [[ "$AOI_MODE" != update ]] && [[ "${EST_100K:-0}" != 0 ]]; then
    local proj_base_n="${ROWS_TOUCHED:-$AOI_COUNT}"
    echo "  PERFORMANCE PROJECTION"
    ui_divider
    printf "  %-20s %s\n" "Count" "Estimated time"
    printf "  %-20s %s\n" "100,000" "$(format_span "$EST_100K")"
    printf "  %-20s %s\n" "1,000,000" "$(format_span "$EST_1M")"
    printf "  %-20s %s\n" "10,000,000" "$(format_span "$EST_10M")"
    echo ""
    echo "  Extrapolation of this load ($(ui_fmt_int "$proj_base_n") properties, ${COMPLEX_PCT}% complex):"
    echo "  measured fixed time + (generation$([[ "$LINK_MUN" == 1 ]] && printf '%s' ', link')$([[ "$CAR_LAYERS" == 1 ]] && printf '%s' ', CAR features')) scaled by N."
    echo ""
  fi

  echo "  GENERATED FILES"
  ui_divider
  echo "  OK ${MANIFEST#"$CORE_DIR"/}"
  echo ""
  ui_print_jdbc_info
}

# Snapshot of what is already in the source (guided UI). Empty if Postgres is down.
print_guided_source_snapshot() {
  local row mun aoi linked ac rest
  if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    echo "  Postgres is stopped. Use [1] Initialize environment before loading."
    echo ""
    return 0
  fi
  if ! docker exec "$CONTAINER_NAME" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
    echo "  The database is not accepting connections yet."
    echo ""
    return 0
  fi
  row="$(
    psql_exec -t -A -c "
WITH rels(ord, qualified, sql) AS (
  VALUES
    (1, 'geo.municipio', 'SELECT count(*)::bigint AS c FROM geo.municipio'),
    (2, 'geo.limite_imovel', 'SELECT count(*)::bigint AS c FROM geo.limite_imovel'),
    (3, 'geo.limite_imovel', \$\$SELECT count(*)::bigint AS c FROM geo.limite_imovel i JOIN geo.municipio m ON m.cd_mun = i.cd_mun\$\$),
    (4, 'geo.area_consolidada', 'SELECT count(*)::bigint AS c FROM geo.area_consolidada')
)
SELECT string_agg(
  CASE
    WHEN to_regclass(qualified) IS NULL
      OR (ord = 3 AND to_regclass('geo.municipio') IS NULL) THEN '0'
    ELSE (xpath('//c/text()', query_to_xml(sql, false, true, '')))[1]::text
  END,
  '|' ORDER BY ord
)
FROM rels
" 2>/dev/null || true
  )"
  row="${row//$'\r'/}"
  if [[ -z "$row" ]]; then
    echo "  Could not read the tables."
    echo ""
    return 0
  fi
  IFS='|' read -r mun aoi linked ac rest <<<"$row"
  echo "  CURRENT DATA"
  ui_divider
  ui_summary_line "Municipalities" "$(ui_fmt_int "$mun")"
  ui_summary_line "Properties (AOI)" "$(ui_fmt_int "$aoi")"
  ui_summary_line "With an IBGE municipality" "$(ui_fmt_int "$linked")"
  ui_summary_line "Consolidated area" "$(ui_fmt_int "$ac")"
  echo ""
}

# Guided load. Sets the same variables the flags set. Exits without loading on no.
prompt_guided() {
  local answer est_sec est_human complex_approx
  ui_subheader "Configure property load"
  ui_print_jdbc_info
  print_guided_source_snapshot
  echo "  Press ENTER to keep the default values [ ]."
  echo ""

  ui_section_open "01" "OPERATION MODE"
  ui_section_hint "[1] Create/Replace  Clears and generates a new load"
  ui_section_hint "[2] Append          Keeps existing rows"
  ui_section_hint "[3] Update          Expands geometries by 15 m"
  ui_read_tty answer "Mode" "1" || exit 0
  case "$answer" in
    1) AOI_MODE=create-replace ;;
    2) AOI_MODE=append ;;
    3) AOI_MODE=update ;;
    *) fail "Invalid mode: $answer" ;;
  esac
  echo ""

  ui_section_open "02" "PROPERTY COUNT"
  ui_section_hint "Each property is an area of interest (AOI)."
  while true; do
    ui_read_tty answer "Count" "" || exit 0
    if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer > 0 )); then
      AOI_COUNT="$answer"
      break
    fi
    echo "  Enter an integer greater than zero."
  done
  echo ""

  if [[ "$AOI_MODE" != update ]]; then
    ui_section_open "03" "GEOMETRY COMPLEXITY"
    ui_section_hint "Percent of properties with irregular outlines."
    ui_section_hint "The rest are represented as circles."
    ui_read_tty answer "Complex percent" "10" || exit 0
    COMPLEX_PCT="${answer:-10}"
    echo ""

    ui_section_open "04" "VERTICES"
    ui_section_hint "Vertex range for complex geometries."
    ui_section_hint "Higher counts increase processing cost."
    ui_read_tty COMPLEX_MIN_VERTICES "Minimum" "5000" || exit 0
    ui_read_tty COMPLEX_MAX_VERTICES "Maximum" "15000" || exit 0
    echo ""

    ui_section_open "05" "GEOMETRY MOLDS"
    ui_section_hint "How many reusable complex shapes to build."
    ui_section_hint "Use 0 to generate a unique shape per property."
    ui_read_tty answer "Molds" "100" || exit 0
    COMPLEX_TEMPLATES="${answer:-100}"
    echo ""
  fi

  ui_section_open "06" "MUNICIPALITY LINK"
  ui_section_hint "Assigns each property to the municipality of its centroid."
  if ui_yes_no_default_s "Link municipality"; then
    LINK_MUN=1
  else
    LINK_MUN=0
  fi
  echo ""

  ui_section_open "07" "COMPLEMENTARY FEATURES"
  ui_section_hint "Generates consolidated area, native vegetation, and rivers."
  if ui_yes_no_default_s "Generate features"; then
    CAR_LAYERS=1
  else
    CAR_LAYERS=0
  fi
  echo ""

  ui_section_open "08" "REPRODUCIBILITY"
  ui_section_hint "The seed lets you reproduce the same load."
  ui_read_tty answer "Seed" "${FAKE_SOURCE_SEED}" || exit 0
  if [[ -n "$answer" ]]; then
    FAKE_SOURCE_SEED="$answer"
  fi
  echo ""

  est_sec="$(guided_estimate_seconds)"
  est_human=""
  if [[ -n "$est_sec" ]]; then
    est_human="$(ui_fmt_duration_short "$est_sec")"
  else
    est_human="no calibrated estimate"
  fi

  ui_subheader "Confirm load"
  echo "  CONFIGURATION"
  ui_divider | sed 's/^/  /'
  ui_summary_line "Operation mode" "$(aoi_mode_label "$AOI_MODE")"
  ui_summary_line "Property count" "$(ui_fmt_int "$AOI_COUNT")"
  if [[ "$AOI_MODE" != update ]]; then
    complex_approx=$(( (AOI_COUNT * COMPLEX_PCT + 50) / 100 ))
    ui_summary_line "Complex percent" \
      "${COMPLEX_PCT}% — about $(ui_fmt_int "$complex_approx") of $(ui_fmt_int "$AOI_COUNT") complex properties"
    ui_summary_line "Minimum vertices" "$(ui_fmt_int "$COMPLEX_MIN_VERTICES")"
    ui_summary_line "Maximum vertices" "$(ui_fmt_int "$COMPLEX_MAX_VERTICES")"
    ui_summary_line "Geometry molds" "$(ui_fmt_int "$COMPLEX_TEMPLATES")"
  fi
  ui_summary_line "Municipality link" "$([[ "$LINK_MUN" == 1 ]] && echo Yes || echo No)"
  ui_summary_line "Complementary features" "$([[ "$CAR_LAYERS" == 1 ]] && echo Yes || echo No)"
  ui_summary_line "Seed" "$FAKE_SOURCE_SEED"
  ui_summary_line "Database" "${DB_NAME}"
  ui_summary_line "User / password" "${DB_USER} / ${DB_PASSWORD}"
  ui_summary_line "JDBC on the host" "jdbc:postgresql://localhost:${HOST_PORT}/${DB_NAME}"
  ui_summary_line "JDBC on Docker" "jdbc:postgresql://${CONTAINER_NAME}:5432/${DB_NAME}"
  if [[ "$AOI_MODE" != update ]]; then
    ui_summary_line "Estimated time" "${est_human}*"
    ui_divider | sed 's/^/  /'
    echo ""
    guided_print_estimate_disclaimer
    echo ""
  else
    ui_divider | sed 's/^/  /'
    echo ""
  fi
  if [[ "$AOI_MODE" == create-replace ]]; then
    echo "  ! WARNING"
    echo "    Existing properties will be deleted in this operation."
    echo ""
  fi
  if ! ui_yes_no_default_s "Confirm load"; then
    echo "  Load cancelled."
    exit 0
  fi
}

if [[ $# -eq 1 && "$1" == --guided ]]; then
  shift
  [[ -t 0 ]] || fail "--guided requires a TTY. Use: $FAKE_SOURCE_ROOT/fake-brasil.sh"
  GUIDED_UI=1
  # shellcheck source=../lib/fake-source-ui.sh
  source "$FAKE_SOURCE_ROOT/lib/fake-source-ui.sh"
  info() { echo "  $*"; }
  ok() { :; }
  prompt_guided
elif [[ $# -eq 0 ]]; then
  fail "Use $FAKE_SOURCE_ROOT/fake-brasil.sh menu interativo ou --count com flags. Veja --help."
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --count) AOI_COUNT="$2"; shift 2 ;;
    --seed)
      FAKE_SOURCE_SEED="$2"
      shift 2
      ;;
    --batch-size) BATCH_SIZE="$2"; shift 2 ;;
    --complex-pct) COMPLEX_PCT="$2"; shift 2 ;;
    --complex-max-vertices) COMPLEX_MAX_VERTICES="$2"; shift 2 ;;
    --complex-min-vertices) COMPLEX_MIN_VERTICES="$2"; shift 2 ;;
    --complex-templates) COMPLEX_TEMPLATES="$2"; shift 2 ;;
    --link-mun) LINK_MUN=1; shift ;;
    --no-link-mun) LINK_MUN=0; shift ;;
    --car-layers) CAR_LAYERS=1; shift ;;
    --no-car-layers) CAR_LAYERS=0; shift ;;
    --mode)
      AOI_MODE_RAW="$2"
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

if [[ -z "$AOI_MODE" ]]; then
  AOI_MODE="$(normalize_aoi_mode "$AOI_MODE_RAW")" \
    || fail "Invalid --mode / FAKE_AOI_MODE: $AOI_MODE_RAW (use create-replace, append, or update)"
fi

[[ -n "$AOI_COUNT" ]] || fail "--count is required (or use fake-brasil.sh / --guided)."
[[ "$AOI_COUNT" =~ ^[0-9]+$ ]] && (( AOI_COUNT > 0 )) || fail "--count must be a positive integer"
[[ "$BATCH_SIZE" =~ ^[0-9]+$ ]] && (( BATCH_SIZE > 0 )) || fail "--batch-size must be a positive integer"
[[ "$COMPLEX_MAX_VERTICES" =~ ^[0-9]+$ ]] && (( COMPLEX_MAX_VERTICES >= 80 )) \
  || fail "--complex-max-vertices must be an integer >= 80"
[[ "$COMPLEX_MIN_VERTICES" =~ ^[0-9]+$ ]] && (( COMPLEX_MIN_VERTICES >= 80 )) \
  && (( COMPLEX_MIN_VERTICES <= COMPLEX_MAX_VERTICES )) \
  || fail "--complex-min-vertices must be an integer from 80 up to --complex-max-vertices"
awk -v p="$COMPLEX_PCT" 'BEGIN { exit !(p+0 >= 0 && p+0 <= 100) }' \
  || fail "--complex-pct must be between 0 and 100"
[[ "$GEOM_METHOD" == "buffer" ]] || fail "Only FAKE_AOI_GEOM_METHOD=buffer is implemented"
[[ "$LINK_MUN" == 0 || "$LINK_MUN" == 1 ]] || fail "FAKE_AOI_LINK_MUN must be 0 or 1"
[[ "$COMPLEX_TEMPLATES" =~ ^[0-9]+$ ]] || fail "--complex-templates must be an integer >= 0"
[[ "$CAR_LAYERS" == 0 || "$CAR_LAYERS" == 1 ]] || fail "FAKE_AOI_CAR_LAYERS must be 0 or 1"
COMPLEX_PCT_FRAC="$(LC_NUMERIC=C awk -v p="$COMPLEX_PCT" 'BEGIN { printf "%.8f", p+0 }')"

ensure_fake_source_postgres

MUN_COUNT="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.municipio")"
[[ "${MUN_COUNT:-0}" -gt 0 ]] || fail "geo.municipio is empty. Run generate-fake-source.sh first."

if [[ "${GUIDED_UI:-0}" == 1 ]]; then
  ui_log_header
fi

SETSEED_FRAC="$(pg_setseed_fraction "$FAKE_SOURCE_SEED")"
START_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
START_EPOCH="$(date +%s)"

STAGE_MARK="$(now_ms)"
info "Geometry helpers (geo_sample.*)..."
psql_exec <"$SQL_DIR/geom/00_setup.sql"
psql_exec <"$SQL_DIR/geom/01_complex_polygon.sql"
mark_stage "helpers"

# One row per word. ord is 1-based so a seeded index lands on a real word.
emit_nome_sql() {
  python3 - "$FAKE_SOURCE_DATA_DIR" <<'PY'
import csv
import sys
from pathlib import Path

root = Path(sys.argv[1])
files = (
    ("aoi_nome_terra", "nomes_de_terra.csv"),
    ("aoi_nome_ave", "aves_do_brasil.csv"),
    ("aoi_nome_adj", "adjetivos_positivos.csv"),
    ("aoi_nome_cor", "cores.csv"),
)

def quote(value):
    return "'" + value.replace("'", "''") + "'"

for table, filename in files:
    path = root / filename
    with path.open(newline="") as handle:
        rows = csv.reader(handle)
        next(rows)
        words = [row[0].strip() for row in rows if row and row[0].strip()]
    if not words:
        raise SystemExit(f"empty name list: {path}")
    values = ",\n".join(f"({i}, {quote(word)})" for i, word in enumerate(words, 1))
    print(f"DROP TABLE IF EXISTS pg_temp.{table};")
    print(f"CREATE TEMP TABLE {table} (ord int PRIMARY KEY, word text);")
    print(f"INSERT INTO {table} (ord, word) VALUES\n{values};")
PY
}

ensure_limite_imovel_schema() {
  psql_exec <<'SQL'
ALTER TABLE geo.limite_imovel ADD COLUMN IF NOT EXISTS status varchar(12);
ALTER TABLE geo.limite_imovel ALTER COLUMN status SET NOT NULL;
DROP VIEW IF EXISTS public.v_geo_limite_imovel;
CREATE VIEW public.v_geo_limite_imovel AS
SELECT cd_imovel, cd_mun, nm_imovel, status, dt_criacao, dt_atualizacao
FROM geo.limite_imovel;
SQL
}

EXISTING_ROWS="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.limite_imovel")"
EXISTING_ROWS="${EXISTING_ROWS//$'\n'/}"

if [[ "$AOI_MODE" == update ]]; then
  [[ "${EXISTING_ROWS:-0}" -gt 0 ]] || fail "Update mode: geo.limite_imovel is empty."
  (( AOI_COUNT <= EXISTING_ROWS )) \
    || fail "Update mode: --count $AOI_COUNT is greater than the $EXISTING_ROWS existing properties."
  SEQ_START=0
  SEQ_END=0
elif [[ "$AOI_MODE" == append ]]; then
  SEQ_START="$(psql_exec -t -A -c "
    SELECT coalesce(max(substring(cd_imovel FROM 4)::bigint), 0)::bigint + 1
    FROM geo.limite_imovel")"
  SEQ_START="${SEQ_START//$'\n'/}"
  SEQ_END=$(( SEQ_START + AOI_COUNT - 1 ))
else
  SEQ_START=1
  SEQ_END=$AOI_COUNT
  info "Modo Criar/Substituir: truncating geo.limite_imovel..."
  psql_exec -c "TRUNCATE TABLE geo.limite_imovel;"
fi
ensure_limite_imovel_schema
mark_stage "truncate"

info "Modo $(aoi_mode_label "$AOI_MODE") (mode=$AOI_MODE); existentes=${EXISTING_ROWS:-0}; seq ${SEQ_START}..${SEQ_END}."

emit_load_sql() {
  cat <<SQL
\\set ON_ERROR_STOP on

DROP TABLE IF EXISTS geo_sample.aoi_load_stats;
CREATE TABLE geo_sample.aoi_load_stats (
    kind varchar(24) PRIMARY KEY,
    n    bigint NOT NULL
);
INSERT INTO geo_sample.aoi_load_stats (kind, n) VALUES
    ('buffer', 0),
    ('complex', 0),
    ('complex_fallback', 0);

DROP TABLE IF EXISTS geo_sample.aoi_stage_time;
CREATE TABLE geo_sample.aoi_stage_time (
    stage varchar(32) PRIMARY KEY,
    n     bigint NOT NULL,
    ms    bigint NOT NULL
);

SELECT set_config('geo_sample.stage_t0', clock_timestamp()::text, false) AS stage_t0 \\gset

DROP TABLE IF EXISTS pg_temp.aoi_brasil;
DROP TABLE IF EXISTS pg_temp.aoi_brasil_box;
-- 500-vertex ring from the quickstart exhibition seed. Not the IBGE mesh.
CREATE TEMP TABLE aoi_brasil AS
SELECT ST_SetSRID(ST_GeomFromText('${BRASIL_WKT}'), 4674) AS geom;
CREATE TEMP TABLE aoi_brasil_box AS
SELECT
    ST_XMin(e) AS x0,
    ST_YMin(e) AS y0,
    ST_XMax(e) AS x1,
    ST_YMax(e) AS y1
FROM (
    SELECT ST_Envelope(geom) AS e
    FROM pg_temp.aoi_brasil
) AS s;

DO \$\$
BEGIN
    IF (SELECT ST_NPoints(geom) FROM pg_temp.aoi_brasil) IS DISTINCT FROM 500 THEN
        RAISE EXCEPTION 'simple Brazil ring must have 500 vertices';
    END IF;
END
\$\$;

INSERT INTO geo_sample.aoi_stage_time (stage, n, ms)
SELECT
    'pais',
    1::bigint,
    coalesce(
        (extract(epoch FROM (clock_timestamp() - current_setting('geo_sample.stage_t0')::timestamptz)) * 1000)::bigint,
        0
    );
SQL

  if (( COMPLEX_TEMPLATES > 0 )); then
    cat <<SQL
DROP TABLE IF EXISTS pg_temp.aoi_complex_tpl;
CREATE TEMP TABLE aoi_complex_tpl AS
SELECT
    g.ord,
    anchor.pt,
    geo_sample.complex_polygon(
        anchor.pt,
        ${FAKE_SOURCE_SEED},
        g.ord,
        ${COMPLEX_MAX_VERTICES},
        ${COMPLEX_MIN_VERTICES}
    ) AS geom
FROM generate_series(1, ${COMPLEX_TEMPLATES}) AS g(ord)
CROSS JOIN pg_temp.aoi_brasil AS pais
CROSS JOIN pg_temp.aoi_brasil_box AS box
CROSS JOIN LATERAL (
    SELECT c.pt
    FROM generate_series(1, 32) AS try(n)
    CROSS JOIN LATERAL (
        SELECT ST_SetSRID(
            ST_MakePoint(
                box.x0 + geo_sample.seeded_fraction(g.ord, ${FAKE_SOURCE_SEED}, 'tplx' || n) * (box.x1 - box.x0),
                box.y0 + geo_sample.seeded_fraction(g.ord, ${FAKE_SOURCE_SEED}, 'tply' || n) * (box.y1 - box.y0)
            ),
            4674
        ) AS pt
    ) AS c
    WHERE ST_Intersects(pais.geom, c.pt)
    ORDER BY n
    LIMIT 1
) AS anchor;

DO \$\$
BEGIN
    RAISE NOTICE '[TIME] complex templates: % valid of ${COMPLEX_TEMPLATES}',
        (SELECT count(*) FROM pg_temp.aoi_complex_tpl WHERE geom IS NOT NULL);
END
\$\$;
SQL
  fi

  if (( COMPLEX_TEMPLATES > 0 )); then
    COMPLEX_GEOM_EXPR=$(cat <<SQL
(
    SELECT ST_Translate(
        tpl.geom,
        ST_X(anchor.pt) - ST_X(tpl.pt),
        ST_Y(anchor.pt) - ST_Y(tpl.pt)
    )::geometry(MultiPolygon, 4674)
    FROM pg_temp.aoi_complex_tpl AS tpl
    WHERE tpl.ord = 1 + floor(
        geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'tpl') * ${COMPLEX_TEMPLATES}
    )::int
      AND tpl.geom IS NOT NULL
)
SQL
)
  else
    COMPLEX_GEOM_EXPR=$(cat <<SQL
geo_sample.complex_polygon(
                        anchor.pt,
                        ${FAKE_SOURCE_SEED},
                        g.imovel_seq,
                        ${COMPLEX_MAX_VERTICES},
                        ${COMPLEX_MIN_VERTICES}
                    )
SQL
)
  fi

  local from=$SEQ_START to
  while (( from <= SEQ_END )); do
    to=$(( from + BATCH_SIZE - 1 ))
    (( to > SEQ_END )) && to=$SEQ_END
    cat <<SQL

\\echo [INFO] batch ${from}-${to}
SELECT set_config('geo_sample.batch_t0', clock_timestamp()::text, false) AS batch_t0 \\gset

WITH timed AS MATERIALIZED (
    SELECT
        g.imovel_seq,
        chr(65 + floor(geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'uf_a') * 26)::int)
            || chr(65 + floor(geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'uf_b') * 26)::int)
            || '-' || lpad(g.imovel_seq::text, 12, '0') AS cd_imovel,
        lpad((g.imovel_seq % 10000000)::text, 7, '0') AS cd_mun,
        fin.geom,
        want.want_complex,
        cx.complex_geom,
        (tick2.t2 - tick0.t0) AS point_iv,
        (tick4.t4 - tick3.t3) AS buffer_iv,
        (tick3.t3 - tick2.t2) AS complex_iv,
        timestamptz '2020-01-01'
            + geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'dt_c') * interval '5 years' AS dt_criacao
    FROM generate_series(${from}, ${to}) AS g(imovel_seq)
    CROSS JOIN pg_temp.aoi_brasil AS pais
    CROSS JOIN pg_temp.aoi_brasil_box AS box
    CROSS JOIN LATERAL (
        SELECT geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'cx')
                   < (${COMPLEX_PCT_FRAC} / 100.0) AS want_complex
    ) AS want
    CROSS JOIN LATERAL (
        SELECT geo_sample.touched_at(g.imovel_seq::text || want.want_complex::text) AS t0
    ) AS tick0
    CROSS JOIN LATERAL (
        SELECT c.pt
        FROM generate_series(1, 32) AS try(n)
        CROSS JOIN LATERAL (
            SELECT ST_SetSRID(
                ST_MakePoint(
                    box.x0 + geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'x' || n) * (box.x1 - box.x0),
                    box.y0 + geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'y' || n) * (box.y1 - box.y0)
                ),
                4674
            ) AS pt
        ) AS c
        WHERE ST_Intersects(pais.geom, c.pt)
        ORDER BY n
        LIMIT 1
    ) AS anchor
    CROSS JOIN LATERAL (
        SELECT geo_sample.touched_at(g.imovel_seq::text || COALESCE(ST_X(anchor.pt)::text, '')) AS t2
    ) AS tick2
    CROSS JOIN LATERAL (
        SELECT
            CASE
                WHEN want.want_complex THEN
                    ${COMPLEX_GEOM_EXPR}
            END AS complex_geom
        -- One call per row. Without OFFSET 0 the planner repeats this function.
        OFFSET 0
    ) AS cx
    CROSS JOIN LATERAL (
        SELECT geo_sample.touched_at(g.imovel_seq::text || COALESCE(ST_NPoints(cx.complex_geom)::text, '0')) AS t3
    ) AS tick3
    CROSS JOIN LATERAL (
        SELECT
            CASE
                WHEN cx.complex_geom IS NOT NULL THEN NULL::geometry
                ELSE ST_Buffer(
                    anchor.pt::geography,
                    (
                        200
                        + geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'buf_r') * 800
                    ),
                    'quad_segs=' || (
                        16 + floor(geo_sample.seeded_fraction(g.imovel_seq, ${FAKE_SOURCE_SEED}, 'buf_q') * 25)
                    )::text
                )::geometry
            END AS buffer_raw
        OFFSET 0
    ) AS buf
    CROSS JOIN LATERAL (
        SELECT geo_sample.touched_at(g.imovel_seq::text || COALESCE(ST_NPoints(buf.buffer_raw)::text, '0')) AS t4
    ) AS tick4
    CROSS JOIN LATERAL (
        SELECT
            CASE
                WHEN cx.complex_geom IS NOT NULL THEN cx.complex_geom
                ELSE ST_SetSRID(ST_Multi(buf.buffer_raw), 4674)::geometry(MultiPolygon, 4674)
            END AS geom
        OFFSET 0
    ) AS fin
),
built_rows AS (
    SELECT
        cd_imovel,
        cd_mun,
        terra.word || ' ' || ave.word || ' '
            || upper(left(adj.word, 1)) || substr(adj.word, 2) || ' '
            || cor.word || ' '
            || lpad(
                floor(geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'nm_n') * 100)::int::text,
                2,
                '0'
            ) AS nm_imovel,
        CASE
            WHEN st.p < 0.70 THEN 'ATIVO'
            WHEN st.p < 0.85 THEN 'PENDENTE'
            WHEN st.p < 0.95 THEN 'SUSPENSO'
            ELSE 'CANCELADO'
        END AS status,
        geom,
        dt_criacao,
        CASE
            WHEN geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'dt_u') < 0.1 THEN
                dt_criacao
                + geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'dt_d') * interval '90 days'
            ELSE NULL
        END AS dt_atualizacao,
        CASE
            WHEN NOT want_complex THEN 'buffer'
            WHEN complex_geom IS NOT NULL THEN 'complex'
            ELSE 'complex_fallback'
        END AS kind
    FROM timed
    CROSS JOIN LATERAL (
        SELECT word
        FROM pg_temp.aoi_nome_terra
        WHERE ord = 1 + floor(geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'nm_terra') * ${NOME_TERRA_N})::int
    ) AS terra
    CROSS JOIN LATERAL (
        SELECT word
        FROM pg_temp.aoi_nome_ave
        WHERE ord = 1 + floor(geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'nm_ave') * ${NOME_AVE_N})::int
    ) AS ave
    CROSS JOIN LATERAL (
        SELECT word
        FROM pg_temp.aoi_nome_adj
        WHERE ord = 1 + floor(geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'nm_adj') * ${NOME_ADJ_N})::int
    ) AS adj
    CROSS JOIN LATERAL (
        SELECT word
        FROM pg_temp.aoi_nome_cor
        WHERE ord = 1 + floor(geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'nm_cor') * ${NOME_COR_N})::int
    ) AS cor
    CROSS JOIN LATERAL (
        SELECT geo_sample.seeded_fraction(imovel_seq, ${FAKE_SOURCE_SEED}, 'st') AS p
    ) AS st
    WHERE geom IS NOT NULL
      AND NOT ST_IsEmpty(geom)
),
ins AS (
    INSERT INTO geo.limite_imovel (
        cd_imovel,
        cd_mun,
        nm_imovel,
        status,
        geom,
        dt_criacao,
        dt_atualizacao
    )
    SELECT
        cd_imovel,
        cd_mun,
        nm_imovel,
        status,
        geom,
        dt_criacao,
        dt_atualizacao
    FROM built_rows
    RETURNING 1
),
time_up AS (
    INSERT INTO geo_sample.aoi_stage_time (stage, n, ms)
    SELECT stage, n, ms
    FROM (
        SELECT 'point'::varchar(32) AS stage,
               count(*)::bigint AS n,
               coalesce((extract(epoch FROM sum(point_iv)) * 1000)::bigint, 0) AS ms
        FROM timed
        UNION ALL
        SELECT 'buffer', count(*)::bigint,
               coalesce((extract(epoch FROM sum(buffer_iv)) * 1000)::bigint, 0)
        FROM timed
        UNION ALL
        SELECT 'complex', count(*)::bigint,
               coalesce((extract(epoch FROM sum(complex_iv)) * 1000)::bigint, 0)
        FROM timed
        WHERE want_complex
    ) AS s
    ON CONFLICT (stage) DO UPDATE
    SET n = geo_sample.aoi_stage_time.n + EXCLUDED.n,
        ms = geo_sample.aoi_stage_time.ms + EXCLUDED.ms
    RETURNING 1
)
INSERT INTO geo_sample.aoi_load_stats (kind, n)
SELECT kind, count(*)::bigint
FROM built_rows
GROUP BY kind
HAVING (SELECT count(*) FROM time_up) >= 0
ON CONFLICT (kind) DO UPDATE
SET n = geo_sample.aoi_load_stats.n + EXCLUDED.n;

DO \$\$
BEGIN
    RAISE NOTICE '[TIME] batch ${from}-${to}: % ms',
        coalesce(
            (extract(epoch FROM (clock_timestamp() - current_setting('geo_sample.batch_t0')::timestamptz)) * 1000)::bigint,
            0
        );
END
\$\$;
SQL
    from=$(( to + 1 ))
  done
}

emit_update_sql() {
  cat <<SQL
\\set ON_ERROR_STOP on
DROP TABLE IF EXISTS geo_sample.aoi_touch_keys;
CREATE TABLE geo_sample.aoi_touch_keys (cd_imovel varchar(64) PRIMARY KEY);

WITH picked AS (
    SELECT i.ctid AS row_id
    FROM geo.limite_imovel AS i
    ORDER BY geo_sample.seeded_fraction(
        substring(i.cd_imovel FROM 4)::bigint,
        ${FAKE_SOURCE_SEED},
        'aoi_update_pick'
    )
    LIMIT ${AOI_COUNT}
),
upd AS (
    UPDATE geo.limite_imovel AS i
    SET geom = ST_SetSRID(
            ST_Multi(
                ST_CollectionExtract(
                    ST_MakeValid(ST_Buffer(i.geom::geography, 15)::geometry),
                    3
                )
            ),
            4674
        )::geometry(MultiPolygon, 4674),
        dt_atualizacao = now()
    FROM picked AS p
    WHERE i.ctid = p.row_id
      AND i.geom IS NOT NULL
      AND NOT ST_IsEmpty(i.geom)
    RETURNING i.cd_imovel
)
INSERT INTO geo_sample.aoi_touch_keys (cd_imovel)
SELECT cd_imovel FROM upd;
SQL
}

link_mun_scope_tail() {
  if [[ "$AOI_MODE" == append ]]; then
    printf 'WHERE substring(i.cd_imovel FROM 4)::bigint BETWEEN %s AND %s\n' \
      "$SEQ_START" "$SEQ_END"
  elif [[ "$AOI_MODE" == update ]]; then
    printf '%s\n' \
      'WHERE i.cd_imovel IN (SELECT cd_imovel FROM geo_sample.aoi_touch_keys)'
  fi
}

build_link_mun_sql() {
  local tail
  tail="$(link_mun_scope_tail)"
  cat <<'EOSQL'
WITH hit AS (
    SELECT i.ctid AS row_id, m.cd_mun, m.sigla_uf
    FROM geo.limite_imovel AS i
    CROSS JOIN LATERAL (
        SELECT ST_Centroid(i.geom) AS centro
    ) AS c
    CROSS JOIN LATERAL (
        SELECT mun.cd_mun, mun.sigla_uf
        FROM geo.municipio AS mun
        WHERE mun.geom && c.centro
          AND ST_Intersects(mun.geom, c.centro)
        ORDER BY mun.cd_mun
        LIMIT 1
    ) AS m
EOSQL
  if [[ -n "$tail" ]]; then
    printf '    %s\n' "$tail"
  fi
  cat <<'EOSQL'
),
upd AS (
    UPDATE geo.limite_imovel AS i
    SET cd_imovel = hit.sigla_uf || substring(i.cd_imovel FROM 3),
        cd_mun = hit.cd_mun
    FROM hit
    WHERE i.ctid = hit.row_id
    RETURNING 1
)
SELECT count(*)::text FROM upd;
EOSQL
}

run_car_layers() {
  local car_where
  car_where='WHERE b.geom IS NOT NULL AND NOT ST_IsEmpty(b.geom)'
  if [[ "$AOI_MODE" == append ]]; then
    car_where="$(printf 'WHERE substring(b.cd_imovel FROM 4)::bigint BETWEEN %s AND %s\nAND b.geom IS NOT NULL AND NOT ST_IsEmpty(b.geom)' \
      "$SEQ_START" "$SEQ_END")"
  elif [[ "$AOI_MODE" == update ]]; then
    car_where="$(printf '%s\nAND b.geom IS NOT NULL AND NOT ST_IsEmpty(b.geom)' \
      'WHERE b.cd_imovel IN (SELECT cd_imovel FROM geo_sample.aoi_touch_keys)')"
  fi

  psql_exec <<SQL
CREATE TABLE IF NOT EXISTS geo.area_consolidada (
    cd_feicao varchar(64) PRIMARY KEY,
    cd_imovel varchar(64) NOT NULL,
    dt_criacao timestamptz NOT NULL,
    geom geometry(MultiPolygon, 4674)
);
CREATE TABLE IF NOT EXISTS geo.vegetacao_nativa (
    cd_feicao varchar(64) PRIMARY KEY,
    cd_imovel varchar(64) NOT NULL,
    dt_criacao timestamptz NOT NULL,
    geom geometry(MultiPolygon, 4674)
);
CREATE TABLE IF NOT EXISTS geo.rio (
    cd_feicao varchar(64) PRIMARY KEY,
    cd_imovel varchar(64) NOT NULL,
    dt_criacao timestamptz NOT NULL,
    geom geometry(MultiPolygon, 4674)
);
SQL

  if [[ "$AOI_MODE" == create-replace ]]; then
    psql_exec <<SQL
DROP TABLE IF EXISTS geo.rio;
CREATE TABLE geo.rio (
    cd_feicao varchar(64) PRIMARY KEY,
    cd_imovel varchar(64) NOT NULL,
    dt_criacao timestamptz NOT NULL,
    geom geometry(MultiPolygon, 4674)
);
TRUNCATE TABLE geo.area_consolidada, geo.vegetacao_nativa, geo.rio;
SQL
  elif [[ "$AOI_MODE" == update ]]; then
    psql_exec <<'SQL'
DELETE FROM geo.area_consolidada AS t
WHERE t.cd_imovel IN (SELECT cd_imovel FROM geo_sample.aoi_touch_keys);
DELETE FROM geo.vegetacao_nativa AS t
WHERE t.cd_imovel IN (SELECT cd_imovel FROM geo_sample.aoi_touch_keys);
DELETE FROM geo.rio AS t
WHERE t.cd_imovel IN (SELECT cd_imovel FROM geo_sample.aoi_touch_keys);
SQL
  fi

  psql_exec <<SQL
CREATE TEMP TABLE aoi_car_parts AS
SELECT
    b.cd_imovel,
    b.dt_criacao,
    CASE
        WHEN clipped.rio IS NULL OR ST_IsEmpty(clipped.rio) THEN NULL
        ELSE ST_Multi(ST_CollectionExtract(ST_MakeValid(clipped.rio), 3))::geometry(MultiPolygon, 4674)
    END AS rio,
    CASE
        WHEN land.consolidada IS NULL OR ST_IsEmpty(land.consolidada) THEN NULL
        ELSE ST_Multi(ST_CollectionExtract(ST_MakeValid(land.consolidada), 3))::geometry(MultiPolygon, 4674)
    END AS consolidada,
    CASE
        WHEN land.vegetacao IS NULL OR ST_IsEmpty(land.vegetacao) THEN NULL
        ELSE ST_Multi(ST_CollectionExtract(ST_MakeValid(land.vegetacao), 3))::geometry(MultiPolygon, 4674)
    END AS vegetacao
FROM geo.limite_imovel AS b
CROSS JOIN LATERAL (
    SELECT
        ST_XMin(env.box) AS x0,
        ST_YMin(env.box) AS y0,
        ST_XMax(env.box) AS x1,
        ST_YMax(env.box) AS y1,
        ST_PointOnSurface(b.geom) AS centro
    FROM (SELECT ST_Envelope(b.geom) AS box) AS env
) AS box
CROSS JOIN LATERAL (
    SELECT geo_sample.seeded_fraction(
        substring(b.cd_imovel FROM 4)::bigint,
        ${FAKE_SOURCE_SEED},
        'rio'
    ) * 2 * pi() AS rad
) AS az
CROSS JOIN LATERAL (
    SELECT ST_Distance(
        ST_SetSRID(ST_MakePoint(box.x0, box.y0), 4674)::geography,
        ST_SetSRID(ST_MakePoint(box.x1, box.y1), 4674)::geography
    ) AS alcance
) AS span
CROSS JOIN LATERAL (
    SELECT ST_SetSRID(ST_MakeLine(
        ST_Project(box.centro::geography, span.alcance, az.rad)::geometry,
        ST_Project(box.centro::geography, span.alcance, az.rad + pi())::geometry
    ), 4674) AS geom
) AS eixo
CROSS JOIN LATERAL (
    SELECT ST_Intersection(
        b.geom,
        ST_SetSRID(ST_Buffer(eixo.geom::geography, 5)::geometry, 4674)
    ) AS rio
) AS clipped
CROSS JOIN LATERAL (
    SELECT
        ST_Difference(
            ST_ClipByBox2D(b.geom, ST_MakeEnvelope(box.x0, box.y0, (box.x0 + box.x1) / 2, box.y1, 4674)),
            clipped.rio
        ) AS consolidada,
        ST_Difference(
            ST_ClipByBox2D(b.geom, ST_MakeEnvelope((box.x0 + box.x1) / 2, box.y0, box.x1, box.y1, 4674)),
            clipped.rio
        ) AS vegetacao
) AS land
${car_where};

INSERT INTO geo.area_consolidada (cd_feicao, cd_imovel, dt_criacao, geom)
SELECT cd_imovel || '-AC', cd_imovel, dt_criacao, consolidada
FROM aoi_car_parts
WHERE consolidada IS NOT NULL AND NOT ST_IsEmpty(consolidada);

INSERT INTO geo.vegetacao_nativa (cd_feicao, cd_imovel, dt_criacao, geom)
SELECT cd_imovel || '-VN', cd_imovel, dt_criacao, vegetacao
FROM aoi_car_parts
WHERE vegetacao IS NOT NULL AND NOT ST_IsEmpty(vegetacao);

INSERT INTO geo.rio (cd_feicao, cd_imovel, dt_criacao, geom)
SELECT cd_imovel || '-RIO', cd_imovel, dt_criacao, rio
FROM aoi_car_parts
WHERE rio IS NOT NULL AND NOT ST_IsEmpty(rio);

CREATE INDEX IF NOT EXISTS area_consolidada_geom_gix ON geo.area_consolidada USING GIST (geom);
CREATE INDEX IF NOT EXISTS area_consolidada_cd_imovel_idx ON geo.area_consolidada (cd_imovel);
CREATE INDEX IF NOT EXISTS vegetacao_nativa_geom_gix ON geo.vegetacao_nativa USING GIST (geom);
CREATE INDEX IF NOT EXISTS vegetacao_nativa_cd_imovel_idx ON geo.vegetacao_nativa (cd_imovel);
CREATE INDEX IF NOT EXISTS rio_geom_gix ON geo.rio USING GIST (geom);
CREATE INDEX IF NOT EXISTS rio_cd_imovel_idx ON geo.rio (cd_imovel);
DROP TABLE aoi_car_parts;
SQL
}

EXHIBITION_SQL="$CORE_DIR/config/db/seed/quickstart/01_territory_exhibition.sql"
[[ -f "$EXHIBITION_SQL" ]] || fail "Missing simple Brazil ring: $EXHIBITION_SQL"
BRASIL_WKT="$(EXHIBITION_SQL="$EXHIBITION_SQL" python3 -c '
import os
import pathlib
line = pathlib.Path(os.environ["EXHIBITION_SQL"]).read_text().splitlines()[5]
start = line.find("MULTIPOLYGON")
end = line.find("'"'"'", start)
print(line[start:end])
')"
[[ "$BRASIL_WKT" == MULTIPOLYGON* ]] || fail "Could not read the Brazil ring from $EXHIBITION_SQL"

count_words() {
  python3 -c 'import pathlib,sys; p=pathlib.Path(sys.argv[1]); print(sum(1 for line in p.read_text().splitlines()[1:] if line.strip()))' "$1"
}
NOME_TERRA_N="$(count_words "$FAKE_SOURCE_DATA_DIR/nomes_de_terra.csv")"
NOME_AVE_N="$(count_words "$FAKE_SOURCE_DATA_DIR/aves_do_brasil.csv")"
NOME_ADJ_N="$(count_words "$FAKE_SOURCE_DATA_DIR/adjetivos_positivos.csv")"
NOME_COR_N="$(count_words "$FAKE_SOURCE_DATA_DIR/cores.csv")"
(( NOME_TERRA_N > 0 && NOME_AVE_N > 0 && NOME_ADJ_N > 0 && NOME_COR_N > 0 )) \
  || fail "Name CSVs in $FAKE_SOURCE_DATA_DIR are empty"

if [[ "$AOI_MODE" == update ]]; then
  info "Updating ${AOI_COUNT} properties (seed=${FAKE_SOURCE_SEED}, expand +15 m, link_mun=${LINK_MUN}, car_layers=${CAR_LAYERS})..."
  emit_update_sql | psql_exec
  ROWS_TOUCHED="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo_sample.aoi_touch_keys")"
  ROWS_TOUCHED="${ROWS_TOUCHED//$'\n'/}"
  [[ "${ROWS_TOUCHED:-0}" -gt 0 ]] || fail "Update mode: no property was updated (invalid geometry?)."
  mark_stage "load"
else
  info "Loading ${AOI_COUNT} properties (mode=${AOI_MODE}, seed=${FAKE_SOURCE_SEED}, batch=${BATCH_SIZE}, complex_pct=${COMPLEX_PCT}, complex_min_vertices=${COMPLEX_MIN_VERTICES}, complex_max_vertices=${COMPLEX_MAX_VERTICES}, complex_templates=${COMPLEX_TEMPLATES}, link_mun=${LINK_MUN}, car_layers=${CAR_LAYERS}, seq=${SEQ_START}..${SEQ_END})..."
  {
    emit_nome_sql
    emit_load_sql
  } | psql_exec
  ROWS_TOUCHED="$AOI_COUNT"
  mark_stage "load"
fi

# Municipality link: the property centroid falls inside geo.municipio (GiST).
LINKED_N=0
if [[ "$LINK_MUN" == 1 ]]; then
  info "Linking properties to the municipality that contains the centroid..."
  LINKED_N="$(build_link_mun_sql | psql_exec -t -A)"
  LINKED_N="${LINKED_N//$'\n'/}"
fi
mark_stage "link_mun"

# Box cut is cheaper than ST_Split. The river is a 10 m wide corridor
# (5 m each side of an axis that crosses the property). The stored
# geometry is that buffer clipped to the property, so it does not stick out.
CAR_AC_N=0
CAR_VN_N=0
CAR_RIO_N=0
if [[ "$CAR_LAYERS" == 1 ]]; then
  info "Building AREA_CONSOLIDADA, VEGETACAO_NATIVA and RIO..."
  run_car_layers
  CAR_AC_N="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.area_consolidada")"
  CAR_VN_N="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.vegetacao_nativa")"
  CAR_RIO_N="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.rio")"
  CAR_AC_N="${CAR_AC_N//$'\n'/}"
  CAR_VN_N="${CAR_VN_N//$'\n'/}"
  CAR_RIO_N="${CAR_RIO_N//$'\n'/}"
fi
mark_stage "car_layers"

info "Indexes on geo.limite_imovel..."
psql_exec <<'SQL'
CREATE INDEX IF NOT EXISTS limite_imovel_geom_gix ON geo.limite_imovel USING GIST (geom);
CREATE INDEX IF NOT EXISTS limite_imovel_cd_mun_idx ON geo.limite_imovel (cd_mun);
CREATE INDEX IF NOT EXISTS limite_imovel_dt_criacao_idx ON geo.limite_imovel (dt_criacao);
CREATE INDEX IF NOT EXISTS limite_imovel_dt_atualizacao_idx ON geo.limite_imovel (dt_atualizacao);
CREATE INDEX IF NOT EXISTS limite_imovel_status_idx ON geo.limite_imovel (status);
ANALYZE geo.limite_imovel;
SQL
mark_stage "indexes"

ROW_COUNT="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.limite_imovel")"
UPDATED="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.limite_imovel WHERE dt_atualizacao IS NOT NULL")"
COMPLEX_N=0
FALLBACK_N=0
BUFFER_N=0
PAIS_MS=0
POINT_N=0
POINT_MS=0
BUFFER_STAGE_N=0
BUFFER_STAGE_MS=0
COMPLEX_STAGE_N=0
COMPLEX_STAGE_MS=0
PER_ROW_MS=0
EST_100K=0
EST_1M=0
EST_10M=0

if [[ "$AOI_MODE" != update ]]; then
  COMPLEX_N="$(psql_exec -t -A -c "SELECT coalesce(n, 0)::text FROM geo_sample.aoi_load_stats WHERE kind = 'complex'")"
  FALLBACK_N="$(psql_exec -t -A -c "SELECT coalesce(n, 0)::text FROM geo_sample.aoi_load_stats WHERE kind = 'complex_fallback'")"
  BUFFER_N="$(psql_exec -t -A -c "SELECT coalesce(n, 0)::text FROM geo_sample.aoi_load_stats WHERE kind = 'buffer'")"
  COMPLEX_N="${COMPLEX_N:-0}"
  FALLBACK_N="${FALLBACK_N:-0}"
  BUFFER_N="${BUFFER_N:-0}"

  while IFS=$'\t' read -r stage n ms; do
    [[ -z "${stage:-}" ]] && continue
    case "$stage" in
      pais) PAIS_MS=$ms ;;
      point) POINT_N=$n; POINT_MS=$ms ;;
      buffer) BUFFER_STAGE_N=$n; BUFFER_STAGE_MS=$ms ;;
      complex) COMPLEX_STAGE_N=$n; COMPLEX_STAGE_MS=$ms ;;
    esac
  done < <(psql_exec -t -A -F $'\t' -c "SELECT stage, n, ms FROM geo_sample.aoi_stage_time")

  if [[ "${GUIDED_UI:-0}" != 1 ]]; then
    info "Stage times (inside the load):"
    psql_exec -c "
SELECT stage,
       n AS rows,
       ms,
       CASE WHEN n > 0 THEN round(ms::numeric / n, 1) ELSE 0 END AS ms_per_row
FROM geo_sample.aoi_stage_time
ORDER BY CASE stage
    WHEN 'pais' THEN 1
    WHEN 'point' THEN 2
    WHEN 'buffer' THEN 3
    WHEN 'complex' THEN 4
    ELSE 9
END;
"
  fi
else
  if [[ "${GUIDED_UI:-0}" != 1 ]]; then
    info "Modo Atualizar: ${ROWS_TOUCHED} imóveis com geometria expandida em 15 m."
  fi
fi

if [[ "${GUIDED_UI:-0}" != 1 ]]; then
  psql_exec -c "
SELECT count(*) AS total,
       round(avg(ST_NPoints(geom)))::int AS n_points_avg,
       min(ST_NPoints(geom)) AS n_points_min,
       max(ST_NPoints(geom)) AS n_points_max
FROM geo.limite_imovel;
"
  psql_exec -c "
SELECT status, count(*) AS n
FROM geo.limite_imovel
GROUP BY status
ORDER BY status;
"
fi
mark_stage "report"

if [[ "$AOI_MODE" != update ]]; then
  compute_scale_projections
fi

format_span() {
  local sec="${1%.*}"
  if (( sec < 90 )); then
    echo "${sec}s"
  elif (( sec < 3600 )); then
    echo "$(( sec / 60 ))min $(( sec % 60 ))s"
  elif (( sec < 172800 )); then
    echo "$(( sec / 3600 ))h $(( (sec % 3600) / 60 ))min"
  else
    echo "$(( sec / 86400 ))d $(( (sec % 86400) / 3600 ))h"
  fi
}

if [[ "$AOI_MODE" != update ]] && [[ "${GUIDED_UI:-0}" != 1 ]]; then
  info "Variable stages about ${PER_ROW_MS} ms/row (load$([[ "$LINK_MUN" == 1 ]] && echo +link_mun)$([[ "$CAR_LAYERS" == 1 ]] && echo +car_layers)) at complex_pct=${COMPLEX_PCT}."
  info "Projection (same config): 100k $(format_span "$EST_100K"), 1m $(format_span "$EST_1M"), 10m $(format_span "$EST_10M")."
fi

END_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
END_EPOCH="$(date +%s)"
DURATION=$(( END_EPOCH - START_EPOCH ))
GIT_SHA="$(git -C "$CORE_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

mkdir -p "$(dirname "$MANIFEST")"
{
  echo '{'
  echo "  \"phase\": \"B\","
  echo "  \"mode\": \"$AOI_MODE\","
  echo "  \"mode_label\": \"$(aoi_mode_label "$AOI_MODE")\","
  echo "  \"started_at\": \"$START_TS\","
  echo "  \"finished_at\": \"$END_TS\","
  echo "  \"duration_sec\": $DURATION,"
  echo "  \"seed\": $FAKE_SOURCE_SEED,"
  echo "  \"requested_count\": $AOI_COUNT,"
  echo "  \"rows_touched\": ${ROWS_TOUCHED:-0},"
  echo "  \"seq_start\": ${SEQ_START:-1},"
  echo "  \"seq_end\": ${SEQ_END:-0},"
  echo "  \"total_row_count\": ${ROW_COUNT:-0},"
  echo "  \"inserted_count\": ${ROW_COUNT:-0},"
  echo "  \"rows_with_dt_atualizacao\": ${UPDATED:-0},"
  echo "  \"geom_method\": \"$GEOM_METHOD\","
  echo "  \"srid\": 4674,"
  echo "  \"batch_size\": $BATCH_SIZE,"
  echo "  \"complex_pct\": $COMPLEX_PCT_FRAC,"
  echo "  \"complex_min_vertices\": $COMPLEX_MIN_VERTICES,"
  echo "  \"complex_max_vertices\": $COMPLEX_MAX_VERTICES,"
  echo "  \"complex_templates\": $COMPLEX_TEMPLATES,"
  echo "  \"complex_count\": ${COMPLEX_N:-0},"
  echo "  \"complex_fallback_count\": ${FALLBACK_N:-0},"
  echo "  \"buffer_count\": ${BUFFER_N:-0},"
  echo "  \"link_mun\": $([[ "$LINK_MUN" == 1 ]] && echo true || echo false),"
  echo "  \"link_mun_count\": ${LINKED_N:-0},"
  echo "  \"car_layers\": $([[ "$CAR_LAYERS" == 1 ]] && echo true || echo false),"
  echo "  \"car_area_consolidada_count\": ${CAR_AC_N:-0},"
  echo "  \"car_vegetacao_nativa_count\": ${CAR_VN_N:-0},"
  echo "  \"car_rio_count\": ${CAR_RIO_N:-0},"
  echo "  \"ms_per_row_estimate\": ${PER_ROW_MS:-0},"
  echo "  \"estimate_sec\": {\"100k\": ${EST_100K:-0}, \"1m\": ${EST_1M:-0}, \"10m\": ${EST_10M:-0}},"
  echo "  \"timings_ms\": {"
  echo "    \"helpers\": ${TIMING_MS[helpers]:-0},"
  echo "    \"truncate\": ${TIMING_MS[truncate]:-0},"
  echo "    \"load\": ${TIMING_MS[load]:-0},"
  echo "    \"link_mun\": ${TIMING_MS[link_mun]:-0},"
  echo "    \"car_layers\": ${TIMING_MS[car_layers]:-0},"
  echo "    \"indexes\": ${TIMING_MS[indexes]:-0},"
  echo "    \"report\": ${TIMING_MS[report]:-0},"
  echo "    \"pais\": ${PAIS_MS:-0},"
  echo "    \"point\": ${POINT_MS:-0},"
  echo "    \"buffer\": ${BUFFER_STAGE_MS:-0},"
  echo "    \"complex\": ${COMPLEX_STAGE_MS:-0}"
  echo "  },"
  echo "  \"git_sha\": \"$GIT_SHA\""
  echo '}'
} >"$MANIFEST"

if [[ "${GUIDED_UI:-0}" == 1 ]]; then
  print_guided_aoi_report
else
  case "$AOI_MODE" in
    create-replace)
      ok "modo Criar/Substituir: ${ROW_COUNT} linhas (pedido ${AOI_COUNT}; buffer=${BUFFER_N}, complex=${COMPLEX_N}, fallback=${FALLBACK_N}; link_mun=${LINK_MUN}, linked=${LINKED_N}; car_layers=${CAR_LAYERS}, consolidada=${CAR_AC_N}, vegetacao=${CAR_VN_N}, rio=${CAR_RIO_N})."
      if (( ROW_COUNT < AOI_COUNT )); then
        info "Warning: $(( AOI_COUNT - ROW_COUNT )) rows skipped (invalid or empty geometry)."
      fi
      ;;
    append)
      ok "modo Acrescentar: +${ROWS_TOUCHED} novos (total ${ROW_COUNT}; seq ${SEQ_START}..${SEQ_END}; link_mun linked=${LINKED_N}; car consolidada=${CAR_AC_N})."
      ;;
    update)
      ok "modo Atualizar: ${ROWS_TOUCHED} imóveis expandidos (+15 m; total ${ROW_COUNT}; link_mun linked=${LINKED_N}; car consolidada=${CAR_AC_N})."
      ;;
  esac
  ok "Manifest: $MANIFEST"
fi