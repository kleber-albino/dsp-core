#!/usr/bin/env bash
# Apply named defect profiles to the JDBC fake source after a clean AOI load.
set -euo pipefail

FAKE_SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/fake-source-env.sh
source "$FAKE_SOURCE_ROOT/lib/fake-source-env.sh"

DEFECTS_DIR="$COMPOSE_DIR/defects"
CATALOG="$DEFECTS_DIR/defects-catalog.json"
SQL_DIR="$DEFECTS_DIR/sql"
MANIFEST="$CACHE_DIR/defect-run-manifest.json"

PROFILE=""
SEED="${FAKE_SOURCE_SEED}"
CASES=""
DRY_RUN=0
IMOVEL_PICK_OFFSET=0

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }

usage() {
  cat <<EOF
Usage: $(basename "$0") --profile NAME [--seed S] [--cases N] [--dry-run]

Applies a defect profile from $CATALOG to the running fake source.
Run after a clean generate-fake-aoi.sh load. Does not change dsp-job-data-migration.

Profiles: smoke-aoi, smoke-car, smoke-territory, demo-misto (see catalog).

Environment: FAKE_SOURCE_SEED (default 112233), FAKE_SOURCE_CONTAINER, etc.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) PROFILE="$2"; shift 2 ;;
    --seed) SEED="$2"; shift 2 ;;
    --cases) CASES="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

[[ -n "$PROFILE" ]] || fail "--profile is required. See --help."
[[ -f "$CATALOG" ]] || fail "Missing catalog: $CATALOG"
if [[ -n "$CASES" ]]; then
  [[ "$CASES" =~ ^[0-9]+$ ]] && (( CASES > 0 )) || fail "--cases must be a positive integer"
fi

ensure_fake_source_postgres

info "Geometry helpers (geo_sample.*)..."
psql_exec <"$FAKE_SOURCE_SQL_DIR/geom/00_setup.sql"
psql_exec <"$SQL_DIR/_bootstrap.sql"

ROWS_BEFORE="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.limite_imovel")"
ROWS_BEFORE="${ROWS_BEFORE//$'\n'/}"

CAR_AC_N=0
if psql_exec -t -A -c "SELECT to_regclass('geo.area_consolidada')::text" | grep -q area_consolidada; then
  CAR_AC_N="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.area_consolidada")"
  CAR_AC_N="${CAR_AC_N//$'\n'/}"
fi

export PROFILE SEED CATALOG DRY_RUN IMOVEL_PICK_OFFSET ROWS_BEFORE CAR_AC_N DEFECT_CASES="$CASES"
export DEFECTS_DIR SQL_DIR FAKE_SOURCE_ROOT COMPOSE_DIR CACHE_DIR MANIFEST
export CONTAINER_NAME DB_USER DB_NAME

START_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
START_EPOCH="$(date +%s)"

RESULT_JSON="$(python3 - "$PROFILE" "$SEED" "$DRY_RUN" "$CATALOG" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

profile = sys.argv[1]
seed = int(sys.argv[2])
dry_run = int(sys.argv[3]) != 0
catalog_path = Path(sys.argv[4])

catalog = json.loads(catalog_path.read_text())
profiles = catalog.get("profiles", {})
defs = catalog.get("defects", {})

if profile not in profiles:
    raise SystemExit(f"Unknown profile: {profile}")

prof = profiles[profile]
if prof.get("requires_car_layers") and int(os.environ.get("CAR_AC_N", "0") or 0) <= 0:
    raise SystemExit(
        "Profile requires CAR layers on the source. "
        "Reload with generate-fake-aoi.sh and car_layers enabled."
    )

fake_root = Path(os.environ["FAKE_SOURCE_ROOT"])
sql_dir = Path(os.environ["SQL_DIR"])

def docker_psql(sql: str, *, tuples_only: bool = False) -> str:
    container = os.environ["CONTAINER_NAME"]
    user = os.environ["DB_USER"]
    db = os.environ["DB_NAME"]
    if dry_run:
        return ""
    cmd = ["docker", "exec", "-i", container, "psql", "-v", "ON_ERROR_STOP=1", "-U", user, "-d", db]
    if tuples_only:
        cmd.extend(["-t", "-A", "-F", "\t"])
    proc = subprocess.run(
        cmd,
        input=sql.encode(),
        capture_output=True,
    )
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr.decode())
        raise SystemExit(proc.returncode)
    return proc.stdout.decode()


def render(template: str, **kwargs) -> str:
    out = template
    for k, v in kwargs.items():
        out = out.replace(f"__{k.upper()}__", str(v))
    return out


