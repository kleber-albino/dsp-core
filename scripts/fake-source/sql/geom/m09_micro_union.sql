INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'micro_union',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    WITH dumped AS (
        SELECT (d).geom AS g
        FROM ST_Dump(ST_GeneratePoints(p.mun_geom, 3 + floor(random() * 4)::int)) AS d
    ),
    blobs AS (
        SELECT ST_Union(ST_Buffer(dumped.g::geography, 30 + random() * 90)::geometry) AS geom
        FROM dumped
    )
    SELECT blobs.geom FROM blobs
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;