# Local test stack (Postgres + Dovecot)

For relay integration tests and for testing the app against a real IMAP server without
touching a real mailbox. Test data only.

```sh
docker compose -f infra/test/docker-compose.yml up -d --build --wait
docker compose -f infra/test/docker-compose.yml down -v      # stop and wipe
```

| Service | Address | Credentials |
|---|---|---|
| Postgres 16 | `127.0.0.1:55432` | user `gato`, password `gato`, db `gato` → `postgres://gato:gato@127.0.0.1:55432/gato` |
| Dovecot 2.3 IMAPS (implicit TLS, IDLE) | `127.0.0.1:59993` | **any** username, password `gato-test-password` |

- Every username gets its own empty mailbox (`it-123@test.local`, `swift@test.local`…), so tests
  can isolate themselves by picking a fresh name. A wrong password fails with `NO [AUTHENTICATIONFAILED]`.
- The TLS certificate is self-signed (CN `localhost`, SAN `localhost` and `127.0.0.1`), generated when
  the image is built. Clients must explicitly opt in to trusting it:
  - relay: `[testing] accept_invalid_imap_certs = true` in the config (never in production);
  - Swift: trust it only in test builds (e.g. a test-only `URLSession`/`NWProtocolTLS` verify block).
- Mail lives on tmpfs: restarting the container wipes it. Postgres data is tmpfs too.
- Supported: LOGIN / AUTHENTICATE PLAIN, IDLE, APPEND, UIDPLUS, CONDSTORE, MOVE. No XOAUTH2.
- Putting a message in a mailbox from a shell (bash):
  ```sh
  MSG=$'From: ana@example.com\r\nSubject: Hola\r\n\r\nPrueba\r\n'
  { printf 'a1 LOGIN me@test.local gato-test-password\r\n'
    printf 'a2 APPEND INBOX {%d+}\r\n%s\r\n' "${#MSG}" "$MSG"
    printf 'a3 LOGOUT\r\n'; sleep 1; } | openssl s_client -quiet -connect 127.0.0.1:59993
  ```
  or with any IMAP library's APPEND, as `relay/tests/integration.rs` does.

## Relay tests

```sh
cd relay
cargo test                                            # unit + protocol vectors + HMAC layer (no docker)
cargo test --test integration -- --ignored --nocapture # starts this stack itself, then runs end to end
```

The integration test creates a scratch database `gato_it` on this Postgres, registers an account and
two devices through the signed HTTP API, APPENDs mail to Dovecot and checks the alerts captured by
a fake APNs sender. Set `GATO_IT_NO_COMPOSE=1` to skip the `docker compose up` step.
