INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'poisson_grid',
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
        SELECT ST_MakeEnvelope(
            b.xmin + (b.xmax - b.xmin) * ((p.feature_id * 17 + 3) % 12) / 12.0,
            b.ymin + (b.ymax - b.ymin) * ((p.feature_id * 31 + 7) % 12) / 12.0,
            b.xmin + (b.xmax - b.xmin) * (((p.feature_id * 17 + 3) % 12) + 1) / 12.0,
            b.ymin + (b.ymax - b.ymin) * (((p.feature_id * 31 + 7) % 12) + 1) / 12.0,
            4674
        ) AS g
        FROM b
    ),
    patch AS (
        SELECT ST_Intersection(cell.g, p.mun_geom) AS geom
        FROM cell
    )
    SELECT ST_Buffer(
        geo_sample.random_point_in(patch.geom)::geography,
        150 + random() * 500,
        'quad_segs=' || (18 + floor(random() * 22))::text
    )::geometry AS geom
    FROM patch
    WHERE patch.geom IS NOT NULL AND NOT ST_IsEmpty(patch.geom)
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;