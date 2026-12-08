#!/usr/bin/env python3
"""Render config/adopter/adopter-config.yaml from the fake Brasil template."""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path
from typing import Any

try:
    import yaml
except ImportError:
    print("Error: the Python 'yaml' module is required. Install PyYAML.", file=sys.stderr)
    raise SystemExit(1)

CORE_SCRIPTS = Path(__file__).resolve().parents[2]
if str(CORE_SCRIPTS) not in sys.path:
    sys.path.insert(0, str(CORE_SCRIPTS))

from apply_adopter_config import dump_yaml  # noqa: E402

AOI_WHERE_LINKED = "cd_mun IN (SELECT cd_mun FROM geo.municipio)"
LAYER_WHERE_LINKED = (
    "cd_imovel IN (SELECT i.cd_imovel FROM geo.limite_imovel i "
    "JOIN geo.municipio m ON m.cd_mun = i.cd_mun)"
)
LAYER_WHERE_ALL = "cd_imovel IN (SELECT i.cd_imovel FROM geo.limite_imovel i)"

DISABLED_THEME = {
    1: {"layer": None, "label": "Theme 1", "unit_of_measurement": "m²", "accent_color": "#cf95e5"},
    2: {"layer": None, "label": "Theme 2", "unit_of_measurement": "m²", "accent_color": "#a698e5"},
    3: {"layer": None, "label": "Theme 3", "unit_of_measurement": "m²", "accent_color": "#91c9e5"},
    4: {"layer": None, "label": "Theme 4", "unit_of_measurement": "m²", "accent_color": "#8ce5b5"},
}


def load_template(path: Path) -> dict[str, Any]:
    data = yaml.safe_load(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise SystemExit(f"Template inválido: {path}")
    return data


def jdbc_url(mode: str, host_port: str, db_name: str, container: str) -> str:
    if mode == "docker":
        return f"jdbc:postgresql://{container}:5432/{db_name}"
    return f"jdbc:postgresql://localhost:{host_port}/{db_name}"


def apply_link_mun(config: dict[str, Any], link_mun: bool) -> None:
    aoi = config["etl"]["area_of_interest"]
    if link_mun:
        aoi["territory_level_3_column"] = "cd_mun"
        aoi["where_clause"] = AOI_WHERE_LINKED
        layer_where = LAYER_WHERE_LINKED
    else:
        aoi.pop("territory_level_3_column", None)
        aoi["where_clause"] = "1=1"
        layer_where = LAYER_WHERE_ALL
    for entry in config["etl"].get("layers") or []:
        if isinstance(entry, dict):
            entry["where_clause"] = layer_where


def apply_environmental_layers(config: dict[str, Any], enabled: bool) -> None:
    kpis = config["installation"]["kpis"]
    if enabled:
        kpis["theme_count"] = 3
        return
    config["etl"]["layers"] = []
    kpis["theme_count"] = 0
    for index, payload in DISABLED_THEME.items():
        kpis[f"theme_{index}"] = dict(payload)


def render(
    template: dict[str, Any],
    *,
    jdbc: str,
    link_mun: bool,
    environmental: bool,
    host_port: str,
    db_name: str,
    container: str,
    db_user: str,
    db_password: str,
) -> dict[str, Any]:
    env = template["environment"]
    env["source_jdbc_url"] = jdbc_url(jdbc, host_port, db_name, container)
    env["source_db_user"] = db_user
    env["source_db_password"] = db_password
    apply_environmental_layers(template, environmental)
    apply_link_mun(template, link_mun)
    return template


def write_atomic(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    tmp.replace(path)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--template", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--jdbc", choices=("docker", "host"), default="docker")
    parser.add_argument("--link-mun", type=int, choices=(0, 1), default=1)
    parser.add_argument("--environmental-layers", type=int, choices=(0, 1), default=1)
    parser.add_argument("--host-port", default=os.environ.get("FAKE_BRASIL_SOURCE_HOST_PORT", "20659"))
    parser.add_argument("--db-name", default=os.environ.get("FAKE_BRASIL_SOURCE_DB", "fake_brasil_source"))
    parser.add_argument(
        "--container",
        default=os.environ.get("FAKE_SOURCE_CONTAINER", "dsp-source-fake-brasil"),
    )
    parser.add_argument("--db-user", default=os.environ.get("FAKE_BRASIL_SOURCE_USER", "fake_brasil"))
    parser.add_argument(
        "--db-password",
        default=os.environ.get("FAKE_BRASIL_SOURCE_PASSWORD", "fake_brasil"),
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    if not args.template.is_file():
        print(f"Template não encontrado: {args.template}", file=sys.stderr)
        raise SystemExit(1)
    config = render(
        load_template(args.template),
        jdbc=args.jdbc,
        link_mun=bool(args.link_mun),
        environmental=bool(args.environmental_layers),
        host_port=str(args.host_port),
        db_name=args.db_name,
        container=args.container,
        db_user=args.db_user,
        db_password=args.db_password,
    )
    write_atomic(args.output, dump_yaml(config))
    print(str(args.output))


if __name__ == "__main__":
    main()
