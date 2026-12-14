# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

Requires Python 3.10+ and MySQL 8.0+ (own server, or `docker compose up -d`; Docker password is `skypoints`).

```bash
pip install -r requirements.txt
# One-time: run sql/mysql/01_schema.sql by hand (e.g. MySQL Workbench) to create DB, tables, views
export MYSQL_PASSWORD=...          # also MYSQL_USER, MYSQL_HOST, MYSQL_PORT, MYSQL_DATABASE

python -m skypoints run --as-of 2026-12-14   # process new files in data/inbox (--inbox to override)
python -m skypoints show                     # print country tables, redemptions, DQ issues, audit
python -m pytest -v                          # DB tests use a separate DB, skypoints_test
python -m pytest tests/test_readers.py -v    # no DB needed
python -m pytest tests/test_pipeline.py::<test_name> -v   # single test
```

DB tests are skipped when MySQL is unreachable; set `REQUIRE_DB=1` to make that a failure.

## Architecture

Daily loyalty-data pipeline: member files (txt/csv/xlsx) and a partner redemption JSON are landed raw, validated and merged in SQL, then split into per-country tables.

- `skypoints/readers.py` — file-name spec (`SKYPOINTS_<MEMBER|REDEMPTION>_<SOURCE>_<YYYYMMDD>_<HHMMSS>.<ext>`), header checks, files → text records. Raises `FileRejected` for bad files.
- `skypoints/pipeline.py` — `run_batch` does everything in **one transaction** (all-or-nothing). Per file: checksum dedupe against `load_audit` (already-loaded files are skipped), land into `raw_member`/`raw_redemption` under a SAVEPOINT (rejected files roll back to the savepoint and are audited as REJECTED). Then runs SQL scripts 02 → 03 → `_sync_country_tables` → 04, then `_reconcile` (landed rows must equal staged + rejected, else the batch fails).
- `skypoints/db.py` — connection, `run_script`, country-table helpers.
- `sql/mysql/` — the real logic. `02` parses dates/validates/computes Age and Stale_Member; `03` latest-record-wins merge plus history; `04` flattens redemption JSON and upserts. **Scripts 02–04 depend on session variables (`@batch_id`, `@as_of`) and temp tables (e.g. `tmp_apply`) set up by Python**, so they must run via the CLI, not standalone.
- Country tables (`member_<code>`) are dynamic, driven by `ref_source`/`db.country_codes`; changed members are deleted from all country tables and reinserted into the one matching their current country.
- `sql/snowflake/` is the production design and is **not executed**.

## Domain rules worth knowing

- Member key is `(id_namespace, member_id)`, not name. Each country workbook (IND/USA/AUS) has its own ID namespace (IDs restart at 1); GLOBAL feed members share one.
- GLOBAL feed: enrollment/flight dates are `YYYYMMDD`, DOB is `MMDDYYYY`.
- "Latest" = newest file timestamp, then newest flight date.
- No flight date → `Stale_Member` is NULL (unknown), not true/false.
- Redemptions join to GLOBAL members.
- Expected sample-inbox result (README): member_ind 4, usa 4, aus 3, can 1, phl 1; one row rejected (enrollment date `2021-13-13`), one DOB warning (`NULL`).
