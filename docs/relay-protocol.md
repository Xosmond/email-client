# Protocolo app ↔ gato-relay (v1)

Contrato compartido entre `relay/` (Rust) y `apps/apple` + `packages/GatoKit` (Swift).
Si algo aquí cambia, cambia en los dos lados y en los vectores de prueba.

- URL pública: `https://mail.moscoso.dev`
- Ruta: iPhone → Cloudflare → túnel → nginx `127.0.0.1:8443` → relay `127.0.0.1:8080`
- Todo el cuerpo es JSON UTF-8 (`Content-Type: application/json`), salvo que se diga otra cosa.

## 1. PSK

- 32 bytes aleatorios.
- Se transporta como base64url sin relleno (43 caracteres).
- En el servidor: archivo `/etc/gato/psk` (modo 600) con esa cadena.
- En la app: Keychain `gato.relay.psk` (bytes crudos).
- Enlace de emparejamiento (para QR o pegar):
  `gato://pair?url=https%3A%2F%2Fmail.moscoso.dev&psk=<base64url>`
  El comando `gato-relay pair` lo imprime como texto y como QR en la terminal.

## 2. Firma de cada petición (excepto `GET /healthz`)

```
mensaje = ts + "\n" + MÉTODO + "\n" + ruta + "\n" + hex(sha256(cuerpo))
firma   = hex(HMAC-SHA256(llave = PSK, mensaje))
```

- `ts`: segundos Unix en decimal.
- `MÉTODO`: en mayúsculas.
- `ruta`: el path exacto con la query si la hay (`/v1/status`, `/v1/devices/abc`), sin host.
- Cuerpo vacío → sha256 de cero bytes.
- `hex`: minúsculas.
- Cabeceras: `X-Gato-Timestamp: <ts>` y `X-Gato-Signature: <firma>`.
- El relay rechaza con `401` si falta una cabecera, si `|ahora − ts| > 300 s` o si la firma no coincide (comparación en tiempo constante).

## 3. Sellado de secretos

```
llave_sello = HKDF-SHA256(ikm = PSK, salt = vacío, info = "gato-seal-v1", L = 32)
aad         = "gato-seal-v1:" + account_id
sello       = base64( nonce(12) || ciphertext || tag(16) )   // ChaCha20-Poly1305, IETF
```

- Es exactamente `ChaChaPoly.SealedBox.combined` de CryptoKit, codificado en base64 estándar con relleno.
- Nonce aleatorio de 12 bytes en cada sellado.
- El AAD ata el secreto a su cuenta: un sello de una cuenta no se puede reusar en otra.
- Texto plano: el secreto en UTF-8 (contraseña de app, contraseña IMAP o refresh token de Outlook).

## 4. Vectores de prueba (calculados con CryptoKit)

Ambos lados deben tener una prueba automática que reproduzca estos valores.

```
psk (hex)        = 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
psk (base64url)  = AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8

# HMAC 1
ts     = 1796170000
método = PUT
ruta   = /v1/accounts/7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d
cuerpo = {"kind":"gmail","label":"Personal"}
sha256(cuerpo) = 881f4b60a9c21bd38cfccec8ae94b74bd3e077add098fa7aa52b06dfebe03167
firma          = 2b1d6b23bbebc186770a284216391053c93144ec896ba0ac7fb69ee186064b83

# HMAC 2 (cuerpo vacío)
ts     = 1796170000
método = GET
ruta   = /v1/status
sha256("") = e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
firma      = ccb6bd895832dbdd550244c70accf260e8b5a5f8520641317e03bc1c7abb10ef

# Sellado
llave_sello = 5c8343d1f47e1f0f9bc40fbc96a34f1efc04e1d5b430186c96e9d440c6593f6a
account_id  = 7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d
aad         = gato-seal-v1:7b1c2d3e-4f50-4a6b-8c7d-9e0f1a2b3c4d
nonce (hex) = 000102030405060708090a0b      # fijo SOLO para la prueba
texto       = abcd efgh ijkl mnop
sello       = AAECAwQFBgcICQoLoEIe+qfz0995jkepANpY+lpn5DhccBc4BDmuyu8F7nIflBs=
```

## 5. API

Errores: código HTTP + `{"error": "<codigo_corto>", "message": "<texto>"}`.
IDs de cuenta: UUID en minúsculas, los genera la app.

### `PUT /v1/accounts/:id` → `204`
Crea o reemplaza una cuenta y (re)arranca su vigilante.

```json
{
  "kind": "gmail | icloud | outlook | imap",
  "label": "Personal",
  "email": "yo@gmail.com",
  "host": "imap.gmail.com",
  "port": 993,
  "username": "yo@gmail.com",
  "auth": "password | xoauth2",
  "secret": "<sello base64>",
  "oauth": { "provider": "microsoft | google", "client_id": "<id>", "tenant": "common" },
  "mailboxes": ["INBOX"],
  "enabled": true
}
```

