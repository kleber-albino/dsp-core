# Terminal UI helpers for fake-brasil.sh (plain text, no boxes).
FAKE_SOURCE_UI_WIDTH="${FAKE_SOURCE_UI_WIDTH:-62}"

ui_repeat() {
  local char="$1" n="$2"
  printf '%*s' "$n" '' | tr ' ' "$char"
}

ui_fmt_int() {
  awk -v n="${1:-0}" 'BEGIN {
    n = int(n + 0)
    neg = (n < 0)
    if (neg) n = -n
    s = sprintf("%d", n)
    out = ""
    while (length(s) > 3) {
      out = "."substr(s, length(s)-2, 3) out
      s = substr(s, 1, length(s)-3)
    }
    out = s out
    if (neg) out = "-" out
    print out
  }'
}

ui_fmt_duration_short() {
  local seconds="${1%.*}"
  if (( seconds < 60 )); then
    echo "~${seconds} seconds"
  elif (( seconds < 3600 )); then
    echo "~$(( seconds / 60 )) min $(( seconds % 60 )) s"
  else
    echo "~$(( seconds / 3600 )) h $(((seconds % 3600) / 60 )) min"
  fi
}

# Milliseconds for human display (ms, s, min, h, d).
ui_fmt_duration_ms() {
  local ms="${1%.*}"
  ms=$(( ms + 0 ))
  if (( ms < 0 )); then
    ms=0
  fi
  if (( ms < 1000 )); then
    echo "${ms} ms"
    return
  fi
  local sec=$(( ms / 1000 ))
  local rem_ms=$(( ms % 1000 ))
  if (( sec < 60 )); then
    if (( rem_ms == 0 )); then
      echo "${sec} s"
    else
      LC_NUMERIC=C awk -v m="$ms" 'BEGIN { printf "%.1f s", m / 1000.0 }'
    fi
    return
  fi
  if (( sec < 3600 )); then
    echo "$(( sec / 60 )) min $(( sec % 60 )) s"
    return
  fi
  if (( sec < 86400 )); then
    echo "$(( sec / 3600 )) h $(((sec % 3600) / 60)) min"
    return
  fi
  echo "$(( sec / 86400 )) d $(((sec % 86400) / 3600)) h"
}

ui_main_header() {
  local env_name="${1:-dsp-source-fake-brasil}"
  echo "DSP CORE - Simulated data source"
  echo "Brazil | PostgreSQL 16 + PostGIS 3.4"
  echo "Environment: ${env_name}"
  echo ""
}

ui_subheader() {
  local title="$1"
  echo "-- DSP / ${title} --"
  echo ""
}

ui_menu_entry() {
  local num="$1" title="$2" desc="$3"
  echo "  [${num}] ${title}"
  echo "      ${desc}"
  echo ""
}

ui_divider() {
  echo "$(ui_repeat '-' "$FAKE_SOURCE_UI_WIDTH")"
}

ui_read_menu_choice() {
  local var_name="$1" tty="/dev/tty" answer=""
  if [[ -r "$tty" ]]; then
    printf '> Select an option: ' >"$tty"
    IFS= read -r answer <"$tty" || return 1
  else
    printf '> Select an option: '
    IFS= read -r answer || return 1
  fi
  printf -v "$var_name" '%s' "$(ui_trim_answer "$answer")"
}

ui_press_enter() {
  local msg="${1:-Press ENTER to return to the menu.}"
  local _="" tty="/dev/tty"
  echo ""
  if [[ -r "$tty" ]]; then
    IFS= read -r -p "$msg" _ <"$tty" || true
  else
    IFS= read -r -p "$msg" _ || true
  fi
}

ui_log_header() {
  echo "LOG"
  echo ""
}

ui_success_stamp() {
  local msg="$1"
  echo ""
  echo "OK ${msg}"
  echo ""
}

ui_result_table2() {
  local label1="$1" val1="$2" label2="$3" val2="$4"
  echo "  RESULT"
  ui_divider | sed 's/^/  /'
  printf "  %s  %s\n" "$label1" "$val1"
  printf "  %s  %s\n" "$label2" "$val2"
  ui_divider | sed 's/^/  /'
}

ui_result_table3() {
  echo "  RESULT"
  ui_divider | sed 's/^/  /'
  printf "  Countries  %s\n" "$1"
  printf "  Federative units  %s\n" "$2"
  printf "  Municipalities  %s\n" "$3"
  ui_divider | sed 's/^/  /'
}

ui_section_open() {
  local num="$1" title="$2"
  echo "  ${num} - ${title}"
}

ui_section_hint() {
  printf '      %s\n' "$1"
}

