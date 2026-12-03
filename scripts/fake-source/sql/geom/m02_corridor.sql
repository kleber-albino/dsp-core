INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'corridor',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    WITH dumped AS (
        SELECT (d).path[1] AS idx, (d).geom AS pt
        FROM ST_Dump(ST_GeneratePoints(p.mun_geom, 2)) AS d
    ),
    line AS (
        SELECT ST_MakeLine(
            (SELECT pt FROM dumped WHERE idx = 1),
            (SELECT pt FROM dumped WHERE idx = 2)
        ) AS l
    )
    SELECT ST_Buffer(line.l::geography, 35 + random() * 120)::geometry AS geom
    FROM line
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;