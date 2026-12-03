INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'boundary_strip',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    WITH ring AS (
        SELECT ST_Boundary(p.mun_geom) AS bnd
    ),
    pt AS (
        SELECT ST_LineInterpolatePoint(ring.bnd, random()) AS g
        FROM ring
        WHERE ring.bnd IS NOT NULL AND NOT ST_IsEmpty(ring.bnd)
    )
    SELECT ST_Buffer(pt.g::geography, 60 + random() * 180, 'quad_segs=20')::geometry AS geom
    FROM pt
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;