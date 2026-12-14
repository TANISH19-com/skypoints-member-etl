-- "Latest record wins": newest file timestamp, then newest flight date.
DROP TEMPORARY TABLE IF EXISTS tmp_winner;
CREATE TEMPORARY TABLE tmp_winner AS
SELECT * FROM (
  SELECT s.*,
    SHA2(CONCAT_WS('|', member_name, country_code, enrollment_date,
         COALESCE(last_flight_date,''), COALESCE(tier_code,''), COALESCE(agent_name,''),
         COALESCE(state,''), COALESCE(post_code,''), COALESCE(dob,''),
         COALESCE(is_active,''), COALESCE(customer_type,'')), 256) AS row_hash,
    ROW_NUMBER() OVER (PARTITION BY id_namespace, member_id
        ORDER BY file_ts DESC, last_flight_date DESC, source_file DESC, row_no DESC) AS rn
  FROM stg_member s WHERE batch_id = @batch_id
) ranked WHERE rn = 1;

-- Keep only winners that are not older than what we already hold.
DROP TEMPORARY TABLE IF EXISTS tmp_apply;
CREATE TEMPORARY TABLE tmp_apply AS
SELECT w.*, c.country_code AS previous_country_code, c.tier_code AS previous_tier_code,
       c.row_hash AS previous_hash
FROM tmp_winner w
LEFT JOIN member_current c ON c.id_namespace = w.id_namespace AND c.member_id = w.member_id
WHERE c.member_id IS NULL
   OR w.file_ts > c.file_ts
   OR (w.file_ts = c.file_ts
       AND COALESCE(w.last_flight_date,'1000-01-01') >= COALESCE(c.last_flight_date,'1000-01-01'));
ALTER TABLE tmp_apply ADD PRIMARY KEY (id_namespace, member_id);

INSERT INTO member_history
  (id_namespace, member_id, country_code, previous_country_code, tier_code, file_ts, batch_id)
SELECT id_namespace, member_id, country_code, previous_country_code, tier_code, file_ts, @batch_id
FROM tmp_apply
WHERE previous_hash IS NULL
   OR country_code <> previous_country_code
   OR NOT (tier_code <=> previous_tier_code);

INSERT INTO member_current
SELECT * FROM (
  SELECT id_namespace, member_id, member_name, country_code, enrollment_date, last_flight_date,
         tier_code, agent_name, state, post_code, dob, is_active, customer_type,
         source_file, file_ts, row_hash
  FROM tmp_apply
) AS n
ON DUPLICATE KEY UPDATE
  member_name = n.member_name, country_code = n.country_code,
  enrollment_date = n.enrollment_date, last_flight_date = n.last_flight_date,
  tier_code = n.tier_code, agent_name = n.agent_name, state = n.state,
  post_code = n.post_code, dob = n.dob, is_active = n.is_active,
  customer_type = n.customer_type, source_file = n.source_file,
  file_ts = n.file_ts, row_hash = n.row_hash;
