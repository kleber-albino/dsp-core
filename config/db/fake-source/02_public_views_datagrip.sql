-- Optional helper views in public for DataGrip / SQL clients that default to schema public.
-- Full geometries remain in geo.* and geo_sample.*.

CREATE OR REPLACE VIEW public.v_geo_pais AS
SELECT cd_pais, nm_pais, dt_criacao, dt_atualizacao
FROM geo.pais;

CREATE OR REPLACE VIEW public.v_geo_unidade_federativa AS
SELECT sigla_uf, nm_uf, cd_pais, dt_criacao, dt_atualizacao
FROM geo.unidade_federativa;

CREATE OR REPLACE VIEW public.v_geo_municipio AS
SELECT cd_mun, nm_mun, sigla_uf, dt_criacao, dt_atualizacao
FROM geo.municipio;

DROP VIEW IF EXISTS public.v_geo_limite_imovel;
CREATE VIEW public.v_geo_limite_imovel AS
SELECT cd_imovel, cd_mun, nm_imovel, status, dt_criacao, dt_atualizacao
FROM geo.limite_imovel;

CREATE OR REPLACE VIEW public.v_geom_samples AS
SELECT method, feature_id, cd_mun, sigla_uf, n_points
FROM geo_sample.features;

-- Sem geometria na grade (mapa: v_geom_samples_100, queries em 04_geom_samples_20_per_method_selects.sql).
-- View 100/método: 03_geom_samples_100_per_method.sql