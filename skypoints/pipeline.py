"""Orchestration: load new files into raw tables, then run the SQL steps.

A batch is one transaction: it lands completely or not at all.
"""
from __future__ import annotations

import json
import uuid
import zipfile
from datetime import date
from itertools import islice
from pathlib import Path

from . import db, readers

CHUNK = 5000
RAW_FIELDS = readers.MEMBER_COLUMNS + ["row_no", "structural_error"]


def _chunks(iterable, size=CHUNK):
    iterator = iter(iterable)
    while block := list(islice(iterator, size)):
        yield block


def _audit(cur, batch_id, name, digest, status, read=0, message=None):
    cur.execute(
        "INSERT INTO load_audit (batch_id, source_file, checksum, status, rows_read, message) "
        "VALUES (%s,%s,%s,%s,%s,%s)", (batch_id, name, digest, status, read, message))


def _land_members(cur, info, batch_id) -> int:
    columns = ["batch_id", "source_code", "source_file", "file_ts"] + RAW_FIELDS
    sql = (f"INSERT INTO raw_member ({', '.join(columns)}) "
           f"VALUES ({', '.join(['%s'] * len(columns))})")
    count = 0
    for block in _chunks(readers.read_members(info.path)):
        head = (batch_id, info.source, info.path.name, info.file_ts)
        cur.executemany(sql, [head + tuple(r[f] for f in RAW_FIELDS) for r in block])
        count += len(block)
    return count


def _land_redemptions(cur, info, batch_id) -> int:
    sql = ("INSERT INTO raw_redemption_txn (batch_id, source_file, seq, member_id, feed_date, "
           "txn_id, txn_date, partner, miles, status) VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)")
    head = (batch_id, info.path.name)
    rows = readers.flatten_redemptions(readers.read_redemptions(info.path))
    count = 0
    for block in _chunks(rows):
        cur.executemany(sql, [head + row for row in block])
        count += len(block)
    return count


def _land_file(cur, path, batch_id, sources) -> None:
    digest = readers.checksum(path)
    cur.execute("SELECT 1 FROM load_audit WHERE checksum=%s AND status='LOADED' LIMIT 1", (digest,))
    if cur.fetchone():
        print(f"  skipped (already loaded): {path.name}")
        return
    cur.execute("SAVEPOINT file_start")
    try:
        info = readers.parse_file_name(path)
        if info.feed == "MEMBER":
            if info.source not in sources:
                raise readers.FileRejected(f"unknown source '{info.source}'")
            count = _land_members(cur, info, batch_id)
        else:
            count = _land_redemptions(cur, info, batch_id)
    except (readers.FileRejected, UnicodeDecodeError, zipfile.BadZipFile) as exc:
        cur.execute("ROLLBACK TO SAVEPOINT file_start")
        _audit(cur, batch_id, path.name, digest, "REJECTED", message=str(exc)[:500])
        print(f"  REJECTED {path.name}: {exc}")
        return
    _audit(cur, batch_id, path.name, digest, "LOADED", count)
    print(f"  landed {count} record(s): {path.name}")


def _sync_country_tables(cur) -> None:
    cols = db.COUNTRY_COLUMNS
    selected = ", ".join(f"m.{c.strip()}" for c in cols.split(","))
    codes = db.country_codes(cur)
    # Remove every changed member from all tables first, then insert into the new one.
    for code in codes:
        cur.execute(
            f"DELETE t FROM member_{code.lower()} t JOIN tmp_apply a "
            "ON a.id_namespace = t.id_namespace AND a.member_id = t.member_id")
    for code in codes:
        cur.execute(
            f"INSERT INTO member_{code.lower()} ({cols}) "
            f"SELECT {selected} FROM member_current m JOIN tmp_apply a "
            "ON a.id_namespace = m.id_namespace AND a.member_id = m.member_id "
            "WHERE m.country_code = %s", (code,))


def _reconcile(cur, batch_id) -> None:
    """Every landed row must end up either staged or rejected."""
    # Member files reject rows; redemption files reject individual transactions.
    cur.execute(
        """UPDATE load_audit a SET rows_rejected =
             (SELECT IF(a.source_file LIKE 'SKYPOINTS\\_REDEMPTION%%',
                        COUNT(*), COUNT(DISTINCT e.raw_id))
                FROM dq_issue e WHERE e.batch_id = a.batch_id
                 AND e.source_file = a.source_file AND e.severity = 'ERROR')
           WHERE a.batch_id = %s AND a.status = 'LOADED'""", (batch_id,))
    cur.execute("UPDATE load_audit SET rows_ok = rows_read - rows_rejected "
                "WHERE batch_id=%s AND status='LOADED'", (batch_id,))
    cur.execute(
        """SELECT (SELECT COUNT(*) FROM raw_member WHERE batch_id=%s),
                  (SELECT COUNT(*) FROM stg_member WHERE batch_id=%s),
                  (SELECT COUNT(DISTINCT e.raw_id) FROM dq_issue e
                     JOIN raw_member r ON r.raw_id=e.raw_id AND r.source_file=e.source_file
                    WHERE e.batch_id=%s AND r.batch_id=%s AND e.severity='ERROR'
)""",
        (batch_id,) * 4)
    landed, staged, rejected = cur.fetchone()
    if landed != staged + rejected:
        raise RuntimeError(f"reconciliation failed: {landed} landed, {staged} staged, {rejected} rejected")


def run_batch(inbox: Path, as_of: date) -> str:
    if not inbox.is_dir():
        raise FileNotFoundError(f"inbox folder not found: {inbox}")
    batch_id = uuid.uuid4().hex
    files = sorted(p for p in inbox.iterdir() if p.is_file() and not p.name.startswith((".", "~")))
    conn = db.connect()
    try:
        with conn.cursor() as cur:
            cur.execute("SET @batch_id = %s, @as_of = %s", (batch_id, as_of))
            cur.execute("SELECT source_code FROM ref_source")
            sources = {row[0] for row in cur.fetchall()}
            for path in files:
                _land_file(cur, path, batch_id, sources)
            db.run_script(cur, "02_stage_members.sql")
            db.run_script(cur, "03_merge_members.sql")
            _sync_country_tables(cur)
            db.run_script(cur, "04_redemptions.sql")
            _reconcile(cur, batch_id)
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()
    return batch_id
