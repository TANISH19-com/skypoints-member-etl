-- Run this once before the pipeline (MySQL Workbench or the mysql client).
-- Safe to re-run: nothing is dropped.
CREATE DATABASE IF NOT EXISTS skypoints CHARACTER SET utf8mb4;
USE skypoints;

-- Reference data ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS ref_source (
  source_code     VARCHAR(10) PRIMARY KEY,
  id_namespace    VARCHAR(20) NOT NULL,      -- member IDs are unique only inside a namespace
  default_country CHAR(3),                   -- used when the file has no Country column
  enroll_fmt      VARCHAR(10) NOT NULL,      -- ISO values (YYYY-MM-DD) are always accepted too
  flight_fmt      VARCHAR(10) NOT NULL,
  dob_fmt         VARCHAR(10) NOT NULL
);
INSERT IGNORE INTO ref_source VALUES
  ('GLOBAL','GLOBAL',    NULL, 'YYYYMMDD','YYYYMMDD','MMDDYYYY'),
  ('IND',   'LEGACY_IND','IND','ISO',     'ISO',     'ISO'),
  ('USA',   'LEGACY_USA','USA','MMDDYYYY','MMDDYYYY','MMDDYYYY'),
  ('AUS',   'LEGACY_AUS','AUS','ISO',     'ISO',     'ISO');

CREATE TABLE IF NOT EXISTS ref_country (
  alias        VARCHAR(5) PRIMARY KEY,       -- value as received
  country_code CHAR(3) NOT NULL              -- canonical ISO 3166-1 alpha-3
);
INSERT IGNORE INTO ref_country VALUES
  ('USA','USA'),('US','USA'),('IND','IND'),('IN','IND'),('AUS','AUS'),('AU','AUS'),
  ('CAN','CAN'),('CA','CAN'),('PHL','PHL'),('PHIL','PHL'),('PH','PHL');

-- Landing: everything is text, so bad values arrive and can be inspected -----
CREATE TABLE IF NOT EXISTS raw_member (
  raw_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  batch_id CHAR(32) NOT NULL, source_code VARCHAR(10) NOT NULL,
  source_file VARCHAR(255) NOT NULL, file_ts DATETIME NOT NULL, row_no BIGINT NOT NULL,
  member_name TEXT, member_id TEXT, enrollment_date TEXT, last_flight_date TEXT,
  tier_code TEXT, agent_name TEXT, state TEXT, country TEXT, post_code TEXT,
  dob TEXT, is_active TEXT, customer_type TEXT,
  structural_error VARCHAR(255),
  KEY k_batch (batch_id)
);

-- One row per transaction, flattened from the JSON in Python (values kept as text).
CREATE TABLE IF NOT EXISTS raw_redemption_txn (
  raw_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  batch_id CHAR(32) NOT NULL, source_file VARCHAR(255) NOT NULL, seq INT NOT NULL,
  member_id TEXT, feed_date TEXT,
  txn_id TEXT, txn_date TEXT, partner TEXT, miles TEXT, status TEXT,
  KEY k_batch (batch_id)
);

-- Staging: typed, validated, with the derived columns -----------------------
CREATE TABLE IF NOT EXISTS stg_member (
  raw_id BIGINT PRIMARY KEY,
  batch_id CHAR(32) NOT NULL, id_namespace VARCHAR(20) NOT NULL,
  member_id VARCHAR(18) NOT NULL, member_name VARCHAR(255) NOT NULL,
  country_code CHAR(3) NOT NULL, enrollment_date DATE NOT NULL, last_flight_date DATE,
  tier_code VARCHAR(5), agent_name VARCHAR(255), state VARCHAR(5), post_code VARCHAR(5),
  dob DATE, is_active CHAR(1), customer_type VARCHAR(5),
  age INT, days_since_flight INT, stale_member TINYINT,   -- NULL = no flight date
  source_file VARCHAR(255) NOT NULL, file_ts DATETIME NOT NULL, row_no BIGINT NOT NULL,
  KEY k_batch_member (batch_id, id_namespace, member_id)
);

-- One row per member: the single source of truth ----------------------------
CREATE TABLE IF NOT EXISTS member_current (
  id_namespace VARCHAR(20) NOT NULL, member_id VARCHAR(18) NOT NULL,
  member_name VARCHAR(255) NOT NULL, country_code CHAR(3) NOT NULL,
  enrollment_date DATE NOT NULL, last_flight_date DATE,
  tier_code VARCHAR(5), agent_name VARCHAR(255), state VARCHAR(5), post_code VARCHAR(5),
  dob DATE, is_active CHAR(1), customer_type VARCHAR(5),
  source_file VARCHAR(255) NOT NULL, file_ts DATETIME NOT NULL,
  row_hash CHAR(64) NOT NULL,
  PRIMARY KEY (id_namespace, member_id),
  KEY k_country (country_code)
);

