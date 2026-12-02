-- gato-relay initial schema. Message bodies are never stored.

CREATE TABLE accounts (
    id              uuid PRIMARY KEY,
    kind            text NOT NULL CHECK (kind IN ('gmail', 'icloud', 'outlook', 'imap')),
    label           text NOT NULL,
    email           text NOT NULL,
    host            text NOT NULL,
    port            integer NOT NULL CHECK (port BETWEEN 1 AND 65535),
    username        text NOT NULL,
    auth_kind       text NOT NULL CHECK (auth_kind IN ('password', 'xoauth2')),
    oauth_client_id text,
    oauth_tenant    text,
    mailboxes       text[] NOT NULL DEFAULT ARRAY['INBOX'],
    -- Secret (password or Outlook refresh token) encrypted with the master key,
    -- XChaCha20-Poly1305: secret_ct = ciphertext || tag, nonce = 24 bytes.
    secret_ct       bytea NOT NULL,
    nonce           bytea NOT NULL,
    enabled         boolean NOT NULL DEFAULT true,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    CHECK (auth_kind <> 'xoauth2' OR (oauth_client_id IS NOT NULL AND oauth_tenant IS NOT NULL))
);

CREATE TABLE mailbox_state (
    account_id  uuid NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
    mailbox     text NOT NULL,
    uidvalidity bigint NOT NULL,
    last_uid    bigint NOT NULL,
    updated_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (account_id, mailbox)
);

CREATE TABLE devices (
    apns_token text PRIMARY KEY,
    env        text NOT NULL CHECK (env IN ('sandbox', 'production')),
    bundle_id  text NOT NULL,
    preview    text NOT NULL CHECK (preview IN ('full', 'sender', 'none')),
    created_at timestamptz NOT NULL DEFAULT now(),
    last_seen  timestamptz NOT NULL DEFAULT now()
);

-- One row per push attempt (per device). account_id is NULL for test pushes.
-- Rows older than 30 days are pruned by the relay.
CREATE TABLE notifications (
    id         bigserial PRIMARY KEY,
    account_id uuid REFERENCES accounts (id) ON DELETE CASCADE,
    uid        bigint,
    apns_id    text,
    status     text NOT NULL,
    sent_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX notifications_sent_at_idx ON notifications (sent_at);
CREATE INDEX notifications_account_idx ON notifications (account_id, sent_at DESC);
