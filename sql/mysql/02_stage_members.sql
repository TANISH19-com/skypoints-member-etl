-- Raw -> validated staging for one batch. Needs @batch_id and @as_of.
-- Non-strict mode makes STR_TO_DATE return NULL for impossible dates instead of aborting.
SET @old_mode = @@SESSION.sql_mode;
SET SESSION sql_mode = 'NO_ENGINE_SUBSTITUTION';

DROP TEMPORARY TABLE IF EXISTS tmp_clean;
CREATE TEMPORARY TABLE tmp_clean AS
SELECT raw_id, source_code, source_file, file_ts, row_no, structural_error,
  NULLIF(TRIM(member_name),'') AS member_name,
  NULLIF(TRIM(member_id),'')   AS member_id,
  NULLIF(NULLIF(TRIM(enrollment_date),''),'NULL')  AS enroll_txt,
  NULLIF(NULLIF(TRIM(last_flight_date),''),'NULL') AS flight_txt,
  NULLIF(NULLIF(TRIM(dob),''),'NULL')              AS dob_txt,
  UPPER(TRIM(dob)) = 'NULL'                        AS dob_literal_null,
  UPPER(NULLIF(TRIM(tier_code),'')) AS tier_code,
  NULLIF(TRIM(agent_name),'')       AS agent_name,
  UPPER(NULLIF(TRIM(state),''))     AS state,
  UPPER(NULLIF(TRIM(country),''))   AS country_txt,
  NULLIF(TRIM(post_code),'')        AS post_code,
  UPPER(NULLIF(TRIM(is_active),'')) AS is_active,
  UPPER(NULLIF(TRIM(customer_type),'')) AS customer_type
FROM raw_member WHERE batch_id = @batch_id;

DROP TEMPORARY TABLE IF EXISTS tmp_parsed;
CREATE TEMPORARY TABLE tmp_parsed AS
SELECT c.*, s.id_namespace,
  COALESCE(rc.country_code, IF(c.country_txt IS NULL, s.default_country, NULL)) AS country_code,
  CASE WHEN enroll_txt RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN STR_TO_DATE(enroll_txt,'%Y-%m-%d')
       WHEN s.enroll_fmt='YYYYMMDD' AND enroll_txt RLIKE '^[0-9]{8}$' THEN STR_TO_DATE(enroll_txt,'%Y%m%d')
       WHEN s.enroll_fmt='MMDDYYYY' AND enroll_txt RLIKE '^[0-9]{7,8}$' THEN STR_TO_DATE(LPAD(enroll_txt,8,'0'),'%m%d%Y')
  END AS enrollment_date,
  CASE WHEN flight_txt RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN STR_TO_DATE(flight_txt,'%Y-%m-%d')
       WHEN s.flight_fmt='YYYYMMDD' AND flight_txt RLIKE '^[0-9]{8}$' THEN STR_TO_DATE(flight_txt,'%Y%m%d')
       WHEN s.flight_fmt='MMDDYYYY' AND flight_txt RLIKE '^[0-9]{7,8}$' THEN STR_TO_DATE(LPAD(flight_txt,8,'0'),'%m%d%Y')
  END AS last_flight_date,
  CASE WHEN dob_txt RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN STR_TO_DATE(dob_txt,'%Y-%m-%d')
       WHEN s.dob_fmt='YYYYMMDD' AND dob_txt RLIKE '^[0-9]{8}$' THEN STR_TO_DATE(dob_txt,'%Y%m%d')
       WHEN s.dob_fmt='MMDDYYYY' AND dob_txt RLIKE '^[0-9]{7,8}$' THEN STR_TO_DATE(LPAD(dob_txt,8,'0'),'%m%d%Y')
  END AS dob,
  COUNT(*) OVER (PARTITION BY c.source_file, c.member_id) AS key_count
FROM tmp_clean c
JOIN ref_source s ON s.source_code = c.source_code
LEFT JOIN ref_country rc ON rc.alias = c.country_txt;

