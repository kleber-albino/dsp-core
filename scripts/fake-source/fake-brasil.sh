#!/usr/bin/env bash
# Single entry point for the fake Brasil JDBC source: interactive menu and shortcuts.
# Task scripts live in bin/ (direct use from CI or automation).
set -euo pipefail

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"
# shellcheck source=lib/fake-source-ui.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-ui.sh"

export FAKE_SOURCE_UI=1
MENU_BIN="$FAKE_SOURCE_BIN_DIR"

warn() { echo "[WARN] $*" >&2; }

ui_hint() {
  echo "  $1"
}

status_count_line() {
  local label="$1" n="${2:-?}"
  if [[ "$n" =~ ^[0-9]+$ ]]; then
    printf "  %-42s %10s\n" "$label" "$(ui_fmt_int "$n")"
  else
    printf "  %-42s %10s\n" "$label" "$n"
  fi
}

show_status() {
  local state ready=0 row pais uf mun aoi linked ac vn rio defects rest
  ui_subheader "Check status"
  if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    state="running"
  elif docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    state="stopped"
  else
    state="absent"
  fi
  ui_summary_line "Container" "${CONTAINER_NAME} (${state})"
  ui_summary_line "JDBC on the host" "jdbc:postgresql://localhost:${HOST_PORT}/${DB_NAME}"
  ui_summary_line "JDBC on the Docker network" "jdbc:postgresql://${CONTAINER_NAME}:5432/${DB_NAME}"
  ui_summary_line "User" "${DB_USER}"
  echo ""
  if [[ "$state" != running ]]; then
    echo "  Postgres is not up. Use [1] Initialize environment."
    echo ""
    return 0
  fi
  if docker exec "$CONTAINER_NAME" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
    ready=1
  fi
  if [[ "$ready" != 1 ]]; then
    echo "  The container is up, but the database is not accepting connections yet."
    echo ""
    return 0
  fi
  # query_to_xml avoids a parse error when the relation does not exist yet
  # (defect_apply_log is created only when defects are injected). A direct FROM
  # fails at planning time, even in the ELSE branch of a CASE.
  row="$(
    psql_exec -t -A -c "
WITH rels(ord, qualified, sql) AS (
  VALUES
    (1, 'geo.pais', 'SELECT count(*)::bigint AS c FROM geo.pais'),
    (2, 'geo.unidade_federativa', 'SELECT count(*)::bigint AS c FROM geo.unidade_federativa'),
    (3, 'geo.municipio', 'SELECT count(*)::bigint AS c FROM geo.municipio'),
    (4, 'geo.limite_imovel', 'SELECT count(*)::bigint AS c FROM geo.limite_imovel'),
    (5, 'geo.limite_imovel', \$\$SELECT count(*)::bigint AS c FROM geo.limite_imovel i JOIN geo.municipio m ON m.cd_mun = i.cd_mun\$\$),
    (6, 'geo.area_consolidada', 'SELECT count(*)::bigint AS c FROM geo.area_consolidada'),
    (7, 'geo.vegetacao_nativa', 'SELECT count(*)::bigint AS c FROM geo.vegetacao_nativa'),
    (8, 'geo.rio', 'SELECT count(*)::bigint AS c FROM geo.rio'),
    (9, 'geo_sample.defect_apply_log', 'SELECT count(*)::bigint AS c FROM geo_sample.defect_apply_log')
)
SELECT string_agg(
  CASE
    WHEN to_regclass(qualified) IS NULL
      OR (ord = 5 AND to_regclass('geo.municipio') IS NULL) THEN '0'
    ELSE (xpath('//c/text()', query_to_xml(sql, false, true, '')))[1]::text
  END,
  '|' ORDER BY ord
)
FROM rels
" 2>/dev/null || true
  )"
  row="${row//$'\r'/}"
  if [[ -z "$row" ]]; then
    echo "  Could not read the tables. Run [1] Initialize environment."
    echo ""
    return 0
  fi
  IFS='|' read -r pais uf mun aoi linked ac vn rio defects rest <<<"$row"
  ui_divider
  echo "  Territorial meshes"
  status_count_line "Countries" "$pais"
  status_count_line "Federative units" "$uf"
  status_count_line "Municipalities" "$mun"
  echo ""
  echo "  Properties (AOI)"
  status_count_line "Total" "$aoi"
  status_count_line "With an IBGE municipality" "$linked"
  echo ""
  echo "  Environmental features"
  status_count_line "Consolidated area" "$ac"
  status_count_line "Native vegetation" "$vn"
  status_count_line "River" "$rio"
  echo ""
  echo "  Defects"
  status_count_line "Log rows" "$defects"
  ui_divider
  if [[ "${mun:-0}" == 0 ]]; then
    echo ""
    echo "  No meshes. Use [1] Initialize environment."
  elif [[ "${aoi:-0}" == 0 ]]; then
    echo ""
    echo "  No properties. Use [2] Manage properties (AOI)."
  fi
  echo ""
}

