-- The CNPG metrics exporter runs as cnpg_metrics_exporter and is granted SELECT
-- on `logs` and `audit_logs` only. newapi_token_key_reveals joins `tokens` to tell a self-reveal
-- from a cross-user one, so without this grant the query fails every scrape with
-- "permission denied for table tokens" and the metric disappears entirely.
--
-- That failure is silent in the worst way: CNPG runs the custom queries in one
-- transaction, so a single permission error rolls the batch back and takes other
-- metrics down with it. A critical alert whose metric is absent never fires, and
-- `absent()` only covers the one series SecurityMetricsMissing watches.
--
-- Column-scoped on purpose. The exporter needs id and user_id to compare owner
-- against actor; it must never be able to read `key`, which is the plaintext
-- API key the alert exists to protect. Verified: `select key from tokens` as
-- this role returns permission denied while the metric query succeeds.
GRANT SELECT (id, user_id) ON tokens TO cnpg_metrics_exporter;

-- Logins, admin actions and refused checks are in `audit_logs`, which every security query
-- reads. No secret columns: token_ref is a sha256 fingerprint.
GRANT SELECT ON audit_logs TO cnpg_metrics_exporter;

-- card top-up velocity (cnpg-security-queries newapi_creem_topup_velocity) needs the account age
GRANT SELECT (id, created_at) ON users TO cnpg_metrics_exporter;

-- chargeback rate (newapi_creem_risk_30d) counts paid subscription orders too. Never
-- provider_payload: it is the raw Creem webhook with the customer's email and name.
GRANT SELECT (payment_method, status, create_time, complete_time) ON subscription_orders TO cnpg_metrics_exporter;

-- logins per 15 minutes (newapi_logins_15m, UserLoginsStopped). Only the timestamp, never the
-- session's refresh hashes, address or user.
GRANT SELECT (created_at) ON user_sessions TO cnpg_metrics_exporter;

-- Catalog metrics (monitoring/extras/cnpg-catalog-queries.yaml): models exposed to
-- users and the size of every option map the sync writes. Whole-table reads; neither
-- table holds secrets (abilities is routing, options is the map set the gateway
-- serves publicly through /api/pricing).
GRANT SELECT ON abilities TO cnpg_metrics_exporter;
GRANT SELECT ON options TO cnpg_metrics_exporter;
-- `options` has row-level security (reader-least-privilege.sql); a grant alone shows
-- the exporter zero rows. This policy is the whole allowlist: the seven map keys the
-- catalog metrics count. Every other row, including the payment and SMTP secrets,
-- stays invisible to the role. Verified: `select count(*) from options` as this role
-- returns 7.
CREATE POLICY metrics_exporter_catalog_maps ON public.options
  FOR SELECT TO cnpg_metrics_exporter
  USING (key IN ('AutoGroups', 'UserUsableGroups', 'GroupRatio', 'ModelRatio',
                 'CompletionRatio', 'CacheRatio', 'ModelPrice'));
