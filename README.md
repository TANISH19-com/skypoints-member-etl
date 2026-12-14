# SkyPoints member ETL

A small batch pipeline for the SkyPoints loyalty programme. It picks up daily member
files (txt, csv, xlsx) and a partner redemption file (json), validates every row,
keeps the latest record per member, and splits members into one table per country.

Python reads the files and drives the run. MySQL does the validation and merging.
A Snowflake version of the same design is in `sql/snowflake/` but is not executed.

## Quick start

Requires Python 3.10+ and MySQL 8.0+ (your own server, or `docker compose up -d`).

1. Create the database and tables: run `sql/mysql/01_schema.sql` once, for example in
   MySQL Workbench.
2. Install and run:

```bash
python -m venv .venv
source .venv/bin/activate            # Windows PowerShell: .venv\Scripts\Activate.ps1
pip install -r requirements.txt

export MYSQL_PASSWORD=your_password  # Windows PowerShell: $env:MYSQL_PASSWORD="your_password"

python -m skypoints run --as-of 2026-12-14   # load everything in data/inbox
python -m skypoints show                     # print tables, issues and audit
python -m pytest -v                          # uses a separate database, skypoints_test
```

| Setting | Default |
|---|---|
| `MYSQL_USER` | `root` |
| `MYSQL_HOST` | `127.0.0.1` |
| `MYSQL_PORT` | `3306` |
| `MYSQL_DATABASE` | `skypoints` |
| `MYSQL_PASSWORD` | none (`skypoints` when using Docker) |

`run` also accepts `--inbox <folder>`. Database tests are skipped when MySQL is not
reachable; set `REQUIRE_DB=1` to make that a failure instead.

## How a run works

```
data/inbox/*  ->  raw_member / raw_redemption_txn  ->  stg_member  ->  member_current + member_history
                       (land as text)            (validate)             |
                                                                        +->  member_<country>
raw_redemption_txn  ->  redemption_txn  ->  vw_redemption_with_member
```

1. **Land.** Each file is read as plain text into a raw table. Nothing is converted at
   this step, so a bad value never stops a file from loading.
2. **Validate** (`02_stage_members.sql`). Dates are parsed, rules are checked, and
   `Age` and `Stale_Member` are calculated. Failing rows go to `dq_issue`.
3. **Merge** (`03_merge_members.sql`). The latest record per member replaces the
   current one, and the change is written to `member_history`.
4. **Split.** Changed members are removed from every country table and inserted into
   the one for their current country.
5. **Redemptions** (`04_redemptions.sql`). Python flattens the JSON to one row per
   transaction while landing it; the SQL validates and upserts by `txn_id`.
6. **Reconcile.** Landed rows must equal staged plus rejected rows, otherwise the whole
   batch fails.

The whole batch is one database transaction: it lands completely or not at all.
Scripts 02 to 04 use session variables and temporary tables that Python sets up, so
run them through the CLI, not on their own.

## Data quality

Rows are never silently dropped. Every problem is recorded in `dq_issue` with the rule
name, the bad value and the source file.

| Severity | What happens | Examples |
|---|---|---|
| ERROR | The row is rejected | missing name or ID, impossible or future enrollment date, unknown country, duplicate ID in one file, value too long, wrong column count |
| WARN | The row loads and the bad optional value becomes NULL | invalid or literal `NULL` DOB, bad flight date, unknown tier, bad post code, bad active flag |

A whole file is rejected, and audited as `REJECTED`, if its name, extension, header
or JSON is invalid. Re-running the same file is safe: files are identified by a SHA-256
checksum and skipped if already loaded (see `load_audit`).

## File name format

`SKYPOINTS_<MEMBER|REDEMPTION>_<SOURCE>_<YYYYMMDD>_<HHMMSS>.<txt|csv|xlsx|json>`

Sources are `GLOBAL`, `IND`, `USA` and `AUS`. Member feeds use txt, csv or xlsx,
and redemption feeds use json. Header spellings are matched flexibly (for example
`Member_Id`, `Member ID` and `Unique ID` all work).

## Expected result for the sample inbox

Run with `--as-of 2026-12-14`:

| Table | Rows |
|---|---|
| member_ind | 4 |
| member_usa | 4 |
| member_aus | 3 |
| member_can | 1 |
| member_phl | 1 |

One row is rejected (enrollment date `2021-13-13`) and one DOB warning is logged (`NULL`).

## Assumptions

- **Key.** Member ID identifies a member, although the spec marks Member Name as the
  key. Names are not unique.
- **ID namespaces.** IDs in the three country workbooks restart at 1 and name different
  people, so each workbook has its own namespace. Members in the GLOBAL feed share one.
  The real key is `(id_namespace, member_id)`.
- **Date formats.** In the GLOBAL feed, enrollment and flight dates are `YYYYMMDD` and
  DOB is `MMDDYYYY`. Formats per source are stored in `ref_source`.
- **"Latest" record.** Newest file timestamp wins, then newest flight date.
- **Stale member.** More than 90 days since the last flight at the as-of date. With no
  flight date, `Stale_Member` is NULL (unknown), not true or false.
- **Redemptions** are joined to GLOBAL members.
- **As-of date.** `--as-of` is used for Age, Stale_Member and "date in the future"
  checks, so results are reproducible.

## Project layout

| Path | Purpose |
|---|---|
| `skypoints/readers.py` | File name and header checks; files to text records |
| `skypoints/pipeline.py` | One transaction per batch: land, run SQL, split, reconcile |
| `skypoints/db.py` | Connection and SQL helpers |
| `skypoints/__main__.py` | Command line (`run`, `show`) |
| `sql/mysql/` | Schema (run by hand) and the three processing scripts |
| `sql/snowflake/` | Production design, **not executed** |
| `tests/` | Reader tests (no database) and end-to-end pipeline tests |
| `data/inbox/` | Sample input files |
