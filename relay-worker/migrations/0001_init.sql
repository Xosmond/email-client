-- gato-relay on D1 (SQLite). Same data as relay/migrations (Postgres), plus the
-- per-account check state that the always-on relay kept in memory.

CREATE TABLE accounts (
    id               TEXT PRIMARY KEY,
    kind             TEXT NOT NULL CHECK (kind IN ('gmail', 'icloud', 'outlook', 'imap')),
    label            TEXT NOT NULL,
    email            TEXT NOT NULL,
    host             TEXT NOT NULL,
    port             INTEGER NOT NULL CHECK (port BETWEEN 1 AND 65535),
    username         TEXT NOT NULL,
    auth_kind        TEXT NOT NULL CHECK (auth_kind IN ('password', 'xoauth2')),
    oauth_provider   TEXT CHECK (oauth_provider IN ('microsoft', 'google')),
    oauth_client_id  TEXT,
    oauth_tenant     TEXT,
    mailboxes        TEXT NOT NULL DEFAULT '["INBOX"]',
    -- Password or OAuth refresh credential, encrypted with the master key
    -- (XChaCha20-Poly1305, AAD gato-master-v1:<id>), stored as base64 text.
    secret_ct        TEXT NOT NULL,
    nonce            TEXT NOT NULL,
    -- Cached OAuth access token, encrypted the same way, and its expiry (Unix ms).
    token_ct         TEXT,
    token_nonce      TEXT,
    token_expires_at INTEGER,
    enabled          INTEGER NOT NULL DEFAULT 1,
    -- What GET /v1/status reports: idle | connecting | backoff | auth_error | disabled.
    state            TEXT NOT NULL DEFAULT 'connecting',
    state_since      TEXT NOT NULL,
    state_detail     TEXT,
    failures         INTEGER NOT NULL DEFAULT 0,
    next_check_at    INTEGER NOT NULL DEFAULT 0,
    -- A run holds the account until this time (Unix ms) so overlapping crons never double-notify.
    lease_until      INTEGER NOT NULL DEFAULT 0,
    created_at       TEXT NOT NULL,
    updated_at       TEXT NOT NULL,
    CHECK (auth_kind <> 'xoauth2' OR (oauth_client_id IS NOT NULL AND (oauth_provider = 'google'
           OR (oauth_provider = 'microsoft' AND oauth_tenant IS NOT NULL))))
);

CREATE TABLE mailbox_state (
    account_id  TEXT NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
    mailbox     TEXT NOT NULL,
    uidvalidity INTEGER NOT NULL,
    last_uid    INTEGER NOT NULL,
    updated_at  TEXT NOT NULL,
    PRIMARY KEY (account_id, mailbox)
);

CREATE TABLE devices (
    apns_token TEXT PRIMARY KEY,
    env        TEXT NOT NULL CHECK (env IN ('sandbox', 'production')),
    bundle_id  TEXT NOT NULL,
    preview    TEXT NOT NULL CHECK (preview IN ('full', 'sender', 'none')),
    created_at TEXT NOT NULL,
    last_seen  TEXT NOT NULL
);

-- One row per push attempt (per device). account_id is NULL for test pushes. Pruned after 30 days.
CREATE TABLE notifications (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id TEXT REFERENCES accounts (id) ON DELETE CASCADE,
    uid        INTEGER,
    apns_id    TEXT,
    status     TEXT NOT NULL,
    sent_at    TEXT NOT NULL
);
CREATE INDEX notifications_sent_at_idx ON notifications (sent_at);
CREATE INDEX notifications_account_idx ON notifications (account_id, sent_at);

-- Small shared values (the APNs provider token, reused for 50 minutes as Apple asks).
CREATE TABLE meta (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
