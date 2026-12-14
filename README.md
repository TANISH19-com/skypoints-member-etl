# SkyPoints loyalty data pipeline

Loads daily member files and the partner redemption JSON, validates them, keeps the
latest record per member and splits members into per-country tables.

## Run it locally

Needs Python 3.10+ and MySQL 8.0+ (your own server, or `docker compose up -d`).

First create the database and tables: open `sql/mysql/01_schema.sql` in MySQL Workbench
and run the whole script once.

```bash
python -m venv .venv
source .venv/bin/activate            # Windows PowerShell: .venv\Scripts\Activate.ps1
pip install -r requirements.txt

export MYSQL_PASSWORD=your_password  # Windows PowerShell: $env:MYSQL_PASSWORD="your_password"

python -m skypoints run --as-of 2026-12-14
python -m skypoints show
python -m pytest -v                  # uses a separate database, skypoints_test
```

Other settings: `MYSQL_USER` (root), `MYSQL_HOST` (127.0.0.1), `MYSQL_PORT` (3306),
`MYSQL_DATABASE` (skypoints). With Docker the password is `skypoints`.
Database tests are skipped if MySQL is unreachable; set `REQUIRE_DB=1` to fail instead.

## Expected result for the sample inbox

| Table | Rows |
|---|---|
| member_ind | 4 |
| member_usa | 4 |
| member_aus | 3 |
| member_can | 1 |
| member_phl | 1 |

One row is rejected (enrollment date `2021-13-13`) and one DOB warning is logged (`NULL`).

## Layout

| Path | What it does |
|---|---|
| `skypoints/readers.py` | File name and header checks; files to text records |
| `skypoints/pipeline.py` | One transaction per batch: land, run SQL, sync, reconcile |
| `skypoints/db.py` | Connection and SQL helpers |
| `sql/mysql/01_schema.sql` | All DDL: database, tables, country tables, views (run by hand) |
| `sql/mysql/02_stage_members.sql` | Date parsing, validation, Age, Stale_Member |
| `sql/mysql/03_merge_members.sql` | Latest record wins, history |
| `sql/mysql/04_redemptions.sql` | JSON flattening and upsert |
| `sql/snowflake/` | Production design (**not executed**) |

Scripts 02 to 04 rely on session variables set by Python, so run them through the CLI.
Use MySQL Workbench to inspect the tables.

## File name specification

`SKYPOINTS_<MEMBER|REDEMPTION>_<SOURCE>_<YYYYMMDD>_<HHMMSS>.<txt|csv|xlsx|json>`
Sources: GLOBAL, IND, USA, AUS. The sample workbooks were renamed to follow this.

## Assumptions

- The key is Member ID, although the spec marks Member Name: names are not unique.
- IDs in the three country workbooks restart at 1 and name different people, so each
  workbook has its own ID namespace. Members in the GLOBAL feed share one.
- Enrollment and flight dates in the GLOBAL feed are YYYYMMDD; DOB is MMDDYYYY.
- "Latest" means newest file timestamp, then newest flight date.
- No flight date means Stale_Member is unknown (NULL), not true or false.
- Redemptions join to GLOBAL members.
