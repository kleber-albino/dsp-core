-- Shared PostGIS helpers for fake-source AOI load (seeded random, timing).

CREATE SCHEMA IF NOT EXISTS geo_sample;

-- Clock taken only after `ignored` is computed. The text must vary per row,
-- otherwise the planner hoists one clock for the whole statement.
CREATE OR REPLACE FUNCTION geo_sample.touched_at(ignored text)
RETURNS timestamptz
LANGUAGE plpgsql
VOLATILE
AS $$
BEGIN
    RETURN clock_timestamp();
END;
$$;

-- Per-row pseudo-random [0,1) from (seed, seq, salt). Avoids one random() value per INSERT batch.
CREATE OR REPLACE FUNCTION geo_sample.seeded_fraction(
    imovel_seq bigint,
    seed integer,
    salt text
)
RETURNS double precision
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT (
        ('x' || left(md5(salt || '|' || seed::text || '|' || imovel_seq::text), 8))::bit(32)::bigint::float8
        / 4294967296.0
    );
$$;

CREATE OR REPLACE FUNCTION geo_sample.seeded_point_in(
    geom geometry,
    imovel_seq bigint,
    seed integer
)
RETURNS geometry(Point, 4674)
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    WITH env AS (
        SELECT ST_Envelope(geom) AS e
    ),
    candidates AS (
        SELECT
            n.salt,
            ST_SetSRID(
                ST_MakePoint(
                    ST_XMin(env.e)
                        + geo_sample.seeded_fraction(imovel_seq, seed, n.salt || '_x')
                            * (ST_XMax(env.e) - ST_XMin(env.e)),
                    ST_YMin(env.e)
                        + geo_sample.seeded_fraction(imovel_seq, seed, n.salt || '_y')
                            * (ST_YMax(env.e) - ST_YMin(env.e))
                ),
                4674
            ) AS p
        FROM env
        CROSS JOIN (VALUES ('pt'), ('pt2'), ('pt3')) AS n(salt)
    ),
    inside AS (
        SELECT cand.p
        FROM candidates AS cand
        -- Same point-in-polygon result, without walking the whole municipality.
        WHERE ST_Covers(ST_ClipByBox2D(geom, ST_Expand(cand.p, 0.001)), cand.p)
        ORDER BY cand.salt
        LIMIT 1
    )
    SELECT coalesce(
        (SELECT inside.p FROM inside),
        ST_PointOnSurface(geom)
    )::geometry(Point, 4674);
$$;

-- Removidas na limpeza da Fase A (amostras por método): finalize_geom, random_point_in.
DROP FUNCTION IF EXISTS geo_sample.finalize_geom(geometry, geometry);
DROP FUNCTION IF EXISTS geo_sample.random_point_in(geometry);