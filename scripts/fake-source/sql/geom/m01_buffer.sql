INSERT INTO geo_sample.features (method, feature_id, cd_mun, sigla_uf, geom, n_points)
SELECT
    'buffer',
    p.feature_id,
    p.cd_mun,
    p.sigla_uf,
    geo_sample.finalize_geom(built.geom, p.mun_geom),
    ST_NPoints(geo_sample.finalize_geom(built.geom, p.mun_geom))
FROM geo_sample.picks p
CROSS JOIN LATERAL (
    SELECT ST_Buffer(
        geo_sample.seeded_point_in(
            p.mun_geom,
            p.feature_id::bigint,
            current_setting('geo_sample.seed', true)::integer
        )::geography,
        (
            200
            + geo_sample.seeded_fraction(p.feature_id::bigint, current_setting('geo_sample.seed', true)::integer, 'buf_r') * 800
        ),
        'quad_segs=' || (
            16 + floor(
                geo_sample.seeded_fraction(p.feature_id::bigint, current_setting('geo_sample.seed', true)::integer, 'buf_q') * 25
            )
        )::text
    )::geometry AS geom
) built
WHERE geo_sample.finalize_geom(built.geom, p.mun_geom) IS NOT NULL;