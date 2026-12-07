-- Complex property ring: stepped outline, optional spikes, then a sine wave.
-- The outline stays at 80 vertices. Remaining vertices up to the seeded target
-- resample each edge. Interior samples shift along the inward normal by
-- A * sin(...), and the corners stay put so the wave meets the next edge.
-- Amplitude stays under the slope that would fold the edge back on itself.
-- A crossing ring is redrawn at half amplitude, then with the samples left on
-- the straight edges. ST_NPoints never exceeds max_vertices. Built in a local
-- azimuthal meter
-- plane and returned in EPSG:4674. NULL when the ring is empty, invalid, or
-- self-intersecting (caller falls back to buffer).

DROP FUNCTION IF EXISTS geo_sample.complex_polygon(geometry, integer, bigint, integer);

CREATE OR REPLACE FUNCTION geo_sample.complex_polygon(
    center geometry,
    seed integer,
    imovel_seq bigint,
    max_vertices integer,
    min_vertices integer DEFAULT 80
)
RETURNS geometry(MultiPolygon, 4674)
LANGUAGE plpgsql
STABLE
SET plpgsql.variable_conflict = use_variable
AS $fn$
DECLARE
    v_center geometry;
    v_lon float8;
    v_lat float8;
    v_proj text;
    v_origin geometry;
    v_n_vertices integer;
    v_max_even integer;
    v_min_even integer;
    v_span integer;
    v_diametro_m float8;
    v_rotacao_graus float8;
    v_half_width float8;
    v_half_height float8;
    v_n_espinhos integer;
    v_shape_key text;
    v_variacao float8 := 0.85;
    v_concentracao float8 := 0.95;
    v_poly geometry;
    v_ring geometry;
    v_px float8[] := ARRAY[]::float8[];
    v_py float8[] := ARRAY[]::float8[];
    v_factor float8;
    v_hw float8;
    v_hh float8;
    v_rot float8;
    v_ox float8;
    v_oy float8;
    v_budget integer;
    v_n integer;
    v_amp float8;
    v_humps integer;
    v_sx float8[];
    v_sy float8[];
    v_reach float8;
    v_try integer;
