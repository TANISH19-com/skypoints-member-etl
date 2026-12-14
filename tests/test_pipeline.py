"""Integration tests against a real MySQL. They use (and drop) skypoints_test only."""
import json
import os
import shutil
from datetime import date
from itertools import count
from pathlib import Path

import pymysql
import pytest

from skypoints import db, pipeline

INBOX = Path(__file__).resolve().parent.parent / "data" / "inbox"
AS_OF = date(2026, 12, 14)
HEADER = "|H|Member_Name|Member_Id|Enrollment_Date|Last_Flight_Date|Tier_Code|Country|DOB|Is_Active\n"


def build_test_schema():
    """Recreate skypoints_test from the schema script (the app itself creates no tables)."""
    script = (db.SQL_DIR / "01_schema.sql").read_text(encoding="utf-8")
    script = script.replace("EXISTS skypoints ", "EXISTS skypoints_test ")
    script = script.replace("USE skypoints;", "USE skypoints_test;")
    conn = db.connect(use_database=False)
    try:
        with conn.cursor() as cur:
            cur.execute("DROP DATABASE IF EXISTS skypoints_test;\n" + script)
            while cur.nextset():
                pass
        conn.commit()
    finally:
        conn.close()


@pytest.fixture(autouse=True)
def fresh_db(monkeypatch):
    monkeypatch.setenv("MYSQL_DATABASE", "skypoints_test")
    try:
        build_test_schema()
    except pymysql.err.OperationalError as exc:
        if os.getenv("REQUIRE_DB"):
            raise
        pytest.skip(f"MySQL not reachable: {exc}")


def query(sql):
    conn = db.connect()
    try:
        with conn.cursor() as cur:
            cur.execute(sql)
            return list(cur.fetchall())
    finally:
        conn.close()


@pytest.fixture
def feed(tmp_path):
    seq = count()

    def run(rows=None, day="20260101", redemptions=None):
        inbox = tmp_path / str(next(seq))
        inbox.mkdir()
        if rows:
            (inbox / f"SKYPOINTS_MEMBER_GLOBAL_{day}_000000.txt").write_text(
                HEADER + "".join(f"|D|{r}\n" for r in rows))
        if redemptions:
            (inbox / f"SKYPOINTS_REDEMPTION_GLOBAL_{day}_000000.json").write_text(
                json.dumps(redemptions))
        pipeline.run_batch(inbox, AS_OF)

    return run


def row(member_id="M1", country="IND", flight="20260101", enrolled="20200101", dob="03051985"):
    return f"Alex|{member_id}|{enrolled}|{flight}|GLD|{country}|{dob}|A"


def test_supplied_files_and_pdf_samples():
    pipeline.run_batch(INBOX, AS_OF)
    sizes = {c: query(f"SELECT COUNT(*) FROM member_{c}")[0][0]
             for c in ("ind", "usa", "aus", "can", "phl")}
    assert sizes == {"ind": 4, "usa": 4, "aus": 3, "can": 1, "phl": 1}
    assert query("SELECT record_key, bad_value FROM dq_issue WHERE severity='ERROR'") == [
        ("2", "2021-13-13")]
    assert query("SELECT COUNT(*) FROM vw_redemption_with_member WHERE match_status='MATCHED'") == [(2,)]
    assert query("SELECT age, stale_member FROM stg_member WHERE member_id='223457'") == [(41, 1)]


def test_move_then_late_older_record(feed):
    feed([row(country="IND", flight="20230501")], day="20260101")
    feed([row(country="USA", flight="20261115")], day="20260301")
    feed([row(country="IND", flight="20220101")], day="20260201")  # arrives late
    assert query("SELECT country_code FROM member_current") == [("USA",)]
    assert query("SELECT COUNT(*) FROM member_ind") == [(0,)]
    assert query("SELECT COUNT(*) FROM member_usa") == [(1,)]


def test_replaying_a_file_changes_nothing(tmp_path):
    inbox = shutil.copytree(INBOX, tmp_path / "in")
    pipeline.run_batch(inbox, AS_OF)
    before = query("SELECT COUNT(*) FROM member_history")
    pipeline.run_batch(inbox, AS_OF)
    assert query("SELECT COUNT(*) FROM member_history") == before


def test_validation_rules(feed):
    feed([row("DUP"), row("DUP", "USA"), row("NOENR", enrolled=""),
          row("FEB30", enrolled="20210230"), row("NOWHERE", country="XXX"),
          row("BADDOB", dob="13451985"), row("NOFLIGHT", flight="")])
    loaded = {r[0] for r in query("SELECT member_id FROM member_current")}
    assert loaded == {"BADDOB", "NOFLIGHT"}
    assert query("SELECT stale_member FROM stg_member WHERE member_id='NOFLIGHT'") == [(None,)]


def test_redemption_status_never_goes_backwards(feed):
    def payload(status, feed_date, txn_date="20260101"):
        return {"member_id": "M1", "feed_date": feed_date, "redemptions": [
            {"txn_id": "T1", "txn_date": txn_date, "partner": "AeroLink",
             "miles_redeemed": 100, "status": status}]}

    feed(redemptions=payload("COMPLETED", "20260102"), day="20260102")
    feed(redemptions=payload("PENDING", "20260103"), day="20260103")
    feed(redemptions=payload("COMPLETED", "20260104", txn_date="20261313"), day="20260104")
    assert query("SELECT status FROM redemption_txn") == [("COMPLETED",)]
    assert query("SELECT COUNT(*) FROM dq_issue WHERE rule_name='BAD_TXN_DATE'") == [(1,)]
