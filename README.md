# Gato

Cliente de correo personal para iPhone y Mac, al estilo de Airmail, con **push propio**: un relay en Rust vigila tus buzones por IMAP IDLE y avisa al teléfono por APNs. Gmail, iCloud, Outlook e IMAP propio en una sola bandeja.

[![CI](https://github.com/Xosmond/email-client/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Xosmond/email-client/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Xosmond/email-client?include_prereleases&label=versi%C3%B3n)](https://github.com/Xosmond/email-client/releases)
[![Funcionalidades](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FXosmond%2Femail-client%2Fbadges%2Ffeatures.json)](#funcionalidades)
[![Coverage relay](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FXosmond%2Femail-client%2Fbadges%2Fcoverage-relay.json)](https://github.com/Xosmond/email-client/actions/workflows/ci.yml)
[![Coverage GatoKit](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FXosmond%2Femail-client%2Fbadges%2Fcoverage-gatokit.json)](https://github.com/Xosmond/email-client/actions/workflows/ci.yml)
[![Tests](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2FXosmond%2Femail-client%2Fbadges%2Ftests.json)](https://github.com/Xosmond/email-client/actions/workflows/ci.yml)
[![Último commit](https://img.shields.io/github/last-commit/Xosmond/email-client?label=%C3%BAltimo%20commit)](https://github.com/Xosmond/email-client/commits/main)

![iOS 26](https://img.shields.io/badge/iOS-26-black?logo=apple)
![macOS 26](https://img.shields.io/badge/macOS-26-black?logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![Rust](https://img.shields.io/badge/Rust-1.92-000000?logo=rust)
![Postgres 17](https://img.shields.io/badge/Postgres-17-4169E1?logo=postgresql&logoColor=white)

## Estado

<!-- progress:start -->

**Funcionalidades: 69%** `██████████████░░░░░░`

| Fase | Progreso | Listo | En curso | Pendiente |
|---|---|:-:|:-:|:-:|
| Fase 1 · Leer correo | `███████████░` 94% | 8 | 1 | 0 |
| Fase 2 · Push propio | `████████████` 100% | 9 | 0 | 0 |
| Fase 3 · Organizar | `███████░░░░░` 60% | 3 | 0 | 2 |
| Fase 4 · Escribir | `█████░░░░░░░` 42% | 2 | 1 | 3 |
| Fase 5 · Buscar | `██████░░░░░░` 50% | 1 | 1 | 1 |
| Fase 6 · Extras | `██░░░░░░░░░░` 20% | 1 | 0 | 4 |
<!-- progress:end -->

Se calcula desde la [lista de funcionalidades](#funcionalidades): listo cuenta 1, en curso 🚧 cuenta ½. Tras editar la lista: `python3 scripts/repo_status.py features --write` (CI lo verifica en cada PR).

## Cómo funciona

```mermaid
flowchart LR
    subgraph Dispositivo["iPhone / Mac"]
        App["App Gato<br/>SwiftUI + GatoKit"]
        NSE["Notification Service<br/>Extension"]
    end
    subgraph CF["Cloudflare"]
        RL["gato-relay<br/>Worker + cron por minuto"] --> D1[("D1")]
    end
    App -- "IMAP / SMTP directo" --> Prov["Gmail · iCloud · Outlook · IMAP"]
    App -- "HTTPS firmado con PSK<br/>mail.moscoso.dev" --> RL
    RL -- "IMAP cada minuto" --> Prov
    RL -- "APNs" --> NSE
```

- **La app** sincroniza, lee y envía directamente contra cada proveedor. Las contraseñas viven en el Llavero.
- **El relay** solo vigila el INBOX y manda el aviso. Recibe los secretos sellados con el PSK y los guarda cifrados con su llave maestra.
- **El relay corre en Cloudflare** ([`relay-worker`](relay-worker)): sin servidor propio y dentro del plan gratis. Con la app cerrada, el aviso llega hasta 60 s después.
- **La alternativa** es el relay en Rust con Docker en la Mac ([`infra`](infra)): IMAP IDLE (aviso inmediato), Postgres y Cloudflare Tunnel, sin abrir puertos.

## Repositorio

| Carpeta | Qué hay |
|---|---|
| [`apps/apple`](apps/apple) | App para iPhone y Mac (SwiftUI, XcodeGen) y extensión de notificaciones |
| [`packages/GatoKit`](packages/GatoKit) | Motor compartido: modelos, SQLite con FTS5, MIME, sanitizador, IMAP/SMTP, protocolo del relay |
| [`relay`](relay) | Relay de push en Rust (alternativa en Docker): IMAP IDLE, APNs, API firmada, Postgres |
| [`relay-worker`](relay-worker) | El relay de producción en Cloudflare Workers + D1: revisa cada minuto, sin servidor |
| [`infra`](infra) | Docker Compose, nginx, Cloudflare Tunnel y el entorno de pruebas (Dovecot, Mailpit, Postgres) |
| [`docs`](docs) | Contrato del protocolo app ↔ relay, notas de implementación y diseño |

## Desarrollo

Requisitos: Xcode 26 o posterior, Rust estable, Docker y [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
# Relay: formato, lint y pruebas (las de integración levantan Postgres + Dovecot en Docker)
cd relay && cargo fmt --check && cargo clippy --all-targets -- -D warnings
cargo test -- --include-ignored

# GatoKit: pruebas unitarias
cd packages/GatoKit && swift test

# GatoKit contra servidores reales locales (Dovecot IMAPS y Mailpit SMTP)
docker compose -f infra/test/docker-compose.yml up -d --build --wait
GATO_IMAP_IT=1 swift test

# App
cd apps/apple && xcodegen generate && open Gato.xcodeproj
```

La app trae **datos de ejemplo** para explorar la interfaz sin cuentas: botón *Probar con datos de ejemplo* o `GATO_SAMPLE=1`.

Despliegue del relay: en Cloudflare, [relay-worker/README.md](relay-worker/README.md); en la Mac con Docker, [infra/README.md](infra/README.md). Protocolo: [docs/relay-protocol.md](docs/relay-protocol.md).

## Versiones

Las versiones las crea [release-please](https://github.com/googleapis/release-please) a partir de los títulos de los PR con [Conventional Commits](https://www.conventionalcommits.org/es/): `feat:` sube la versión menor, `fix:` la de parche, y `feat!:` o `BREAKING CHANGE` la mayor. Al fusionar a `main`, release-please abre o actualiza un PR de versión con el `CHANGELOG.md`; al fusionarlo, se crea el tag y el release. La versión vive en [`version.txt`](version.txt), `relay/Cargo.toml` y `apps/apple/project.yml`.

## Funcionalidades

<!-- features:start -->
### Fase 1 · Leer correo
- [x] Cuenta iCloud con contraseña de app
- [x] Gmail con Iniciar sesión con Google (OAuth y PKCE)
- [x] Cuenta IMAP propia con servidor de salida SMTP
- [x] Outlook con Iniciar sesión con Microsoft (OAuth y PKCE)
- [x] Sincronización de carpetas y encabezados (CONDSTORE / QRESYNC)
- [x] Bandeja unificada con filtros (no leídos, destacados, hoy, adjuntos)
- [x] Lector HTML seguro: sin JavaScript, CSP, imágenes remotas bloqueadas, aviso de enlaces
- [x] Adjuntos e imágenes en línea en el lector
- [ ] 🚧 Gmail sin duplicados entre etiquetas (X-GM-MSGID; falta probar con Gmail real)

### Fase 2 · Push propio
- [x] Relay en Rust con IMAP IDLE por cuenta
- [x] API firmada con PSK (HMAC) y secretos sellados y cifrados
- [x] Envío por APNs con vista previa configurable
- [x] Emparejamiento app ↔ relay por QR
- [x] Despliegue en Docker detrás de nginx y Cloudflare Tunnel
- [x] Relay en Cloudflare Workers + D1 (revisión por minuto, plan gratis)
- [x] Aviso real en el iPhone
- [x] Relay renueva el token de Outlook
- [x] Relay renueva el token de Google

### Fase 3 · Organizar
- [x] Leído / no leído y destacar
- [x] Archivar, eliminar y spam (deslizar, lector, menú)
- [x] Cola sin conexión con reintentos
- [ ] Mover a carpeta
- [ ] Vista de conversación por hilos

### Fase 4 · Escribir
- [x] Redactar, responder, responder a todos y reenviar
- [ ] 🚧 Envío SMTP y copia en Enviados (falta probar con cuentas reales)
- [x] Adjuntar archivos y fotos
- [ ] Borradores sincronizados
- [ ] Firmas por cuenta
- [ ] Deshacer envío

### Fase 5 · Buscar
- [x] Búsqueda local con operadores (de:, para:, asunto:, tiene:adjunto, es:noleido…)
- [ ] 🚧 Búsqueda en el servidor (falta probar con cuentas reales)
- [ ] Autocompletar contactos

### Fase 6 · Extras
- [x] Bloqueo de píxeles de rastreo
- [ ] Posponer correos (en el relay)
- [ ] Enviar más tarde (en el relay)
- [ ] Acciones rápidas en la notificación
- [ ] Atajos de teclado completos en Mac
<!-- features:end -->
