INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'interior',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    WITH shrunk AS (
        SELECT CASE
            WHEN ST_IsEmpty(ST_Buffer(p.mun_geom::geography, -150)::geometry) THEN p.mun_geom
            ELSE ST_Buffer(p.mun_geom::geography, -150)::geometry
        END AS zone
    )
    SELECT ST_Buffer(
        geo_sample.random_point_in(shrunk.zone)::geography,
        120 + random() * 400,
        'quad_segs=' || (20 + floor(random() * 20))::text
    )::geometry AS geom
    FROM shrunk
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;