#!/usr/bin/env bash
# Phase B: load geo.limite_imovel. Points fall inside the 500-vertex Brazil ring
# from config/db/seed/quickstart/01_territory_exhibition.sql.
# Default geometry is an unclipped buffer; --complex-pct marks a seeded share as zigzag polygons.
# --link-mun rewrites cd_mun and the UF letters from the municipality that contains the centroid.
# nm_imovel is terra + bird + adjective + color + two digits, seeded. Repeats are allowed.
# status is a seeded label: 70% ATIVO, 15% PENDENTE, 10% SUSPENSO, 5% CANCELADO.
# --complex-templates N builds N complex molds and moves a copy to each property center.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_DIR="$SCRIPT_DIR/sql"
# shellcheck source=lib/fake-source-env.sh
source "$SCRIPT_DIR/lib/fake-source-env.sh"

AOI_COUNT="${FAKE_AOI_COUNT:-100000}"
BATCH_SIZE="${FAKE_AOI_BATCH_SIZE:-5000}"
GEOM_METHOD="${FAKE_AOI_GEOM_METHOD:-buffer}"
COMPLEX_PCT="${FAKE_AOI_COMPLEX_PCT:-0}"
COMPLEX_MAX_VERTICES="${FAKE_AOI_COMPLEX_MAX_VERTICES:-900}"
LINK_MUN="${FAKE_AOI_LINK_MUN:-0}"
COMPLEX_TEMPLATES="${FAKE_AOI_COMPLEX_TEMPLATES:-0}"
MANIFEST="$CACHE_DIR/run-manifest.json"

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
  info "time ${name}: ${ms} ms"
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [--count N] [--preset 100k|1m|10m] [--seed S] [--batch-size N]
       [--complex-pct P] [--complex-max-vertices N] [--complex-templates N] [--link-mun]

Loads geo.limite_imovel. P percent of rows (seeded) try a zigzag polygon;
the rest stay buffer. Invalid zigzag rows fall back to buffer.
--complex-templates N builds N molds once and copies one to each complex property.
--link-mun assigns each property to the municipality that contains its centroid.
Requires territorio (generate-fake-source.sh) and a running $CONTAINER_NAME.

Environment:
  FAKE_AOI_COUNT, FAKE_AOI_BATCH_SIZE, FAKE_AOI_GEOM_METHOD, FAKE_SOURCE_SEED
  FAKE_AOI_COMPLEX_PCT (default 0), FAKE_AOI_COMPLEX_MAX_VERTICES (default 900)
  FAKE_AOI_COMPLEX_TEMPLATES (default 0), FAKE_AOI_LINK_MUN (default 0)
EOF
}

preset_count() {
  case "$1" in
    100k|100K) echo 100000 ;;
    1m|1M) echo 1000000 ;;
    10m|10M) echo 10000000 ;;
    *) fail "Unknown preset: $1 (use 100k, 1m, 10m)" ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --count) AOI_COUNT="$2"; shift 2 ;;
    --preset) AOI_COUNT="$(preset_count "$2")"; shift 2 ;;
    --seed)
      FAKE_SOURCE_SEED="$2"
      shift 2
      ;;
    --batch-size) BATCH_SIZE="$2"; shift 2 ;;
    --complex-pct) COMPLEX_PCT="$2"; shift 2 ;;
    --complex-max-vertices) COMPLEX_MAX_VERTICES="$2"; shift 2 ;;
    --complex-templates) COMPLEX_TEMPLATES="$2"; shift 2 ;;
    --link-mun) LINK_MUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

[[ "$AOI_COUNT" =~ ^[0-9]+$ ]] && (( AOI_COUNT > 0 )) || fail "--count must be a positive integer"
[[ "$BATCH_SIZE" =~ ^[0-9]+$ ]] && (( BATCH_SIZE > 0 )) || fail "--batch-size must be a positive integer"
[[ "$COMPLEX_MAX_VERTICES" =~ ^[0-9]+$ ]] && (( COMPLEX_MAX_VERTICES >= 80 )) \
  || fail "--complex-max-vertices must be an integer >= 80"
awk -v p="$COMPLEX_PCT" 'BEGIN { exit !(p+0 >= 0 && p+0 <= 100) }' \
  || fail "--complex-pct must be between 0 and 100"
