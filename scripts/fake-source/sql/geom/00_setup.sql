-- Shared helpers for geometry sample generation (run once per batch).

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

CREATE OR REPLACE FUNCTION geo_sample.finalize_geom(
    g geometry,
    mun geometry
)
RETURNS geometry(MultiPolygon, 4674)
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT CASE
        WHEN g IS NULL OR mun IS NULL OR ST_IsEmpty(g) OR NOT ST_IsValid(g) THEN NULL
        ELSE (
            SELECT ST_Multi(
                ST_CollectionExtract(
                    ST_Intersection(
                        s.simple,
                        -- Clip first. Intersecting a small buffer with the whole municipality walks every vertex.
                        ST_ClipByBox2D(mun, ST_Envelope(s.simple))
                    ),
                    3
                )
            )::geometry(MultiPolygon, 4674)
            FROM (
                SELECT ST_SimplifyPreserveTopology(
                    g,
                    CASE
                        WHEN ST_NPoints(g) > 200 THEN 0.00015
                        WHEN ST_NPoints(g) > 120 THEN 0.00008
                        ELSE 0
                    END
                ) AS simple
            ) AS s
        )
    END;
$$;

CREATE OR REPLACE FUNCTION geo_sample.random_point_in(geom geometry)
RETURNS geometry(Point, 4674)
LANGUAGE sql
VOLATILE
AS $$
    SELECT (ST_Dump(ST_GeneratePoints(geom, 1))).geom::geometry(Point, 4674);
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