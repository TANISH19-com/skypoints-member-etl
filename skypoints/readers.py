"""Turn input files into plain text records. No business rules live here."""
from __future__ import annotations

import csv
import hashlib
import json
import re
from datetime import date, datetime
from pathlib import Path
from typing import Iterator, NamedTuple, Optional

import openpyxl

# <SKYPOINTS>_<FEED>_<SOURCE>_<YYYYMMDD>_<HHMMSS>.<ext>
FILE_NAME = re.compile(
    r"^SKYPOINTS_(MEMBER|REDEMPTION)_([A-Z]+)_(\d{8})_(\d{6})\.(txt|csv|xlsx|json)$")

MEMBER_COLUMNS = [
    "member_name", "member_id", "enrollment_date", "last_flight_date", "tier_code",
    "agent_name", "state", "country", "post_code", "dob", "is_active", "customer_type",
]
# Header spellings seen across the feeds, compared with spaces/underscores removed.
ALIASES = {
    "membername": "member_name", "name": "member_name",
    "memberid": "member_id", "id": "member_id", "uniqueid": "member_id",
    "enrollmentdate": "enrollment_date", "dateofenrollment": "enrollment_date",
    "lastflightdate": "last_flight_date", "flightdate": "last_flight_date",
    "dateofflight": "last_flight_date",
    "tiercode": "tier_code", "tiertype": "tier_code",
    "agentname": "agent_name", "state": "state", "country": "country",
    "postcode": "post_code", "dob": "dob", "dateofbirth": "dob",
    "isactive": "is_active", "activemember": "is_active",
    "individualorcorporate": "customer_type",
}
REQUIRED = {"member_name", "member_id", "enrollment_date"}


class FileRejected(ValueError):
    """The whole file is unusable (bad name, header or JSON)."""


class FileInfo(NamedTuple):
    path: Path
    feed: str
    source: str
    file_ts: datetime


def parse_file_name(path: Path) -> FileInfo:
    match = FILE_NAME.match(path.name)
    if not match:
        raise FileRejected("file name does not match SKYPOINTS_<FEED>_<SOURCE>_YYYYMMDD_HHMMSS")
    feed, source, day, time, ext = match.groups()
    if (ext == "json") != (feed == "REDEMPTION"):
        raise FileRejected(f".{ext} is not valid for a {feed} feed")
    try:
        file_ts = datetime.strptime(day + time, "%Y%m%d%H%M%S")
    except ValueError as exc:
        raise FileRejected("invalid timestamp in file name") from exc
    return FileInfo(path, feed, source, file_ts)


def checksum(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def map_header(header: list) -> list:
    columns = []
    for name in header:
        key = re.sub(r"[\s_]", "", str(name or "")).lower()
        if key not in ALIASES:
            raise FileRejected(f"unknown column: {name!r}")
        columns.append(ALIASES[key])
    if len(set(columns)) != len(columns):
        raise FileRejected("two header columns map to the same field")
    missing = REQUIRED - set(columns)
    if missing:
        raise FileRejected(f"missing mandatory columns: {', '.join(sorted(missing))}")
    return columns


def to_text(value: object) -> Optional[str]:
    """Excel cells to text: real dates become ISO, 6152022 stays '6152022'."""
    if value is None:
        return None
    if isinstance(value, (datetime, date)):
        return value.strftime("%Y-%m-%d")
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    return str(value)


def _record(columns: list, values: list, row_no: int) -> dict:
    record = dict.fromkeys(MEMBER_COLUMNS)
    error = None
    if len(values) != len(columns):
        error = f"expected {len(columns)} fields, got {len(values)}"
    record.update(zip(columns, values))
    record.update(row_no=row_no, structural_error=error)
    return record


def _read_pipe(path: Path) -> Iterator[dict]:
    with path.open(encoding="utf-8-sig") as handle:
        header = handle.readline().rstrip("\r\n").split("|")
        if header[:2] != ["", "H"]:
            raise FileRejected("first line is not a |H| header record")
        columns = map_header(header[2:])
        for row_no, line in enumerate(handle, start=2):
            fields = line.rstrip("\r\n").split("|")
            if fields == [""]:
                continue
            if fields[:2] != ["", "D"]:
                raise FileRejected(f"line {row_no} is not a |D| detail record")
            yield _record(columns, fields[2:], row_no)


def _read_table(rows: Iterator) -> Iterator[dict]:
    header = list(next(rows, []))
    while header and header[-1] in (None, ""):
        header.pop()
    columns = map_header(header)
    for row_no, row in enumerate(rows, start=2):
        values = [to_text(v) for v in row]
        while len(values) > len(columns) and values[-1] in (None, ""):
            values.pop()
        if any(v not in (None, "") for v in values):
            yield _record(columns, values, row_no)


def read_members(path: Path) -> Iterator[dict]:
    if path.suffix == ".txt":
        yield from _read_pipe(path)
    elif path.suffix == ".csv":
        with path.open(encoding="utf-8-sig", newline="") as handle:
            yield from _read_table(csv.reader(handle))
    else:
        book = openpyxl.load_workbook(path, read_only=True, data_only=True)
        try:
            yield from _read_table(book.worksheets[0].iter_rows(values_only=True))
        finally:
            book.close()


def read_redemptions(path: Path) -> list:
    """Accepts one object (as in the spec) or an array of objects."""
    try:
        data = json.loads(path.read_text(encoding="utf-8-sig"))
    except json.JSONDecodeError as exc:
        raise FileRejected(f"invalid JSON: {exc}") from exc
    payloads = data if isinstance(data, list) else [data]
    for payload in payloads:
        if not isinstance(payload, dict) or not isinstance(payload.get("redemptions"), list):
            raise FileRejected("each payload needs a 'redemptions' array")
    return payloads


def _text(value: object) -> Optional[str]:
    """JSON scalar to text, as MySQL's JSON_TABLE did. Objects and arrays become None."""
    if value is None or isinstance(value, (dict, list)):
        return None
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def flatten_redemptions(payloads: list) -> Iterator[tuple]:
    """One tuple per transaction: (seq, member_id, feed_date, txn_id, txn_date, partner, miles, status).

    Values stay text; the SQL step validates and converts them. A transaction that is
    not a JSON object still yields a row (all empty) so it is rejected and counted.
    """
    for payload in payloads:
        member_id = _text(payload.get("member_id"))
        feed_date = _text(payload.get("feed_date"))
        for seq, txn in enumerate(payload["redemptions"], start=1):
            txn = txn if isinstance(txn, dict) else {}
            yield (seq, member_id, feed_date, _text(txn.get("txn_id")), _text(txn.get("txn_date")),
                   _text(txn.get("partner")), _text(txn.get("miles_redeemed")), _text(txn.get("status")))
