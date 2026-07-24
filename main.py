"""MXB daily report. Reads mxbuild.reporting.daily_report, renders HTML, sends via Resend.

Env vars:
  RESEND_API_KEY   - Resend API key
  REPORT_FROM      - e.g. "MXB Reports <reports@mxbuild.co>" (domain must be verified in Resend)
  REPORT_TO        - comma-separated recipients
  GCP_PROJECT      - defaults to mxbuild
"""

import os
import sys
from datetime import date, timedelta
from zoneinfo import ZoneInfo
from datetime import datetime

from google.cloud import bigquery
from jinja2 import Environment, FileSystemLoader
import resend

PROJECT = os.environ.get("GCP_PROJECT", "mxbuild")
TABLE = f"{PROJECT}.reporting.daily_report"
TZ = ZoneInfo("America/Chicago")


def fetch_rows(client: bigquery.Client) -> list[dict]:
    sql = f"""
        SELECT *
        FROM `{TABLE}`
        WHERE day >= DATE_SUB(CURRENT_DATE('America/Chicago'), INTERVAL 8 DAY)
        ORDER BY day DESC
    """
    return [dict(r) for r in client.query(sql).result()]


def build_context(rows: list[dict]) -> dict:
    if not rows:
        raise RuntimeError("daily_report is empty; scheduled query likely failed")

    yesterday = rows[0]  # most recent day (D-1, preliminary)
    d2 = rows[1] if len(rows) > 1 else None  # D-2, locked

    # Freshness check: rows[0] should be D-1. If the source table hasn't been
    # refreshed, the freshest day lags behind, and the "Daily" report would
    # silently show old numbers. Flag it so recipients aren't misled.
    expected_latest = datetime.now(TZ).date() - timedelta(days=1)  # D-1 (CT)
    days_behind = (expected_latest - yesterday["day"]).days
    stale = {
        "is_stale": days_behind >= 1,
        "latest_day": yesterday["day"],
        "days_behind": days_behind,
    }

    last7 = rows[:7]
    wk = {
        "total_spend": sum(r["meta_spend"] + r["google_spend"] for r in last7),
        "meta_spend": sum(r["meta_spend"] for r in last7),
        "google_spend": sum(r["google_spend"] for r in last7),
        "accounts": sum(r["accounts_created"] for r in last7),
        "first_estimates": sum(r["first_estimates"] for r in last7),
        "subs": sum(r["subscriptions_started"] for r in last7),
        "signups": sum(r["signup_forms_completed"] for r in last7),
    }
    wk["cpl"] = round(wk["total_spend"] / wk["accounts"], 2) if wk["accounts"] else None
    wk["activation_rate"] = (
        round(100 * wk["first_estimates"] / wk["accounts"], 1) if wk["accounts"] else None
    )

    return {
        "report_date": datetime.now(TZ).strftime("%A, %B %-d, %Y"),
        "yesterday": yesterday,
        "d2": d2,
        "rows": rows[:7],
        "wk": wk,
        "stale": stale,
    }


def main() -> int:
    client = bigquery.Client(project=PROJECT)
    rows = fetch_rows(client)
    ctx = build_context(rows)

    env = Environment(loader=FileSystemLoader(os.path.dirname(__file__) or "."))
    html = env.get_template("report.html.j2").render(**ctx)

    subject = (f"MXB Daily: {ctx['yesterday']['day']} | "
               f"{ctx['yesterday']['accounts_created']} accounts | "
               f"${ctx['yesterday']['meta_spend'] + ctx['yesterday']['google_spend']:,.0f} spend")
    if ctx["stale"]["is_stale"]:
        subject = f"[STALE {ctx['stale']['days_behind']}d] " + subject
        print(f"WARNING: source table is stale — latest day "
              f"{ctx['stale']['latest_day']} is {ctx['stale']['days_behind']} "
              f"day(s) behind expected D-1 ({datetime.now(TZ).date() - timedelta(days=1)})")

    resend.api_key = os.environ["RESEND_API_KEY"]
    to = [a.strip() for a in os.environ["REPORT_TO"].split(",")]
    result = resend.Emails.send({
        "from": os.environ["REPORT_FROM"],
        "to": to,
        "subject": subject,
        "html": html,
    })
    print(f"sent: {result.get('id')} to {to}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
