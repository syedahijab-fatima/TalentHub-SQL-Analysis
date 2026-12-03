/* =====================================================================
   TalentHub - Application -> Interview Conversion Analysis
   Database : database/talenthub.db  (SQLite 3.25+ needed for window functions)
   Tables   : candidates, jobs, applications   (raw data is NEVER modified)

   Goal
   ----
   1. Clean the raw data (inside a VIEW, so the raw tables stay untouched).
   2. Monthly Application -> Interview conversion rate with window functions.
   3. Break the conversion down by job category and (if available) candidate
      source using CTEs, to see whether the drop is in ONE segment or general.

   Definitions used
   ----------------
   * Job category      = jobs.department
   * Reached interview = current status is Interview, Offered or Hired
                         (the data stores only the CURRENT status, not the
                          full history, so Rejected / Withdrawn cannot be
                          traced back to "had an interview or not").
   * Conversion rate   = applications that reached interview / all applications

   NOTE: the dataset has NO "candidate source" column. Section 6 shows the
   query that will work as soon as a `source` column is added; location is
   used as a substitute segment in Section 5.

   How to run: execute the sections in order (Section 1 must run first).
   ===================================================================== */


/* =====================================================================
   SECTION 1 - CLEANING VIEW  (non-destructive)
   Fixes: duplicate application_ids, invalid / future / impossible dates,
          misspelt, blank or unknown statuses, missing department.
   ===================================================================== */
DROP VIEW IF EXISTS v_clean_applications;

CREATE VIEW v_clean_applications AS
WITH standardised AS (
    SELECT
        a.app_row_id,
        a.application_id,
        a.candidate_row_id,
        a.job_row_id,
        j.job_title,
        COALESCE(NULLIF(TRIM(j.department), ''), 'Unknown') AS job_category,
        COALESCE(NULLIF(TRIM(j.location),   ''), 'Unknown') AS location,

        -- keep the date only if it is a real calendar date inside the data window
        CASE
            WHEN a.application_date GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
             AND date(a.application_date) = a.application_date
             AND a.application_date BETWEEN '2026-01-01' AND '2026-11-30'
            THEN a.application_date
        END AS app_date,

        -- one spelling per status; anything else becomes NULL (invalid)
        CASE LOWER(TRIM(a.application_status))
            WHEN 'applied'   THEN 'Applied'
            WHEN 'screening' THEN 'Screening'
            WHEN 'interview' THEN 'Interview'
            WHEN 'offered'   THEN 'Offered'
            WHEN 'hired'     THEN 'Hired'
            WHEN 'rejected'  THEN 'Rejected'
            WHEN 'withdrawn' THEN 'Withdrawn'
        END AS status
    FROM applications a
    JOIN jobs j ON j.job_row_id = a.job_row_id
),
deduplicated AS (
    -- the same application_id appears more than once: keep the best row
    SELECT *,
           ROW_NUMBER() OVER (
               PARTITION BY application_id
               ORDER BY (status   IS NOT NULL) DESC,
                        (app_date IS NOT NULL) DESC,
                        app_row_id
           ) AS rn
    FROM standardised
)
SELECT
    app_row_id, application_id, candidate_row_id, job_row_id,
    job_title, job_category, location,
    app_date,
    substr(app_date, 1, 7) AS app_month,
    status,
    CASE WHEN status IN ('Interview', 'Offered', 'Hired') THEN 1 ELSE 0 END AS reached_interview
FROM deduplicated
WHERE rn = 1
  AND app_date IS NOT NULL
  AND status   IS NOT NULL;


/* =====================================================================
   SECTION 2 - DATA QUALITY SUMMARY  (what the cleaning removed)
   ===================================================================== */
WITH raw AS (
    SELECT COUNT(*) AS raw_rows, COUNT(DISTINCT application_id) AS distinct_ids
    FROM applications
),
clean AS (
    SELECT COUNT(*) AS clean_rows FROM v_clean_applications
)
SELECT raw_rows,
       raw_rows - distinct_ids             AS duplicate_rows_removed,
       distinct_ids - clean_rows           AS invalid_date_or_status_removed,
       clean_rows                          AS rows_used_in_analysis
FROM raw, clean;


/* =====================================================================
   SECTION 3 - OVERALL MONTHLY CONVERSION (window functions)
   LAG()  : previous month's rate and month-on-month change
   AVG() OVER (ROWS ...) : 3-month moving average to smooth the noise
   ===================================================================== */
