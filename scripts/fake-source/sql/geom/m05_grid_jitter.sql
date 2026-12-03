INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'grid_jitter',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    WITH b AS (
        SELECT
            ST_XMin(p.mun_geom) AS xmin,
            ST_XMax(p.mun_geom) AS xmax,
            ST_YMin(p.mun_geom) AS ymin,
            ST_YMax(p.mun_geom) AS ymax
    ),
    cell AS (
        SELECT
            ST_MakeEnvelope(
                b.xmin + (b.xmax - b.xmin) * gi / 8.0 + (random() - 0.5) * 0.001,
                b.ymin + (b.ymax - b.ymin) * gj / 8.0 + (random() - 0.5) * 0.001,
                b.xmin + (b.xmax - b.xmin) * (gi + 1) / 8.0 + (random() - 0.5) * 0.001,
                b.ymin + (b.ymax - b.ymin) * (gj + 1) / 8.0 + (random() - 0.5) * 0.001,
                4674
            ) AS rect
        FROM b
        CROSS JOIN LATERAL (
            SELECT floor(random() * 8)::int AS gi, floor(random() * 8)::int AS gj
        ) g
    )
    SELECT ST_Intersection(cell.rect, p.mun_geom) AS geom
    FROM cell
    WHERE ST_Area(ST_Intersection(cell.rect, p.mun_geom)::geography) > 1000
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;