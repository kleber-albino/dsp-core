-- Empty stub for the next phase (AOI / property boundary load).
CREATE TABLE IF NOT EXISTS geo.limite_imovel (
    cd_imovel     VARCHAR(64) PRIMARY KEY,
    cd_mun        VARCHAR(7)  NOT NULL,
    nm_imovel     TEXT,
    status        VARCHAR(12) NOT NULL,
    geom          geometry(MultiPolygon, 4674),
    dt_criacao    TIMESTAMPTZ NOT NULL,
    dt_atualizacao TIMESTAMPTZ
);