# Fake JDBC source — Brazil (IBGE meshes)

PostGIS with an **L1/L2/L3** hierarchy in schema `geo`, for migration tests without a production database.

| Level | Table | PK |
|-------|--------|-----|
| L1 | `geo.pais` | `cd_pais` (`BR`) |
| L2 | `geo.unidade_federativa` | `sigla_uf` (e.g. `SP`, `RO`) |
| L3 | `geo.municipio` | `cd_mun` (territorial FK: `sigla_uf`) |
| AOI | `geo.limite_imovel` | `cd_imovel` (`{UF}-` + 12-digit sequence) |

## Menu (single entry point)

From the `dsp-core` root:

```bash
./scripts/fake-source/fake-brasil.sh
```

The menu covers IBGE meshes, AOI load, defect injection, JDBC status, and stopping/removing Docker. Flag-based scripts live in `scripts/fake-source/bin/` (CI and automation).

Shortcuts without the menu: `./scripts/fake-source/fake-brasil.sh malhas`, `./scripts/fake-source/fake-brasil.sh status`, `./scripts/fake-source/fake-brasil.sh down` (stop containers), `./scripts/fake-source/fake-brasil.sh adopter-config` (write the DSP YAML).

To delete Postgres volumes (database data, not the IBGE cache in `cache/`): `./scripts/fake-source/bin/teardown-fake-source.sh --volumes` or menu option **5**.

## Start and load meshes

Same as menu option **1** (or `fake-brasil.sh malhas`):

```bash
./scripts/fake-source/bin/generate-fake-source.sh
```