-- ERROR rules: the row is rejected -------------------------------------------
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'ERROR', 'BAD_COLUMN_COUNT', structural_error
  FROM tmp_parsed WHERE structural_error IS NOT NULL;
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'ERROR', 'MISSING_MEMBER_NAME', NULL
  FROM tmp_parsed WHERE member_name IS NULL;
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, NULL, 'ERROR', 'MISSING_MEMBER_ID', NULL
  FROM tmp_parsed WHERE member_id IS NULL;
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'ERROR', 'BAD_ENROLLMENT_DATE', LEFT(enroll_txt,255)
  FROM tmp_parsed WHERE enrollment_date IS NULL OR enrollment_date > @as_of;
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'ERROR', 'UNKNOWN_COUNTRY', LEFT(country_txt,255)
  FROM tmp_parsed WHERE country_code IS NULL;
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'ERROR', 'DUPLICATE_KEY_IN_FILE', LEFT(member_id,255)
  FROM tmp_parsed WHERE member_id IS NOT NULL AND key_count > 1;
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'ERROR', 'VALUE_TOO_LONG', NULL
  FROM tmp_parsed
 WHERE CHAR_LENGTH(member_name) > 255 OR CHAR_LENGTH(member_id) > 18 OR CHAR_LENGTH(tier_code) > 5
    OR CHAR_LENGTH(agent_name) > 255 OR CHAR_LENGTH(state) > 5;

-- WARN rules: the row loads, the bad optional value is blanked or flagged ------
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'WARN', 'BAD_DOB', LEFT(dob_txt,255)
  FROM tmp_parsed
 WHERE dob_literal_null OR (dob_txt IS NOT NULL AND (dob IS NULL OR dob > @as_of OR dob < '1900-01-01'));
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'WARN', 'BAD_FLIGHT_DATE', LEFT(flight_txt,255)
  FROM tmp_parsed WHERE flight_txt IS NOT NULL AND (last_flight_date IS NULL OR last_flight_date > @as_of);
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'WARN', 'FLIGHT_BEFORE_ENROLLMENT', flight_txt
  FROM tmp_parsed WHERE last_flight_date < enrollment_date;
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'WARN', 'UNKNOWN_TIER', LEFT(tier_code,255)
  FROM tmp_parsed WHERE tier_code NOT IN ('SLV','GLD','PLT');
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'WARN', 'BAD_POST_CODE', LEFT(post_code,255)
  FROM tmp_parsed WHERE post_code NOT RLIKE '^[0-9]{1,5}$';
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(member_id,100), 'WARN', 'BAD_ACTIVE_FLAG', LEFT(is_active,255)
  FROM tmp_parsed WHERE is_active NOT IN ('A','I');

-- Load staging with Age and Stale_Member ---------------------------------------
INSERT INTO stg_member
SELECT p.raw_id, @batch_id, p.id_namespace, p.member_id, p.member_name, p.country_code,
  p.enrollment_date,
  IF(p.last_flight_date <= @as_of, p.last_flight_date, NULL),
  p.tier_code, p.agent_name, p.state,
  IF(p.post_code RLIKE '^[0-9]{1,5}$', p.post_code, NULL),
  IF(p.dob BETWEEN '1900-01-01' AND @as_of, p.dob, NULL),
  IF(p.is_active IN ('A','I'), p.is_active, NULL),
  LEFT(p.customer_type,5),
  TIMESTAMPDIFF(YEAR, IF(p.dob BETWEEN '1900-01-01' AND @as_of, p.dob, NULL), @as_of),
  DATEDIFF(@as_of, IF(p.last_flight_date <= @as_of, p.last_flight_date, NULL)),
  DATEDIFF(@as_of, IF(p.last_flight_date <= @as_of, p.last_flight_date, NULL)) > 90,
  p.source_file, p.file_ts, p.row_no
FROM tmp_parsed p
WHERE NOT EXISTS (SELECT 1 FROM dq_issue e
                   WHERE e.batch_id = @batch_id AND e.raw_id = p.raw_id AND e.severity = 'ERROR');

SET SESSION sql_mode = @old_mode;
