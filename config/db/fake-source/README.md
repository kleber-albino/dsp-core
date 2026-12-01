# Fonte JDBC fake — Brasil (malhas IBGE)

PostGIS com hierarquia **L1/L2/L3** no schema `geo`, para testes de migração sem banco de produção.

| Nível | Tabela | PK |
|-------|--------|-----|
| L1 | `geo.pais` | `cd_pais` (`BR`) |
| L2 | `geo.unidade_federativa` | `sigla_uf` (ex.: `SP`, `RO`) |
| L3 | `geo.municipio` | `cd_mun` (FK territorial: `sigla_uf`) |
| AOI (stub) | `geo.limite_imovel` | `cd_imovel` (vazia) |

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

Variáveis opcionais: `FAKE_BRASIL_SOURCE_HOST_PORT`, `FAKE_BRASIL_SOURCE_DB`, `FAKE_BRASIL_SOURCE_USER`, `FAKE_BRASIL_SOURCE_PASSWORD`.

## Rede

O compose usa `dsp_network` como rede **externa**. Se ainda não existir:

```bash
docker network create dsp_network
```

(ou suba o stack principal do `dsp-core` uma vez.)

## Cache

Arquivos baixados ficam em `cache/` (ignorado pelo git).