The script downloads [BR_Municipios_2025.zip](https://geoftp.ibge.gov.br/organizacao_do_territorio/malhas_territoriais/malhas_municipais/municipio_2025/Brasil/BR_Municipios_2025.zip), imports with GDAL, builds `pais` / `unidade_federativa` / `municipio`, and starts the container on `dsp_network`.

## JDBC

| Context | URL |
|----------|-----|
| Host (DataGrip, psql) | `jdbc:postgresql://localhost:20659/fake_brasil_source` |
| Container on `dsp_network` | `jdbc:postgresql://dsp-source-fake-brasil:5432/fake_brasil_source` |

Default user/password: `fake_brasil` / `fake_brasil`.

### DataGrip

1. Data source: **DSP - Fake Brasil JDBC (ETL source)** — host `localhost`, port `20659`, database `fake_brasil_source`.
2. Under **Schemas** (or *Manage Shown Schemas*), enable `geo` and `geo_sample` as well as `public`, then **Refresh**.
3. Fast views in `public` (no heavy geometry in the grid): `v_geo_municipio`, `v_geo_unidade_federativa`, `v_geo_pais`, `v_geo_limite_imovel`. Full geometry: `geo.*`; load/defect telemetry in `geo_sample` (no per-method sample tables).
4. Polygon map: DataGrip does not draw a map; export with SQL, for example:

```sql
SELECT cd_mun, nm_mun, ST_AsGeoJSON(geom) AS geojson
FROM geo.municipio
WHERE sigla_uf = 'SP'
LIMIT 5;
```

Apply views after recreating the volume: `docker exec -i dsp-source-fake-brasil psql -U fake_brasil -d fake_brasil_source -f - < config/db/fake-source/02_public_views_datagrip.sql`

Optional variables: `FAKE_BRASIL_SOURCE_HOST_PORT`, `FAKE_BRASIL_SOURCE_DB`, `FAKE_BRASIL_SOURCE_USER`, `FAKE_BRASIL_SOURCE_PASSWORD`.

## DSP configuration (`adopter-config.yaml`)

The generator only writes `config/adopter/adopter-config.yaml`. It does **not** call `apply_adopter_config.py`. Then run `./config.sh` and choose **1**.

Recommended order: meshes (menu **1**) → AOI (menu **2**, with or without municipality linking and with or without CAR features) → generate YAML (menu **6**, same choices) → `./config.sh` option 1.

```bash
./scripts/fake-source/fake-brasil.sh adopter-config --guided
./scripts/fake-source/bin/generate-fake-adopter-config.sh --jdbc docker --link-mun --car-layers --yes
./scripts/fake-source/bin/generate-fake-adopter-config.sh --jdbc host --no-link-mun --no-car-layers --yes
```

| JDBC | Generated URL |
|------|------------|
| `docker` (default) | `jdbc:postgresql://dsp-source-fake-brasil:5432/fake_brasil_source` — jobs on `dsp_network` |
| `host` | `jdbc:postgresql://localhost:20659/fake_brasil_source` — DataGrip or a process on the host |

`--link-mun` (default) writes `territory_level_3_column: cd_mun` and a `where_clause` with `cd_mun IN (SELECT cd_mun FROM geo.municipio)`. That is valid only after an AOI load **with** municipality linking. `--no-link-mun` omits the L3 column (`1=1` on the AOI); DSP derives the municipality from geometry. Without that change, the municipality filter **zeros** the migration when `cd_mun` is synthetic.

`--car-layers` includes the three environmental features and `theme_count: 3`. `--no-car-layers` leaves `etl.layers: []` and `theme_count: 0`.

Versioned template: `config/adopter/fake-brasil-adopter-config.template.yaml`. The active YAML stays in `.gitignore`.

## Network

Compose uses `dsp_network` as an **external** network. If it does not exist yet:

```bash
docker network create dsp_network
```

(or start the main `dsp-core` stack once.)

## AOI (`geo.limite_imovel`, buffer method)

Meshes must already be loaded.

In the menu (`fake-brasil.sh` → AOI load) the wizard asks for **mode**, count, and the other choices. The time estimate (except Update mode) adds a **fixed 15 s** (building the 100 molds) to the remainder measured with 5,000 properties (24 s at 0% complex and 4 min 27 s at 100% in total), scaled by count. With `bin/generate-fake-aoi.sh`, `--count` is required; `--mode` defaults to `create-replace` (alias `replace`).

| Mode (`--mode`) | Name | What it does |
|-----------------|------|-----------|
| `create-replace` | Create/Replace | Truncates `geo.limite_imovel` and CAR features; generates `--count` properties from scratch. |
| `append` | Append | Keeps existing rows; inserts `--count` new ones (sequence after the largest `cd_imovel`). |
| `update` | Update | Picks `--count` properties (seeded), expands geometry by **15 m**, sets `dt_atualizacao = now()`. |

One mode per run. `--count` means: total in Create/Replace; new rows in Append; updated rows in Update.

```bash
./scripts/fake-source/bin/generate-fake-aoi.sh --mode create-replace --count 10000
./scripts/fake-source/bin/generate-fake-aoi.sh --mode append --count 2000
./scripts/fake-source/bin/generate-fake-aoi.sh --mode update --count 500
# no property features and no molds:
./scripts/fake-source/bin/generate-fake-aoi.sh --mode create-replace --count 10000 --no-car-layers --complex-templates 0
```

- **Geometry:** a buffer (200–1,000 m) around a uniform point inside the 500-vertex ring from `config/db/seed/quickstart/01_territory_exhibition.sql`. Sampling uses that ring’s box and discards points that fall outside. The circle is not clipped to the coast. With `--complex-pct P`, that seeded share tries a stepped outline: diameter 500 m–5 km, 0–6 spikes. The coarse outline has 80 vertices. The even target is drawn from `--complex-min-vertices` (default 5000) to `--complex-max-vertices` (default 15000); the maximum is the stored cap, including the closing vertex. The remainder becomes a wave on each edge: corners stay put and midpoints oscillate in and out, with amplitude small enough that the border does not fold on itself. If the ring self-intersects, the same wave is drawn again at half height, then with vertices on the straight edge. Only if the coarse outline also fails does it fall back to buffer, and only then is the buffer computed. With `--complex-templates N` (default 100), the load draws N molds already with that wave and only shifts a copy to each complex property center. `0` draws each property on its own.
- **Example:** `./scripts/fake-source/bin/generate-fake-aoi.sh --count 15000 --complex-pct 10 --complex-max-vertices 360`
- **PK:** `QK-000000012345`. The two letters are seeded (A–Z). `cd_mun` is a 7-digit sequence, not an IBGE code. By default the property centroid looks up the municipality: `cd_mun` becomes the IBGE code and the two letters become the UF acronym. A centroid outside every municipality keeps the synthetic code. `--no-link-mun` leaves the sequential code.
- **Example without municipality:** `./scripts/fake-source/bin/generate-fake-aoi.sh --count 15000 --no-link-mun`
- **Name:** `Fazenda Sabiá Exuberante Azul 42`. Words come from `scripts/fake-source/data/` (land, bird, adjective, color) plus two digits. The seed picks each part. Adjectives are capitalized in `positive_adjectives.csv`. Duplicate names are allowed.
- **Status:** `ATIVO` 70%, `PENDENTE` 15%, `SUSPENSO` 10%, `CANCELADO` 5%. Seeded. There is an index on `status`.
- **Property features:** each property generates `geo.area_consolidada`, `geo.vegetacao_nativa`, and `geo.rio`. Area split is half of the bounding box. The river is a 10 m corridor that crosses the property and is clipped to the boundary, so it does not leave it. That same corridor is cut out of both areas. Layers are on by default. `--no-car-layers` turns them off. The feature id is the property id plus `-AC`, `-VN`, or `-RIO`.
- **Dates:** `dt_criacao` random in the last 5 years; ~10% with a later `dt_atualizacao`.
- **Indexes:** `geom` (GiST), `cd_mun`, `status`, `dt_criacao`, `dt_atualizacao` (created after the load and, if requested, after the municipality link).
- **Manifest:** `cache/run-manifest.json` (seed, counts, duration, and `timings_ms` per stage). At the end the script prints time for helpers, truncate, load, link, indexes, and, inside the load, country prep, point, buffer, and wave. It also projects 100 thousand, 1 million, and 10 million at the same percent. With `--link-mun`, it records `link_mun_count`.

Variables: `FAKE_AOI_MODE` (default `create-replace`), `FAKE_AOI_BATCH_SIZE`, `FAKE_AOI_GEOM_METHOD` (`buffer` only), `FAKE_SOURCE_SEED` (default 112233), `FAKE_AOI_COMPLEX_PCT` (default 10), `FAKE_AOI_COMPLEX_MIN_VERTICES` (default 5000), `FAKE_AOI_COMPLEX_MAX_VERTICES` (default 15000), `FAKE_AOI_COMPLEX_TEMPLATES` (default 100), `FAKE_AOI_LINK_MUN` (default 1), `FAKE_AOI_CAR_LAYERS` (default 1). Count is not an env var: it comes from the menu or `--count`.

The manifest also records `complex_count`, `complex_fallback_count`, and `buffer_count`. Counts by type live in `geo_sample.aoi_load_stats`.

Reload AOI from scratch: **Create/Replace** mode (IBGE meshes stay).

### Defect catalog (lab)

After a **clean** load (`generate-fake-aoi.sh`), use `inject-fake-defects.sh` to apply a **profile** of invalid or inconsistent data on the JDBC source. It does not change the migration job; it is for demos and manual tests.

Catalog: [`defects/defects-catalog.json`](defects/defects-catalog.json). Last injection manifest: `cache/defect-run-manifest.json`.

| Profile | Summary |
|--------|-------------------|
| `smoke-aoi` | 6 properties: 2× geom NULL, 1× EMPTY, 1× bowtie, 1× orphan municipality, 1× inverted date |
| `smoke-car` | Orphan feature, vegetation removed, consolidated area shifted (requires features in the load) |
| `smoke-territory` | 1 municipality with invalid geometry (≥3 linked properties) |
| `demo-misto` | Union of the three profiles above |

```bash
./scripts/fake-source/bin/generate-fake-aoi.sh --mode create-replace --count 200
./scripts/fake-source/bin/inject-fake-defects.sh --profile smoke-aoi --seed 112233
./scripts/fake-source/bin/inject-fake-defects.sh --profile demo-misto --seed 112233
```

**Checks after `smoke-aoi`** (expected counts when the profile is applied once on a clean load):

```sql
SELECT defect_id, count(*) FROM geo_sample.defect_apply_log GROUP BY 1 ORDER BY 1;
SELECT count(*) FROM geo.limite_imovel WHERE geom IS NULL;              -- 2
SELECT count(*) FROM geo.limite_imovel WHERE geom IS NOT NULL AND ST_IsEmpty(geom);  -- 1
SELECT count(*) FROM geo.limite_imovel WHERE geom IS NOT NULL AND NOT ST_IsValid(geom);  -- 1 (bowtie)
SELECT count(*) FROM geo.limite_imovel WHERE cd_mun = '9999999';       -- 1
SELECT count(*) FROM geo.limite_imovel WHERE dt_atualizacao < dt_criacao;  -- 1
```

Same `--seed` and same profile → same `cd_imovel` values in the manifest (`touched`).

**Back to clean:** Create/Replace on the AOI load. If the territorial mesh was corrupted (`smoke-territory` / `demo-misto`), run menu option 1 again or `bin/generate-fake-source.sh`.

**Expected behavior today** in AOI migration: the reader skips null/empty geometry; infrastructure failures (missing table) follow criterion 4 of the Japan lab.

Lab docs (parent `dsp` repo): `banco-de-dados/japao/issue/criterio-defeitos-fonte-fake/README.md`.

## Stop and remove Docker

Compose: `docker-compose.yml` → container **`dsp-source-fake-brasil`**, port **20659** (`FAKE_BRASIL_SOURCE_HOST_PORT`), volume **`fake_brasil_source_data`**.

```bash
# Stop, keep Postgres data
./scripts/fake-source/bin/teardown-fake-source.sh

# Stop and delete the volume (the next "malhas" recreates an empty database; ZIP in cache/ stays)
./scripts/fake-source/bin/teardown-fake-source.sh --volumes --yes
```

The **`dsp_network`** network is external to this compose file and is **not** removed (DSP stack).

## Cache

Downloaded files live in `cache/` (gitignored). Teardown does **not** delete `cache/`.
