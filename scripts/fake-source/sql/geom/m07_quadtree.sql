INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'quadtree',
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
    leaf AS (
        SELECT
            b.xmin + (b.xmax - b.xmin) * (0.1 + random() * 0.5) AS x0,
            b.ymin + (b.ymax - b.ymin) * (0.1 + random() * 0.5) AS y0,
            b.xmin + (b.xmax - b.xmin) * (0.4 + random() * 0.5) AS x1,
            b.ymin + (b.ymax - b.ymin) * (0.4 + random() * 0.5) AS y1
        FROM b
    ),
    rect AS (
        SELECT ST_MakeEnvelope(leaf.x0, leaf.y0, leaf.x1, leaf.y1, 4674) AS r
        FROM leaf
    ),
    patch AS (
        SELECT ST_Intersection(rect.r, p.mun_geom) AS geom
        FROM rect
    )
    SELECT ST_Buffer(
        geo_sample.random_point_in(patch.geom)::geography,
        80 + random() * 300,
        'quad_segs=24'
    )::geometry AS geom
    FROM patch
    WHERE patch.geom IS NOT NULL AND NOT ST_IsEmpty(patch.geom)
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;