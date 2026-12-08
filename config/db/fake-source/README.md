# Fonte JDBC fake — Brasil (malhas IBGE)

PostGIS com hierarquia **L1/L2/L3** no schema `geo`, para testes de migração sem banco de produção.

| Nível | Tabela | PK |
|-------|--------|-----|
| L1 | `geo.pais` | `cd_pais` (`BR`) |
| L2 | `geo.unidade_federativa` | `sigla_uf` (ex.: `SP`, `RO`) |
| L3 | `geo.municipio` | `cd_mun` (FK territorial: `sigla_uf`) |
| AOI | `geo.limite_imovel` | `cd_imovel` (`{UF}-` + seq 12 dígitos) |

## Menu (ponto único)

Na raiz do `dsp-core`:

```bash
./scripts/fake-source/fake-brasil.sh
```

O menu cobre malhas IBGE, carga AOI, injeção de defeitos, status JDBC e parar/remover Docker. Scripts com flags ficam em `scripts/fake-source/bin/` (CI e automação).

Atalhos sem menu: `./scripts/fake-source/fake-brasil.sh malhas`, `./scripts/fake-source/fake-brasil.sh status`, `./scripts/fake-source/fake-brasil.sh down` (parar containers), `./scripts/fake-source/fake-brasil.sh adopter-config` (gerar YAML do DSP).

Para apagar volumes Postgres (dados do banco, não o cache IBGE em `cache/`): `./scripts/fake-source/bin/teardown-fake-source.sh --all --volumes` ou menu opção **5**.

## Subir e carregar malhas

Equivalente à opção **1** do menu (ou `fake-brasil.sh malhas`):

```bash
./scripts/fake-source/bin/generate-fake-source.sh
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
3. Views rápidas em `public` (sem geometria pesada na grade): `v_geo_municipio`, `v_geo_unidade_federativa`, `v_geo_pais`, `v_geo_limite_imovel`. Geometria completa: `geo.*`; telemetria de carga/defeitos em `geo_sample` (sem tabelas de amostra por método).
4. Mapa de polígonos: o DataGrip não desenha mapa; exporte com SQL, por exemplo:

```sql
SELECT cd_mun, nm_mun, ST_AsGeoJSON(geom) AS geojson
FROM geo.municipio
WHERE sigla_uf = 'SP'
LIMIT 5;
```

Aplicar views após recriar o volume: `docker exec -i dsp-source-fake-brasil psql -U fake_brasil -d fake_brasil_source -f - < config/db/fake-source/02_public_views_datagrip.sql`

Variáveis opcionais: `FAKE_BRASIL_SOURCE_HOST_PORT`, `FAKE_BRASIL_SOURCE_DB`, `FAKE_BRASIL_SOURCE_USER`, `FAKE_BRASIL_SOURCE_PASSWORD`.

## Configuração DSP (`adopter-config.yaml`)

O gerador só grava `config/adopter/adopter-config.yaml`. **Não** chama `apply_adopter_config.py`. Depois rode `./config.sh` e escolha **1**.

Ordem recomendada: malhas (menu **1**) → AOI (menu **2**, com ou sem vinculação municipal e com ou sem feições CAR) → gerar YAML (menu **6**, as mesmas escolhas) → `./config.sh` opção 1.

```bash
./scripts/fake-source/fake-brasil.sh adopter-config --guided
./scripts/fake-source/bin/generate-fake-adopter-config.sh --jdbc docker --link-mun --car-layers --yes
./scripts/fake-source/bin/generate-fake-adopter-config.sh --jdbc host --no-link-mun --no-car-layers --yes
```

| JDBC | URL gerada |
|------|------------|
| `docker` (padrão) | `jdbc:postgresql://dsp-source-fake-brasil:5432/fake_brasil_source` — jobs na `dsp_network` |
| `host` | `jdbc:postgresql://localhost:20659/fake_brasil_source` — DataGrip ou processo no host |

`--link-mun` (padrão) grava `territory_level_3_column: cd_mun` e `where_clause` com `cd_mun IN (SELECT cd_mun FROM geo.municipio)`. Só é válido se a carga AOI foi **com** vinculação municipal. `--no-link-mun` omite a coluna L3 (`1=1` na AOI); o DSP deriva o município pela geometria. Sem esse ajuste, o filtro municipal **zera** a migração quando o `cd_mun` é sintético.

`--car-layers` inclui as três feições ambientais e `theme_count: 3`. `--no-car-layers` deixa `etl.layers: []` e `theme_count: 0`.

Template versionado: `config/adopter/fake-brasil-adopter-config.template.yaml`. O YAML ativo continua no `.gitignore`.

## Rede

O compose usa `dsp_network` como rede **externa**. Se ainda não existir:

```bash
docker network create dsp_network
```

(ou suba o stack principal do `dsp-core` uma vez.)

## AOI (`geo.limite_imovel`, método buffer)

Malhas carregadas:

No menu (`fake-brasil.sh` → carga AOI) o assistente pergunta o **modo**, a quantidade e as demais escolhas. A estimativa de tempo (exceto no modo Atualizar) soma **15 s fixos** (geração dos 100 moldes) ao restante medido com 5.000 imóveis (24 s a 0% complexo e 4 min 27 s a 100% no total), proporcional à quantidade. Via `bin/generate-fake-aoi.sh`, `--count` é obrigatório; `--mode` padrão é `create-replace` (alias `replace`).

| Modo (`--mode`) | Nome | O que faz |
|-----------------|------|-----------|
| `create-replace` | Criar/Substituir | Esvazia `geo.limite_imovel` e as feições CAR; gera `--count` imóveis do zero. |
| `append` | Acrescentar | Mantém os existentes; insere `--count` novos (sequência após o maior `cd_imovel`). |
| `update` | Atualizar | Sorteia `--count` imóveis (semente), expande a geometria em **15 m**, define `dt_atualizacao = now()`. |

Um modo por execução. `--count` significa: total no Criar/Substituir; novos no Acrescentar; atualizados no Atualizar.

```bash
./scripts/fake-source/bin/generate-fake-aoi.sh --mode create-replace --count 10000
./scripts/fake-source/bin/generate-fake-aoi.sh --mode append --count 2000
./scripts/fake-source/bin/generate-fake-aoi.sh --mode update --count 500
# sem feições do imóvel e sem moldes:
./scripts/fake-source/bin/generate-fake-aoi.sh --mode create-replace --count 10000 --no-car-layers --complex-templates 0
```

- **Geometria:** buffer (200–1 000 m) num ponto uniforme dentro do anel de 500 vértices de `config/db/seed/quickstart/01_territory_exhibition.sql`. O sorteio usa a caixa desse anel e descarta o ponto que cai fora. O círculo não é recortado na costa. Com `--complex-pct P`, essa fração (fixa pela semente) tenta um contorno em degraus: diâmetro 500 m–5 km, 0–6 espinhos. O contorno grosso fica em 80 vértices. O alvo sorteado, par, vai de `--complex-min-vertices` (padrão 5000) até `--complex-max-vertices` (padrão 15000) e o máximo é o teto gravado, inclusive o ponto que fecha o anel. O que sobra vira uma onda em cada reta: os cantos ficam no lugar e os pontos do meio oscilam para dentro e para fora, com amplitude pequena o bastante para a borda não dobrar sobre si mesma. Se o anel cruzar, a mesma onda é desenhada de novo com metade da altura e, ainda cruzando, com os vértices em cima da reta. Só se o contorno grosso também falhar é que volta a ser buffer, e só nesse caso o buffer é calculado. Com `--complex-templates N` (padrão 100), a carga desenha N moldes já com essa onda e só desloca uma cópia até o centro de cada imóvel complexo. `0` desenha cada imóvel sozinho.
- **Exemplo:** `./scripts/fake-source/bin/generate-fake-aoi.sh --count 15000 --complex-pct 10 --complex-max-vertices 360`
- **PK:** `QK-000000012345`. As duas letras são sorteadas pela semente (A–Z). `cd_mun` é o sequencial em 7 dígitos, não um código IBGE. Por padrão o centro do imóvel busca o município: `cd_mun` vira o código IBGE e as duas letras viram a sigla da UF. Centro fora de todos os municípios mantém o código sintético. `--no-link-mun` deixa o código sequencial.
- **Exemplo sem município:** `./scripts/fake-source/bin/generate-fake-aoi.sh --count 15000 --no-link-mun`
- **Nome:** `Fazenda Sabiá Exuberante Azul 42`. As palavras saem de `scripts/fake-source/data/` (terra, ave, adjetivo, cor) mais dois dígitos. A semente escolhe cada parte. O adjetivo entra com a inicial maiúscula. Nome repetido pode.
- **Status:** `ATIVO` 70%, `PENDENTE` 15%, `SUSPENSO` 10%, `CANCELADO` 5%. A semente escolhe. Há índice em `status`.
- **Feições do imóvel:** cada imóvel gera `geo.area_consolidada`, `geo.vegetacao_nativa` e `geo.rio`. O corte das áreas é a metade da caixa. O rio é o corredor de 10 m de largura que atravessa o imóvel e é cortado na borda, então não sai dele. Esse mesmo corredor sai das duas áreas. As camadas vêm ligadas. `--no-car-layers` desliga. O código da feição é o do imóvel com sufixo `-AC`, `-VN` ou `-RIO`.
- **Datas:** `dt_criacao` aleatória nos últimos 5 anos; ~10 % com `dt_atualizacao` posterior.
- **Índices:** `geom` (GiST), `cd_mun`, `status`, `dt_criacao`, `dt_atualizacao` (criados após a carga e, se pedida, após o vínculo com o município).
- **Manifest:** `cache/run-manifest.json` (seed, contagens, duração e `timings_ms` de cada etapa). No fim o script imprime o tempo de helpers, truncate, carga, vínculo, índices e, dentro da carga, preparo do país, ponto, buffer e onda. Também projeta 100 mil, 1 milhão e 10 milhões com o mesmo percentual. Com `--link-mun`, grava `link_mun_count`.

