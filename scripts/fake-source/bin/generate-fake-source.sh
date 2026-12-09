#!/usr/bin/env bash
# Downloads IBGE 2025 municipality mesh, builds geo.pais / unidade_federativa / municipio,
# and starts dsp-source-fake-brasil Postgres on dsp_network.
set -euo pipefail

readonly ZIP_URL="https://geoftp.ibge.gov.br/organizacao_do_territorio/malhas_territoriais/malhas_municipais/municipio_2025/Brasil/BR_Municipios_2025.zip"
readonly ZIP_NAME="BR_Municipios_2025.zip"
readonly SRID="4674"

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"
if [[ "${FAKE_SOURCE_UI:-0}" == 1 ]]; then
  # shellcheck source=../lib/fake-source-ui.sh
  source "$FAKE_SOURCE_ROOT/lib/fake-source-ui.sh"
fi

DB_NAME="${FAKE_BRASIL_SOURCE_DB:-fake_brasil_source}"
DB_USER="${FAKE_BRASIL_SOURCE_USER:-fake_brasil}"
DB_PASSWORD="${FAKE_BRASIL_SOURCE_PASSWORD:-fake_brasil}"
HOST_PORT="${FAKE_BRASIL_SOURCE_HOST_PORT:-20659}"
CONTAINER_NAME="dsp-source-fake-brasil"

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'

info() {
  if [[ "${FAKE_SOURCE_UI:-0}" == 1 ]]; then
    echo "  $*"
  else
    echo -e "${BLUE}[INFO]${NC} $*"
  fi
}
ok() {
  if [[ "${FAKE_SOURCE_UI:-0}" == 1 ]]; then
    :
  else
    echo -e "${GREEN}[OK]${NC} $*"
  fi
}
fail() { echo -e "${RED}[ERRO]${NC} $*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Comando obrigatório ausente: $1"
}