run_init() {
  ui_subheader "Initialize environment"
  ui_log_header
  "$MENU_BIN/generate-fake-source.sh"
}

aoi_menu() {
  "$MENU_BIN/generate-fake-aoi.sh" --guided
}

inject_menu() {
  local answer seed profile_desc profile default_cases cases_hint
  ui_subheader "Inject defects"
  echo "  Applies invalid or inconsistent data to the JDBC source (lab)."
  echo "  Use it after a clean AOI load."
  echo ""
  echo "  Available profiles:"
  echo ""
  echo "  [1] smoke-aoi"
  echo "      Sampled properties (seed; count is the next question): a mix of"
  echo "      2 with no geometry, 1 empty polygon, 1 invalid geometry (bowtie),"
  echo "      1 missing municipality (9999999), and 1 inverted date — same ratio."
  echo ""
  echo "  [2] smoke-car"
  echo "      Requires features from the AOI load: an orphan feature with no parent,"
  echo "      native vegetation removed from one property, and consolidated area"
  echo "      shifted outside the boundary."
  echo ""
  echo "  [3] smoke-territory"
  echo "      One municipality with at least 3 properties gets invalid geometry (bowtie)."
  echo "      To undo it, reinitialize the environment (IBGE meshes), not only the AOI."
  echo ""
  echo "  [4] demo-misto"
  echo "      Runs smoke-aoi, smoke-car, and smoke-territory in one pass."
  echo ""
  ui_read_tty answer "Profile" "1" || return 0
  case "${answer:-1}" in
    1)
      profile=smoke-aoi
      profile_desc="smoke-aoi — bad geometry, municipality, or date on sampled properties"
      default_cases=6
      cases_hint="Properties affected (profile default: 6)."
      ;;
    2)
      profile=smoke-car
      profile_desc="smoke-car — inconsistent CAR features"
      default_cases=3
      cases_hint="CAR cases (default: 3 — orphan, vegetation, outside the boundary)."
      ;;
    3)
      profile=smoke-territory
      profile_desc="smoke-territory — municipalities with invalid geometry"
      default_cases=1
      cases_hint="Municipalities affected (default: 1; each needs at least 3 properties)."
      ;;
    4)
      profile=demo-misto
      profile_desc="demo-misto — every defect from the profiles above"
      default_cases=10
      cases_hint="Cases added together in the mix (default: 10)."
      ;;
    *) warn "Invalid profile."; return 1 ;;
  esac
  echo ""
  echo "  Selected: ${profile_desc}"
  echo "  ${cases_hint}"
  echo "  The split across defect types keeps the profile ratio."
  echo ""
  while true; do
    ui_read_tty answer "Number of cases" "$default_cases" || return 0
    if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer > 0 )); then
      break
    fi
    echo "  Enter an integer greater than zero."
  done
  echo ""
  echo "  The same seed and profile produce the same rows in the manifest (defect_apply_log)."
  echo ""
  ui_read_tty seed "Seed" "${FAKE_SOURCE_SEED}" || return 0
  ui_log_header
  "$MENU_BIN/inject-fake-defects.sh" --profile "$profile" --seed "$seed" --cases "$answer"
}

