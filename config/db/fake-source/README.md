# Fonte JDBC fake — Brasil (malhas IBGE)

PostGIS com hierarquia **L1/L2/L3** no schema `geo`, para testes de migração sem banco de produção.

| Nível | Tabela | PK |
|-------|--------|-----|
| L1 | `geo.pais` | `cd_pais` (`BR`) |
| L2 | `geo.unidade_federativa` | `sigla_uf` (ex.: `SP`, `RO`) |
| L3 | `geo.municipio` | `cd_mun` (FK territorial: `sigla_uf`) |
| AOI | `geo.limite_imovel` | `cd_imovel` (`{UF}-` + seq 12 dígitos) |

## Subir e carregar malhas

Na raiz do `dsp-core`:

```bash
./scripts/fake-source/generate-fake-source.sh
```

O script baixa [BR_Municipios_2025.zip](https://geoftp.ibge.gov.br/organizacao_do_territorio/malhas_territoriais/malhas_municipais/municipio_2025/Brasil/BR_Municipios_2025.zip), importa com GDAL, monta `pais` / `unidade_federativa` / `municipio` e sobe o container na rede `dsp_network`.

## JDBC

| Contexto | URL |
|----------|-----|
| Host (DataGrip, psql) | `jdbc:postgresql://localhost:20659/fake_brasil_source` |
| Container na `dsp_network` | `jdbc:postgresql://dsp-source-fake-brasil:5432/fake_brasil_source` |

Usuário/senha padrão: `fake_brasil` / `fake_brasil`.

### DataGrip

1. Data source: **DSP - Fake Brasil JDBC (fonte ETL)** — host `localhost`, porta `20659`, database `fake_brasil_source`.
2. Em **Schemas** (ou *Manage Shown Schemas*), marque `geo` e `geo_sample` além de `public`, depois **Refresh**.
3. Views rápidas em `public` (sem geometria pesada na grade): `v_geo_municipio`, `v_geo_unidade_federativa`, `v_geo_pais`, `v_geom_samples`. Geometria completa: `geo.*` e `geo_sample.features`.
4. Mapa de polígonos: o DataGrip não desenha mapa; use os `.geojson` em `cache/geom-samples/` (QGIS / geojson.io) ou:

```sql
SELECT cd_mun, nm_mun, ST_AsGeoJSON(geom) AS geojson
FROM geo.municipio
WHERE sigla_uf = 'SP'
LIMIT 5;
```

Aplicar views após recriar o volume: `docker exec -i dsp-source-fake-brasil psql -U fake_brasil -d fake_brasil_source -f - < config/db/fake-source/02_public_views_datagrip.sql`

Variáveis opcionais: `FAKE_BRASIL_SOURCE_HOST_PORT`, `FAKE_BRASIL_SOURCE_DB`, `FAKE_BRASIL_SOURCE_USER`, `FAKE_BRASIL_SOURCE_PASSWORD`.

## Rede

O compose usa `dsp_network` como rede **externa**. Se ainda não existir:

```bash
docker network create dsp_network
```

(ou suba o stack principal do `dsp-core` uma vez.)

## Fase A — amostras de geometria (AOI)

Com malhas carregadas e o container ativo:

```bash
./scripts/fake-source/generate-geom-samples.sh
```

Gera **1 000** polígonos (método **buffer**, seed padrão `424242`):

- `cache/geom-samples/buffer/samples.geojson`
- `cache/geom-samples/manifest.json`

Outras formas de desenho: lista em [GEOMETRY-STRATEGIES.md](GEOMETRY-STRATEGIES.md) (Voronoi/Shapely/slots descartados).

Variáveis: `FAKE_GEOM_SAMPLE_COUNT`, `FAKE_SOURCE_SEED`. Flags: `--count`, `--seed`.

Abra o GeoJSON no QGIS ou [geojson.io](https://geojson.io) antes da Fase B.

## Fase B — AOI (`geo.limite_imovel`, método buffer)

Malhas carregadas:

```bash
./scripts/fake-source/generate-fake-aoi.sh --preset 100k
# ou: --count 50000 --seed 424242 --batch-size 5000
```

| Preset | Imóveis |
|--------|---------|
| `100k` | 100 000 |
| `1m` | 1 000 000 |
| `10m` | 10 000 000 |

- **Geometria:** buffer (200–1 000 m) num ponto uniforme dentro do anel de 500 vértices de `config/db/seed/quickstart/01_territory_exhibition.sql`. O sorteio usa a caixa desse anel e descarta o ponto que cai fora. O círculo não é recortado na costa. Com `--complex-pct P`, essa fração (fixa pela semente) tenta um contorno em degraus: diâmetro 500 m–5 km, 0–6 espinhos, vértices pares entre 80 e `--complex-max-vertices` (padrão 900). Anel inválido volta a ser buffer, e só nesse caso o buffer é calculado. Com `--complex-templates N`, a carga desenha N moldes uma vez e desloca uma cópia até o centro de cada imóvel complexo.
- **Exemplo:** `./scripts/fake-source/generate-fake-aoi.sh --count 15000 --complex-pct 10 --complex-max-vertices 360`
- **PK:** `QK-000000012345`. As duas letras são sorteadas pela semente (A–Z). `cd_mun` é o sequencial em 7 dígitos, não um código IBGE. Com `--link-mun`, o centro do imóvel busca o município: `cd_mun` vira o código IBGE e as duas letras viram a sigla da UF. Centro fora de todos os municípios mantém o código sintético. A flag vem desligada.
- **Exemplo com município:** `./scripts/fake-source/generate-fake-aoi.sh --count 15000 --link-mun`
- **Nome:** `Fazenda Sabiá Exuberante Azul 42`. As palavras saem de `scripts/fake-source/data/` (terra, ave, adjetivo, cor) mais dois dígitos. A semente escolhe cada parte. O adjetivo entra com a inicial maiúscula. Nome repetido pode.
- **Status:** `ATIVO` 70%, `PENDENTE` 15%, `SUSPENSO` 10%, `CANCELADO` 5%. A semente escolhe. Há índice em `status`.
- **Datas:** `dt_criacao` aleatória nos últimos 5 anos; ~10 % com `dt_atualizacao` posterior.
- **Índices:** `geom` (GiST), `cd_mun`, `status`, `dt_criacao`, `dt_atualizacao` (criados após a carga e, se pedida, após o vínculo com o município).
- **Manifest:** `cache/run-manifest.json` (seed, contagens, duração e `timings_ms` de cada etapa). No fim o script imprime o tempo de helpers, truncate, carga, vínculo, índices e, dentro da carga, preparo do país, ponto, buffer e zigue-zague. Também projeta 100 mil, 1 milhão e 10 milhões com o mesmo percentual. Com `--link-mun`, grava `link_mun_count`.

Variáveis: `FAKE_AOI_COUNT`, `FAKE_AOI_BATCH_SIZE`, `FAKE_AOI_GEOM_METHOD` (só `buffer`), `FAKE_SOURCE_SEED`, `FAKE_AOI_COMPLEX_PCT` (padrão 0), `FAKE_AOI_COMPLEX_MAX_VERTICES` (padrão 900), `FAKE_AOI_COMPLEX_TEMPLATES` (padrão 0), `FAKE_AOI_LINK_MUN` (padrão 0).

O manifest também grava `complex_count`, `complex_fallback_count` e `buffer_count`. A contagem por tipo fica em `geo_sample.aoi_load_stats`.

Recarregar só AOI: `TRUNCATE` implícito no script (malhas intactas).

### Reprodutibilidade (segundo Postgres)

Com **`seed`**, **`--count`** e **`--link-mun`** iguais, duas gerações com o **mesmo** `geo.municipio` devem produzir os mesmos dados (após o fix de ponto determinístico em `geo_sample.seeded_point_in`).

```bash
./scripts/fake-source/verify-aoi-reproducibility.sh 15000
```

Sobe o container **`dsp-source-fake-brasil-repro`** (porta **20660**), clona as malhas da instância principal, roda de novo o `generate-fake-aoi.sh` e compara o digest em `cache/repro-check/`.

Variáveis: `FAKE_SOURCE_CONTAINER`, `FAKE_BRASIL_SOURCE_HOST_PORT`, `FAKE_BRASIL_SOURCE_REPRO_HOST_PORT`.

## Cache

Arquivos baixados ficam em `cache/` (ignorado pelo git).