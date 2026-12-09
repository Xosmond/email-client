# Posibles mejoras con Cloudflare

Ideas para aprovechar más Cloudflare en Gato (app + relay en `mail.moscoso.dev`).
Están escritas de memoria, sin revisar la documentación actual: antes de construir
cualquiera hay que confirmar límites y precios.

## Prioridad sugerida

1. Push instantáneo para Gmail y Outlook
2. Quitar el aviso en todos los dispositivos
3. Posponer y "enviar más tarde"

El primero mejora lo central de la app, el segundo es pequeño y el tercero
completa algo que ya estaba planeado.

## Las que valen la pena

### Push instantáneo para Gmail y Outlook

- **Pieza:** un endpoint en el Worker que recibe los webhooks de cada proveedor
  (Gmail vía Pub/Sub, Outlook vía suscripciones de Microsoft Graph).
  Alarmas de Durable Objects renuevan la suscripción antes de que caduque
  (Gmail cada 7 días, Graph cada pocos días).
- **Qué gana Gato:** avisos en segundos en vez de hasta un minuto, y menos sondeo.
- **Límite:** iCloud e IMAP propio siguen con el cron.

### Posponer y "enviar más tarde"

- **Pieza:** Durable Objects con alarmas, o Workflows (pasos durables que esperan
  hasta una fecha).
- **Qué gana Gato:** el relay despierta a la hora exacta; devuelve el correo a la
  bandeja y avisa, o lo envía por SMTP con tu cuenta.

### Quitar el aviso en todos los dispositivos

- **Pieza:** un endpoint nuevo en el relay más un push silencioso. No hace falta
  ningún producto nuevo.
- **Qué gana Gato:** lees en el Mac y el aviso desaparece del iPhone, como en Mail.

### Página de inicio y política de privacidad

- **Pieza:** assets estáticos en un Worker en `moscoso.dev`.
- **Qué gana Gato:** Google pide una página de inicio y una URL de política de
  privacidad para verificar la app; con eso "Iniciar sesión con Google" puede
  salir del modo de prueba.

### Adjuntos grandes por enlace

- **Pieza:** R2 con enlaces firmados que caducan.
- **Qué gana Gato:** mandar un archivo de 2 GB como enlace, como Mail Drop, sin el
  límite de 25 MB.

### Métricas del relay

- **Pieza:** Workers Analytics Engine.
- **Qué gana Gato:** tiempo desde que llega el correo hasta el aviso, fallos de
  APNs por cuenta, todo consultable.

## Posibles, pero con costos reales

| Idea | Pieza | Costo o límite |
|---|---|---|
| Alias propios en `moscoso.dev` | Email Routing + Email Workers | Push instantáneo para ese dominio sin IMAP, y direcciones desechables. Solo sirve para correo enviado a tu dominio |
| IDLE real para iCloud e IMAP propio | Containers, o Durable Objects con un socket abierto | Una conexión siempre abierta se cobra por el tiempo que vive: probablemente varios dólares por cuenta al mes, frente a casi $0 hoy |
| Resúmenes, categorías, búsqueda semántica | Workers AI, Vectorize | El contenido de tus correos pasaría por Cloudflare. Hoy el relay solo ve credenciales selladas y cabeceras. Mejor usar el modelo en el dispositivo de Apple (Foundation Models en iOS/macOS 26) |
| Enviar desde Cloudflare | Email Service (estaba en beta la última vez) | Solo útil para correo del sistema desde tu dominio. Tus correos deben salir por el SMTP de cada proveedor para quedar en Enviados con la firma correcta |

## Lo que no haría

- **KV:** D1 ya lo cubre.
- **Turnstile:** no hay formularios públicos.
- **Access o Zero Trust delante de la API:** la firma HMAC ya la protege.
- **Hyperdrive:** no usamos una base de datos externa.