def imovel_pick_prefix(seed: int, salt: str, offset: int, count: int) -> str:
    return f"""
WITH ranked AS (
    SELECT
        i.cd_imovel,
        row_number() OVER (
            ORDER BY geo_sample.seeded_fraction(
                substring(i.cd_imovel FROM 4)::bigint,
                {seed},
                '{salt}'
            )
        ) AS rn
    FROM geo.limite_imovel AS i
),
picked AS (
    SELECT cd_imovel FROM ranked
    WHERE rn > {offset} AND rn <= {offset + count}
)"""


def imovel_pick_sql(seed: int, salt: str, offset: int, count: int, tail: str) -> str:
    return imovel_pick_prefix(seed, salt, offset, count) + tail


APPLIED = []
imovel_offset = int(os.environ.get("IMOVEL_PICK_OFFSET", "0"))

handlers = {
    "aoi-geom-null": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    UPDATE geo.limite_imovel AS i
    SET geom = NULL
    FROM picked AS p
    WHERE i.cd_imovel = p.cd_imovel
    RETURNING i.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'aoi-geom-null', 'cd_imovel', t.cd_imovel, jsonb_build_object('geom', 'NULL')
FROM touched AS t;
"""),
    "aoi-geom-empty": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    UPDATE geo.limite_imovel AS i
    SET geom = ST_SetSRID(ST_GeomFromText('MULTIPOLYGON EMPTY'), 4674)::geometry(MultiPolygon, 4674)
    FROM picked AS p
    WHERE i.cd_imovel = p.cd_imovel
    RETURNING i.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'aoi-geom-empty', 'cd_imovel', t.cd_imovel, jsonb_build_object('geom', 'EMPTY')
FROM touched AS t;
"""),
    "aoi-geom-invalid": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    UPDATE geo.limite_imovel AS i
    SET geom = ST_SetSRID(
        ST_GeomFromText('MULTIPOLYGON((( -48.0 -16.0, -47.99 -15.99, -47.99 -16.0, -48.0 -15.99, -48.0 -16.0 )))'),
        4674
    )::geometry(MultiPolygon, 4674)
    FROM picked AS p
    WHERE i.cd_imovel = p.cd_imovel
    RETURNING i.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'aoi-geom-invalid', 'cd_imovel', t.cd_imovel, jsonb_build_object('geom', 'bowtie')
FROM touched AS t;
"""),
    "aoi-mun-orphan": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    UPDATE geo.limite_imovel AS i
    SET cd_mun = '9999999'
    FROM picked AS p
    WHERE i.cd_imovel = p.cd_imovel
    RETURNING i.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'aoi-mun-orphan', 'cd_imovel', t.cd_imovel, jsonb_build_object('cd_mun', '9999999')
FROM touched AS t;
"""),
    "aoi-dt-inverted": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    UPDATE geo.limite_imovel AS i
    SET dt_atualizacao = i.dt_criacao - interval '1 day'
    FROM picked AS p
    WHERE i.cd_imovel = p.cd_imovel
    RETURNING i.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'aoi-dt-inverted', 'cd_imovel', t.cd_imovel, jsonb_build_object('dt_atualizacao', 'before_creation')
FROM touched AS t;
"""),
    "aoi-status-unknown": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    UPDATE geo.limite_imovel AS i
    SET status = 'DESCONHECIDO'
    FROM picked AS p
    WHERE i.cd_imovel = p.cd_imovel
    RETURNING i.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'aoi-status-unknown', 'cd_imovel', t.cd_imovel, jsonb_build_object('status', 'DESCONHECIDO')
FROM touched AS t;
"""),
    "uf-sigla-mismatch": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
logged AS (
    INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
    SELECT 'uf-sigla-mismatch', 'cd_imovel', p.cd_imovel, jsonb_build_object('new_prefix', 'ZZ')
    FROM picked AS p
    RETURNING entity_key
)
UPDATE geo.limite_imovel AS i
SET cd_imovel = 'ZZ' || substring(i.cd_imovel FROM 3)
FROM logged AS l
WHERE i.cd_imovel = l.entity_key
  AND i.cd_mun ~ '^[0-9]{7}$';
"""),
    "car-orphan-feicao": lambda c, salt: f"""
