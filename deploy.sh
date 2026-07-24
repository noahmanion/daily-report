#!/bin/bash
# One-time setup. Run from this directory. Assumes gcloud auth'd to project mxbuild.
set -euo pipefail

PROJECT=mxbuild
REGION=us-central1
SA=daily-report@${PROJECT}.iam.gserviceaccount.com

# Service account + perms
gcloud iam service-accounts create daily-report --project=$PROJECT || true

# Wait for the new service account to propagate through IAM before binding roles
# (create is eventually consistent; an immediate binding can fail "does not exist")
until gcloud iam service-accounts describe "$SA" --project=$PROJECT >/dev/null 2>&1; do
  echo "Waiting for service account $SA to propagate..."
  sleep 5
done

gcloud projects add-iam-policy-binding $PROJECT \
  --member="serviceAccount:${SA}" --role="roles/bigquery.jobUser"
gcloud projects add-iam-policy-binding $PROJECT \
  --member="serviceAccount:${SA}" --role="roles/bigquery.dataViewer"

# Secret for Resend key (paste key when prompted)
echo -n "Enter Resend API key: " && read -rs KEY && echo
echo -n "$KEY" | gcloud secrets create resend-api-key --data-file=- --project=$PROJECT || \
echo -n "$KEY" | gcloud secrets versions add resend-api-key --data-file=- --project=$PROJECT
gcloud secrets add-iam-policy-binding resend-api-key \
  --member="serviceAccount:${SA}" --role="roles/secretmanager.secretAccessor" --project=$PROJECT

# Build + deploy job
gcloud run jobs deploy daily-report \
  --source . \
  --project=$PROJECT --region=$REGION \
  --service-account=$SA \
  --set-env-vars="^|^GCP_PROJECT=${PROJECT}|REPORT_FROM=MXB Reports <reports@mail.softpath.co>|REPORT_TO=jammil.handal@prth.com,susana.arce@prth.com,atish.samant@prth.com,ctr.andrea.scott@prth.com,noah@softpath.co,noah.manion@gmail.com" \
  --set-secrets="RESEND_API_KEY=resend-api-key:latest" \
  --max-retries=1 --task-timeout=300

# Scheduler: 6am CT daily (after the 5am scheduled query)
gcloud scheduler jobs create http daily-report-trigger \
  --project=$PROJECT --location=$REGION \
  --schedule="0 6 * * *" --time-zone="America/Chicago" \
  --uri="https://${REGION}-run.googleapis.com/apis/run.googleapis.com/v1/namespaces/${PROJECT}/jobs/daily-report:run" \
  --http-method=POST \
  --oauth-service-account-email=$SA || echo "scheduler job may already exist"

# Scheduler SA needs run.invoker on the job
gcloud run jobs add-iam-policy-binding daily-report \
  --project=$PROJECT --region=$REGION \
  --member="serviceAccount:${SA}" --role="roles/run.invoker"

# ---------------------------------------------------------------------------
# Source-table refresh: BigQuery scheduled query that rebuilds
# reporting.daily_report from the raw ad/event datasets every morning at
# ~4am CT (09:00 UTC), before the 6am email job. See sql/daily_report_refresh.sql.
# ---------------------------------------------------------------------------

# SA needs write access to the reporting dataset to CREATE OR REPLACE the table.
# (Dataset-level IAM binding is gated behind allowlisting, so update the ACL directly.)
DS_JSON=$(mktemp)
bq show --format=prettyjson ${PROJECT}:reporting > "$DS_JSON"
python3 - "$DS_JSON" "$SA" <<'PY'
import json, sys
path, sa = sys.argv[1], sys.argv[2]
d = json.load(open(path)); acc = d.get("access", [])
if not any(a.get("userByEmail") == sa and a.get("role") in ("WRITER", "roles/bigquery.dataEditor") for a in acc):
    acc.append({"role": "WRITER", "userByEmail": sa}); d["access"] = acc
    json.dump(d, open(path, "w")); print("added WRITER for", sa)
else:
    print("WRITER already present")
PY
bq update --source="$DS_JSON" ${PROJECT}:reporting
rm -f "$DS_JSON"

# Create the scheduled query (runs as the daily-report SA). Idempotency: this
# creates a new config each run — check `bq ls --transfer_config` before re-running.
bq mk --transfer_config \
  --project_id=$PROJECT \
  --target_dataset=reporting \
  --display_name="daily_report_refresh" \
  --data_source=scheduled_query \
  --schedule="every day 09:00" \
  --service_account_name="$SA" \
  --params="$(python3 -c 'import json;print(json.dumps({"query":open("sql/daily_report_refresh.sql").read()}))')" \
  || echo "scheduled query may already exist"

echo "Done. Test with: gcloud run jobs execute daily-report --project=$PROJECT --region=$REGION"
