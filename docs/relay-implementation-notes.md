# gato-relay: implementation notes (v0.1.0)

Details the protocol doc leaves open, as implemented in `relay/`. The contract itself is
`docs/relay-protocol.md`; nothing here changes it.

- **Signature path**: the relay verifies against the request URI exactly as received
  (`path?query`). nginx forwards it unchanged (`proxy_pass` without a URI part).
- **Content-Type**: JSON bodies are parsed even if `Content-Type` is missing or different (the body
  is already authenticated by the HMAC). The app should still send `application/json`.
- **Errors**: `401 unauthorized`, `413 too_large` (> 64 KB), `400 invalid_request`, `400 invalid_id`
  (account id not a lowercase UUID), `400 seal_invalid`, `500 internal`. All as
  `{"error": ..., "message": ...}`.
- **PUT /v1/accounts/:id**: `port` defaults to 993, `mailboxes` to `["INBOX"]`, `enabled` to `true`.
  Only INBOX is watched in v1, whatever `mailboxes` says (the list is stored). If host, port or
  username change, the stored UID state is reset (no alerts for existing mail).
- **Seal plaintext** must be non-empty UTF-8.
- **Devices**: `token` is hex (32–200 chars), stored lowercase. `DELETE /v1/devices/:token` is
  case-insensitive.
- **Summary alert** (> 5 new at once): `title = "N correos nuevos"`, `body = "Abre Gato para leerlos"`,
  `subtitle` = label, for every preview mode (no sender/subject). `uid` = highest new UID; `acct`,
  `mbox`, `uidv`, `thread-id` as for single alerts.
- **Empty subject** → body `"(sin asunto)"` in `full` mode. Sender = decoded display name, or the
  address if there is none. Sender is cut at 120 chars, subject at 240.
- **Test notification** payload: `{"aps":{"alert":{"title":"Gato","subtitle":"Relay","body":"Aviso de prueba: el relay funciona"},"sound":"default"}}`
  (no `acct`/`uid`, no `mutable-content`): the notification extension should leave it alone.
- **Skipped**: messages already `\Seen` when fetched, and messages whose From address equals the
  account's `email` or `username` (case-insensitive).
- **Status**: `since` changes only when `state` changes. `detail` is a short server/network reason
  for `backoff` and `auth_error`, else `null`. `last_notification_at` = last push APNs accepted for
  that account (any device), or `null`.
- **Retries**: network errors back off exponentially with jitter up to 5 min. `auth_error` retries
  every 30 min (to avoid lockouts); a new `PUT` for the account restarts it immediately.
- **Missed mail**: on (re)connect the relay fetches everything above the stored `last_uid`, so mail
  that arrived while the relay or the connection was down is still announced (summary if > 5).
- **Outlook**: refresh tokens rotated by Microsoft are re-encrypted and stored; the access token is
  cached in memory until 5 min before expiry.
