# Despliegue de gato-relay

> **Producción hoy:** el relay corre en Cloudflare Workers + D1; ver [`relay-worker/README.md`](../relay-worker/README.md).
> Esta guía es la alternativa autoalojada, para volver a ella o si hace falta aviso inmediato con IMAP IDLE.
> Para volver: quita `mail.moscoso.dev` de `domains` en `relay-worker/cloudflare.config.ts` y haz
> `cf deploy`, ponlo de nuevo como *Public hostname* del túnel, `docker compose start` y reescanea el QR.

Hay dos formas de correrlo:
- **Docker Compose en la Mac** (Docker Desktop, Apple Silicon): sección A.
- **systemd en Linux o launchd en macOS, sin Docker:** sección B.

```
iPhone → Cloudflare → túnel ─┐
                             │  red de Docker (nada publicado en la Mac ni en la LAN)
                  cloudflared → nginx:8443 → relay:8080 → postgres:5432
```

Nombre público: `https://mail.moscoso.dev`. Nada escucha en la red de casa: el único camino de
entrada es el túnel de Cloudflare.

| Archivo | Para qué |
|---|---|
| `docker/docker-compose.yml` | **producción**: postgres, relay, nginx, cloudflared |
| `docker/env.example` | plantilla de `docker/.env` (Key ID / Team ID de APNs, modo del túnel) |
| `docker/nginx/gato.conf` | nginx dentro de Docker (TLS en 8443, solo `/v1/`) |
| `docker/cloudflared/config.yml` | túnel en modo “config” (alternativo al token) |
| `docker/secrets/` | llaves y certificados (no se suben a git; ver su README) |
| `../relay/Dockerfile`, `../relay/config.docker.toml` | imagen del relay y su configuración |
| `test/` | Postgres + Dovecot de pruebas (ver `test/README.md`) |
| `nginx/`, `cloudflared/`, `systemd/`, `launchd/`, `postgres/` | alternativa sin Docker (sección B) |

Lo que tienes que tener a mano:

- La llave APNs `.p8` (developer.apple.com → Certificates, IDs & Profiles → Keys → “+”, marca
  *Apple Push Notifications service*), su **Key ID** (10 caracteres) y tu **Team ID**.
- Acceso a la cuenta de Cloudflare donde está la zona `moscoso.dev`.

---

## A. Docker en la Mac (recomendado)

Todos los comandos se ejecutan desde `infra/docker/`:

```sh
cd infra/docker
```

### A1. Docker Desktop

