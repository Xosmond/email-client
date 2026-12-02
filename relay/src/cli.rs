//! Command line: serve | migrate | gen-keys | pair.

use crate::apns::{ApnsSender, DisabledSender, Notifier, PushSender};
use crate::config::{Config, DEFAULT_CONFIG_PATH};
use crate::supervisor::Supervisor;
use crate::{App, Timing, crypto, db};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

const USAGE: &str = "\
gato-relay — push relay for Gato

USAGE:
    gato-relay [-c CONFIG] <COMMAND> [OPTIONS]

    -c, --config PATH   config file (default /etc/gato/relay.toml, or $GATO_CONFIG)

COMMANDS:
    serve                         run the relay (applies pending migrations first)
    migrate                       apply database migrations and exit
    gen-keys [--dir DIR | --psk PATH --master-key PATH]
                                  create the PSK and master key (mode 600, never overwrites)
    healthcheck                   exit 0 if GET /healthz on the configured listen address answers 200
    pair [--url URL] [--psk PATH] [--no-qr] [--light]
                                  print the gato://pair link and a terminal QR code
    version                       print the version
";

struct Args {
    config: PathBuf,
    command: String,
    rest: Vec<String>,
}

fn parse_args() -> Result<Args, String> {
    let mut it = std::env::args().skip(1);
    let mut config = std::env::var_os("GATO_CONFIG")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(DEFAULT_CONFIG_PATH));
    let mut command = None;
    let mut rest = Vec::new();
    while let Some(a) = it.next() {
        if command.is_none() {
            match a.as_str() {
                "-c" | "--config" => config = PathBuf::from(it.next().ok_or("--config needs a path")?),
                "-h" | "--help" | "help" => command = Some("help".to_string()),
                "-V" | "--version" => command = Some("version".to_string()),
                _ if a.starts_with('-') => return Err(format!("unknown option {a}")),
                _ => command = Some(a),
            }
        } else {
            rest.push(a);
        }
    }
    Ok(Args {
        config,
        command: command.unwrap_or_else(|| "help".into()),
        rest,
    })
}

/// `--name value` from the remaining args.
fn opt(rest: &[String], name: &str) -> Option<String> {
    rest.iter()
        .position(|a| a == name)
        .and_then(|i| rest.get(i + 1))
        .cloned()
}

fn flag(rest: &[String], name: &str) -> bool {
    rest.iter().any(|a| a == name)
}

pub fn main() -> std::process::ExitCode {
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("error: {e}\n\n{USAGE}");
            return std::process::ExitCode::from(2);
        }
    };
    let result = match args.command.as_str() {
        "help" => {
            print!("{USAGE}");
            Ok(())
        }
        "version" => {
            println!("gato-relay {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        "gen-keys" => gen_keys(&args),
        "healthcheck" => healthcheck(&args),
        "pair" => pair(&args),
        "serve" | "migrate" => runtime().and_then(|rt| {
            rt.block_on(async {
                let cfg = Config::load(&args.config)?;
                if args.command == "serve" {
                    serve(cfg).await
                } else {
                    migrate(cfg).await
                }
            })
        }),
        other => Err(format!("unknown command {other}\n\n{USAGE}")),
    };
    match result {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("error: {e}");
            std::process::ExitCode::FAILURE
        }
    }
}

fn runtime() -> Result<tokio::runtime::Runtime, String> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("tokio runtime: {e}"))
}

fn init_tracing(level: &str) {
    use tracing_subscriber::filter::{LevelFilter, Targets};
    use tracing_subscriber::prelude::*;
    let level: LevelFilter = level.parse().unwrap_or(LevelFilter::INFO);
    // Dependencies stay quiet: their debug output could include raw protocol data.
    let filter = Targets::new()
        .with_default(level)
        .with_target("sqlx", LevelFilter::WARN)
        .with_target("hyper", LevelFilter::WARN)
        .with_target("hyper_util", LevelFilter::WARN)
        .with_target("h2", LevelFilter::WARN)
        .with_target("reqwest", LevelFilter::WARN)
        .with_target("rustls", LevelFilter::WARN)
        .with_target("async_imap", LevelFilter::WARN)
        .with_target("imap_proto", LevelFilter::WARN);
    let fmt = tracing_subscriber::fmt::layer().with_ansi(false).with_target(false);
    tracing_subscriber::registry().with(filter).with(fmt).init();
}

