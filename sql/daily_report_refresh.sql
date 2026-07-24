-- Refresh mxbuild.reporting.daily_report — rolling 30-day window, per-day metrics.
-- Runs as a BigQuery scheduled query at 05:00 America/Chicago (before the 6am email job).
-- Full replace each run: the last 30 full days (yesterday back 30 days), Chicago time.
--
-- Reconstructed 2026-07-24 and validated day-by-day against the previous 30 stored rows:
-- 7/9 columns matched exactly; meta_spend/cpl differed only on the latest (unsettled) day
-- because Meta restates spend for ~48h (already footnoted in the report).
--
-- Count semantics that matter:
--   * facebook_ads.insights stores repeated daily snapshots per ad (same `id`, many
--     loaded_at). Naive SUM multi-counts — keep only the latest snapshot per `id`.
--   * signup_forms_completed = COUNT(DISTINCT COALESCE(user_id, anonymous_id)).
--   * net_backend events = COUNT(DISTINCT id), grouped by Chicago day.
--   * google_spend is intentionally 0.0 — MXB is not currently running Google Ads.
--     If Google spend resumes, replace the literal with a sum of
--     ad_data.ads_AccountStats_6023425554 cost (metrics_cost_micros / 1e6) so that
--     total spend and cpl_7d_trailing stay correct.

CREATE OR REPLACE TABLE `mxbuild.reporting.daily_report` AS
WITH days AS (
  SELECT day
  FROM UNNEST(GENERATE_DATE_ARRAY(
    DATE_SUB(CURRENT_DATE('America/Chicago'), INTERVAL 30 DAY),
    DATE_SUB(CURRENT_DATE('America/Chicago'), INTERVAL 1 DAY)
  )) AS day
),

-- META spend + link clicks: keep latest snapshot per insight `id`, sum per ad-account day.
meta AS (
  SELECT
    d AS day,
    ROUND(SUM(spend), 2) AS meta_spend,
    CAST(SUM(link_clicks) AS INT64) AS meta_link_clicks
  FROM (
    SELECT
      id,
      DATE(date_start) AS d,
      spend,
      link_clicks,
      ROW_NUMBER() OVER (PARTITION BY id ORDER BY loaded_at DESC) AS rn
    FROM `mxbuild.facebook_ads.insights`
    WHERE DATE(date_start) BETWEEN
      DATE_SUB(CURRENT_DATE('America/Chicago'), INTERVAL 30 DAY) AND
      DATE_SUB(CURRENT_DATE('America/Chicago'), INTERVAL 1 DAY)
  )
  WHERE rn = 1
  GROUP BY d
),

signups AS (
  SELECT
    DATE(timestamp, 'America/Chicago') AS day,
    COUNT(DISTINCT COALESCE(user_id, anonymous_id)) AS signup_forms_completed
  FROM `mxbuild.loveable_landing_page.signup_form_completed`
  GROUP BY day
),

accounts AS (
  SELECT
    DATE(timestamp, 'America/Chicago') AS day,
    COUNT(DISTINCT id) AS accounts_created
  FROM `mxbuild.net_backend.account_created`
  GROUP BY day
),

first_est AS (
  SELECT
    DATE(timestamp, 'America/Chicago') AS day,
    COUNT(DISTINCT id) AS first_estimates
  FROM `mxbuild.net_backend.first_real_estimate_created`
  GROUP BY day
),

subs AS (
  SELECT
    DATE(timestamp, 'America/Chicago') AS day,
    COUNT(DISTINCT id) AS subscriptions_started
  FROM `mxbuild.net_backend.subscription_started`
  GROUP BY day
),

assembled AS (
  SELECT
    d.day,
    IFNULL(m.meta_spend, 0.0) AS meta_spend,
    IFNULL(m.meta_link_clicks, 0) AS meta_link_clicks,
    CAST(0.0 AS FLOAT64) AS google_spend,
    IFNULL(s.signup_forms_completed, 0) AS signup_forms_completed,
    IFNULL(a.accounts_created, 0) AS accounts_created,
    IFNULL(fe.first_estimates, 0) AS first_estimates,
    IFNULL(su.subscriptions_started, 0) AS subscriptions_started
  FROM days d
  LEFT JOIN meta       m  ON m.day  = d.day
  LEFT JOIN signups    s  ON s.day  = d.day
  LEFT JOIN accounts   a  ON a.day  = d.day
  LEFT JOIN first_est  fe ON fe.day = d.day
  LEFT JOIN subs       su ON su.day = d.day
)

SELECT
  day,
  meta_spend,
  meta_link_clicks,
  google_spend,
  signup_forms_completed,
  accounts_created,
  first_estimates,
  subscriptions_started,
  ROUND(
    SUM(meta_spend + google_spend)
      OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)
    / NULLIF(
        SUM(accounts_created)
          OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW),
        0),
    2
  ) AS cpl_7d_trailing
FROM assembled
ORDER BY day;
