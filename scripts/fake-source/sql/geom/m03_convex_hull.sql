INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'convex_hull',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    SELECT ST_ConvexHull(ST_Collect((d).geom)) AS geom
    FROM ST_Dump(ST_GeneratePoints(p.mun_geom, 8 + floor(random() * 8)::int)) AS d
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;