Variáveis: `FAKE_AOI_MODE` (padrão `create-replace`), `FAKE_AOI_BATCH_SIZE`, `FAKE_AOI_GEOM_METHOD` (só `buffer`), `FAKE_SOURCE_SEED` (padrão 112233), `FAKE_AOI_COMPLEX_PCT` (padrão 10), `FAKE_AOI_COMPLEX_MIN_VERTICES` (padrão 5000), `FAKE_AOI_COMPLEX_MAX_VERTICES` (padrão 15000), `FAKE_AOI_COMPLEX_TEMPLATES` (padrão 100), `FAKE_AOI_LINK_MUN` (padrão 1), `FAKE_AOI_CAR_LAYERS` (padrão 1). A quantidade não vem de variável: entra no menu ou em `--count`.

O manifest também grava `complex_count`, `complex_fallback_count` e `buffer_count`. A contagem por tipo fica em `geo_sample.aoi_load_stats`.

Recarregar só AOI do zero: modo **Criar/Substituir** (malhas IBGE intactas).

### Catálogo de defeitos (laboratório)

Depois de uma carga **limpa** (`generate-fake-aoi.sh`), use `inject-fake-defects.sh` para aplicar um **perfil** de dados inválidos ou inconsistentes na fonte JDBC. Não altera o job de migração; serve para demos e testes manuais.

Catálogo: [`defects/defects-catalog.json`](defects/defects-catalog.json). Manifest da última injeção: `cache/defect-run-manifest.json`.

| Perfil | Conteúdo resumido |
|--------|-------------------|
| `smoke-aoi` | 6 imóveis: 2× geom NULL, 1× EMPTY, 1× bowtie, 1× município órfão, 1× data invertida |
| `smoke-car` | Feição órfã, vegetação removida, área consolidada deslocada (exige feições na carga) |
| `smoke-territory` | 1 município com geometria inválida (≥3 imóveis vinculados) |
| `demo-misto` | União dos três perfis acima |

```bash
./scripts/fake-source/bin/generate-fake-aoi.sh --mode create-replace --count 200
./scripts/fake-source/bin/inject-fake-defects.sh --profile smoke-aoi --seed 112233
./scripts/fake-source/bin/inject-fake-defects.sh --profile demo-misto --seed 112233
```

**Verificação após `smoke-aoi`** (contagens esperadas com perfil aplicado uma vez sobre carga limpa):

```sql
SELECT defect_id, count(*) FROM geo_sample.defect_apply_log GROUP BY 1 ORDER BY 1;
SELECT count(*) FROM geo.limite_imovel WHERE geom IS NULL;              -- 2
SELECT count(*) FROM geo.limite_imovel WHERE geom IS NOT NULL AND ST_IsEmpty(geom);  -- 1
SELECT count(*) FROM geo.limite_imovel WHERE geom IS NOT NULL AND NOT ST_IsValid(geom);  -- 1 (bowtie)
SELECT count(*) FROM geo.limite_imovel WHERE cd_mun = '9999999';       -- 1
SELECT count(*) FROM geo.limite_imovel WHERE dt_atualizacao < dt_criacao;  -- 1
```

Mesmo `--seed` e mesmo perfil → mesmos `cd_imovel` no manifest (`touched`).

**Voltar ao limpo:** Criar/Substituir na carga AOI. Se a malha territorial foi corrompida (`smoke-territory` / `demo-misto`), rode de novo a opção 1 do menu ou `bin/generate-fake-source.sh`.

Comportamento **esperado hoje** na migração AOI: o reader ignora geometria nula/vazia; falhas de infraestrutura (tabela inexistente) seguem o critério 4 do laboratório Japão.

Documentação do laboratório (repositório pai `dsp`): `banco-de-dados/japao/issue/criterio-defeitos-fonte-fake/README.md`.

## Parar e remover Docker

Compose: `docker-compose.yml` → container **`dsp-source-fake-brasil`**, porta **20659** (`FAKE_BRASIL_SOURCE_HOST_PORT`), volume **`fake_brasil_source_data`**.

```bash
# Parar, manter dados do Postgres
./scripts/fake-source/bin/teardown-fake-source.sh

# Parar e apagar volume (próximo "malhas" recria banco vazio; ZIP em cache/ permanece)
./scripts/fake-source/bin/teardown-fake-source.sh --volumes --yes
```

A rede **`dsp_network`** é externa ao compose e **não** é removida (stack DSP).

## Cache

Arquivos baixados ficam em `cache/` (ignorado pelo git). O teardown **não** apaga `cache/`.