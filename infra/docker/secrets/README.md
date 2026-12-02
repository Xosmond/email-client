# Secrets for infra/docker (never commit them)

```
secrets/
├── relay/            → mounted read-only at /etc/gato/secrets in the relay container
│   ├── psk           (gato-relay gen-keys)
│   ├── master.key    (gato-relay gen-keys)  ← back this up
│   └── apns.p8       (AuthKey_XXXXXXXXXX.p8 from developer.apple.com, renamed)
├── nginx/            → mounted read-only at /etc/gato/certs in the nginx container
│   ├── fullchain.pem (Cloudflare Origin Certificate)
│   └── privkey.pem
└── cloudflared/      → only one of the two:
    ├── tunnel.env    (mode "tunnel-token":  TUNNEL_TOKEN=eyJ...)
    └── tunnel.json   (mode "tunnel-config": credentials from `cloudflared tunnel create gato`)
```

Suggested permissions: `chmod 600` on every file, `chmod 700` on the folders.
See infra/README.md for how to create each one.