WITH base AS (
    SELECT coalesce(max(substring(cd_feicao from '-([0-9]+)$')::bigint), 0) AS m
    FROM geo.area_consolidada
    WHERE cd_feicao ~ ('^ORPHAN-DEFECT-{seed}-[0-9]+$')
),
ins AS (
    INSERT INTO geo.area_consolidada (cd_feicao, cd_imovel, dt_criacao, geom)
    SELECT
        'ORPHAN-DEFECT-{seed}-' || (base.m + g.n)::text,
        'ORPHAN-IMOVEL-NOT-IN-LIMITE-' || (base.m + g.n)::text,
        now(),
        ST_SetSRID(
            ST_GeomFromText('MULTIPOLYGON((( -48.1 -16.1, -48.09 -16.1, -48.09 -16.09, -48.1 -16.09, -48.1 -16.1 )))'),
            4674
        )
    FROM base, generate_series(1, {c}) AS g(n)
    RETURNING cd_feicao
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT
    'car-orphan-feicao', 'cd_feicao', ins.cd_feicao,
    jsonb_build_object('cd_imovel', 'ORPHAN-IMOVEL-NOT-IN-LIMITE')
FROM ins;
""",
    "car-missing-vegetacao": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    DELETE FROM geo.vegetacao_nativa AS v
    USING picked AS p
    WHERE v.cd_imovel = p.cd_imovel
    RETURNING v.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'car-missing-vegetacao', 'cd_imovel', t.cd_imovel, jsonb_build_object('removed', 'vegetacao_nativa')
FROM touched AS t;
"""),
    "car-geom-outside-limit": lambda c, salt: imovel_pick_sql(seed, salt, imovel_offset, c, """
,
touched AS (
    UPDATE geo.area_consolidada AS a
    SET geom = ST_SetSRID(
            ST_CollectionExtract(
                ST_MakeValid(ST_Translate(a.geom, 0.05, 0.05)),
                3
            ),
            4674
        )::geometry(MultiPolygon, 4674)
    FROM picked AS p
    WHERE a.cd_imovel = p.cd_imovel
    RETURNING a.cd_imovel
)
INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
SELECT 'car-geom-outside-limit', 'cd_imovel', t.cd_imovel, jsonb_build_object('shift', '0.05_deg')
FROM touched AS t;
"""),
    "mun-geom-invalid": lambda c, salt: f"""
WITH mun_counts AS (
    SELECT m.cd_mun, count(i.*)::int AS n
    FROM geo.municipio AS m
    JOIN geo.limite_imovel AS i ON i.cd_mun = m.cd_mun
    GROUP BY m.cd_mun
    HAVING count(i.*) >= 3
),
ranked AS (
    SELECT
        mc.cd_mun,
        mc.n,
        row_number() OVER (
            ORDER BY geo_sample.defect_mun_rank(mc.cd_mun, {seed}, '{salt}')
        ) AS rn
    FROM mun_counts AS mc
),
chosen AS (
    SELECT cd_mun FROM ranked WHERE rn <= {c}
),
upd AS (
    UPDATE geo.municipio AS m
    SET geom = ST_SetSRID(
        ST_GeomFromText('MULTIPOLYGON((( -48.0 -16.0, -47.99 -15.99, -47.99 -16.0, -48.0 -15.99, -48.0 -16.0 )))'),
        4674
    )
    FROM chosen AS c
    WHERE m.cd_mun = c.cd_mun
    RETURNING m.cd_mun, m.nm_mun, m.sigla_uf,
        (SELECT count(*)::int FROM geo.limite_imovel AS i WHERE i.cd_mun = m.cd_mun) AS imoveis
),
logged AS (
    INSERT INTO geo_sample.defect_apply_log (defect_id, entity_type, entity_key, detail)
    SELECT
        'mun-geom-invalid', 'cd_mun', u.cd_mun,
        jsonb_build_object(
            'imoveis_vinculados', u.imoveis,
            'sigla_uf', u.sigla_uf,
            'nm_mun', u.nm_mun
        )
    FROM upd AS u
    RETURNING entity_key
)
SELECT u.cd_mun, u.nm_mun, u.sigla_uf FROM upd AS u ORDER BY u.cd_mun;
""",
}


def parse_mun_psql_rows(stdout: str):
    rows = []
    for line in stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        cd_mun, nm_mun, sigla = parts[0].strip(), parts[1].strip(), parts[2].strip()
        if cd_mun.isdigit() and sigla:
            rows.append({"cd_mun": cd_mun, "nm_mun": nm_mun, "sigla_uf": sigla})
    return rows


def scale_profile_defects(defect_items, target_cases: int):
    if target_cases <= 0:
        return defect_items
    base = sum(int(x.get("count", 1)) for x in defect_items)
    if base <= 0 or target_cases == base:
        return [dict(x) for x in defect_items]
    scaled = []
    assigned = 0
    n = len(defect_items)
    for idx, item in enumerate(defect_items):
        orig = int(item.get("count", 1))
        if idx == n - 1:
            cnt = target_cases - assigned
        else:
            cnt = max(1, round(orig * target_cases / base))
        cnt = max(1, cnt)
        assigned += cnt
        scaled.append({"id": item["id"], "count": cnt})
    total = sum(s["count"] for s in scaled)
    if total != target_cases and scaled:
        scaled[-1]["count"] = max(1, scaled[-1]["count"] + (target_cases - total))
    return scaled

