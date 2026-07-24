# MXB Daily Report

A scheduled job that emails a daily marketing & growth summary for MX Build. Every
morning it reads yesterday's pre-aggregated stats from BigQuery, renders them into an
HTML email, and sends it via [Resend](https://resend.com).

## How it works

```
Scheduled query (4am CT)  →  reporting.daily_report
                                     │
Cloud Scheduler (6am CT)  →  Cloud Run job  →  BigQuery read  →  Jinja2 render  →  Resend send
```

1. A **BigQuery scheduled query** (`daily_report_refresh`) runs at ~4am America/Chicago
   (09:00 UTC) and rebuilds `mxbuild.reporting.daily_report` — a rolling 30 days of
   per-day marketing/growth metrics — from the raw ad and event datasets. The query
   lives in `sql/daily_report_refresh.sql`; it runs as the `daily-report` service account.
2. A **Cloud Scheduler** job fires an HTTP trigger at 6:00am America/Chicago.
3. The **Cloud Run job** (`daily-report`) reads the last 8 days from
   `mxbuild.reporting.daily_report` in BigQuery.
4. It builds a context of yesterday's numbers plus a rolling 7-day summary
   (spend, accounts, activation rate, CPL, etc.).
5. **Freshness guard:** if the table's newest day isn't yesterday (D-1) — e.g. the
   refresh query failed — the email is prefixed `[STALE Nd]` and carries a warning
   banner so recipients aren't misled by old numbers. It clears itself once the data
   catches up.
6. `report.html.j2` is rendered with that context into an HTML email.
7. The email is sent through Resend to the configured recipients, with a subject line
   summarizing yesterday's accounts and ad spend.

## Files

| File               | Purpose                                                        |
| ------------------ | -------------------------------------------------------------- |
| `main.py`          | Entry point: fetch rows, build context, render, send.         |
| `report.html.j2`   | Jinja2 template for the HTML email.                            |
| `requirements.txt` | Python dependencies.                                           |
| `Dockerfile`       | Container image for the Cloud Run job (Python 3.12 slim).     |
| `deploy.sh`        | One-time setup: service account, secret, job, scheduler, refresh query. |
| `sql/daily_report_refresh.sql` | Scheduled query that rebuilds the source table daily. |

## Configuration

The job is configured through environment variables:

| Variable         | Description                                                          |
| ---------------- | ------------------------------------------------------------------- |
| `RESEND_API_KEY` | Resend API key (injected from Secret Manager `resend-api-key`).      |
| `REPORT_FROM`    | Sender, e.g. `MXB Reports <reports@mxbuild.co>` (domain verified).  |
| `REPORT_TO`      | Comma-separated list of recipients.                                 |
| `GCP_PROJECT`    | GCP project ID (defaults to `mxbuild`).                              |

## Deploying

The infrastructure is provisioned once via `deploy.sh` (requires `gcloud` authenticated
to the `mxbuild` project). It creates the service account and IAM bindings, stores the
Resend key in Secret Manager, builds and deploys the Cloud Run job, and sets up the
scheduler trigger.

```bash
./deploy.sh
```

To redeploy after code changes:

```bash
gcloud run jobs deploy daily-report --source . --project=mxbuild --region=us-central1
```

## Running / testing

Trigger an ad-hoc run of the deployed job:

```bash
gcloud run jobs execute daily-report --project=mxbuild --region=us-central1
```

To run locally, set the environment variables above and ensure Application Default
Credentials are available with BigQuery read access:

```bash
pip install -r requirements.txt
python main.py
```
