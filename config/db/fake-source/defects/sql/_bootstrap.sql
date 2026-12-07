-- Idempotent helpers for defect injection (requires geo_sample from generate-fake-aoi helpers).
CREATE SCHEMA IF NOT EXISTS geo_sample;

DROP TABLE IF EXISTS geo_sample.defect_apply_log;
CREATE TABLE geo_sample.defect_apply_log (
    defect_id   varchar(64) NOT NULL,
    entity_type varchar(32) NOT NULL,
    entity_key  text        NOT NULL,
    detail      jsonb,
    applied_at  timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION geo_sample.defect_mun_rank(cd_mun text, seed integer, salt text)
RETURNS double precision
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT (
        ('x' || left(md5(salt || '|' || seed::text || '|' || cd_mun), 8))::bit(32)::bigint::float8
        / 4294967296.0
    );
$$;