BEGIN
    IF center IS NULL OR ST_IsEmpty(center) OR max_vertices < 80 THEN
        RETURN NULL;
    END IF;

    v_center := ST_SetSRID(center, 4674);
    v_lon := ST_X(v_center);
    v_lat := ST_Y(v_center);
    v_max_even := max_vertices - (max_vertices % 2);
    IF v_max_even < 80 THEN
        RETURN NULL;
    END IF;

    v_min_even := min_vertices - (min_vertices % 2);
    IF v_min_even < 80 THEN
        v_min_even := 80;
    END IF;
    IF v_min_even > v_max_even THEN
        RETURN NULL;
    END IF;
    v_span := (v_max_even - v_min_even) / 2;
    v_n_vertices := v_min_even + 2 * floor(
        geo_sample.seeded_fraction(imovel_seq, seed, 'nv') * (v_span + 1)
    )::integer;
    IF v_n_vertices > v_max_even THEN
        v_n_vertices := v_max_even;
    END IF;

    v_diametro_m := 500.0 + geo_sample.seeded_fraction(imovel_seq, seed, 'dia') * 4500.0;
    v_rotacao_graus := 180.0 * (2 * geo_sample.seeded_fraction(imovel_seq, seed, 'rot') - 1);
    v_half_width := 1 + v_variacao * 0.9 * (geo_sample.seeded_fraction(imovel_seq, seed, 'asp') - 0.5);
    v_half_height := 1 - v_variacao * 0.9 * (geo_sample.seeded_fraction(imovel_seq, seed, 'asp') - 0.5);
    v_n_espinhos := floor(geo_sample.seeded_fraction(imovel_seq, seed, 'spk') * 7)::integer;
    IF v_n_espinhos > 6 THEN
        v_n_espinhos := 6;
    END IF;
    IF v_n_espinhos < 0 THEN
        v_n_espinhos := 0;
    END IF;

    v_shape_key := seed::text || ':' || imovel_seq::text;
    v_proj := '+proj=aeqd +lat_0=' || v_lat::text
        || ' +lon_0=' || v_lon::text
        || ' +datum=WGS84 +units=m +no_defs';
    v_origin := ST_Transform(v_center, v_proj);

    WITH shapes AS (
        SELECT
            1 AS id,
            80 AS n_vertices,
            v_diametro_m AS diametro_m,
            v_rotacao_graus AS rotacao_graus,
            v_half_width AS half_width,
            v_half_height AS half_height,
            v_n_espinhos AS n_espinhos,
            v_variacao AS variacao_forma,
            v_concentracao AS concentracao_degraus,
            v_shape_key AS shape_key,
            v_origin AS origin
    ),
    side_base AS (
        SELECT
            s.id,
            s.shape_key,
            s.variacao_forma,
            s.concentracao_degraus,
            side.i AS side,
            (s.n_vertices - 4) / 8
                + CASE
                    WHEN side.i <= ((s.n_vertices - 4) / 2) % 4 THEN 1
                    ELSE 0
                  END AS pairs,
            (CASE WHEN side.i <= s.n_espinhos THEN 1 ELSE 0 END)
                + (CASE WHEN side.i <= s.n_espinhos - 4 THEN 1 ELSE 0 END) AS spike_wanted,
            geo_sample.seeded_fraction(imovel_seq, seed, 'sd' || side.i || 'c') AS u_count,
            geo_sample.seeded_fraction(imovel_seq, seed, 'sd' || side.i || 'p') AS u_position,
            geo_sample.seeded_fraction(imovel_seq, seed, 'sd' || side.i || 'd') AS u_depth,
            geo_sample.seeded_fraction(imovel_seq, seed, 'sd' || side.i || 'k') AS u_spike
        FROM shapes s
        CROSS JOIN generate_series(1, 4) AS side(i)
    ),
    side_choices AS (
        SELECT
            b.*,
            LEAST(b.spike_wanted, b.pairs / 2) AS spike_count
        FROM side_base b
    ),
    side_budgets AS (
        SELECT
            c.*,
            GREATEST(
                CASE WHEN c.spike_count >= 2 THEN 2 ELSE c.spike_count END,
                LEAST(
                    GREATEST(c.pairs - c.spike_count, 1),
                    5 + floor(6 * c.u_count)::integer
                )
            ) AS coarse_count
        FROM side_choices c
    ),
    coarse_weights AS (
        SELECT
            b.*,
            step.i,
            1 + floor(b.u_position * b.coarse_count)::integer AS slot1,
            CASE
                WHEN b.spike_count < 2 THEN NULL
                WHEN (1 + floor(b.u_depth * GREATEST(b.coarse_count - 1, 0))::integer)
                     = (1 + floor(b.u_position * b.coarse_count)::integer)
                THEN 1 + (
                    (1 + floor(b.u_position * b.coarse_count)::integer) % b.coarse_count
                )
                ELSE 1 + floor(b.u_depth * GREATEST(b.coarse_count - 1, 0))::integer
            END AS slot2,
            geo_sample.seeded_fraction(imovel_seq, seed, 'cw' || b.side || 'w' || step.i) AS width_draw,
            geo_sample.seeded_fraction(imovel_seq, seed, 'cw' || b.side || 'h' || step.i) AS height_draw
        FROM side_budgets b
        CROSS JOIN LATERAL generate_series(1, b.coarse_count) AS step(i)
    ),
    coarse_marked AS (
        SELECT
            w.*,
            (w.spike_count >= 1 AND w.i = w.slot1)
                OR (w.spike_count >= 2 AND w.slot2 IS NOT NULL AND w.i = w.slot2) AS is_spike,
            1 + 1.45 * w.variacao_forma * (w.width_draw - 0.5) AS width_weight,
            0.40 + 0.13 * (w.u_depth - 0.5)
                + w.variacao_forma * (
                    0.42 * (w.height_draw - 0.5)
                    + 0.11 * sin(2 * pi() * w.i / w.coarse_count + 2 * pi() * w.u_position)
                )
                + CASE WHEN w.i % 2 = 0 THEN 0 ELSE 0.05 END AS y1
        FROM coarse_weights w
    ),
    coarse_ends AS (
        SELECT
            m.*,
            CASE
                WHEN m.i = m.coarse_count THEN 1.0::float8
                ELSE sum(m.width_weight) OVER w / sum(m.width_weight) OVER (PARTITION BY m.id, m.side)
            END AS x1,
            count(*) FILTER (WHERE NOT m.is_spike) OVER w AS regular_i,
            m.coarse_count - m.spike_count AS regular_count,
            m.pairs - 2 * m.spike_count AS regular_pairs
        FROM coarse_marked m
        WINDOW w AS (PARTITION BY m.id, m.side ORDER BY m.i)
    ),
    coarse AS (
        SELECT
            e.*,
            lag(e.x1, 1, 0.0::float8) OVER w AS x0,
            lag(e.y1, 1, 0.0::float8) OVER w AS y0
        FROM coarse_ends e
        WINDOW w AS (PARTITION BY e.id, e.side ORDER BY e.i)
    ),
    fine_intervals AS (
        SELECT
            c.id,
            c.side,
            c.i,
            sub.j,
            CASE
                WHEN sub.j = 1 THEN c.x0
                ELSE c.x0 + (c.x1 - c.x0) * (fraction.t0 - drift.d0)
            END AS start_x,
            CASE
                WHEN sub.j = budget.parts THEN c.x1
                ELSE c.x0 + (c.x1 - c.x0) * (fraction.t1 - drift.d1)
            END AS end_x,
            CASE
                WHEN sub.j = budget.parts THEN c.y1
                ELSE c.y0 + (c.y1 - c.y0) * (fraction.t1 + drift.d1)
            END AS outset
        FROM coarse c
        CROSS JOIN LATERAL (
            SELECT CASE
                WHEN c.regular_count <= 0 THEN 0
                ELSE c.regular_i * c.regular_pairs / c.regular_count
                    - (c.regular_i - 1) * c.regular_pairs / c.regular_count
            END AS parts
        ) AS budget
        CROSS JOIN LATERAL generate_series(1::bigint, budget.parts) AS sub(j)
        CROSS JOIN LATERAL (
            SELECT
                (sub.j - 1)::float8 / budget.parts AS t0,
                sub.j::float8 / budget.parts AS t1
        ) AS fraction
        CROSS JOIN LATERAL (
            SELECT
                (2 * c.concentracao_degraus - 1) * least(fraction.t0, 1 - fraction.t0) AS d0,
                (2 * c.concentracao_degraus - 1) * least(fraction.t1, 1 - fraction.t1) AS d1
        ) AS drift
        WHERE NOT c.is_spike
          AND budget.parts >= 1
    ),
    path AS (
        SELECT
            id,
            side,
            0 AS i,
            0::bigint AS j,
            0 AS point_no,
            0.0::float8 AS t,
            0.0::float8 AS outset,
            false AS shelf_start
        FROM side_budgets
        UNION ALL
        SELECT
            id,
            side,
            i,
            j,
            v.point_no,
            v.t,
            outset,
            v.point_no = 1
        FROM fine_intervals
        CROSS JOIN LATERAL (VALUES (1, start_x), (2, end_x)) AS v(point_no, t)
        UNION ALL
        SELECT
            id,
            side,
            i,
            1::bigint,
            v.point_no,
            v.t,
            v.outset,
            false
        FROM coarse
        CROSS JOIN LATERAL (
            VALUES
                (1, x0, y1),
                (2, x0 + (x1 - x0) * 0.12, y1),
                (3, x0 + (x1 - x0) * (0.35 + 0.31 * u_spike), y1 + 0.16 + 0.32 * u_spike),
                (4, x1, y1)
        ) AS v(point_no, t, outset)
        WHERE is_spike
    ),
    local_points AS (
        SELECT
            q.id,
            q.side,
            q.i,
            q.j,
            q.point_no,
            q.outset,
            q.shelf_start,
            ST_MakePoint(
                CASE q.side
                    WHEN 1 THEN (2 * q.t - 1) * s.half_width
                    WHEN 2 THEN s.half_width + q.outset
                    WHEN 3 THEN (1 - 2 * q.t) * s.half_width
                    ELSE -s.half_width - q.outset
                END,
                CASE q.side
                    WHEN 1 THEN -s.half_height - q.outset
                    WHEN 2 THEN (2 * q.t - 1) * s.half_height
                    WHEN 3 THEN s.half_height + q.outset
                    ELSE (1 - 2 * q.t) * s.half_height
                END
            ) AS pt
        FROM path q
        JOIN shapes s ON s.id = q.id
    ),
    base_hulls AS (
        SELECT id, ST_ConvexHull(ST_MakeLine(pt ORDER BY side, i, j, point_no)) AS hull
        FROM local_points
        GROUP BY id
    ),
    scales AS (
        SELECT
            s.*,
            s.diametro_m / NULLIF(ST_MaxDistance(b.hull, b.hull), 0) AS factor
        FROM shapes s
        JOIN base_hulls b ON b.id = s.id
    ),
    metric_points AS (
        SELECT
            p.side,
            p.i,
            p.j,
            p.point_no,
            p.shelf_start,
            ST_Scale(p.pt, s.factor, s.factor) AS pt,
            s.factor,
            s.half_width,
            s.half_height,
            s.rotacao_graus,
            s.origin
        FROM local_points p
        JOIN scales s ON s.id = p.id
        WHERE s.factor IS NOT NULL AND s.factor > 0
    )
    SELECT
        array_agg(ST_X(m.pt) ORDER BY m.side, m.i, m.j, m.point_no),
        array_agg(ST_Y(m.pt) ORDER BY m.side, m.i, m.j, m.point_no),
        max(m.factor),
        max(m.half_width),
        max(m.half_height),
        max(m.rotacao_graus),
        max(ST_X(m.origin)),
        max(ST_Y(m.origin))
    INTO v_px, v_py, v_factor, v_hw, v_hh, v_rot, v_ox, v_oy
    FROM metric_points AS m;

    v_n := coalesce(cardinality(v_px), 0);
    IF v_n < 3 OR v_factor IS NULL OR v_factor <= 0 THEN
        RETURN NULL;
    END IF;
    -- v_n_vertices is the seeded target. The repeated closing point counts.
    v_budget := v_n_vertices - (v_n + 1);
    IF v_budget < 0 THEN
        v_budget := 0;
    END IF;

    -- One wave along the outline. Corners stay fixed. Extra vertices are
    -- spread by edge length. The sine is zero at both ends of each edge.
    -- Reach 1 is the full wave, 0.5 is half height, 0 leaves the samples
    -- on the straight edge.
    v_sx := v_px;
    v_sy := v_py;
    v_amp := 0.35 + 0.50 * geo_sample.seeded_fraction(imovel_seq, seed, 'wamp');
    v_humps := 1 + floor(geo_sample.seeded_fraction(imovel_seq, seed, 'whum') * 4)::integer;
    v_try := 0;
    WHILE v_try < CASE WHEN v_budget > 0 THEN 3 ELSE 1 END LOOP
        v_reach := CASE v_try WHEN 0 THEN 1.0 WHEN 1 THEN 0.5 ELSE 0 END;
        v_px := v_sx;
        v_py := v_sy;
        IF v_budget > 0 THEN
        WITH pts AS (
            SELECT ord::integer AS ord, x, y
            FROM unnest(v_px, v_py) WITH ORDINALITY AS u(x, y, ord)
        ),
        bounds AS (
            SELECT count(*)::integer AS n FROM pts
        ),
        edges AS (
            SELECT
                p.ord,
                p.x AS x0,
                p.y AS y0,
                nxt.x AS x1,
                nxt.y AS y1,
                sqrt((nxt.x - p.x) ^ 2 + (nxt.y - p.y) ^ 2) AS len
            FROM pts AS p
            JOIN bounds AS b ON true
            JOIN pts AS nxt
                ON nxt.ord = CASE WHEN p.ord = b.n THEN 1 ELSE p.ord + 1 END
        ),
        peri AS (
            SELECT sum(len) AS peri FROM edges
        ),
        shares AS (
            SELECT
                e.ord,
                e.x0,
                e.y0,
                e.x1,
                e.y1,
                e.len,
                floor(v_budget * e.len / p.peri)::integer AS base,
                (v_budget * e.len / p.peri) - floor(v_budget * e.len / p.peri) AS frac
            FROM edges AS e
            CROSS JOIN peri AS p
            WHERE p.peri > 0
        ),
        remain AS (
            SELECT greatest(v_budget - coalesce(sum(base), 0), 0) AS left_n
            FROM shares
        ),
        extras AS (
            SELECT
                s.ord,
                s.x0,
                s.y0,
                s.x1,
                s.y1,
                s.len,
                s.base + CASE
                    WHEN row_number() OVER (ORDER BY s.frac DESC, s.ord) <= r.left_n THEN 1
                    ELSE 0
                END AS extra
            FROM shares AS s
            CROSS JOIN remain AS r
        ),
        ringed AS (
            SELECT
                e.*,
                coalesce(
                    lag(e.len) OVER (ORDER BY e.ord),
                    first_value(e.len) OVER (ORDER BY e.ord DESC)
                ) AS prev_len,
                coalesce(
                    lead(e.len) OVER (ORDER BY e.ord),
                    first_value(e.len) OVER (ORDER BY e.ord)
                ) AS next_len
            FROM extras AS e
        ),
        samples AS (
            SELECT
                e.ord,
                j.j,
                e.x0 + (j.j / (e.extra + 1.0)) * (e.x1 - e.x0) AS bx,
                e.y0 + (j.j / (e.extra + 1.0)) * (e.y1 - e.y0) AS by,
                CASE
                    WHEN e.len > 1e-6 THEN -(e.y1 - e.y0) / e.len
                    ELSE 0
                END AS nx,
                CASE
                    WHEN e.len > 1e-6 THEN (e.x1 - e.x0) / e.len
                    ELSE 0
                END AS ny,
                CASE
                    WHEN e.extra <= 0 OR j.j = 0 OR e.len <= 1e-6 THEN 0
                    ELSE least(
                        v_amp * e.len / (h.m * pi()),
                        0.05 * least(e.len, e.prev_len, e.next_len),
                        0.08 * least(v_hw, v_hh) * v_factor
                    ) * sin(h.m * pi() * j.j / (e.extra + 1.0)) * v_reach
                END AS off
            FROM ringed AS e
            CROSS JOIN LATERAL (
                SELECT least(v_humps, greatest(1, e.extra / 6)) AS m
            ) AS h
            CROSS JOIN LATERAL generate_series(0, e.extra) AS j(j)
        )
        SELECT
            array_agg(bx + nx * off ORDER BY ord, j),
            array_agg(by + ny * off ORDER BY ord, j)
        INTO v_px, v_py
        FROM samples;

        IF v_px IS NULL OR cardinality(v_px) < 3 THEN
            RETURN NULL;
        END IF;
    END IF;

    SELECT ST_Transform(
        ST_ForcePolygonCCW(
            ST_Translate(
                g.geom,
                v_ox - (ST_XMin(g.geom) + ST_XMax(g.geom)) / 2,
                v_oy - (ST_YMin(g.geom) + ST_YMax(g.geom)) / 2
            )
        ),
        v_proj,
        4674
    )
    INTO v_poly
    FROM (
        SELECT ST_Rotate(
            ST_MakePolygon(ST_AddPoint(ln.geom, ST_StartPoint(ln.geom))),
            radians(v_rot)
        ) AS geom
        FROM (
            SELECT ST_MakeLine(ST_MakePoint(u.x, u.y) ORDER BY u.ord) AS geom
            FROM unnest(v_px, v_py) WITH ORDINALITY AS u(x, y, ord)
        ) AS ln
        WHERE ln.geom IS NOT NULL
          AND ST_NPoints(ln.geom) >= 3
          AND NOT ST_Equals(ST_StartPoint(ln.geom), ST_EndPoint(ln.geom))
    ) AS g;

    -- The wave stays under the cap. The coarse outline is kept even when its
    -- closing point is the one vertex a very small cap cannot name.
    IF v_poly IS NOT NULL
       AND NOT ST_IsEmpty(v_poly)
       AND ST_NPoints(v_poly) > max_vertices
       AND ST_NPoints(v_poly) > v_n + 1 THEN
        RETURN NULL;
    END IF;

    IF v_poly IS NOT NULL
       AND NOT ST_IsEmpty(v_poly)
       AND ST_IsValid(v_poly, 0) THEN
        v_ring := ST_ExteriorRing(v_poly);
        IF v_ring IS NOT NULL AND ST_IsSimple(v_ring) THEN
            RETURN ST_Multi(v_poly)::geometry(MultiPolygon, 4674);
        END IF;
    END IF;
        v_try := v_try + 1;
    END LOOP;

    RETURN NULL;
EXCEPTION
    WHEN OTHERS THEN
        RETURN NULL;
END;
$fn$;
