-- PRODUCTION DESIGN. Not executed: no Snowflake account was available. Validate before use.
CREATE SCHEMA IF NOT EXISTS skypoints;
USE SCHEMA skypoints;

CREATE FILE FORMAT IF NOT EXISTS ff_pipe TYPE = CSV FIELD_DELIMITER = '|' SKIP_HEADER = 1;
CREATE FILE FORMAT IF NOT EXISTS ff_json TYPE = JSON STRIP_OUTER_ARRAY = TRUE;
CREATE STAGE IF NOT EXISTS inbox;

CREATE TABLE IF NOT EXISTS raw_member (
  member_name STRING, member_id STRING, enrollment_date STRING, last_flight_date STRING,
  tier_code STRING, agent_name STRING, state STRING, country STRING, dob STRING,
  is_active STRING, source_file STRING, file_ts TIMESTAMP_NTZ, row_no NUMBER);
CREATE TABLE IF NOT EXISTS raw_redemption (payload VARIANT, source_file STRING);
CREATE STREAM IF NOT EXISTS raw_member_stream ON TABLE raw_member APPEND_ONLY = TRUE;
CREATE STREAM IF NOT EXISTS raw_redemption_stream ON TABLE raw_redemption APPEND_ONLY = TRUE;

CREATE TABLE IF NOT EXISTS ref_country (alias STRING, country_code STRING);
INSERT OVERWRITE INTO ref_country VALUES
  ('USA','USA'),('US','USA'),('IND','IND'),('IN','IND'),('AUS','AUS'),('AU','AUS'),
  ('CAN','CAN'),('CA','CAN'),('PHL','PHL'),('PHIL','PHL'),('PH','PHL');

-- Keeps every row; reject_reason IS NOT NULL means quarantined.
CREATE TABLE IF NOT EXISTS stg_member (
  member_id STRING, member_name STRING, country_code STRING, enrollment_date DATE,
  last_flight_date DATE, tier_code STRING, agent_name STRING, state STRING, dob DATE,
  is_active STRING, age NUMBER, stale_member BOOLEAN, source_file STRING,
  file_ts TIMESTAMP_NTZ, row_no NUMBER, reject_reason STRING,
  loaded_at TIMESTAMP_NTZ)
CLUSTER BY (TO_DATE(loaded_at));

CREATE TABLE IF NOT EXISTS member_current (
  member_id STRING, member_name STRING, country_code STRING, enrollment_date DATE,
  last_flight_date DATE, tier_code STRING, agent_name STRING, state STRING, dob DATE,
  is_active STRING, file_ts TIMESTAMP_NTZ)
CLUSTER BY (country_code);

CREATE TABLE IF NOT EXISTS redemption_txn (
  txn_id STRING, member_id STRING, feed_date DATE, txn_date DATE, partner STRING,
  miles_redeemed NUMBER, status STRING)
CLUSTER BY (txn_date);

-- One per country (IND shown; repeat per ref_country code). Refreshed incrementally.
CREATE DYNAMIC TABLE IF NOT EXISTS member_ind TARGET_LAG = '1 hour' WAREHOUSE = etl_wh AS
  SELECT * FROM member_current WHERE country_code = 'IND';
CREATE DYNAMIC TABLE IF NOT EXISTS member_usa TARGET_LAG = '1 hour' WAREHOUSE = etl_wh AS
  SELECT * FROM member_current WHERE country_code = 'USA';