defects = prof.get("defects", [])
cases_raw = os.environ.get("DEFECT_CASES", "").strip()
if cases_raw:
    target_cases = int(cases_raw)
    defects = scale_profile_defects(defects, target_cases)

uses_imovel_pick = {
    "aoi-geom-null", "aoi-geom-empty", "aoi-geom-invalid", "aoi-mun-orphan",
    "aoi-dt-inverted", "aoi-status-unknown", "uf-sigla-mismatch",
    "car-missing-vegetacao", "car-geom-outside-limit",
}

for item in defects:
    did = item["id"]
    count = int(item.get("count", 1))
    if did not in defs:
        raise SystemExit(f"Defect {did} not in catalog.defects")
    if did not in handlers:
        raise SystemExit(f"No handler for defect {did}")
    if count < 1:
        continue
    salt = f"{profile}|{did}"
    sql = "BEGIN;\n" + handlers[did](count, salt) + "\nCOMMIT;\n"
    if dry_run:
        entry = {"id": did, "count": count, "dry_run": True, "imovel_pick_offset": imovel_offset}
        if did == "mun-geom-invalid":
            entry["municipios"] = []
        APPLIED.append(entry)
    else:
        entry = {"id": did, "count": count, "dry_run": False, "imovel_pick_offset": imovel_offset}
        if did == "mun-geom-invalid":
            out = docker_psql(sql, tuples_only=True)
            entry["municipios"] = parse_mun_psql_rows(out)
        else:
            docker_psql(sql)
        APPLIED.append(entry)
    if did in uses_imovel_pick:
        imovel_offset += count

result = {
    "profile": profile,
    "seed": seed,
    "cases_requested": int(cases_raw) if cases_raw else None,
    "dry_run": dry_run,
    "defects_applied": APPLIED,
    "imovel_pick_offset_final": imovel_offset,
    "rows_limite_imovel_before": int(os.environ.get("ROWS_BEFORE", "0") or 0),
}
print(json.dumps(result))
PY
)"

if [[ "$DRY_RUN" -eq 1 ]]; then
  info "Dry run — nenhuma alteração no banco."
fi

echo "$RESULT_JSON" | python3 -c "import json,sys; json.dump(json.load(sys.stdin), sys.stdout, indent=2, ensure_ascii=False)" >"${MANIFEST}.tmp"
mv "${MANIFEST}.tmp" "$MANIFEST"

END_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
END_EPOCH="$(date +%s)"
DURATION=$(( END_EPOCH - START_EPOCH ))

python3 - "$MANIFEST" "$START_TS" "$END_TS" "$DURATION" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
data = json.loads(path.read_text())
data["started_at"] = sys.argv[2]
data["finished_at"] = sys.argv[3]
data["duration_sec"] = int(sys.argv[4])
if not data.get("dry_run"):
    import subprocess
    container = __import__("os").environ.get("CONTAINER_NAME", "dsp-source-fake-brasil")
    user = __import__("os").environ.get("DB_USER", "fake_brasil")
    db = __import__("os").environ.get("DB_NAME", "fake_brasil_source")
    proc = subprocess.run(
        [
            "docker", "exec", container, "psql", "-U", user, "-d", db,
            "-t", "-A", "-F", "\t",
            "-c",
            "SELECT defect_id, entity_type, entity_key, coalesce(detail::text, '') "
            "FROM geo_sample.defect_apply_log ORDER BY applied_at, entity_key",
        ],
        capture_output=True,
        text=True,
    )
    touched = []
    for line in proc.stdout.strip().splitlines():
        if not line:
            continue
        parts = line.split("\t", 3)
        while len(parts) < 4:
            parts.append("")
        touched.append({
            "defect_id": parts[0],
            "entity_type": parts[1],
            "entity_key": parts[2],
            "detail": parts[3],
        })
    data["touched"] = touched
path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
PY

ROWS_AFTER="$(psql_exec -t -A -c "SELECT count(*)::text FROM geo.limite_imovel")"
ROWS_AFTER="${ROWS_AFTER//$'\n'/}"
info "geo.limite_imovel: ${ROWS_BEFORE} → ${ROWS_AFTER} linhas (defeitos não removem linhas)."

if [[ "$DRY_RUN" -eq 0 ]]; then
  printf '%s' "$RESULT_JSON" | python3 -c '
import json
import sys

data = json.load(sys.stdin)
rows = []
for item in data.get("defects_applied", []):
    for m in item.get("municipios") or []:
        rows.append(m)
if not rows:
    sys.exit(0)
print("")
print("  Municipalities affected (invalid geometry):")
for m in rows:
    nm = m.get("nm_mun") or "—"
    print("    %s  %s  UF %s" % (m.get("cd_mun", "?"), nm, m.get("sigla_uf", "?")))
print("")
'
fi

ok "Profile $PROFILE applied (seed=$SEED). Manifest: $MANIFEST"