//! TOML configuration (see relay/config.example.toml).

use serde::Deserialize;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};

pub const DEFAULT_CONFIG_PATH: &str = "/etc/gato/relay.toml";

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    #[serde(default = "default_listen")]
    pub listen: SocketAddr,
    pub database_url: String,
    #[serde(default = "default_db_max_connections")]
    pub db_max_connections: u32,
    #[serde(default = "default_psk_path")]
    pub psk_path: PathBuf,
    #[serde(default = "default_master_key_path")]
    pub master_key_path: PathBuf,
    /// Public URL used by `pair` when `--url` is not given.
    #[serde(default)]
    pub public_url: Option<String>,
    #[serde(default = "default_log_level")]
    pub log_level: String,
    /// When absent, the relay runs but only logs that it would have notified.
    #[serde(default)]
    pub apns: Option<ApnsConfig>,
    #[serde(default)]
    pub testing: TestingConfig,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ApnsConfig {
    /// Path to the AuthKey_XXXXXXXXXX.p8 file from developer.apple.com.
    pub key_path: PathBuf,
    pub key_id: String,
    pub team_id: String,
}

/// Switches that only make sense against the local docker test stack.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TestingConfig {
    /// Accept ANY IMAP server certificate (self-signed Dovecot in
    /// infra/test). Never enable this in production.
    #[serde(default)]
    pub accept_invalid_imap_certs: bool,
}

fn default_listen() -> SocketAddr {
    SocketAddr::from(([127, 0, 0, 1], 8080))
}
fn default_db_max_connections() -> u32 {
    3
}
fn default_psk_path() -> PathBuf {
    PathBuf::from("/etc/gato/psk")
}
fn default_master_key_path() -> PathBuf {
    PathBuf::from("/etc/gato/master.key")
}
fn default_log_level() -> String {
    "info".to_string()
}

impl Config {
    /// Reads the file, then applies environment overrides (non-empty values
    /// only): GATO_DATABASE_URL, GATO_LOG_LEVEL, GATO_APNS_KEY_ID,
    /// GATO_APNS_TEAM_ID. Used by the Docker deployment so the tracked config
    /// file needs no editing.
    pub fn load(path: &Path) -> Result<Config, String> {
        let text = std::fs::read_to_string(path).map_err(|e| format!("cannot read config {}: {e}", path.display()))?;
        let mut cfg = Self::parse(&text).map_err(|e| format!("invalid config {}: {e}", path.display()))?;
        cfg.apply_env(|k| std::env::var(k).ok());
        Ok(cfg)
    }

    pub fn apply_env(&mut self, get: impl Fn(&str) -> Option<String>) {
        let val = |k: &str| get(k).map(|v| v.trim().to_string()).filter(|v| !v.is_empty());
        if let Some(v) = val("GATO_DATABASE_URL") {
            self.database_url = v;
        }
        if let Some(v) = val("GATO_LOG_LEVEL") {
            self.log_level = v;
        }
        if let Some(apns) = self.apns.as_mut() {
            if let Some(v) = val("GATO_APNS_KEY_ID") {
                apns.key_id = v;
            }
            if let Some(v) = val("GATO_APNS_TEAM_ID") {
                apns.team_id = v;
            }
        }
    }

    pub fn parse(text: &str) -> Result<Config, String> {
        toml::from_str(text).map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn example_config_parses() {
        let c = Config::parse(include_str!("../config.example.toml")).unwrap();
        assert_eq!(c.listen.to_string(), "127.0.0.1:8080");
        assert_eq!(c.psk_path, PathBuf::from("/etc/gato/psk"));
        assert!(c.apns.is_some());
        assert!(!c.testing.accept_invalid_imap_certs);
    }

    #[test]
    fn docker_config_and_env_overrides() {
        let mut c = Config::parse(include_str!("../config.docker.toml")).unwrap();
        assert_eq!(c.listen.to_string(), "0.0.0.0:8080");
        assert_eq!(c.apns.as_ref().unwrap().key_id, "");
        c.apply_env(|k| match k {
            "GATO_APNS_KEY_ID" => Some("ABC123DEFG".into()),
            "GATO_APNS_TEAM_ID" => Some(" TEAM123456 ".into()),
            "GATO_LOG_LEVEL" => Some("".into()),
            _ => None,
        });
        let a = c.apns.unwrap();
        assert_eq!((a.key_id.as_str(), a.team_id.as_str()), ("ABC123DEFG", "TEAM123456"));
        assert_eq!(c.log_level, "info");
    }
}
