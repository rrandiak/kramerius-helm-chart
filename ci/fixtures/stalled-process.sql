CREATE TABLE pcp_profile (profile_id text PRIMARY KEY, plugin_id text NOT NULL);
CREATE TABLE pcp_process (
    process_id text PRIMARY KEY,
    status integer,
    started timestamp,
    planned timestamp,
    profile_id text NOT NULL REFERENCES pcp_profile(profile_id)
);