adopter_config_menu() {
  "$MENU_BIN/generate-fake-adopter-config.sh" --guided
}

teardown_menu() {
  local answer
  ui_subheader "Manage infrastructure"
  echo "  [1] Stop container (keep the Postgres volume)"
  echo "  [2] Stop and delete the volume (empty database)"
  echo "  [0] Back"
  echo ""
  while true; do
    if ! ui_read_tty answer "Choice (0=back, 1 or 2)" ""; then
      warn "Input cancelled."
      return 0
    fi
    case "$answer" in
      0) return 0 ;;
      1|2) break ;;
      "") echo "  Enter 0, 1, or 2." ;;
      *) echo "  Invalid option: ${answer}" ;;
    esac
  done
  case "$answer" in
    1)
      echo ""
      echo "  The container will stop; data in the Postgres volume stays."
      ;;
    2)
      echo ""
      echo "  The Postgres volume will be deleted; run menu option 1 to recreate the database."
      ;;
  esac
  if ! ui_yes_no_default_s "Confirm"; then
    echo "  Cancelled."
    return 0
  fi
  ui_log_header
  if [[ "$answer" == 2 ]]; then
    if ! "$MENU_BIN/teardown-fake-source.sh" --volumes --yes; then
      warn "Failed to stop the environment (see LOG above). The container may already be stopped."
      return 1
    fi
  else
    if ! "$MENU_BIN/teardown-fake-source.sh" --yes; then
      warn "Failed to stop the environment (see LOG above)."
      return 1
    fi
  fi
}

usage_cli() {
  cat <<EOF
Usage: $(basename "$0")              interactive menu (default)
       $(basename "$0") status       container status and row counts
       $(basename "$0") malhas       download IBGE meshes and start Postgres
       $(basename "$0") down         stop containers (see bin/teardown-fake-source.sh --help)
       $(basename "$0") adopter-config  write config/adopter/adopter-config.yaml
       $(basename "$0") help         this help

Automation: use the scripts in $MENU_BIN/ (flags are documented in config/db/fake-source/README.md).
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
    adopter-config|adopter)
      shift
      exec "$MENU_BIN/generate-fake-adopter-config.sh" "$@"
      ;;
    help|-h|--help) usage_cli; exit 0 ;;
    "") ;;
    *) fail "Unknown command: $1. Run with no arguments for the menu, or: help" ;;
  esac
}

main_menu() {
  [[ -t 0 ]] || fail "The interactive menu requires a TTY. Use: $0 help, or call bin/*.sh directly."
  while true; do
    ui_main_header "$CONTAINER_NAME"
    ui_menu_entry 1 "Initialize environment" \
      "Docker, PostgreSQL, and IBGE territorial meshes"
    ui_menu_entry 2 "Manage properties (AOI)" \
      "Create, append, or update rows"
    ui_menu_entry 3 "Inject defects" \
      "Apply test profiles to the data"
    ui_menu_entry 4 "Check status" \
      "Container, JDBC, meshes, properties, features, and defects"
    ui_menu_entry 5 "Manage infrastructure" \
      "Stop the environment or remove data"
    ui_menu_entry 6 "Generate DSP configuration" \
      "adopter-config.yaml (JDBC, municipalities, environmental features)"
    echo "  [0] Exit"
    echo ""
    ui_divider
    local choice
    if ! ui_read_menu_choice choice; then
      echo ""
      exit 0
    fi
    echo ""
    # Submenus may fail (docker, validation); do not exit the terminal shell.
    set +e
    case "$choice" in
      1) run_init; ui_press_enter ;;
      2) aoi_menu; ui_press_enter ;;
      3) inject_menu; ui_press_enter ;;
      4) show_status; ui_press_enter ;;
      5) teardown_menu; ui_press_enter ;;
      6) adopter_config_menu; ui_press_enter ;;
      0|q|Q) set -e; echo "Goodbye."; exit 0 ;;
      *) warn "Invalid option."; ui_press_enter "Press ENTER to continue..." ;;
    esac
    set -e
  done
}

if [[ $# -gt 0 ]]; then
  run_cli "$@"
else
  main_menu
fi