WITH monthly AS (
    SELECT app_month                                          AS month,
           COUNT(*)                                           AS applications,
           SUM(reached_interview)                             AS interviews,
           ROUND(100.0 * SUM(reached_interview) / COUNT(*), 1) AS conv_rate_pct
    FROM v_clean_applications
    GROUP BY app_month
)
SELECT month,
       applications,
       interviews,
       conv_rate_pct,
       LAG(conv_rate_pct) OVER (ORDER BY month)                         AS prev_month_rate_pct,
       ROUND(conv_rate_pct - LAG(conv_rate_pct) OVER (ORDER BY month), 1) AS change_pp,
       ROUND(AVG(conv_rate_pct) OVER (ORDER BY month
             ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 1)              AS moving_avg_3m_pct,
       CASE WHEN applications < 30 THEN 'LOW VOLUME - ignore' ELSE '' END AS note
FROM monthly
ORDER BY month;


/* =====================================================================
   SECTION 4 - BY JOB CATEGORY (CTEs + window functions)
   4A. Monthly conversion per job category, with month-on-month change
   ===================================================================== */
WITH dept_monthly AS (
    SELECT job_category,
           app_month                                           AS month,
           COUNT(*)                                            AS applications,
           SUM(reached_interview)                              AS interviews,
           ROUND(100.0 * SUM(reached_interview) / COUNT(*), 1) AS conv_rate_pct
    FROM v_clean_applications
    WHERE app_month <= '2026-10'            -- Nov has only 1 row, so it is left out
    GROUP BY job_category, app_month
)
SELECT job_category,
       month,
       applications,
       interviews,
       conv_rate_pct,
       ROUND(conv_rate_pct - LAG(conv_rate_pct) OVER (
             PARTITION BY job_category ORDER BY month), 1) AS change_pp
FROM dept_monthly
ORDER BY job_category, month;


/* 4B. Quarterly conversion per job category (monthly numbers per department
       are small, so quarters are more reliable). Oct is the start of Q4. */
WITH dept_quarter AS (
    SELECT job_category,
           CASE WHEN app_month BETWEEN '2026-01' AND '2026-03' THEN 'Q1'
                WHEN app_month BETWEEN '2026-04' AND '2026-06' THEN 'Q2'
                WHEN app_month BETWEEN '2026-07' AND '2026-09' THEN 'Q3'
                ELSE 'Q4 (Oct only)' END                        AS quarter,
           COUNT(*)                                             AS applications,
           SUM(reached_interview)                               AS interviews,
           ROUND(100.0 * SUM(reached_interview) / COUNT(*), 1)  AS conv_rate_pct
    FROM v_clean_applications
    WHERE app_month <= '2026-10'
    GROUP BY job_category, quarter
)
SELECT job_category, quarter, applications, interviews, conv_rate_pct,
       ROUND(conv_rate_pct - LAG(conv_rate_pct) OVER (
             PARTITION BY job_category ORDER BY quarter), 1) AS change_vs_prev_quarter_pp
FROM dept_quarter
ORDER BY job_category, quarter;


/* 4C. WHERE IS THE DROP?  Baseline (Jan-Jun) vs Recent (Jul-Oct) per job category.
       Overall change is split into:
         rate_effect = the category itself converts better / worse
         mix_effect  = the category's share of applications changed
       rate_effect + mix_effect adds up to the overall change in percentage points. */
WITH period_data AS (
    SELECT job_category,
           CASE WHEN app_month <= '2026-06' THEN 'baseline' ELSE 'recent' END AS period,
           COUNT(*)               AS apps,
           SUM(reached_interview) AS interviews
    FROM v_clean_applications
    WHERE app_month <= '2026-10'
    GROUP BY job_category, period
),
pivoted AS (
    SELECT job_category,
           SUM(CASE WHEN period = 'baseline' THEN apps       END) AS apps_0,
           SUM(CASE WHEN period = 'baseline' THEN interviews END) AS int_0,
           SUM(CASE WHEN period = 'recent'   THEN apps       END) AS apps_1,
           SUM(CASE WHEN period = 'recent'   THEN interviews END) AS int_1
    FROM period_data
    GROUP BY job_category
),
shares AS (
    SELECT *,
           1.0 * int_0 / apps_0                          AS rate_0,
           1.0 * int_1 / apps_1                          AS rate_1,
           1.0 * apps_0 / SUM(apps_0) OVER ()            AS share_0,
           1.0 * apps_1 / SUM(apps_1) OVER ()            AS share_1
    FROM pivoted
)
SELECT job_category,
       apps_0                                   AS apps_baseline,
       apps_1                                   AS apps_recent,
       ROUND(100 * rate_0, 1)                   AS rate_baseline_pct,
       ROUND(100 * rate_1, 1)                   AS rate_recent_pct,
       ROUND(100 * (rate_1 - rate_0), 1)        AS change_pp,
       ROUND(100 * share_1 * (rate_1 - rate_0), 2)   AS rate_effect_pp,
       ROUND(100 * (share_1 - share_0) * rate_0, 2)  AS mix_effect_pp,
       RANK() OVER (ORDER BY share_1 * (rate_1 - rate_0)) AS drop_rank   -- 1 = biggest contributor to the drop
FROM shares
ORDER BY drop_rank;


/* =====================================================================
   SECTION 5 - SUBSTITUTE SEGMENT: JOB LOCATION
   (used because candidate source is not in the dataset)
   ===================================================================== */
WITH loc_period AS (
    SELECT location,
           CASE WHEN app_month <= '2026-06' THEN 'baseline' ELSE 'recent' END AS period,
           COUNT(*)                                            AS apps,
           SUM(reached_interview)                              AS interviews
    FROM v_clean_applications
    WHERE app_month <= '2026-10'
    GROUP BY location, period
)
SELECT location,
       SUM(CASE WHEN period = 'baseline' THEN apps END)                                   AS apps_baseline,
       SUM(CASE WHEN period = 'recent'   THEN apps END)                                   AS apps_recent,
       ROUND(100.0 * SUM(CASE WHEN period = 'baseline' THEN interviews END)
                   / SUM(CASE WHEN period = 'baseline' THEN apps END), 1)                 AS rate_baseline_pct,
       ROUND(100.0 * SUM(CASE WHEN period = 'recent' THEN interviews END)
                   / SUM(CASE WHEN period = 'recent' THEN apps END), 1)                   AS rate_recent_pct,
       ROUND(100.0 * SUM(CASE WHEN period = 'recent' THEN interviews END)
                   / SUM(CASE WHEN period = 'recent' THEN apps END)
           - 100.0 * SUM(CASE WHEN period = 'baseline' THEN interviews END)
                   / SUM(CASE WHEN period = 'baseline' THEN apps END), 1)                 AS change_pp
FROM loc_period
GROUP BY location
ORDER BY change_pp;


/* =====================================================================
   SECTION 6 - CANDIDATE SOURCE BREAKDOWN  (template - needs a source column)
   The current database has no `source` column (LinkedIn, Referral, ...).
   Once it is added (e.g. ALTER TABLE applications ADD COLUMN source TEXT;
   and filled in), remove the comment markers and run this query.
   ===================================================================== */
/*
WITH src_period AS (
    SELECT COALESCE(NULLIF(TRIM(a.source), ''), 'Unknown') AS source,
           CASE WHEN v.app_month <= '2026-06' THEN 'baseline' ELSE 'recent' END AS period,
           COUNT(*)                  AS apps,
           SUM(v.reached_interview)  AS interviews
    FROM v_clean_applications v
    JOIN applications a ON a.app_row_id = v.app_row_id
    WHERE v.app_month <= '2026-10'
    GROUP BY source, period
)
SELECT source,
       SUM(CASE WHEN period = 'baseline' THEN apps END) AS apps_baseline,
       SUM(CASE WHEN period = 'recent'   THEN apps END) AS apps_recent,
       ROUND(100.0 * SUM(CASE WHEN period = 'baseline' THEN interviews END)
                   / SUM(CASE WHEN period = 'baseline' THEN apps END), 1) AS rate_baseline_pct,
       ROUND(100.0 * SUM(CASE WHEN period = 'recent' THEN interviews END)
                   / SUM(CASE WHEN period = 'recent' THEN apps END), 1)   AS rate_recent_pct
FROM src_period
GROUP BY source;
*/


/* =====================================================================
   SECTION 7 - FINAL CHECK: is the drop concentrated or general?
   Number of job categories whose conversion fell vs rose (baseline -> recent).
   ===================================================================== */
WITH p AS (
    SELECT job_category,
           1.0 * SUM(CASE WHEN app_month >  '2026-06' THEN reached_interview END)
               / SUM(CASE WHEN app_month >  '2026-06' THEN 1 END) AS rate_recent,
           1.0 * SUM(CASE WHEN app_month <= '2026-06' THEN reached_interview END)
               / SUM(CASE WHEN app_month <= '2026-06' THEN 1 END) AS rate_base
    FROM v_clean_applications
    WHERE app_month <= '2026-10'
    GROUP BY job_category
)
SELECT SUM(rate_recent <  rate_base) AS categories_with_drop,
       SUM(rate_recent >= rate_base) AS categories_flat_or_up,
       COUNT(*)                      AS total_categories
FROM p;


/* =====================================================================
   FINDINGS (from running this file on talenthub.db)
   ---------------------------------------------------------------------
   Data used : 624 of 651 rows (15 duplicate application_ids and 12 rows
               with invalid dates / statuses were removed).

   1. Overall trend: monthly conversion peaked in Apr-May (about 26-30%)
      and has stayed lower, about 18-23%, from Jul to Oct. Jan-Jun
      average = 22.3%, Jul-Oct average = 20.6% (-1.7 pp). Compared with
      the Apr-Jun peak (26.3%) the fall is about 5.7 pp.
   2. The drop is NOT general. 4 of 6 job categories fell, 2 rose:
        Marketing        28.0% -> 15.2%  (-12.8 pp, largest contributor)
        Data Science     22.2% -> 13.6%  (-8.6 pp)
        Sales            18.5% -> 12.9%  (-5.6 pp)
        Engineering      22.6% -> 21.5%  (-1.1 pp, roughly flat)
        Human Resources  22.2% -> 27.0%  (+4.8 pp)
        Finance          19.5% -> 29.6%  (+10.1 pp)
   3. By job location, Remote jobs fell the most (30.6% -> 18.3%,
      -12.3 pp); all on-site cities were flat or up.
   4. Candidate source could not be analysed: the dataset has no source
      column (see Section 6 for the ready-to-use query).

   Caution: each segment has only about 30-85 applications per period, so
   individual changes are noisy; treat them as leads to investigate, not
   as proven causes.
   ===================================================================== */
