# Estratégias para gerar geometria de `geo.limite_imovel`

**Descartadas** (Fase A): Voronoi, Shapely/Python, tabela auxiliar `geo_sample.slots` (muita sobreposição visual).

**Método em produção (Fase B):** buffer PostGIS (ponto aleatório no município + buffer em metros + clip) — script `generate-fake-aoi.sh`.

Cada estratégia assume: `MultiPolygon` SRID **4674**, recorte dentro do `geo.municipio`, **~30–80 vértices** (ou simplify no final), seed **`FAKE_SOURCE_SEED`** para reprodutibilidade.

| # | Nome | Ideia (PostGIS salvo Shapely) | Prós | Contras |
|---|------|------------------------------|------|---------|
| **1** | **Buffer local** | `ST_GeneratePoints(mun,1)` → `ST_Buffer(::geography, r)` → `ST_Intersection(mun)` | Simples, foi o único plausível na Fase A | Sobreposição se muitos imóveis no mesmo município |
| **2** | **Casca / corredor** | Ponto A e B aleatórios no município → `ST_Buffer(ST_MakeLine(A,B), w)` → clip | Formas alongadas (estrada, APP, gleba) | Precisa validar largura mín/máx |
| **3** | **Casco convexo local** | `k` pontos aleatórios num disco (ex.: 8–15) → `ST_ConvexHull` → clip | Irregular, poucos vértices | Tendência a “mancha”; pouco realista para imóvel grande |
| **4** | **Elipse rotacionada** | Centro aleatório + eixos + azimute → polígono aproximado (buffer em geometry ou vértices paramétricos) | Controle de área e orientação | Implementação um pouco mais chata |
| **5** | **Grade jittered** | `ST_SquareGrid` ou grade na bbox do município → célula sorteada → cantos com jitter → clip | Espalha bem; menos sobreposição | Células “quadradas” se não jitterar bastante |
| **6** | **Recorte no interior (negative buffer)** | `ST_Buffer(mun, -d)` = faixa interna → ponto só no interior → buffer local | Imóvel longe da fronteira municipal | Municípios muito pequenos podem sumir |
| **7** | **Parcela em subdivisão quadtree** | Recursão: split bbox com linha aleatória; escolhe uma folha; buffer/jitter na folha | Diversidade de tamanhos | SQL mais complexo; custo em lote grande |
| **8** | **Contorno simplificado + inset** | Amostra um trecho do anel do município (`ST_DumpPoints` + arco) → offset para dentro → polígono estreito | Parece imóvel “na borda” | Menos representativo do interior |
| **9** | **Agregado de micro-buffers** | Vários micro-buffers no mesmo município → `ST_Union` → `ST_SimplifyPreserveTopology(tol)` um por imóvel | Formas orgânicas | Custo de union; ajustar tol para 30–80 pts |
| **10** | **Poisson / distância mínima** | Sorteia pontos no município rejeitando se distância &lt; `d_min` de pontos já usados (por município ou global) | Reduz sobreposição em escala nacional | Estado extra (tabela de pontos) ou passagem em duas fases |

### Complementos (qualquer estratégia)

- **`ST_SimplifyPreserveTopology`** no final para caber na faixa de vértices.
- **Cap de imóveis por município** na carga (ex.: proporcional à área com teto) — evita “mancha” em SP/AM.
- **Distribuição de área alvo** (log-normal em hectares) antes de escolher o raio do buffer.

### Próximo passo de validação

Implementar amostras **1 000 feições × estratégias escolhidas** (GeoJSON em `cache/geom-samples/<metodo>/`) antes de gravar em `geo.limite_imovel` nos volumes 100k / 1M / 10M.