ui_trim_answer() {
  local v="${1//$'\r'/}"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

# Read from the real terminal (prompt and input on /dev/tty).
ui_read_tty() {
  local var_name="$1" prompt="$2" default="${3-}"
  # Distinct internal name: printf -v "$var_name" must not clash with a caller local (e.g. answer).
  local _ui_line="" tty="/dev/tty"
  if [[ -r "$tty" ]]; then
    if [[ -n "$default" ]]; then
      printf '  > %s [%s]: ' "$prompt" "$default" >"$tty"
      IFS= read -r _ui_line <"$tty" || return 1
      _ui_line="$(ui_trim_answer "$_ui_line")"
      printf -v "$var_name" '%s' "${_ui_line:-$default}"
    else
      printf '  > %s: ' "$prompt" >"$tty"
      IFS= read -r _ui_line <"$tty" || return 1
      printf -v "$var_name" '%s' "$(ui_trim_answer "$_ui_line")"
    fi
  else
    if [[ -n "$default" ]]; then
      IFS= read -r -p "  > ${prompt} [${default}]: " _ui_line || return 1
      _ui_line="$(ui_trim_answer "$_ui_line")"
      printf -v "$var_name" '%s' "${_ui_line:-$default}"
    else
      IFS= read -r -p "  > ${prompt}: " _ui_line || return 1
      printf -v "$var_name" '%s' "$(ui_trim_answer "$_ui_line")"
    fi
  fi
}

ui_yes_no_default_s() {
  ui_yes_no "$1" s
}

ui_yes_no_default_n() {
  ui_yes_no "$1" n
}

# ENTER accepts the default: s/y = yes, n = no.
ui_yes_no() {
  local prompt="$1" default="${2:-s}" answer="" tty="/dev/tty" hint
  case "$default" in
    s|S) hint="[Y/n]" ;;
    *) hint="[y/N]"; default=n ;;
  esac
  while true; do
    if [[ -r "$tty" ]]; then
      printf '  > %s? %s: ' "$prompt" "$hint" >"$tty"
      IFS= read -r answer <"$tty" || return 1
    else
      IFS= read -r -p "  > ${prompt}? ${hint}: " answer || return 1
    fi
    answer="$(ui_trim_answer "$answer")"
    if [[ -z "$answer" ]]; then
      [[ "$default" == s ]] && return 0
      return 1
    fi
    case "$answer" in
      s|S|y|Y|sim|yes) return 0 ;;
      n|N|nao|não|no) return 1 ;;
      *) echo "  Answer Y or n." ;;
    esac
  done
}

ui_summary_line() {
  printf "  %s: %s\n" "$1" "$2"
}

# Fake-source credentials and JDBC (lab). Uses fake-source-env.sh variables.
ui_print_jdbc_info() {
  local state="absent"
  if docker ps --format '{{.Names}}' | grep -qx "${CONTAINER_NAME:-}"; then
    state="running"
  elif docker ps -a --format '{{.Names}}' | grep -qx "${CONTAINER_NAME:-}"; then
    state="stopped"
  fi
  echo "  CONNECTION"
  ui_divider
  ui_summary_line "Container" "${CONTAINER_NAME} (${state})"
  ui_summary_line "Database" "${DB_NAME}"
  ui_summary_line "User" "${DB_USER}"
  ui_summary_line "Password" "${DB_PASSWORD}"
  ui_summary_line "Host port" "${HOST_PORT}"
  ui_summary_line "JDBC on the host" "jdbc:postgresql://localhost:${HOST_PORT}/${DB_NAME}"
  ui_summary_line "JDBC on the Docker network" "jdbc:postgresql://${CONTAINER_NAME}:5432/${DB_NAME}"
  ui_summary_line "psql" "docker exec -it ${CONTAINER_NAME} psql -U ${DB_USER} -d ${DB_NAME}"
  echo ""
}

ui_bar_line() {
  local label="$1" count="$2" total="$3" width="${4:-28}"
  local pct=0
  if (( total > 0 )); then
    pct=$(( count * 100 / total ))
  fi
  local filled=$(( pct * width / 100 ))
  local empty=$(( width - filled ))
  local bar
  bar="$(printf '%*s' "$filled" '' | tr ' ' '#')$(printf '%*s' "$empty" '' | tr ' ' '.')"
  printf "  %-10s %s  %5d  %4d%%\n" "$label" "$bar" "$count" "$pct"
}

ui_kv_line() {
  printf "  %s: %s\n" "$1" "$2"
}

ui_timing_line() {
  local label="$1" ms="$2"
  ui_kv_line "$label" "$(ui_fmt_duration_ms "$ms")"
}