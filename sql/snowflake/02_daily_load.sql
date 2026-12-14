-- PRODUCTION DESIGN. Not executed. GLOBAL pipe feed (column order as in the sample header).
USE SCHEMA skypoints;

COPY INTO raw_member FROM (
  SELECT $3,$4,$5,$6,$7,$8,$9,$10,$11,$12, METADATA$FILENAME,
         TO_TIMESTAMP_NTZ(REGEXP_SUBSTR(METADATA$FILENAME,'[0-9]{8}_[0-9]{6}'),'YYYYMMDD_HH24MISS'),
         METADATA$FILE_ROW_NUMBER
  FROM @inbox)
FILE_FORMAT = (FORMAT_NAME = 'ff_pipe') PATTERN = '.*SKYPOINTS_MEMBER_GLOBAL_.*[.]txt.*';

COPY INTO raw_redemption FROM (SELECT $1, METADATA$FILENAME FROM @inbox)
FILE_FORMAT = (FORMAT_NAME = 'ff_json') PATTERN = '.*SKYPOINTS_REDEMPTION_.*[.]json.*';

BEGIN;

INSERT INTO stg_member
WITH p AS (
  SELECT s.*, c.country_code,
    TRY_TO_DATE(enrollment_date,'YYYYMMDD') AS enroll_d,
    TRY_TO_DATE(last_flight_date,'YYYYMMDD') AS flight_d,
    TRY_TO_DATE(LPAD(s.dob,8,'0'),'MMDDYYYY') AS dob_d,
    COUNT(*) OVER (PARTITION BY source_file, member_id) AS key_count
  FROM raw_member_stream s
  LEFT JOIN ref_country c ON c.alias = UPPER(TRIM(s.country))
)
SELECT TRIM(member_id), TRIM(member_name), country_code, enroll_d, flight_d,
  UPPER(TRIM(tier_code)), agent_name, state, dob_d, is_active,
  DATEDIFF(year, dob_d, CURRENT_DATE)
    - IFF(TO_CHAR(CURRENT_DATE,'MMDD') < TO_CHAR(dob_d,'MMDD'), 1, 0),
  DATEDIFF(day, flight_d, CURRENT_DATE) > 90,
  source_file, file_ts, row_no,
  CASE WHEN NULLIF(TRIM(member_name),'') IS NULL THEN 'MISSING_MEMBER_NAME'
       WHEN NULLIF(TRIM(member_id),'') IS NULL THEN 'MISSING_MEMBER_ID'
       WHEN enroll_d IS NULL THEN 'BAD_ENROLLMENT_DATE'
       WHEN country_code IS NULL THEN 'UNKNOWN_COUNTRY'
       WHEN key_count > 1 THEN 'DUPLICATE_KEY_IN_FILE'
       WHEN LENGTH(member_id) > 18 OR LENGTH(tier_code) > 5 THEN 'VALUE_TOO_LONG'
  END,
  CURRENT_TIMESTAMP
FROM p;

MERGE INTO member_current t USING (
  SELECT * FROM stg_member
  WHERE reject_reason IS NULL AND loaded_at >= DATEADD(day,-1,CURRENT_TIMESTAMP)
  QUALIFY ROW_NUMBER() OVER (PARTITION BY member_id
          ORDER BY file_ts DESC, last_flight_date DESC NULLS LAST, row_no DESC) = 1
) s ON t.member_id = s.member_id
WHEN MATCHED AND (s.file_ts > t.file_ts OR (s.file_ts = t.file_ts AND
     COALESCE(s.last_flight_date,'1000-01-01') >= COALESCE(t.last_flight_date,'1000-01-01')))
THEN UPDATE SET member_name=s.member_name, country_code=s.country_code,
  enrollment_date=s.enrollment_date, last_flight_date=s.last_flight_date, tier_code=s.tier_code,
  agent_name=s.agent_name, state=s.state, dob=s.dob, is_active=s.is_active, file_ts=s.file_ts
WHEN NOT MATCHED THEN INSERT VALUES (s.member_id, s.member_name, s.country_code,
  s.enrollment_date, s.last_flight_date, s.tier_code, s.agent_name, s.state, s.dob,
  s.is_active, s.file_ts);

MERGE INTO redemption_txn t USING (
  SELECT f.value:txn_id::STRING AS txn_id, r.payload:member_id::STRING AS member_id,
    TRY_TO_DATE(r.payload:feed_date::STRING,'YYYYMMDD') AS feed_date,
    TRY_TO_DATE(f.value:txn_date::STRING,'YYYYMMDD') AS txn_date,
    f.value:partner::STRING AS partner,
    TRY_TO_NUMBER(f.value:miles_redeemed::STRING) AS miles,
    UPPER(f.value:status::STRING) AS status
  FROM raw_redemption_stream r, LATERAL FLATTEN(input => r.payload:redemptions) f
  WHERE txn_id IS NOT NULL AND member_id IS NOT NULL AND feed_date IS NOT NULL
    AND txn_date IS NOT NULL AND miles > 0 AND status IN ('PENDING','COMPLETED','CANCELLED')
  QUALIFY ROW_NUMBER() OVER (PARTITION BY txn_id
          ORDER BY feed_date DESC, IFF(status='PENDING',0,1) DESC) = 1
) s ON t.txn_id = s.txn_id
WHEN MATCHED AND s.feed_date >= t.feed_date AND NOT (t.status <> 'PENDING' AND s.status = 'PENDING')
THEN UPDATE SET member_id=s.member_id, feed_date=s.feed_date, txn_date=s.txn_date,
  partner=s.partner, miles_redeemed=s.miles, status=s.status
WHEN NOT MATCHED THEN INSERT VALUES
  (s.txn_id, s.member_id, s.feed_date, s.txn_date, s.partner, s.miles, s.status);

COMMIT;