[[ "$GEOM_METHOD" == "buffer" ]] || fail "Only FAKE_AOI_GEOM_METHOD=buffer is implemented"
[[ "$LINK_MUN" == 0 || "$LINK_MUN" == 1 ]] || fail "FAKE_AOI_LINK_MUN must be 0 or 1"
[[ "$COMPLEX_TEMPLATES" =~ ^[0-9]+$ ]] || fail "--complex-templates must be an integer >= 0"
COMPLEX_PCT_FRAC="$(LC_NUMERIC=C awk -v p="$COMPLEX_PCT" 'BEGIN { printf "%.8f", p+0 }')"

ensure_fake_source_postgres

MUN_COUNT="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.municipio")"
[[ "${MUN_COUNT:-0}" -gt 0 ]] || fail "geo.municipio is empty. Run generate-fake-source.sh first."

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
  python3 - "$SCRIPT_DIR/data" <<'PY'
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

info "Truncating geo.limite_imovel..."
psql_exec <<'SQL'
TRUNCATE TABLE geo.limite_imovel;
ALTER TABLE geo.limite_imovel ADD COLUMN IF NOT EXISTS status varchar(12);
ALTER TABLE geo.limite_imovel ALTER COLUMN status SET NOT NULL;
DROP VIEW IF EXISTS public.v_geo_limite_imovel;
CREATE VIEW public.v_geo_limite_imovel AS
SELECT cd_imovel, cd_mun, nm_imovel, status, dt_criacao, dt_atualizacao
FROM geo.limite_imovel;
SQL
mark_stage "truncate"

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
        ${COMPLEX_MAX_VERTICES}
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
                        ${COMPLEX_MAX_VERTICES}
                    )
SQL
)
  fi

  local from=1 to
  while (( from <= AOI_COUNT )); do
    to=$(( from + BATCH_SIZE - 1 ))
    (( to > AOI_COUNT )) && to=$AOI_COUNT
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
NOME_TERRA_N="$(count_words "$SCRIPT_DIR/data/nomes_de_terra.csv")"
NOME_AVE_N="$(count_words "$SCRIPT_DIR/data/aves_do_brasil.csv")"
NOME_ADJ_N="$(count_words "$SCRIPT_DIR/data/adjetivos_positivos.csv")"
NOME_COR_N="$(count_words "$SCRIPT_DIR/data/cores.csv")"
(( NOME_TERRA_N > 0 && NOME_AVE_N > 0 && NOME_ADJ_N > 0 && NOME_COR_N > 0 )) \
  || fail "Name CSVs in $SCRIPT_DIR/data are empty"

info "Loading ${AOI_COUNT} properties (seed=${FAKE_SOURCE_SEED}, batch=${BATCH_SIZE}, complex_pct=${COMPLEX_PCT}, complex_max_vertices=${COMPLEX_MAX_VERTICES}, complex_templates=${COMPLEX_TEMPLATES}, link_mun=${LINK_MUN})..."
{
  emit_nome_sql
  emit_load_sql
} | psql_exec
mark_stage "load"

# One pass after every geometry exists. The municipality GiST answers the centroid;
# rows whose center misses every municipality keep the synthetic code and letters.
LINKED_N=0
if [[ "$LINK_MUN" == 1 ]]; then
  info "Linking properties to the municipality that contains the centroid..."
  LINKED_N="$(psql_exec -t -A <<'SQL'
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
SQL
)"
  LINKED_N="${LINKED_N//$'\n'/}"
fi
mark_stage "link_mun"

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
COMPLEX_N="$(psql_exec -t -A -c "SELECT coalesce(n, 0)::text FROM geo_sample.aoi_load_stats WHERE kind = 'complex'")"
FALLBACK_N="$(psql_exec -t -A -c "SELECT coalesce(n, 0)::text FROM geo_sample.aoi_load_stats WHERE kind = 'complex_fallback'")"
BUFFER_N="$(psql_exec -t -A -c "SELECT coalesce(n, 0)::text FROM geo_sample.aoi_load_stats WHERE kind = 'buffer'")"
COMPLEX_N="${COMPLEX_N:-0}"
FALLBACK_N="${FALLBACK_N:-0}"
BUFFER_N="${BUFFER_N:-0}"

PAIS_MS=0
POINT_N=0; POINT_MS=0
BUFFER_STAGE_N=0; BUFFER_STAGE_MS=0
COMPLEX_STAGE_N=0; COMPLEX_STAGE_MS=0
while IFS=$'\t' read -r stage n ms; do
  [[ -z "${stage:-}" ]] && continue
  case "$stage" in
    pais) PAIS_MS=$ms ;;
    point) POINT_N=$n; POINT_MS=$ms ;;
    buffer) BUFFER_STAGE_N=$n; BUFFER_STAGE_MS=$ms ;;
    complex) COMPLEX_STAGE_N=$n; COMPLEX_STAGE_MS=$ms ;;
  esac
