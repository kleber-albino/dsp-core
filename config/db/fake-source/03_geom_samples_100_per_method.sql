-- Phase A preview: up to 100 polygons per method (stable order by feature_id).
-- Methods with fewer than 100 rows in geo_sample.features return all of them.

CREATE OR REPLACE VIEW public.v_geom_samples_100 AS
SELECT
    method,
    feature_id,
    cd_mun,
    sigla_uf,
    n_points,
    geom
FROM (
    SELECT
        f.method,
        f.feature_id,
        f.cd_mun,
        f.sigla_uf,
        f.n_points,
        f.geom,
        row_number() OVER (PARTITION BY f.method ORDER BY f.feature_id) AS rn
    FROM geo_sample.features AS f
) AS ranked
WHERE ranked.rn <= 100;

-- Quick check:
-- SELECT method, count(*) AS n FROM public.v_geom_samples_100 GROUP BY method ORDER BY method;