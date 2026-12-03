#!/usr/bin/env bash
# Phase A: N samples × 10 geometry methods in geo_sample.features (+ optional GeoJSON export).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_DIR="$SCRIPT_DIR/sql/geom"
# shellcheck source=lib/fake-source-env.sh
source "$SCRIPT_DIR/lib/fake-source-env.sh"

SAMPLE_COUNT="${FAKE_GEOM_SAMPLE_COUNT:-1000}"
SETSEED_FRAC="$(pg_setseed_fraction "$FAKE_SOURCE_SEED")"
OUT_ROOT="$CACHE_DIR/geom-samples"
MANIFEST="$OUT_ROOT/manifest.json"
EXPORT_GEOJSON="${FAKE_GEOM_EXPORT_GEOJSON:-1}"

METHODS=(
  buffer
  corridor
  convex_hull
  ellipse
  grid_jitter
  interior
  quadtree
  boundary_strip
  micro_union
  poisson_grid
)

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [--count N] [--seed S] [--no-geojson]

Populates geo_sample.picks and geo_sample.features (10 methods × N rows).
See config/db/fake-source/GEOMETRY-STRATEGIES.md
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --count) SAMPLE_COUNT="$2"; shift 2 ;;
    --seed)
      FAKE_SOURCE_SEED="$2"
      SETSEED_FRAC="$(pg_setseed_fraction "$FAKE_SOURCE_SEED")"
      shift 2
      ;;
    --no-geojson) EXPORT_GEOJSON=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

[[ "$SAMPLE_COUNT" =~ ^[0-9]+$ ]] && (( SAMPLE_COUNT > 0 )) || fail "--count must be a positive integer"

ensure_fake_source_postgres

START_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

info "Setup + picks ($SAMPLE_COUNT rows, seed=$FAKE_SOURCE_SEED)..."
psql_exec <"$SQL_DIR/00_setup.sql"

psql_exec <<SQL
SELECT set_config('geo_sample.seed', '${FAKE_SOURCE_SEED}', false);

DROP TABLE IF EXISTS geo_sample.features CASCADE;
DROP TABLE IF EXISTS geo_sample.picks CASCADE;

CREATE TABLE geo_sample.picks (
    feature_id     INTEGER PRIMARY KEY,
    cd_mun         VARCHAR(7) NOT NULL,
    sigla_uf       VARCHAR(2) NOT NULL,
    mun_geom       geometry(MultiPolygon, 4674) NOT NULL
);

CREATE TABLE geo_sample.features (
    method         VARCHAR(32) NOT NULL,
    feature_id     INTEGER NOT NULL,
    cd_mun         VARCHAR(7) NOT NULL,
    sigla_uf       VARCHAR(2) NOT NULL,
    geom           geometry(MultiPolygon, 4674) NOT NULL,
    n_points       INTEGER,
    PRIMARY KEY (method, feature_id)
);

CREATE INDEX features_geom_gix ON geo_sample.features USING GIST (geom);
CREATE INDEX features_method_idx ON geo_sample.features (method);

INSERT INTO geo_sample.picks (feature_id, cd_mun, sigla_uf, mun_geom)
SELECT
    g.feature_id,
    pick.cd_mun,
    pick.sigla_uf,
    pick.geom
FROM generate_series(1, ${SAMPLE_COUNT}) AS g(feature_id)
CROSS JOIN LATERAL (
    SELECT w.cd_mun, w.sigla_uf, w.geom
    FROM (
        SELECT
            m.cd_mun,
            m.sigla_uf,
            m.geom,
            sum(ST_Area(m.geom::geography)) OVER (ORDER BY m.cd_mun)
                / sum(ST_Area(m.geom::geography)) OVER () AS cum_share
        FROM geo.municipio m
    ) AS w
    WHERE w.cum_share >= geo_sample.seeded_fraction(
        g.feature_id::bigint, ${FAKE_SOURCE_SEED}, 'mun'
    )
    ORDER BY w.cum_share
    LIMIT 1
) AS pick;
SQL

for sql_file in "$SQL_DIR"/m*.sql; do
  info "Running $(basename "$sql_file")..."
  psql_exec <"$sql_file"
done

info "Row counts per method:"
psql_exec -c "
SELECT method, count(*) AS n,
       round(avg(n_points))::int AS n_avg,
       min(n_points) AS n_min,
       max(n_points) AS n_max
FROM geo_sample.features
GROUP BY method
ORDER BY method;
"

if [[ "$EXPORT_GEOJSON" == "1" ]]; then
  PG_CONN="$(pg_connection_string)"
  for method in "${METHODS[@]}"; do
    mkdir -p "$OUT_ROOT/$method"
    out="$OUT_ROOT/$method/samples.geojson"
    run_ogr2ogr_rw -overwrite -f GeoJSON "$out" "$PG_CONN" \
      -sql "SELECT feature_id, cd_mun, sigla_uf, n_points, geom FROM geo_sample.features WHERE method = '${method}'"
    ok "GeoJSON $method"
  done
fi

GIT_SHA="$(git -C "$CORE_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
END_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

psql_exec -t -A -F $'\t' -c "
SELECT method, count(*)::text, coalesce(round(avg(n_points))::int::text, ''),
       coalesce(min(n_points)::text, ''), coalesce(max(n_points)::text, '')
FROM geo_sample.features GROUP BY method ORDER BY method;
" >"$OUT_ROOT/stats.tsv"

METHODS_JSON=$(printf '"%s",' "${METHODS[@]}")
METHODS_JSON="[${METHODS_JSON%,}]"

{
  echo '{'
  echo "  \"phase\": \"A\","
  echo "  \"started_at\": \"$START_TS\","
  echo "  \"finished_at\": \"$END_TS\","
  echo "  \"seed\": $FAKE_SOURCE_SEED,"
  echo "  \"sample_count_per_method\": $SAMPLE_COUNT,"
  echo "  \"methods\": $METHODS_JSON,"
  echo "  \"git_sha\": \"$GIT_SHA\","
  echo '  "stats": ['
  first=1
  while IFS=$'\t' read -r method n n_avg n_min n_max; do
    [[ -n "$method" ]] || continue
    if (( first )); then first=0; else echo ','; fi
    printf '    {"method": "%s", "features": %s, "n_points_avg": %s, "n_points_min": %s, "n_points_max": %s}' \
      "$method" "${n:-0}" "${n_avg:-null}" "${n_min:-null}" "${n_max:-null}"
  done <"$OUT_ROOT/stats.tsv"
  echo ""
  echo '  ]'
  echo '}'
} >"$MANIFEST"

ok "Banco: geo_sample.picks + geo_sample.features (${#METHODS[@]} métodos)."
ok "Manifest: $MANIFEST"