- `oauth` solo con `auth = xoauth2`. El secreto es el refresh token. Clientes públicos, sin client secret.
  - `provider` (opcional, por omisión `microsoft`):
    - `microsoft` (Outlook): `tenant` obligatorio. Endpoint de token `https://login.microsoftonline.com/{tenant}/oauth2/v2.0/token`,
      scope `https://outlook.office.com/IMAP.AccessAsUser.All offline_access`.
    - `google` (solo `kind = gmail`): sin `tenant`. Endpoint `https://oauth2.googleapis.com/token`, sin scope en la
      renovación (Google conserva el consentido, `https://mail.google.com/`). `client_id` es el del cliente iOS
      (`…apps.googleusercontent.com`).
  - Si el proveedor devuelve un refresh token nuevo, el relay lo guarda (recifrado) y sigue usando el más reciente.
- Siempre TLS implícito (puerto 993). STARTTLS no se soporta en v1.
- `400` si el sello no abre (`seal_invalid`) o faltan campos.

### `DELETE /v1/accounts/:id` → `204`
Detiene el vigilante y borra la cuenta y su estado. Idempotente.

### `POST /v1/devices` → `204`
```json
{ "token": "<hex del token APNs>", "env": "sandbox | production", "bundle_id": "dev.moscoso.gato", "preview": "full | sender | none" }
```
Upsert por `token`. `preview` decide qué muestra el aviso (ver §6).

### `DELETE /v1/devices/:token` → `204`
Idempotente. El relay también borra solo un dispositivo cuando APNs responde `410` o `BadDeviceToken`.

### `GET /v1/status` → `200`
```json
{
  "version": "0.1.0",
  "devices": 1,
  "accounts": [
    {
      "id": "7b1c…",
      "label": "Personal",
      "kind": "gmail",
      "state": "idle | polling | connecting | backoff | auth_error | disabled",
      "since": "2026-12-02T07:12:00Z",
      "detail": null,
      "last_notification_at": "2026-12-02T08:40:00Z"
    }
  ]
}
```
`polling` = el servidor no soporta IDLE y se hace NOOP cada 2 min.

### `POST /v1/test-notification` → `202`
Sin cuerpo. Manda un aviso de prueba a todos los dispositivos ("Enviar aviso de prueba" en la pantalla Relay).

### `POST /v1/check` → `202`
Sin cuerpo. La app cambió algo en el servidor (leyó, archivó, borró) y quiere que el número del ícono
siga ya en todos los dispositivos, sin esperar la próxima revisión. El relay revisa enseguida las
cuentas sanas (las que están en `backoff` o `auth_error` siguen su calendario) y manda el número si
cambió. Solo el relay en Workers lo implementa; `relay/` responde `404` y la app lo ignora.

### `GET /healthz` → `200 ok`
Sin firma. nginx no lo expone hacia afuera (solo `/v1/`).

## 6. Aviso APNs

Cabeceras: `apns-push-type: alert`, `apns-priority: 10`, `apns-topic: <bundle_id>`, JWT ES256 renovado cada ~50 min.
Host según `env`: `api.sandbox.push.apple.com` o `api.push.apple.com`.

```json
{
  "aps": {
    "alert": { "title": "Ana Pérez", "subtitle": "Personal", "body": "Factura de noviembre" },
    "thread-id": "<account_id>:INBOX",
    "mutable-content": 1,
    "sound": "default"
  },
  "acct": "<account_id>",
  "mbox": "INBOX",
  "uid": 48213,
  "uidv": 1
}
```

Según `preview` del dispositivo:

| preview | title | body |
|---|---|---|
| `full` | remitente | asunto |
| `sender` | remitente | `Correo nuevo` |
| `none` | `Correo nuevo` | `Abre Gato para leerlo` |

`subtitle` siempre es la etiqueta de la cuenta. Más de 5 correos nuevos de golpe en la misma cuenta → un solo aviso "N correos nuevos".

### Número del ícono (solo el relay en Workers)

En cada revisión el relay lee los no leídos del INBOX con `STATUS INBOX (UNSEEN)` y suma los de
todas las cuentas activas. Ese total es el número del ícono, igual para todos los dispositivos:

- Los avisos de correo nuevo lo llevan en `aps.badge`.
- Si cambió sin correo nuevo (leído en otro dispositivo o en el webmail, cuenta quitada), manda un
  push solo con el número, sin banner ni sonido: `{ "aps": { "badge": 4 } }`.
- No repite un número que ya mandó. Un dispositivo recién registrado recibe el actual en la siguiente revisión.

## 7. Identificadores Apple (propuestos, el dueño los confirma)

| Cosa | Valor |
|---|---|
| App | `dev.moscoso.gato` |
| Extensión de notificaciones | `dev.moscoso.gato.NotificationService` |
| App Group | `group.dev.moscoso.gato` |
| Keychain compartido | `$(AppIdentifierPrefix)dev.moscoso.gato.shared` |
| Esquema de URL | `gato://` (emparejamiento y redirect de OAuth de Microsoft: `gato://oauth/outlook`) |
| Redirect de Google | `com.googleusercontent.apps.<id>:/oauth2redirect` (client ID invertido) |
