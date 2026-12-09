# Shared environment for fake-source scripts (source from other .sh files).
FAKE_SOURCE_SEED="${FAKE_SOURCE_SEED:-112233}"

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAKE_SOURCE_ROOT="$(cd "$_LIB_DIR/.." && pwd)"
FAKE_SOURCE_BIN_DIR="$FAKE_SOURCE_ROOT/bin"
FAKE_SOURCE_DATA_DIR="$FAKE_SOURCE_ROOT/data"
FAKE_SOURCE_SQL_DIR="$FAKE_SOURCE_ROOT/sql"
CORE_DIR="$(cd "$FAKE_SOURCE_ROOT/../.." && pwd)"
COMPOSE_DIR="$CORE_DIR/config/db/fake-source"
CACHE_DIR="$COMPOSE_DIR/cache"

DB_NAME="${FAKE_BRASIL_SOURCE_DB:-fake_brasil_source}"
DB_USER="${FAKE_BRASIL_SOURCE_USER:-fake_brasil}"
DB_PASSWORD="${FAKE_BRASIL_SOURCE_PASSWORD:-fake_brasil}"
HOST_PORT="${FAKE_BRASIL_SOURCE_HOST_PORT:-20659}"
CONTAINER_NAME="${FAKE_SOURCE_CONTAINER:-dsp-source-fake-brasil}"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

psql_exec() {
  docker exec -i "$CONTAINER_NAME" \
    psql -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" "$@"
}

pg_connection_string() {
  printf 'PG:host=127.0.0.1 port=%s dbname=%s user=%s password=%s' \
    "$HOST_PORT" "$DB_NAME" "$DB_USER" "$DB_PASSWORD"
}

pg_setseed_fraction() {
  local seed="$1"
  LC_NUMERIC=C awk -v s="$seed" 'BEGIN { printf "%.12f", (s % 999983) / 999983.0 }'
}

ensure_fake_source_postgres() {
  if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    fail "Container $CONTAINER_NAME is not running. Use the menu: Initialize environment (option 1)."
  fi
  if ! docker exec "$CONTAINER_NAME" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
    fail "Postgres on $CONTAINER_NAME is not ready."
  fi
}

cache_bind_path() {
  local path="$1"
  if [[ "$path" != "$CACHE_DIR"/* ]]; then
    echo "$path"
    return
  fi
  echo "/data/${path#"$CACHE_DIR"/}"
}

run_ogr2ogr_rw() {
  local -a args=("$@")
  local idx
  for idx in "${!args[@]}"; do
    if [[ "${args[$idx]}" == "$CACHE_DIR"/* ]]; then
      args[$idx]="$(cache_bind_path "${args[$idx]}")"
    fi
  done
  if command -v ogr2ogr >/dev/null 2>&1; then
    ogr2ogr "${args[@]}"
    return
  fi
  docker run --rm --network host \
    -v "$CACHE_DIR:/data" \
    ghcr.io/osgeo/gdal:alpine-small-latest \
    ogr2ogr "${args[@]}"
}