cache_bind_path() {
  local path="$1"
  if [[ "$path" != "$CACHE_DIR"/* ]]; then
    echo "$path"
    return
  fi
  echo "/data/${path#"$CACHE_DIR"/}"
}

run_ogr2ogr() {
  if command -v ogr2ogr >/dev/null 2>&1; then
    ogr2ogr "$@"
    return
  fi
  info "ogr2ogr local não encontrado; usando imagem osgeo/gdal."
  local -a args=("$@")
  local idx
  for idx in "${!args[@]}"; do
    if [[ "${args[$idx]}" == "$CACHE_DIR"/* ]]; then
      args[$idx]="$(cache_bind_path "${args[$idx]}")"
    fi
  done
  docker run --rm --network host \
    -v "$CACHE_DIR:/data:ro" \
    ghcr.io/osgeo/gdal:alpine-small-latest \
    ogr2ogr "${args[@]}"
}

run_ogrinfo() {
  local shp="$1"
  shift
  local container_shp
  container_shp="$(cache_bind_path "$shp")"
  local -a args=("$@")
  if command -v ogrinfo >/dev/null 2>&1; then
    ogrinfo "$shp" "${args[@]}"
    return
  fi
  for idx in "${!args[@]}"; do
    if [[ "${args[$idx]}" == "$CACHE_DIR"/* ]]; then
      args[$idx]="$(cache_bind_path "${args[$idx]}")"
    fi
  done
  docker run --rm \
    -v "$CACHE_DIR:/data:ro" \
    ghcr.io/osgeo/gdal:alpine-small-latest \
    ogrinfo "$container_shp" "${args[@]}"
}

psql_exec() {
  docker exec -i "$CONTAINER_NAME" \
    psql -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" "$@"
}

wait_for_postgres() {
  local attempt
  for attempt in $(seq 1 60); do
    if docker exec "$CONTAINER_NAME" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then
      ok "Postgres pronto."
      return
    fi
    sleep 2
  done
  fail "Timeout aguardando Postgres em $CONTAINER_NAME."
}

find_shapefile() {
  local root="$1"
  local shp
  shp="$(find "$root" -type f -name '*.shp' | head -n 1)"
  [[ -n "$shp" ]] || fail "Nenhum .shp encontrado em $root"
  echo "$shp"
}

layer_name_from_shp() {
  local shp="$1"
  basename "$shp" .shp
}

pick_field() {
  local shp="$1"
  local layer="$2"
  shift 2
  local fields
  fields="$(
    run_ogrinfo "$shp" "$layer" -so | awk -F: '
      /^[A-Z][A-Z0-9_]*:[[:space:]]+(String|Integer|Real|Integer64|Date|DateTime)/ {
        gsub(/^[ \t]+/, "", $1)
        print tolower($1)
      }
    '
  )"
  local candidate
  for candidate in "$@"; do
    local lower="${candidate,,}"
    if echo "$fields" | grep -qx "$lower"; then
      echo "$candidate"
      return 0
    fi
  done
  fail "Não foi possível localizar coluna entre: $* (shapefile: $shp)"
}

main() {
  require_cmd docker
  require_cmd curl
  require_cmd unzip

  mkdir -p "$CACHE_DIR"

  if ! docker network inspect dsp_network >/dev/null 2>&1; then
    info "Rede dsp_network ausente; criando."
    docker network create dsp_network
  fi

  info "Build e subida do compose fake-source (pode levar alguns minutos)..."
  if [[ "${FAKE_SOURCE_UI:-0}" == 1 ]]; then
    docker compose -f "$COMPOSE_DIR/docker-compose.yml" build --progress=plain
  else
    docker compose -f "$COMPOSE_DIR/docker-compose.yml" build
  fi
  docker compose -f "$COMPOSE_DIR/docker-compose.yml" up -d

  wait_for_postgres

  local zip_path="$CACHE_DIR/$ZIP_NAME"
  if [[ ! -f "$zip_path" ]]; then
    info "Baixando $ZIP_URL ..."
    curl -fL --retry 3 --retry-delay 2 -o "$zip_path" "$ZIP_URL"
    ok "Download concluído."
  else
    info "ZIP já em cache: $zip_path"
  fi

  local extract_dir="$CACHE_DIR/extracted"
  rm -rf "$extract_dir"
  mkdir -p "$extract_dir"
  unzip -q -o "$zip_path" -d "$extract_dir"

  local shp
  shp="$(find_shapefile "$extract_dir")"
  info "Shapefile: $shp"

  local layer
  layer="$(layer_name_from_shp "$shp")"

  local fld_mun fld_nm fld_sigla fld_nm_uf
  fld_mun="$(pick_field "$shp" "$layer" CD_MUN cd_mun Cd_Mun)"
  fld_nm="$(pick_field "$shp" "$layer" NM_MUN nm_mun Nm_Mun)"
  fld_sigla="$(pick_field "$shp" "$layer" SIGLA_UF sigla_uf Sigla_Uf)"
  fld_nm_uf="$(pick_field "$shp" "$layer" NM_UF nm_uf Nm_Uf)"
  fld_mun_lc="${fld_mun,,}"
  fld_nm_lc="${fld_nm,,}"
  fld_sigla_lc="${fld_sigla,,}"
  fld_nm_uf_lc="${fld_nm_uf,,}"

  local pg_conn="PG:host=127.0.0.1 port=$HOST_PORT dbname=$DB_NAME user=$DB_USER password=$DB_PASSWORD"
  local shp_ogr="$shp"
  if ! command -v ogr2ogr >/dev/null 2>&1; then
    shp_ogr="$(cache_bind_path "$shp")"
  fi

  info "Importando staging (EPSG:$SRID)..."
  run_ogr2ogr -overwrite -f PostgreSQL "$pg_conn" "$shp_ogr" \
    -nln geo._staging_municipio \
    -nlt PROMOTE_TO_MULTI \
    -t_srs "EPSG:$SRID" \
    -lco GEOMETRY_NAME=geom

  info "Montando geo.municipio, geo.unidade_federativa e geo.pais..."
  psql_exec <<SQL
DO \$\$
BEGIN
  IF to_regclass('geo._staging_municipio') IS NULL THEN
    RAISE EXCEPTION 'Tabela geo._staging_municipio não encontrada após ogr2ogr';
  END IF;
END \$\$;

DROP TABLE IF EXISTS geo.municipio CASCADE;
DROP TABLE IF EXISTS geo.unidade_federativa CASCADE;
DROP TABLE IF EXISTS geo.pais CASCADE;

CREATE TABLE geo.municipio AS
SELECT
  LPAD(TRIM(CAST(${fld_mun_lc} AS TEXT)), 7, '0') AS cd_mun,
  TRIM(CAST(${fld_nm_lc} AS TEXT)) AS nm_mun,
  UPPER(TRIM(CAST(${fld_sigla_lc} AS TEXT))) AS sigla_uf,
  TRIM(CAST(${fld_nm_uf_lc} AS TEXT)) AS nm_uf,
  ST_SetSRID(ST_Multi(geom), 4674)::geometry(MultiPolygon, 4674) AS geom,
  NOW() AS dt_criacao,
  NOW() AS dt_atualizacao
FROM geo._staging_municipio
WHERE ${fld_mun_lc} IS NOT NULL
  AND ${fld_sigla_lc} IS NOT NULL
  AND TRIM(CAST(${fld_sigla_lc} AS TEXT)) <> ''
  AND geom IS NOT NULL
  AND NOT ST_IsEmpty(geom);

ALTER TABLE geo.municipio ADD PRIMARY KEY (cd_mun);
CREATE INDEX municipio_geom_gix ON geo.municipio USING GIST (geom);
CREATE INDEX municipio_sigla_uf_idx ON geo.municipio (sigla_uf);

CREATE TABLE geo.unidade_federativa AS
SELECT
  m.sigla_uf,
  MAX(m.nm_uf) AS nm_uf,
  'BR'::varchar(2) AS cd_pais,
  ST_SetSRID(
    ST_Multi(ST_Union(m.geom)),
    4674
  )::geometry(MultiPolygon, 4674) AS geom,
  NOW() AS dt_criacao,
  NOW() AS dt_atualizacao
FROM geo.municipio m
GROUP BY m.sigla_uf;

DROP TABLE geo._staging_municipio;

ALTER TABLE geo.municipio DROP COLUMN IF EXISTS nm_uf;

ALTER TABLE geo.unidade_federativa ADD PRIMARY KEY (sigla_uf);
CREATE INDEX uf_geom_gix ON geo.unidade_federativa USING GIST (geom);
CREATE INDEX uf_cd_pais_idx ON geo.unidade_federativa (cd_pais);

CREATE TABLE geo.pais AS
SELECT
  'BR'::varchar(2) AS cd_pais,
  'Brasil'::text AS nm_pais,
  ST_SetSRID(
    ST_Multi(ST_Union(geom)),
    4674
  )::geometry(MultiPolygon, 4674) AS geom,
  NOW() AS dt_criacao,
  NOW() AS dt_atualizacao
FROM geo.municipio;

ALTER TABLE geo.pais ADD PRIMARY KEY (cd_pais);
CREATE INDEX pais_geom_gix ON geo.pais USING GIST (geom);
SQL

  if [[ "${FAKE_SOURCE_UI:-0}" == 1 ]]; then
    local n_pais n_uf n_mun
    n_pais="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.pais")"
    n_uf="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.unidade_federativa")"
    n_mun="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.municipio")"
    echo ""
    ui_result_table3 "$(ui_fmt_int "$n_pais")" "$(ui_fmt_int "$n_uf")" "$(ui_fmt_int "$n_mun")"
    echo ""
    ui_success_stamp "Environment initialized successfully!"
  else
    ok "Malhas carregadas."
    echo ""
    info "JDBC (host): jdbc:postgresql://localhost:${HOST_PORT}/${DB_NAME}"
    info "JDBC (rede dsp): jdbc:postgresql://${CONTAINER_NAME}:5432/${DB_NAME}"
    info "User/password: ${DB_USER} / ${DB_PASSWORD}"
  fi
}

main "$@"