/// Reads a 32-byte key file and warns if it is readable by group/others.
pub fn read_key(path: &Path, what: &str) -> Result<[u8; crypto::KEY_LEN], String> {
    let bytes = std::fs::read(path)
        .map_err(|e| format!("cannot read {what} {}: {e} (run `gato-relay gen-keys`)", path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(m) = std::fs::metadata(path)
            && m.permissions().mode() & 0o077 != 0
        {
            tracing::warn!(path = %path.display(), "{what} file is readable by group/others; chmod 600 it");
        }
    }
    crypto::decode_key_file(&bytes).map_err(|e| format!("{what} {}: {e}", path.display()))
}

pub async fn serve(cfg: Config) -> Result<(), String> {
    init_tracing(&cfg.log_level);
    let _ = rustls::crypto::ring::default_provider().install_default();
    let psk = read_key(&cfg.psk_path, "PSK")?;
    let master_key = read_key(&cfg.master_key_path, "master key")?;
    let pool = db::connect(&cfg.database_url, cfg.db_max_connections)
        .await
        .map_err(|e| format!("database: {e}"))?;
    db::migrate(&pool).await.map_err(|e| format!("migrations: {e}"))?;

    let http = crate::http_client();
    let sender: Arc<dyn PushSender> = match &cfg.apns {
        Some(a) => Arc::new(ApnsSender::new(a, http.clone())?),
        None => {
            tracing::warn!("[apns] not configured: notifications will be dropped");
            Arc::new(DisabledSender)
        }
    };
    if cfg.testing.accept_invalid_imap_certs {
        tracing::warn!("TEST MODE: IMAP server certificates are NOT verified ([testing] accept_invalid_imap_certs)");
    }
    let app = Arc::new(App {
        pool: pool.clone(),
        psk,
        master_key,
        notifier: Notifier::new(pool, sender),
        http,
        tls: crate::imap_tls(cfg.testing.accept_invalid_imap_certs),
        supervisor: Supervisor::new(),
        timing: Timing::default(),
    });
    run(app, cfg.listen, shutdown_signal()).await
}

/// Starts watchers, the pruning task and the HTTP server; returns on shutdown.
pub async fn run(
    app: Arc<App>,
    listen: std::net::SocketAddr,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> Result<(), String> {
    let listener = tokio::net::TcpListener::bind(listen)
        .await
        .map_err(|e| format!("cannot listen on {listen}: {e}"))?;
    run_with_listener(app, listener, shutdown).await
}

pub async fn run_with_listener(
    app: Arc<App>,
    listener: tokio::net::TcpListener,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> Result<(), String> {
    let n = Supervisor::start_all(&app)
        .await
        .map_err(|e| format!("loading accounts: {e}"))?;
    tracing::info!(accounts = n, "watchers started");

    let pool = app.pool.clone();
    let pruner = tokio::spawn(async move {
        loop {
            match db::prune_notifications(&pool).await {
                Ok(n) if n > 0 => tracing::info!(rows = n, "pruned old notifications"),
                Ok(_) => {}
                Err(e) => tracing::warn!(error = %e, "pruning notifications failed"),
            }
            tokio::time::sleep(Duration::from_secs(6 * 3600)).await;
        }
    });

    let addr = listener.local_addr().map_err(|e| e.to_string())?;
    tracing::info!(%addr, version = env!("CARGO_PKG_VERSION"), "gato-relay listening");
    let res = axum::serve(listener, crate::api::router(app.clone()))
        .with_graceful_shutdown(shutdown)
        .await
        .map_err(|e| format!("http server: {e}"));
    pruner.abort();
    app.supervisor.stop_all();
    app.pool.close().await;
    tracing::info!("stopped");
    res
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut term = signal(SignalKind::terminate()).expect("SIGTERM handler");
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = term.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

async fn migrate(cfg: Config) -> Result<(), String> {
    init_tracing(&cfg.log_level);
    let pool = db::connect(&cfg.database_url, 1)
        .await
        .map_err(|e| format!("database: {e}"))?;
    db::migrate(&pool).await.map_err(|e| format!("migrations: {e}"))?;
    println!("migrations applied ({} known)", db::MIGRATOR.iter().count());
    Ok(())
}

fn key_paths(args: &Args) -> Result<(PathBuf, PathBuf), String> {
    let cfg = if args.config.exists() {
        Some(Config::load(&args.config)?)
    } else {
        None
    };
    // --dir DIR: write/read DIR/psk and DIR/master.key (Docker: a writable mount).
    let dir = opt(&args.rest, "--dir").map(PathBuf::from);
    let psk = opt(&args.rest, "--psk")
        .map(PathBuf::from)
        .or_else(|| dir.as_ref().map(|d| d.join("psk")))
        .or_else(|| cfg.as_ref().map(|c| c.psk_path.clone()))
        .unwrap_or_else(|| PathBuf::from("/etc/gato/psk"));
    let master = opt(&args.rest, "--master-key")
        .map(PathBuf::from)
        .or_else(|| dir.as_ref().map(|d| d.join("master.key")))
        .or_else(|| cfg.as_ref().map(|c| c.master_key_path.clone()))
        .unwrap_or_else(|| PathBuf::from("/etc/gato/master.key"));
    Ok((psk, master))
}

fn write_new_secret_file(path: &Path, contents: &[u8]) -> Result<(), String> {
    if let Some(dir) = path.parent()
        && !dir.as_os_str().is_empty()
        && !dir.exists()
    {
        std::fs::create_dir_all(dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    }
    let mut o = std::fs::OpenOptions::new();
    o.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        o.mode(0o600);
    }
    let mut f = o
        .open(path)
        .map_err(|e| format!("cannot create {}: {e}", path.display()))?;
    f.write_all(contents)
        .and_then(|_| f.sync_all())
        .map_err(|e| format!("cannot write {}: {e}", path.display()))
}

/// Creates whichever of the two key files is missing. Never overwrites: if
/// both exist it refuses. (Creating a new master key next to an old PSK makes
/// stored account secrets unreadable; the app then has to re-send them.)
fn gen_keys(args: &Args) -> Result<(), String> {
    let (psk_path, master_path) = key_paths(args)?;
    if psk_path.exists() && master_path.exists() {
        return Err(format!(
            "{} and {} already exist; refusing to overwrite (move a file away yourself to rotate it)",
            psk_path.display(),
            master_path.display()
        ));
    }
    for (path, what) in [(&psk_path, "PSK"), (&master_path, "master key")] {
        if path.exists() {
            println!("{what} {} already exists: kept as is", path.display());
            continue;
        }
        write_new_secret_file(path, crypto::encode_key(&crypto::random_key()).as_bytes())?;
        println!("{what} written to {} (mode 600)", path.display());
    }
    println!("Back up the master key: without it the stored account secrets cannot be decrypted.");
    println!("Next: gato-relay pair --url https://mail.moscoso.dev");
    Ok(())
}

/// For container healthchecks (the runtime image has no shell or curl).
fn healthcheck(args: &Args) -> Result<(), String> {
    use std::io::Read;
    let cfg = Config::load(&args.config)?;
    let mut addr = cfg.listen;
    if addr.ip().is_unspecified() {
        addr.set_ip(if addr.is_ipv4() {
            std::net::Ipv4Addr::LOCALHOST.into()
        } else {
            std::net::Ipv6Addr::LOCALHOST.into()
        });
    }
    let t = Duration::from_secs(3);
    let mut s = std::net::TcpStream::connect_timeout(&addr, t).map_err(|e| format!("connect {addr}: {e}"))?;
    s.set_read_timeout(Some(t)).ok();
    s.write_all(b"GET /healthz HTTP/1.0\r\nHost: localhost\r\n\r\n")
        .map_err(|e| e.to_string())?;
    let mut buf = Vec::new();
    s.read_to_end(&mut buf).map_err(|e| e.to_string())?;
    let head = String::from_utf8_lossy(&buf);
    if head.starts_with("HTTP/1.1 200") || head.starts_with("HTTP/1.0 200") {
        Ok(())
    } else {
        Err(format!("unhealthy: {}", head.lines().next().unwrap_or("")))
    }
}

pub fn pair_link(url: &str, psk: &[u8; crypto::KEY_LEN]) -> String {
    format!(
        "gato://pair?url={}&psk={}",
        crate::oauth::pct(url),
        crypto::encode_key(psk)
    )
}

fn pair(args: &Args) -> Result<(), String> {
    let cfg = if args.config.exists() {
        Some(Config::load(&args.config)?)
    } else {
        None
    };
    let url = opt(&args.rest, "--url")
        .or_else(|| cfg.as_ref().and_then(|c| c.public_url.clone()))
        .ok_or("--url https://mail.moscoso.dev is required (or set public_url in the config)")?;
    let url = url.trim_end_matches('/').to_string();
    if !url.starts_with("https://") {
        return Err("the URL must start with https://".into());
    }
    let (psk_path, _) = key_paths(args)?;
    let psk = read_key(&psk_path, "PSK")?;
    let link = pair_link(&url, &psk);
    if !flag(&args.rest, "--no-qr") {
        use qrcode::render::unicode::Dense1x2;
        let code = qrcode::QrCode::new(link.as_bytes()).map_err(|e| format!("QR: {e}"))?;
        // Default: light modules drawn as blocks, for dark terminal themes.
        let (dark, light) = if flag(&args.rest, "--light") {
            (Dense1x2::Dark, Dense1x2::Light)
        } else {
            (Dense1x2::Light, Dense1x2::Dark)
        };
        let qr = code
            .render::<Dense1x2>()
            .dark_color(dark)
            .light_color(light)
            .quiet_zone(true)
            .build();
        println!("{qr}");
    }
    println!("{link}");
    eprintln!("\nThis link contains the PSK: scan it in Gato → Relay and do not share or screenshot it.");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pair_link_matches_protocol() {
        let mut k = [0u8; 32];
        for (i, b) in k.iter_mut().enumerate() {
            *b = i as u8;
        }
        assert_eq!(
            pair_link("https://mail.moscoso.dev", &k),
            "gato://pair?url=https%3A%2F%2Fmail.moscoso.dev&psk=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        );
    }
}