done < <(psql_exec -t -A -F $'\t' -c "SELECT stage, n, ms FROM geo_sample.aoi_stage_time")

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
mark_stage "report"

# Every row pays point+buffer. The configured percent also pays the complex polygon.
EST_LINE="$(LC_NUMERIC=C awk \
  -v rows="$POINT_N" -v point="$POINT_MS" -v buf="$BUFFER_STAGE_MS" \
  -v cxn="$COMPLEX_STAGE_N" -v cx="$COMPLEX_STAGE_MS" \
  -v pct="$COMPLEX_PCT_FRAC" \
  'BEGIN {
    if (rows+0 <= 0) { print "0 0 0 0"; exit }
    per = (point + buf) / rows
    if (cxn+0 > 0) per += (pct / 100.0) * (cx / cxn)
    printf "%.1f %.0f %.0f %.0f\n", per, per * 100000 / 1000, per * 1000000 / 1000, per * 10000000 / 1000
  }')"
read -r PER_ROW_MS EST_100K EST_1M EST_10M <<<"$EST_LINE"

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

info "Per row about ${PER_ROW_MS} ms at complex_pct=${COMPLEX_PCT} and complex_max_vertices=${COMPLEX_MAX_VERTICES}."
info "Estimate (same mix): 100k $(format_span "$EST_100K"), 1m $(format_span "$EST_1M"), 10m $(format_span "$EST_10M")."

END_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
END_EPOCH="$(date +%s)"
DURATION=$(( END_EPOCH - START_EPOCH ))
GIT_SHA="$(git -C "$CORE_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

mkdir -p "$(dirname "$MANIFEST")"
{
  echo '{'
  echo "  \"phase\": \"B\","
  echo "  \"started_at\": \"$START_TS\","
  echo "  \"finished_at\": \"$END_TS\","
  echo "  \"duration_sec\": $DURATION,"
  echo "  \"seed\": $FAKE_SOURCE_SEED,"
  echo "  \"requested_count\": $AOI_COUNT,"
  echo "  \"inserted_count\": ${ROW_COUNT:-0},"
  echo "  \"rows_with_dt_atualizacao\": ${UPDATED:-0},"
  echo "  \"geom_method\": \"$GEOM_METHOD\","
  echo "  \"srid\": 4674,"
  echo "  \"batch_size\": $BATCH_SIZE,"
  echo "  \"complex_pct\": $COMPLEX_PCT_FRAC,"
  echo "  \"complex_max_vertices\": $COMPLEX_MAX_VERTICES,"
  echo "  \"complex_templates\": $COMPLEX_TEMPLATES,"
  echo "  \"complex_count\": ${COMPLEX_N:-0},"
  echo "  \"complex_fallback_count\": ${FALLBACK_N:-0},"
  echo "  \"buffer_count\": ${BUFFER_N:-0},"
  echo "  \"link_mun\": $([[ "$LINK_MUN" == 1 ]] && echo true || echo false),"
  echo "  \"link_mun_count\": ${LINKED_N:-0},"
  echo "  \"ms_per_row_estimate\": ${PER_ROW_MS:-0},"
  echo "  \"estimate_sec\": {\"100k\": ${EST_100K:-0}, \"1m\": ${EST_1M:-0}, \"10m\": ${EST_10M:-0}},"
  echo "  \"timings_ms\": {"
  echo "    \"helpers\": ${TIMING_MS[helpers]:-0},"
  echo "    \"truncate\": ${TIMING_MS[truncate]:-0},"
  echo "    \"load\": ${TIMING_MS[load]:-0},"
  echo "    \"link_mun\": ${TIMING_MS[link_mun]:-0},"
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

ok "geo.limite_imovel: ${ROW_COUNT} rows (requested ${AOI_COUNT}; buffer=${BUFFER_N}, complex=${COMPLEX_N}, fallback=${FALLBACK_N}; link_mun=${LINK_MUN}, linked=${LINKED_N})."
ok "Manifest: $MANIFEST"
if (( ROW_COUNT < AOI_COUNT )); then
  info "Warning: $(( AOI_COUNT - ROW_COUNT )) rows skipped (invalid or empty geometry)."
fi