CREATE TABLE IF NOT EXISTS schema_version (version INTEGER PRIMARY KEY);
CREATE TABLE IF NOT EXISTS peak_schedule (id BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id), from_hour SMALLINT NOT NULL DEFAULT 9, to_hour SMALLINT NOT NULL DEFAULT 17, updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_by TEXT NOT NULL DEFAULT 'migration');
CREATE TABLE IF NOT EXISTS profiles (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL UNIQUE, position INTEGER NOT NULL, ip CIDR, username TEXT, headers JSONB NOT NULL DEFAULT '{}', hdr_fp TEXT, updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_by TEXT NOT NULL DEFAULT 'migration');
CREATE UNIQUE INDEX IF NOT EXISTS profiles_position_uq ON profiles(position);
CREATE TABLE IF NOT EXISTS rules (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL UNIQUE, position INTEGER NOT NULL, endpoints TEXT[] NOT NULL DEFAULT '{}', profile_refs TEXT[] NOT NULL DEFAULT '{}', rl_window INTEGER NOT NULL DEFAULT 60, rl_peak INTEGER NOT NULL DEFAULT 100, rl_off INTEGER NOT NULL DEFAULT 100, dl_window INTEGER NOT NULL DEFAULT 3600, dl_peak BIGINT NOT NULL DEFAULT 1073741824, dl_off BIGINT NOT NULL DEFAULT 1073741824, updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_by TEXT NOT NULL DEFAULT 'migration');
CREATE UNIQUE INDEX IF NOT EXISTS rules_position_uq ON rules(position);
CREATE TABLE IF NOT EXISTS bans (id BIGSERIAL PRIMARY KEY, target_cidr CIDR, target_fp TEXT, reason TEXT NOT NULL, source TEXT NOT NULL CHECK (source IN ('operator','auto')), kind TEXT NOT NULL DEFAULT 'ban' CHECK (kind IN ('ban','throttle')), detector TEXT, evidence JSONB, created_at TIMESTAMPTZ NOT NULL DEFAULT now(), created_by TEXT NOT NULL, expires_at TIMESTAMPTZ, revoked_at TIMESTAMPTZ, revoked_by TEXT, CHECK (num_nonnulls(target_cidr,target_fp)=1));
CREATE INDEX IF NOT EXISTS bans_cidr_idx ON bans(target_cidr);
CREATE INDEX IF NOT EXISTS bans_fp_idx ON bans(target_fp);
CREATE INDEX IF NOT EXISTS bans_expires_idx ON bans(expires_at) WHERE revoked_at IS NULL;
CREATE TABLE IF NOT EXISTS allowlist (id BIGSERIAL PRIMARY KEY, target_cidr CIDR, target_fp TEXT, reason TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now(), created_by TEXT NOT NULL, CHECK (num_nonnulls(target_cidr,target_fp)=1));
CREATE UNIQUE INDEX IF NOT EXISTS allowlist_cidr_uq ON allowlist(target_cidr) WHERE target_cidr IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS allowlist_fp_uq ON allowlist(target_fp) WHERE target_fp IS NOT NULL;
CREATE TABLE IF NOT EXISTS audit (id BIGSERIAL PRIMARY KEY, at TIMESTAMPTZ NOT NULL DEFAULT now(), actor TEXT NOT NULL, action TEXT NOT NULL, object_type TEXT NOT NULL, object_id TEXT, before JSONB, after JSONB);
ALTER TABLE profiles ADD COLUMN IF NOT EXISTS hdr_fp TEXT;
ALTER TABLE bans ADD COLUMN IF NOT EXISTS target_fp TEXT;
ALTER TABLE bans ADD COLUMN IF NOT EXISTS target_cidr CIDR;
ALTER TABLE bans ADD COLUMN IF NOT EXISTS kind TEXT NOT NULL DEFAULT 'ban';
-- Per-decision throttle rate; NULL means the gateway's configured gateway.autoBan.throttle.
-- Added without a schema version bump: older code never selects it, so components of
-- either version keep working on the same database.
ALTER TABLE bans ADD COLUMN IF NOT EXISTS rate_per_minute INTEGER CHECK (rate_per_minute > 0);
ALTER TABLE allowlist ADD COLUMN IF NOT EXISTS target_fp TEXT;
ALTER TABLE allowlist ADD COLUMN IF NOT EXISTS target_cidr CIDR;
