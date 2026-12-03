INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'ellipse',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    WITH c AS (
        SELECT geo_sample.random_point_in(p.mun_geom) AS center
    ),
    base AS (
        SELECT ST_Buffer(c.center::geography, 120 + random() * 500)::geometry AS g
        FROM c
    ),
    scaled AS (
        SELECT ST_Rotate(
            ST_Scale(
                g,
                0.55 + random() * 0.7,
                1.1 + random() * 0.9
            ),
            random() * 2 * pi()
        ) AS geom
        FROM base
    )
    SELECT geom FROM scaled
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;