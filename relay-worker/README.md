# gato-relay en Cloudflare (Worker + D1)

El relay de producción. Es el mismo relay de `relay/`, pero sin servidor:
- un Worker atiende la API `/v1`, con el mismo protocolo, la misma firma y el mismo sellado;
- un cron revisa **cada minuto** el INBOX de cada cuenta y manda el push;
- D1 guarda cuentas, estado de buzones, dispositivos y el registro de avisos.

Sirve en `https://mail.moscoso.dev`. Medido en producción: unos 3 ms de CPU por ejecución, dentro del plan gratis.

**Diferencia con el relay de la Mac:** con la app cerrada, el aviso llega **hasta 60 s después**, porque el Worker no mantiene IMAP IDLE. Con la app abierta no cambia nada. La versión con Docker (`infra/docker`) sigue funcionando como alternativa.

## Estructura

| Archivo | Qué hace |
|---|---|
| `cloudflare.config.ts` | Worker, binding de D1, variables, cron y dominio. `cf deploy` aplica todo lo que dice |
| `src/api.ts` | API `/v1` y verificación HMAC (protocolo §2 y §5) |
| `src/poll.ts` | La revisión de cada minuto: login, `UIDNEXT`, correos nuevos, avisos y reintentos |
| `src/imap.ts` | Cliente IMAP mínimo sobre cualquier stream: sockets de Workers, o TLS de Node en las pruebas |
| `src/crypto.ts` | Firma, sellado (protocolo §3) y cifrado en reposo con la llave maestra |
| `src/apns.ts`, `src/notify.ts` | Payload, token ES256 (reusado 50 min) y envío a APNs |
| `src/oauth.ts` | Renovación de tokens de Google y Microsoft |
| `migrations/` | Esquema de D1 |

## Desarrollo

Con Node instalado: `npm ci` y luego `npm run typecheck` y `npm test`. Sin Node en la Mac, lo mismo corre en Docker. El volumen anónimo `/app/node_modules` evita mezclar los binarios de Linux con los de macOS:

```bash
docker run --rm -it -v "$PWD:/app" -v /app/node_modules -w /app node:24.22.2-bookworm sh -c 'npm ci && npx tsc --noEmit && npx vitest run'
```

**Contra el Dovecot de `infra/test`:** prueba IMAP real y la revisión completa, con APNs simulado.

```bash
docker compose -f ../infra/test/docker-compose.yml up -d --build --wait dovecot
GATO_IMAP_IT=1 GATO_IMAP_HOST=host.docker.internal npx vitest run
```

**Worker local:** `npm run dev`. Toma `PSK` y `MASTER_KEY` de prueba de `.dev.vars` (base64url de 32 bytes; ignorado por git).
- Sirve para la API y `/__scheduled`.
- `cf` todavía no aplica SQL a la D1 local, así que la revisión completa se prueba con los tests de Dovecot.
- APNs no funciona en local, porque workerd habla HTTP/1.1 y Apple exige HTTP/2. En Cloudflare sí funciona.

**Pruebas firmadas contra un Worker ya desplegado:**

```bash
GATO_SMOKE_URL=https://mail.moscoso.dev GATO_SMOKE_PSK="$(cat ../infra/docker/secrets/relay/psk)" npx vitest run test/smoke.test.ts
```

## Despliegue desde cero con `cf`

Todo desde `relay-worker/`. La sesión es la de `cf auth login`; no hace falta token.

**1. Base de datos.** Créala en el panel (Storage & Databases → D1 → `gato-relay`) y pon su ID en `cloudflare.config.ts`. Luego aplica el esquema:

```bash
cf d1 query <ID> --sql="$(sed '/^[[:space:]]*--/d' migrations/0001_init.sql)"
cf d1 query <ID> --sql="$(sed '/^[[:space:]]*--/d' migrations/0002_unseen.sql)"
```

**Actualizar un relay ya desplegado:** aplica primero las migraciones nuevas, una por una y en orden, y después haz el deploy. El código nuevo asume que el esquema ya está al día; si despliegas antes, las revisiones fallan y las cuentas quedan en `backoff` hasta que apliques la migración.

**2. Deploy.** Primero el `--dry-run`, que no toca nada:

```bash
cf deploy --dry-run
cf deploy
```

**3. Secretos.** Después del primer deploy, porque el Worker ya tiene que existir. Cada secreto crea una versión nueva del Worker. Después de cualquier deploy, `cf workers secrets list --worker gato-relay` debe mostrar los cuatro.

```bash
cf workers secrets update PSK --worker gato-relay --type secret_text --text="$(cat ../infra/docker/secrets/relay/psk)"
cf workers secrets update MASTER_KEY --worker gato-relay --type secret_text --text="$(cat ../infra/docker/secrets/relay/master.key)"
cf workers secrets update APNS_KEY_P8 --worker gato-relay --type secret_text --text="$(cat ../infra/docker/secrets/relay/apns.p8)"
cf workers secrets update APNS_KEY_ID --worker gato-relay --type secret_text --text="$(grep '^GATO_APNS_KEY_ID=' ../infra/docker/.env | cut -d= -f2)"
```

**4. Emparejar la app.** Se escanea el mismo QR de siempre, porque el PSK es el mismo. Desde la raíz del repo:

```bash
docker compose -f infra/docker/docker-compose.yml run --rm --no-deps relay pair --url https://mail.moscoso.dev
```

### Trampas conocidas de `cf`

- **Valores que empiezan con `-`:** base64url usa `-`, y el comentario SQL empieza con `--`. Con `--sql "…"` o `--text "…"`, `cf` toma el valor por una opción: da errores como *Unknown arguments* o *--zone requires a non-empty value*. Siempre con `=`: `--text="…"`.
- **`--type secret_text`:** sin esa opción, `cf` pregunta el tipo de forma interactiva, y `secret_key` entregaría una `CryptoKey` que el Worker no lee.
- **Si falta `PSK` o `MASTER_KEY`:** la API responde `500 misconfigured` con el nombre del secreto, y el cron no hace nada.

## Operación

- **Logs en vivo:** `cf observability tail --worker gato-relay`, o en el panel: Worker → *Observability*.
- **CPU:** panel → Worker → *Metrics*. El plan gratis permite 10 ms por ejecución.
- **Volver al relay de la Mac:**
  1. Quita `mail.moscoso.dev` de `domains` y haz `cf deploy`.
  2. Vuelve a ponerlo como *Public hostname* del túnel `gato`.
  3. `docker compose start` en `infra/docker`.
  4. Reescanea el QR.
