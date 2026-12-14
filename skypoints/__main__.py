"""Command line:  python -m skypoints run | show"""
import argparse
from datetime import date
from pathlib import Path

from . import db, pipeline


def _print_query(cur, title, sql):
    cur.execute(sql)
    headers = [d[0] for d in cur.description]
    rows = [["" if v is None else str(v) for v in row] for row in cur.fetchall()]
    widths = [max(len(x) for x in col) for col in zip(headers, *rows)]
    print(f"\n== {title} ({len(rows)} rows)")
    for row in [headers] + rows:
        print("  ".join(v.ljust(w) for v, w in zip(row, widths)))


def show():
    conn = db.connect()
    try:
        with conn.cursor() as cur:
            for code in db.country_codes(cur):
                _print_query(cur, f"member_{code.lower()}",
                             f"SELECT id_namespace, member_id, member_name, tier_code, "
                             f"enrollment_date, last_flight_date FROM member_{code.lower()} "
                             "ORDER BY id_namespace, member_id")
            _print_query(cur, "redemptions joined to members",
                         "SELECT txn_id, member_id, member_name, country_code, miles_redeemed, "
                         "status, match_status FROM vw_redemption_with_member ORDER BY txn_id")
            _print_query(cur, "data quality issues",
                         "SELECT severity, rule_name, record_key, bad_value, source_file "
                         "FROM dq_issue ORDER BY issue_id DESC LIMIT 50")
            _print_query(cur, "file audit",
                         "SELECT source_file, status, rows_read, rows_ok, rows_rejected "
                         "FROM load_audit ORDER BY audit_id")
    finally:
        conn.close()


def main():
    parser = argparse.ArgumentParser(prog="skypoints")
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run", help="process every new file in the inbox")
    run.add_argument("--inbox", type=Path, default=Path("data/inbox"))
    run.add_argument("--as-of", type=date.fromisoformat, default=date.today(),
                     help="date used for Age and Stale_Member (YYYY-MM-DD)")
    sub.add_parser("show", help="print results")
    args = parser.parse_args()

    if args.command == "run":
        print(f"batch {pipeline.run_batch(args.inbox, args.as_of)} committed")
    else:
        show()


if __name__ == "__main__":
    main()