Instala Docker Desktop para Apple Silicon y en Settings → General activa
**Start Docker Desktop when you sign in to your computer**. Lee también
[La Mac como servidor](#la-mac-como-servidor).

### A2. Configuración

```sh
cp env.example .env
open -e .env        # GATO_APNS_KEY_ID y GATO_APNS_TEAM_ID; deja COMPOSE_PROFILES=tunnel-token
chmod 700 secrets/relay secrets/nginx secrets/cloudflared
```

`relay/config.docker.toml` ya apunta a `postgres` y a los secretos montados; no hay que tocarlo.

### A3. Llaves del relay (PSK y llave maestra)

```sh
docker compose build
docker compose run --rm --no-deps -v ./secrets/relay:/out relay gen-keys --dir /out
```

Crea `secrets/relay/psk` y `secrets/relay/master.key` (modo 600) y nunca sobrescribe.
El `-v ./secrets/relay:/out` hace falta solo aquí: en el servicio normal esa carpeta se monta
en solo lectura. **Haz copia de `master.key`** (fuera de la Mac, cifrada): sin ella las
contraseñas guardadas no se pueden descifrar y habría que volver a añadir las cuentas.

### A4. Llave APNs

```sh
cp ~/Downloads/AuthKey_XXXXXXXXXX.p8 secrets/relay/apns.p8
chmod 600 secrets/relay/apns.p8
```

### A5. Certificado para nginx

Como solo cloudflared habla con nginx (y dentro de la red de Docker), sirve un
**Cloudflare Origin Certificate** gratuito:

1. Cloudflare → `moscoso.dev` → SSL/TLS → Origin Server → **Create Certificate**.
2. Hostnames: `mail.moscoso.dev`. Formato PEM. Validez: la que quieras (hasta 15 años).
3. Pega el certificado en `secrets/nginx/fullchain.pem` y la llave privada en
   `secrets/nginx/privkey.pem`; luego `chmod 600 secrets/nginx/*.pem`.

### A6. Túnel de Cloudflare

Hay dos modos. **Recomiendo el token**: no instalas nada en la Mac, no hay
`cloudflared tunnel login` ni archivo de credenciales, el registro DNS se crea solo y la
configuración vive en el panel de Cloudflare. Es un único secreto (una línea).

**Modo token (`COMPOSE_PROFILES=tunnel-token`, el de `env.example`)**

1. Cloudflare → Zero Trust → Networks → Tunnels → **Create a tunnel** → tipo *Cloudflared* →
   nombre `gato`.
2. En “Install and run a connector” elige Docker y copia solo el token (la cadena larga
   `eyJ...` que va tras `--token`). Guárdalo:
   ```sh
   printf 'TUNNEL_TOKEN=%s\n' 'eyJ...pega-aquí...' > secrets/cloudflared/tunnel.env
   chmod 600 secrets/cloudflared/tunnel.env
   ```
3. Pestaña **Public Hostname** → Add a public hostname:
   - Subdomain `mail`, Domain `moscoso.dev`, Path vacío
   - Service: Type **HTTPS**, URL **`nginx:8443`**
   - Additional application settings → TLS → **Origin Server Name: `mail.moscoso.dev`**
4. Si al probar cloudflared registra un error de certificado (“unknown authority”) con el
   Origin Certificate, activa en ese mismo apartado **No TLS Verify**. Es aceptable aquí: el
   salto cloudflared → nginx no sale de la red interna de Docker.

**Modo config (`COMPOSE_PROFILES=tunnel-config`)**: túnel gestionado localmente.

```sh
brew install cloudflared
cloudflared tunnel login                              # abre el navegador; elige moscoso.dev
cloudflared tunnel create gato                        # imprime el UUID; crea ~/.cloudflared/<UUID>.json
cloudflared tunnel route dns gato mail.moscoso.dev
cp ~/.cloudflared/<UUID>.json secrets/cloudflared/tunnel.json && chmod 600 secrets/cloudflared/tunnel.json
open -e cloudflared/config.yml                        # pon el UUID en "tunnel:"
# y en .env: COMPOSE_PROFILES=tunnel-config
```

`cloudflared/config.yml` ya apunta a `https://nginx:8443` con `originServerName: mail.moscoso.dev`;
si cloudflared rechaza el Origin Certificate, usa la línea `caPool` comentada (descarga
`https://developers.cloudflare.com/ssl/static/origin_ca_rsa_root.pem` a `secrets/cloudflared/`).

### A7. Arrancar

```sh
docker compose up -d --build
docker compose ps            # relay "healthy"; postgres "healthy"; nginx y cloudflared "Up"
docker compose logs -f cloudflared   # debe decir "Registered tunnel connection"
```

Desde fuera de casa (p. ej. con el iPhone sin Wi-Fi o desde otra red):

```sh
curl https://mail.moscoso.dev/v1/status      # → 401 {"error":"unauthorized",...}  (bien: hace falta firma)
curl -o /dev/null -w '%{http_code}\n' https://mail.moscoso.dev/healthz   # → 404
```

Las migraciones de la base de datos se aplican solas al arrancar el relay.

### A8. Emparejar la app

```sh
docker compose run --rm --no-deps relay pair --url https://mail.moscoso.dev
```

Imprime un QR y el enlace `gato://pair?...`. Escanéalo en Gato → Relay. El enlace contiene el
PSK: no lo compartas ni le hagas captura. Si la terminal tiene fondo claro y el QR no se lee,
añade `--light`. Luego, en la app: añade las cuentas, activa los avisos y pulsa
“Enviar aviso de prueba”.

### A9. Operación

| Qué | Comando (en `infra/docker/`) |
|---|---|
| Registros | `docker compose logs -f relay` (nunca muestran remitentes, asuntos ni secretos) |
| Estado de los servicios | `docker compose ps` |
| Memoria | `docker stats --no-stream` |
| Actualizar | `git pull && docker compose up -d --build` |
| Reiniciar el relay | `docker compose restart relay` |
| Parar todo | `docker compose down` |
| Abrir la base en TablePlus | `127.0.0.1:5433`, usuario y base `gato`, sin contraseña (solo desde esta Mac) |

**Dónde vive la base de datos**: en una carpeta normal del disco, `infra/docker/data/postgres`
(o la que pongas en `GATO_DATA_DIR` dentro de `.env`), no en un volumen de Docker. Sobrevive a
`docker compose down -v`, a reinstalar o resetear Docker Desktop, y Time Machine la respalda.
Git la ignora. Para borrar la base de verdad: `docker compose down` y luego borra esa carpeta.
Si la mueves de sitio, para el stack antes, mueve la carpeta y actualiza `GATO_DATA_DIR`.

**Copias de seguridad**

```sh
# Base de datos (cuentas cifradas, dispositivos, estado de buzones)
docker compose exec -T postgres pg_dump -U gato gato > gato-$(date +%F).sql
# Restaurar en una instalación nueva (con el stack arriba y la base vacía)
docker compose exec -T postgres psql -U gato -d gato < gato-AAAA-MM-DD.sql
```

Guarda además `secrets/relay/master.key` y `secrets/relay/psk`. Sin `master.key` el volcado
no sirve para nada (los secretos de las cuentas van cifrados con ella).

**Rotar el PSK**: `mv secrets/relay/psk secrets/relay/psk.old`, repite el `gen-keys` de A3
(solo crea el que falta), `docker compose restart relay` y vuelve a emparejar la app. Las
cuentas siguen funcionando (están cifradas con la llave maestra, no con el PSK).

Estados en la pantalla Relay de la app: `idle` (bien), `polling` (el servidor no tiene IDLE;
NOOP cada 2 min), `connecting`, `backoff` (error de red; reintenta con espera creciente hasta
5 min), `auth_error` (contraseña o token rechazado: vuelve a guardar la cuenta en la app;
reintenta solo cada 30 min), `disabled`.

### La Mac como servidor

- **Docker Desktop tiene que arrancar solo**: Settings → General → *Start Docker Desktop when you
  sign in to your computer*. Los contenedores tienen `restart: unless-stopped`, así que vuelven en
  cuanto Docker arranca. Docker Desktop solo corre con una sesión de usuario abierta: tras un
  reinicio (p. ej. una actualización de macOS) alguien tiene que iniciar sesión, o activa el
  inicio de sesión automático en Ajustes → Usuarios y grupos (no disponible con FileVault activo).
- **La Mac no puede dormir**, o no hay avisos. Ajustes del Sistema → Energía (en portátiles:
  Batería → Opciones) → *Evitar el reposo automático cuando la pantalla esté apagada*
  (con el adaptador de corriente). O por terminal:
  ```sh
  sudo pmset -a sleep 0 disksleep 0     # nunca dormir (la pantalla sí puede apagarse)
  sudo pmset -a autorestart 1           # encender tras un corte de luz (Mac de escritorio)
  pmset -g                              # comprobar
  ```
- **Memoria**: la máquina virtual de Docker Desktop reserva mucha más memoria que lo que usan los
  contenedores (relay ~6 MB, nginx ~11 MB, Postgres ~80 MB, cloudflared unas decenas de MB). Puedes bajar
  su límite en Settings → Resources → Memory limit (1–2 GB sobra para este stack).
  OrbStack es una alternativa más ligera a Docker Desktop y usa este mismo `docker-compose.yml`
  sin cambios, por si algún día te interesa.
- Ninguno de los servicios publica puertos en la Mac: no hay que abrir nada en el router ni en el
  firewall de macOS.

---

## B. Alternativa sin Docker (systemd en Linux o launchd en macOS)

Solo si algún día el relay corre directamente en el sistema. Los comandos usan Debian/Ubuntu;
en Mac, mira [macOS sin Docker](#macos-sin-docker).

### 1. Postgres

```sh
sudo apt install postgresql
# memoria baja (ajusta 16 a tu versión: ls /etc/postgresql)
sudo cp infra/postgres/gato-lowmem.conf /etc/postgresql/16/main/conf.d/
sudo systemctl restart postgresql

# rol y base de datos "gato" (sin contraseña: se entra por socket Unix con el usuario del sistema "gato")
sudo -u postgres createuser gato
sudo -u postgres createdb -O gato gato
```

### 2. Compilar e instalar el binario

En el servidor (o en otra máquina con la misma arquitectura y sistema):

```sh
curl https://sh.rustup.rs -sSf | sh        # si no tienes Rust
cd relay
cargo build --release
sudo install -m 755 target/release/gato-relay /usr/local/bin/gato-relay
```

El binario pesa ~5 MB y no necesita OpenSSL ni nada más instalado.

### 3. Usuario y llaves

```sh
sudo useradd --system --no-create-home --shell /usr/sbin/nologin gato
sudo install -d -o gato -g gato -m 700 /etc/gato

sudo install -o gato -g gato -m 600 relay/config.example.toml /etc/gato/relay.toml
sudoedit /etc/gato/relay.toml
#   database_url = "postgres:///gato?host=/var/run/postgresql"
#   [apns] key_path = "/etc/gato/AuthKey_XXXXXXXXXX.p8", key_id, team_id

# Llave APNs
sudo install -o gato -g gato -m 600 AuthKey_XXXXXXXXXX.p8 /etc/gato/

# PSK y llave maestra (modo 600; nunca sobrescribe)
sudo -u gato gato-relay -c /etc/gato/relay.toml gen-keys

# Tablas
sudo -u gato gato-relay -c /etc/gato/relay.toml migrate
```

**Haz copia de `/etc/gato/master.key`** (fuera del servidor, cifrada). Sin ella las contraseñas
guardadas no se pueden descifrar y habría que volver a añadir las cuentas desde la app.

### 4. Servicio

```sh
sudo cp infra/systemd/gato-relay.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now gato-relay
systemctl status gato-relay            # "Memory:" debería rondar 7–12 MB
curl http://127.0.0.1:8080/healthz      # → ok
journalctl -u gato-relay -f             # registros (nunca muestran remitentes, asuntos ni secretos)
```

### 5. Certificado para nginx

Como solo cloudflared habla con nginx, sirve un **Cloudflare Origin Certificate** gratuito:

1. Cloudflare → `moscoso.dev` → SSL/TLS → Origin Server → **Create Certificate**.
2. Hostnames: `mail.moscoso.dev`. Formato PEM. Validez: la que quieras (hasta 15 años).
3. Guarda el certificado y la llave:

```sh
sudo install -d -m 755 /etc/gato/certs
sudo tee /etc/gato/certs/fullchain.pem   # pega el "Origin Certificate", Ctrl-D
sudo tee /etc/gato/certs/privkey.pem     # pega la "Private key", Ctrl-D
sudo chmod 600 /etc/gato/certs/privkey.pem
```

nginx los lee como root al arrancar, así que no necesitan ser legibles por otros usuarios.
(También vale un certificado de Let's Encrypt u otro; las rutas son las mismas.)

El Origin Certificate no lo firma una CA pública. Si cloudflared se queja de la autoridad
(“x509: certificate signed by unknown authority”), descarga la raíz de Cloudflare Origin CA y
activa `caPool` en `config.yml`:

```sh
sudo curl -o /etc/cloudflared/origin_ca_rsa_root.pem https://developers.cloudflare.com/ssl/static/origin_ca_rsa_root.pem
# (si elegiste llave ECC: origin_ca_ecc_root.pem)
```

### 6. nginx

```sh
sudo apt install nginx
sudo cp infra/nginx/gato.conf /etc/nginx/sites-available/gato.conf
sudo ln -s /etc/nginx/sites-available/gato.conf /etc/nginx/sites-enabled/gato.conf
sudo nginx -t && sudo systemctl reload nginx

# prueba local: /v1/ responde (401 sin firma), lo demás es 404
curl -sk --resolve mail.moscoso.dev:8443:127.0.0.1 https://mail.moscoso.dev:8443/v1/status
curl -sk -o /dev/null -w '%{http_code}\n' --resolve mail.moscoso.dev:8443:127.0.0.1 https://mail.moscoso.dev:8443/healthz
```

### 7. Túnel de Cloudflare

```sh
# instalar cloudflared: https://pkg.cloudflare.com/ (Debian/Ubuntu) o `brew install cloudflared`
cloudflared tunnel login                              # abre el navegador; elige la zona moscoso.dev
cloudflared tunnel create gato                        # imprime el UUID y crea ~/.cloudflared/<UUID>.json
cloudflared tunnel route dns gato mail.moscoso.dev    # crea el CNAME en Cloudflare

sudo install -d -m 755 /etc/cloudflared
sudo cp ~/.cloudflared/<UUID>.json /etc/cloudflared/
sudo cp infra/cloudflared/config.yml /etc/cloudflared/config.yml
sudoedit /etc/cloudflared/config.yml                  # pon el UUID en credentials-file

cloudflared tunnel --config /etc/cloudflared/config.yml ingress validate
cloudflared tunnel --config /etc/cloudflared/config.yml run gato   # prueba en primer plano; Ctrl-C

sudo cloudflared service install                      # lo deja como servicio (usa /etc/cloudflared/config.yml)
sudo systemctl enable --now cloudflared
```

Desde fuera de casa:

```sh
curl https://mail.moscoso.dev/v1/status      # → 401 {"error":"unauthorized",...}  (bien: hace falta firma)
curl -o /dev/null -w '%{http_code}\n' https://mail.moscoso.dev/healthz   # → 404
```

Si cloudflared no conecta con `localhost:8443` (algunas máquinas resuelven `localhost` a `::1`
y nginx solo escucha en `127.0.0.1`), cambia `service:` a `https://127.0.0.1:8443`;
`originServerName` sigue haciendo que el nombre del certificado cuadre.

### 8. Emparejar la app

```sh
sudo -u gato gato-relay -c /etc/gato/relay.toml pair --url https://mail.moscoso.dev
```

Imprime un QR en la terminal y el enlace `gato://pair?...`. Escanéalo en Gato → Relay.
El enlace contiene el PSK: no lo compartas ni le hagas captura. Si tu terminal tiene fondo
claro y el QR no se lee, añade `--light`.

Luego, en la app: añade las cuentas, activa los avisos y pulsa “Enviar aviso de prueba”.

---

### macOS sin Docker

Si el servidor es un Mac:

- Paquetes: `brew install postgresql@16 nginx cloudflared` y `brew services start postgresql@16`.
  Crea el rol y la base: `createuser gato && createdb -O gato gato`.
  En `relay.toml`: `database_url = "postgres://gato@localhost/gato"`.
- Memoria de Postgres: copia `postgres/gato-lowmem.conf` junto a
  `$(brew --prefix)/var/postgresql@16/postgresql.conf` y añade al final de este
  `include 'gato-lowmem.conf'`; luego `brew services restart postgresql@16`.
- El relay corre con tu usuario de macOS (crear usuarios de sistema en macOS es engorroso):
  ```sh
  sudo install -d -o $(whoami) -m 700 /etc/gato
  sudo install -m 755 relay/target/release/gato-relay /usr/local/bin/
  sudo mkdir -p /usr/local/var/log
  gato-relay -c /etc/gato/relay.toml gen-keys
  gato-relay -c /etc/gato/relay.toml migrate
  sed "s/TU_USUARIO/$(whoami)/" infra/launchd/dev.moscoso.gato-relay.plist | sudo tee /Library/LaunchDaemons/dev.moscoso.gato-relay.plist
  sudo chown root:wheel /Library/LaunchDaemons/dev.moscoso.gato-relay.plist
  sudo launchctl bootstrap system /Library/LaunchDaemons/dev.moscoso.gato-relay.plist
  tail -f /usr/local/var/log/gato-relay.log
  ```
  Para reiniciarlo: `sudo launchctl kickstart -k system/dev.moscoso.gato-relay`.
  launchd no tiene un límite de memoria duro como `MemoryMax`.
- nginx: copia `nginx/gato.conf` a `$(brew --prefix)/etc/nginx/servers/` y
  `sudo brew services start nginx` (o `brew services start nginx`; escucha en 8443, no hace falta root).
- cloudflared: mismos comandos que en Linux; `sudo cloudflared service install` instala un
  LaunchDaemon que lee `/etc/cloudflared/config.yml`.
- Ajustes del Mac: que no duerma (Ajustes → Batería/Energía → evitar reposo automático) y que
  arranque solo tras un corte de luz.

---

### Operación sin Docker

- **Estado**: la pantalla Relay de la app (`GET /v1/status`). Estados: `idle` (bien), `polling`
  (el servidor no tiene IDLE; NOOP cada 2 min), `connecting`, `backoff` (error de red; reintenta
  con espera creciente hasta 5 min), `auth_error` (contraseña o token rechazado: vuelve a
  guardar la cuenta en la app; reintenta solo cada 30 min), `disabled`.
- **Memoria**: `ps -o rss= -C gato-relay` (KB). Medido: ~6–7 MB en Linux con 5 cuentas en IDLE.
- **Actualizar**: compilar, `sudo install ...` y `sudo systemctl restart gato-relay`. Las
  migraciones se aplican solas al arrancar.
- **Copias**: `/etc/gato/master.key`, `/etc/gato/psk`, y `sudo -u gato pg_dump gato`.
- **Rotar el PSK**: `sudo mv /etc/gato/psk /etc/gato/psk.old`,
  `sudo -u gato gato-relay -c /etc/gato/relay.toml gen-keys` (solo crea el que falta),
  reinicia el servicio y vuelve a emparejar la app. Las cuentas guardadas siguen funcionando
  (están cifradas con la llave maestra, no con el PSK).
- **Historial de avisos**: la tabla `notifications` se poda sola (30 días).
- El relay nunca guarda cuerpos de correo y nunca registra remitentes, asuntos ni secretos.
