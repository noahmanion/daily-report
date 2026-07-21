#!/bin/bash
# One-time setup. Run from this directory. Assumes gcloud auth'd to project mxbuild.
set -euo pipefail

PROJECT=mxbuild
REGION=us-central1
SA=daily-report@${PROJECT}.iam.gserviceaccount.com

# Service account + perms
gcloud iam service-accounts create daily-report --project=$PROJECT || true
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
  --set-env-vars="GCP_PROJECT=${PROJECT},REPORT_FROM=MXB Reports <reports@mxbuild.co>,REPORT_TO=noah@softpath.co" \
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

echo "Done. Test with: gcloud run jobs execute daily-report --project=$PROJECT --region=$REGION"
