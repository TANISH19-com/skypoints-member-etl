-- Flatten the JSON, validate, then upsert by txn_id.
SET @old_mode = @@SESSION.sql_mode;
SET SESSION sql_mode = 'NO_ENGINE_SUBSTITUTION';

DROP TEMPORARY TABLE IF EXISTS tmp_txn;
CREATE TEMPORARY TABLE tmp_txn AS
SELECT r.raw_id, r.source_file, j.seq,
  NULLIF(TRIM(j.txn_id),'') AS txn_id,
  NULLIF(NULLIF(TRIM(r.payload->>'$.member_id'),''),'null') AS member_id,
  IF(r.payload->>'$.feed_date' RLIKE '^[0-9]{8}$', STR_TO_DATE(r.payload->>'$.feed_date','%Y%m%d'), NULL) AS feed_date,
  IF(j.txn_date RLIKE '^[0-9]{8}$', STR_TO_DATE(j.txn_date,'%Y%m%d'), NULL) AS txn_date,
  NULLIF(TRIM(j.partner),'') AS partner,
  IF(j.miles RLIKE '^[0-9]{1,12}$', CAST(j.miles AS UNSIGNED), NULL) AS miles,
  UPPER(TRIM(j.status)) AS status
FROM raw_redemption r,
JSON_TABLE(r.payload, '$.redemptions[*]' COLUMNS (
  seq FOR ORDINALITY,
  txn_id   VARCHAR(65)  PATH '$.txn_id',
  txn_date VARCHAR(20)  PATH '$.txn_date',
  partner  VARCHAR(100) PATH '$.partner',
  miles    VARCHAR(20)  PATH '$.miles_redeemed',
  status   VARCHAR(20)  PATH '$.status'
)) AS j
WHERE r.batch_id = @batch_id;

ALTER TABLE tmp_txn ADD COLUMN reason VARCHAR(50);
UPDATE tmp_txn SET reason = CASE
  WHEN txn_id IS NULL OR CHAR_LENGTH(txn_id) > 64 THEN 'BAD_TXN_ID'
  WHEN member_id IS NULL OR CHAR_LENGTH(member_id) > 18 THEN 'BAD_MEMBER_ID'
  WHEN feed_date IS NULL THEN 'BAD_FEED_DATE'
  WHEN txn_date IS NULL OR txn_date > feed_date THEN 'BAD_TXN_DATE'
  WHEN partner IS NULL THEN 'MISSING_PARTNER'
  WHEN miles IS NULL OR miles = 0 THEN 'BAD_MILES'
  WHEN status IS NULL OR status NOT IN ('PENDING','COMPLETED','CANCELLED') THEN 'BAD_STATUS'
END;

INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, source_file, raw_id, LEFT(txn_id,100), 'ERROR', reason, NULL
FROM tmp_txn WHERE reason IS NOT NULL;

DROP TEMPORARY TABLE IF EXISTS tmp_txn_win;
CREATE TEMPORARY TABLE tmp_txn_win AS
SELECT * FROM (
  SELECT t.*, ROW_NUMBER() OVER (PARTITION BY txn_id
       ORDER BY feed_date DESC, status <> 'PENDING' DESC, raw_id DESC, seq DESC) AS rn
  FROM tmp_txn t WHERE reason IS NULL
) x WHERE rn = 1;

-- Skip older feeds, and never move a settled transaction back to PENDING.
DROP TEMPORARY TABLE IF EXISTS tmp_txn_apply;
CREATE TEMPORARY TABLE tmp_txn_apply AS
SELECT w.* FROM tmp_txn_win w
LEFT JOIN redemption_txn r ON r.txn_id = w.txn_id
WHERE r.txn_id IS NULL
   OR (w.feed_date >= r.feed_date AND NOT (r.status <> 'PENDING' AND w.status = 'PENDING'));

INSERT INTO redemption_txn
SELECT * FROM (
  SELECT txn_id, member_id, feed_date, txn_date, partner, miles AS miles_redeemed, status
  FROM tmp_txn_apply
) AS n
ON DUPLICATE KEY UPDATE
  member_id = n.member_id, feed_date = n.feed_date, txn_date = n.txn_date,
  partner = n.partner, miles_redeemed = n.miles_redeemed, status = n.status;

-- A redemption for an unknown member is kept (the profile may arrive later) and flagged.
INSERT INTO dq_issue (batch_id, source_file, raw_id, record_key, severity, rule_name, bad_value)
SELECT @batch_id, a.source_file, a.raw_id, a.txn_id, 'WARN', 'ORPHAN_REDEMPTION', a.member_id
FROM tmp_txn_apply a
LEFT JOIN member_current m ON m.id_namespace = 'GLOBAL' AND m.member_id = a.member_id
WHERE m.member_id IS NULL;

SET SESSION sql_mode = @old_mode;
