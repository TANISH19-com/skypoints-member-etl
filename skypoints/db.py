"""MySQL connection and SQL helpers. Settings come from environment variables."""
from __future__ import annotations

import os
import re
from pathlib import Path

import pymysql
from pymysql.constants import CLIENT

SQL_DIR = Path(__file__).resolve().parent.parent / "sql" / "mysql"

COUNTRY_COLUMNS = (
    "id_namespace, member_id, member_name, country_code, enrollment_date, last_flight_date, "
    "tier_code, agent_name, state, post_code, dob, is_active, customer_type")


def database_name() -> str:
    name = os.getenv("MYSQL_DATABASE", "skypoints")
    if not re.fullmatch(r"[A-Za-z0-9_]+", name):
        raise ValueError("MYSQL_DATABASE may contain only letters, digits and _")
    return name


def connect(use_database: bool = True) -> pymysql.connections.Connection:
    params = dict(
        user=os.getenv("MYSQL_USER", "root"),
        password=os.getenv("MYSQL_PASSWORD", ""),
        charset="utf8mb4",
        autocommit=False,
        client_flag=CLIENT.MULTI_STATEMENTS,
    )
    if os.getenv("MYSQL_SOCKET"):
        params["unix_socket"] = os.environ["MYSQL_SOCKET"]
    else:
        params["host"] = os.getenv("MYSQL_HOST", "127.0.0.1")
        params["port"] = int(os.getenv("MYSQL_PORT", "3306"))
    if use_database:
        params["database"] = database_name()
    return pymysql.connect(**params)


def run_script(cursor, file_name: str) -> None:
    cursor.execute((SQL_DIR / file_name).read_text(encoding="utf-8"))
    while cursor.nextset():
        pass


def country_codes(cursor) -> list:
    cursor.execute("SELECT DISTINCT country_code FROM ref_country ORDER BY country_code")
    codes = [row[0] for row in cursor.fetchall()]
    # Codes become table names, so refuse anything but three letters.
    bad = [c for c in codes if not re.fullmatch(r"[A-Z]{3}", c)]
    if bad:
        raise ValueError(f"invalid country codes in ref_country: {bad}")
    return codes