CREATE TABLE IF NOT EXISTS member_history (
  history_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  id_namespace VARCHAR(20) NOT NULL, member_id VARCHAR(18) NOT NULL,
  country_code CHAR(3) NOT NULL, previous_country_code CHAR(3),
  tier_code VARCHAR(5), file_ts DATETIME NOT NULL, batch_id CHAR(32) NOT NULL,
  KEY k_member (id_namespace, member_id)
);

-- Country target tables ------------------------------------------------------
CREATE TABLE IF NOT EXISTS member_aus (PRIMARY KEY (id_namespace, member_id)) AS
SELECT id_namespace, member_id, member_name, country_code, enrollment_date, last_flight_date,
       tier_code, agent_name, state, post_code, dob, is_active, customer_type
FROM member_current WHERE 1 = 0;

CREATE TABLE IF NOT EXISTS member_can (PRIMARY KEY (id_namespace, member_id)) AS
SELECT id_namespace, member_id, member_name, country_code, enrollment_date, last_flight_date,
       tier_code, agent_name, state, post_code, dob, is_active, customer_type
FROM member_current WHERE 1 = 0;

CREATE TABLE IF NOT EXISTS member_ind (PRIMARY KEY (id_namespace, member_id)) AS
SELECT id_namespace, member_id, member_name, country_code, enrollment_date, last_flight_date,
       tier_code, agent_name, state, post_code, dob, is_active, customer_type
FROM member_current WHERE 1 = 0;

CREATE TABLE IF NOT EXISTS member_phl (PRIMARY KEY (id_namespace, member_id)) AS
SELECT id_namespace, member_id, member_name, country_code, enrollment_date, last_flight_date,
       tier_code, agent_name, state, post_code, dob, is_active, customer_type
FROM member_current WHERE 1 = 0;

CREATE TABLE IF NOT EXISTS member_usa (PRIMARY KEY (id_namespace, member_id)) AS
SELECT id_namespace, member_id, member_name, country_code, enrollment_date, last_flight_date,
       tier_code, agent_name, state, post_code, dob, is_active, customer_type
FROM member_current WHERE 1 = 0;

-- Redemptions ----------------------------------------------------------------
CREATE TABLE IF NOT EXISTS redemption_txn (
  txn_id VARCHAR(64) PRIMARY KEY,
  member_id VARCHAR(18) NOT NULL, feed_date DATE NOT NULL, txn_date DATE NOT NULL,
  partner VARCHAR(100) NOT NULL, miles_redeemed BIGINT NOT NULL, status VARCHAR(10) NOT NULL,
  KEY k_member (member_id)
);

-- Quality and audit ----------------------------------------------------------
CREATE TABLE IF NOT EXISTS dq_issue (
  issue_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  batch_id CHAR(32) NOT NULL, source_file VARCHAR(255) NOT NULL,
  raw_id BIGINT, record_key VARCHAR(100),
  severity VARCHAR(5) NOT NULL,              -- ERROR = row rejected, WARN = row loaded
  rule_name VARCHAR(50) NOT NULL, bad_value VARCHAR(255),
  KEY k_batch (batch_id, raw_id)
);

CREATE TABLE IF NOT EXISTS load_audit (
  audit_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  batch_id CHAR(32) NOT NULL, source_file VARCHAR(255) NOT NULL, checksum CHAR(64) NOT NULL,
  status VARCHAR(10) NOT NULL,               -- LOADED or REJECTED
  rows_read BIGINT, rows_ok BIGINT, rows_rejected BIGINT, message VARCHAR(500),
  loaded_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  KEY k_checksum (checksum)
);

CREATE OR REPLACE VIEW vw_member AS
SELECT m.*,
       TIMESTAMPDIFF(YEAR, dob, CURRENT_DATE)         AS age,
       DATEDIFF(CURRENT_DATE, last_flight_date)       AS days_since_flight,
       DATEDIFF(CURRENT_DATE, last_flight_date) > 90  AS stale_member
FROM member_current m;

CREATE OR REPLACE VIEW vw_redemption_with_member AS
SELECT r.txn_id, r.member_id, r.txn_date, r.feed_date, r.partner, r.miles_redeemed, r.status,
       m.member_name, m.country_code, m.tier_code,
       IF(m.member_id IS NULL, 'ORPHAN', 'MATCHED') AS match_status
FROM redemption_txn r
LEFT JOIN member_current m
       ON m.id_namespace = 'GLOBAL' AND m.member_id = r.member_id;
