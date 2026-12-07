#!/usr/bin/env bash
# Clone territorial tables from the main fake source into a second container,
# regenerate geo.limite_imovel, and compare a digest with the main instance.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
COMPOSE_DIR="$CORE_DIR/config/db/fake-source"
# shellcheck source=lib/fake-source-env.sh
source "$SCRIPT_DIR/lib/fake-source-env.sh"

MAIN_CONTAINER="dsp-source-fake-brasil"
REPRO_CONTAINER="dsp-source-fake-brasil-repro"
REPRO_PORT="${FAKE_BRASIL_SOURCE_REPRO_HOST_PORT:-20660}"
AOI_COUNT="${1:-15000}"
SEED="${FAKE_SOURCE_SEED:-112233}"
DUMP_DIR="$CACHE_DIR/repro-check"
MAIN_FINGERPRINT="$DUMP_DIR/main-limite_imovel.fingerprint"
REPRO_FINGERPRINT="$DUMP_DIR/repro-limite_imovel.fingerprint"

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }
bad() { echo "[DIFF] $*" >&2; }

fingerprint_sql() {
  cat <<'SQL'
SELECT md5(
    string_agg(row_digest, '' ORDER BY cd_imovel)
) AS fingerprint
FROM (
    SELECT
        cd_imovel,
        md5(
            cd_imovel || '|' || cd_mun || '|'
            || coalesce(nm_imovel, '') || '|'
            || status || '|'
            || encode(ST_AsBinary(geom), 'hex') || '|'
            || dt_criacao::text || '|'
            || coalesce(dt_atualizacao::text, '')
        ) AS row_digest
    FROM geo.limite_imovel
) AS rows;
SQL
}

fingerprint_for() {
  local container="$1"
  docker exec "$container" psql -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" -t -A -c "$(fingerprint_sql)"
}

wait_repro() {
  local attempt reg
  for attempt in $(seq 1 90); do
    if docker exec "$REPRO_CONTAINER" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
      reg="$(docker exec "$REPRO_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -t -A -c \
        "SELECT to_regclass('geo.limite_imovel')::text")"
      if [[ -n "$reg" && "$reg" != "" ]]; then
        return 0
      fi
    fi
    sleep 2
  done
  fail "Timeout waiting for $REPRO_CONTAINER (init SQL)"
}

[[ "$AOI_COUNT" =~ ^[0-9]+$ ]] && (( AOI_COUNT > 0 )) || fail "Usage: $(basename "$0") [count]"

docker ps --format '{{.Names}}' | grep -qx "$MAIN_CONTAINER" \
  || fail "$MAIN_CONTAINER is not running."

MAIN_ROWS="$(docker exec "$MAIN_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -t -A -c \
  "SELECT count(*)::text FROM geo.limite_imovel")"
if [[ "$MAIN_ROWS" != "$AOI_COUNT" ]]; then
  fail "Main container has $MAIN_ROWS rows in geo.limite_imovel; expected $AOI_COUNT for comparison."
fi

mkdir -p "$DUMP_DIR"

info "Fingerprint on $MAIN_CONTAINER ($MAIN_ROWS rows, seed=$SEED)..."
fingerprint_for "$MAIN_CONTAINER" >"$MAIN_FINGERPRINT"
ok "Main fingerprint: $(cat "$MAIN_FINGERPRINT")"

info "Starting repro container ($REPRO_CONTAINER, port $REPRO_PORT)..."
docker compose -f "$COMPOSE_DIR/docker-compose.repro.yml" up -d
wait_repro

TERRITORIO_DUMP="$DUMP_DIR/territorio-main.dump"
info "Clone territorial data (geo.pais/unidade_federativa/municipio) from main → repro..."
docker exec "$MAIN_CONTAINER" pg_dump -U "$DB_USER" -d "$DB_NAME" \
  -t geo.pais -t geo.unidade_federativa -t geo.municipio -Fc \
  >"$TERRITORIO_DUMP"

docker exec -i "$REPRO_CONTAINER" pg_restore -U "$DB_USER" -d "$DB_NAME" \
  --clean --if-exists <"$TERRITORIO_DUMP"

info "Regenerate AOI on repro: count=$AOI_COUNT seed=$SEED (modo Criar/Substituir)..."
FAKE_SOURCE_CONTAINER="$REPRO_CONTAINER" \
FAKE_BRASIL_SOURCE_HOST_PORT="$REPRO_PORT" \
FAKE_SOURCE_SEED="$SEED" \
"$SCRIPT_DIR/generate-fake-aoi.sh" --mode create-replace --count "$AOI_COUNT"

info "Fingerprint on $REPRO_CONTAINER..."
fingerprint_for "$REPRO_CONTAINER" >"$REPRO_FINGERPRINT"
ok "Repro fingerprint: $(cat "$REPRO_FINGERPRINT")"

MAIN_FP="$(cat "$MAIN_FINGERPRINT")"
REPRO_FP="$(cat "$REPRO_FINGERPRINT")"

if [[ "$MAIN_FP" == "$REPRO_FP" ]]; then
  ok "Reproducible: digests match ($MAIN_FP)."
  exit 0
fi

bad "Digests differ."
bad "  main:  $MAIN_FP  ($DUMP_DIR/main-limite_imovel.fingerprint)"
bad "  repro: $REPRO_FP  ($DUMP_DIR/repro-limite_imovel.fingerprint)"

MAIN_KEYS="$DUMP_DIR/main.cd_imovel.txt"
REPRO_KEYS="$DUMP_DIR/repro.cd_imovel.txt"
docker exec "$MAIN_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -t -A \
  -c "SELECT cd_imovel FROM geo.limite_imovel ORDER BY 1" >"$MAIN_KEYS"
docker exec "$REPRO_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -t -A \
  -c "SELECT cd_imovel FROM geo.limite_imovel ORDER BY 1" >"$REPRO_KEYS"
info "Key lists: $MAIN_KEYS vs $REPRO_KEYS (diff -u if needed)."

exit 1