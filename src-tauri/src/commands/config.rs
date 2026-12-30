use crate::error::{AppError, AppResult};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};

const KEYCHAIN_SERVICE: &str = "ai.relari.reos.s3";

fn secret_mem_cache() -> &'static Mutex<HashMap<String, String>> {
    static CACHE: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn default_max_cache_mb() -> u64 {
    250
}

fn escape_security_arg(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        if ch == '\n' || ch == '\r' || ch == '\0' {
            continue;
        }
        if ch == '\\' || ch == '"' {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('"');
    out
}

pub fn keychain_get_s3_secret(access_key_id: &str) -> Option<String> {
    let acct = access_key_id.trim();
    if acct.is_empty() {
        return None;
    }
    if let Ok(guard) = secret_mem_cache().lock() {
        if let Some(cached) = guard.get(acct) {
            return Some(cached.clone());
        }
    }
    #[cfg(target_os = "macos")]
    {
        let out = Command::new("/usr/bin/security")
            .args([
                "find-generic-password",
                "-s",
                KEYCHAIN_SERVICE,
                "-a",
                acct,
                "-w",
            ])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        let secret = String::from_utf8_lossy(&out.stdout)
            .trim_end_matches(&['\r', '\n'][..])
            .to_string();
        if secret.is_empty() {
            None
        } else {
            if let Ok(mut guard) = secret_mem_cache().lock() {
                guard.insert(acct.to_string(), secret.clone());
            }
            Some(secret)
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = acct;
        std::env::var("REOS_S3_SECRET_ACCESS_KEY").ok()
    }
}

pub fn keychain_set_s3_secret(access_key_id: &str, secret: &str) -> Result<(), String> {
    let acct = access_key_id.trim();
    let sec = secret.trim();
    if acct.is_empty() || sec.is_empty() {
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        // Pipe command to `security -i` via stdin so the secret never appears in `ps` / argv.
        let line = format!(
            "add-generic-password -U -s {} -a {} -w {}\n",
            escape_security_arg(KEYCHAIN_SERVICE),
            escape_security_arg(acct),
            escape_security_arg(sec)
        );
        let mut child = Command::new("/usr/bin/security")
            .arg("-i")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("Failed spawning macOS Keychain utility: {e}"))?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin
                .write_all(line.as_bytes())
                .map_err(|e| format!("Failed writing to macOS Keychain utility: {e}"))?;
        }
        let out = child
            .wait_with_output()
            .map_err(|e| format!("Failed waiting for macOS Keychain utility: {e}"))?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr);
            return Err(format!("macOS Keychain rejected saving S3 secret: {}", err.trim()));
        }
        if let Ok(mut guard) = secret_mem_cache().lock() {
            guard.insert(acct.to_string(), sec.to_string());
        }
        Ok(())
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (acct, sec);
        Ok(())
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct S3Config {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub endpoint: String,
    #[serde(default)]
    pub region: String,
    #[serde(default)]
    pub bucket: String,
    #[serde(default)]
    pub access_key_id: String,
    /// Never written to `~/.reos/config.json`; stored in macOS Keychain.
    #[serde(default, skip_serializing)]
    pub secret_access_key: String,
    /// Indicates to the UI whether a secret exists in macOS Keychain for `access_key_id`.
    #[serde(default)]
    pub has_secret: bool,
    #[serde(default = "default_max_cache_mb")]
    pub max_cache_mb: u64,
}

impl S3Config {
    /// Fill `secret_access_key` from macOS Keychain if not provided inline,
    /// or save an inline secret to Keychain when `persist_new` is true.
    pub fn resolve_with_keychain(&mut self, persist_new: bool) -> Result<(), String> {
        let acct = self.access_key_id.trim().to_string();
        if !self.secret_access_key.trim().is_empty() {
            let sec = self.secret_access_key.trim().to_string();
            if persist_new && !acct.is_empty() {
                keychain_set_s3_secret(&acct, &sec)?;
            }
            self.secret_access_key = sec;
            self.has_secret = true;
        } else if !acct.is_empty() {
            if let Some(sec) = keychain_get_s3_secret(&acct) {
                self.secret_access_key = sec;
                self.has_secret = true;
            } else {
                self.has_secret = false;
            }
        } else {
            self.has_secret = false;
        }
        Ok(())
    }

    pub fn is_configured(&self) -> bool {
        self.enabled
            && !self.endpoint.trim().is_empty()
            && !self.bucket.trim().is_empty()
            && !self.access_key_id.trim().is_empty()
            && (!self.secret_access_key.trim().is_empty() || self.has_secret)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReosConfig {
    pub papers_dir: Option<String>,
    /// Default model for paper/thread chats ("sonnet" | "opus").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_model: Option<String>,
    /// S3-compatible object storage (Backblaze B2, Cloudflare R2, etc.).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub s3: Option<S3Config>,
    /// Keys this struct doesn't know about, kept so saving doesn't drop them.
    #[serde(flatten)]
    pub extra: serde_json::Map<String, serde_json::Value>,
}

pub fn config_dir() -> AppResult<PathBuf> {
    let home = dirs::home_dir().ok_or(AppError::NoHome)?;
    Ok(home.join(".reos"))
}

fn config_file() -> AppResult<PathBuf> {
    Ok(config_dir()?.join("config.json"))
}

pub fn ensure_config_dir() -> AppResult<()> {
    let dir = config_dir()?;
    if !dir.exists() {
        fs::create_dir_all(&dir)?;
    }
    let cache_dir = dir.join("cache");
    if !cache_dir.exists() {
        fs::create_dir_all(&cache_dir)?;
    }
    Ok(())
}

/// Internal loader for Rust backend callers: hydrates `s3.secret_access_key` from macOS Keychain.
pub fn load_config_with_secrets() -> AppResult<ReosConfig> {
    let path = config_file()?;
    if !path.exists() {
        return Ok(ReosConfig::default());
    }
    let raw = fs::read_to_string(&path)?;
    let mut cfg: ReosConfig = serde_json::from_str(&raw).unwrap_or_default();
    if let Some(s3) = &mut cfg.s3 {
        // If an older config.json had a plaintext secret, migrate it into Keychain and scrub disk.
        let had_plaintext = !s3.secret_access_key.trim().is_empty();
        let _ = s3.resolve_with_keychain(had_plaintext);
        if had_plaintext {
            if let Ok(pretty) = serde_json::to_string_pretty(&cfg) {
                let _ = fs::write(&path, pretty);
            }
        }
    }
    Ok(cfg)
}

/// Frontend Tauri command: never exposes the raw Keychain secret to the WebView,
/// only sets `s3.hasSecret = true` when a Keychain entry exists.
#[tauri::command]
pub fn load_config() -> AppResult<ReosConfig> {
    let mut cfg = load_config_with_secrets()?;
    if let Some(s3) = &mut cfg.s3 {
        s3.has_secret = !s3.secret_access_key.is_empty();
        s3.secret_access_key.clear();
    }
    Ok(cfg)
}

#[tauri::command]
pub fn save_config(mut config: ReosConfig) -> AppResult<()> {
    ensure_config_dir()?;
    if let Some(s3) = &mut config.s3 {
        s3.resolve_with_keychain(true)
            .map_err(|e| std::io::Error::other(e))?;
        s3.has_secret = !s3.secret_access_key.is_empty();
        s3.secret_access_key.clear();
    }
    let path = config_file()?;
    let pretty = serde_json::to_string_pretty(&config)?;
    fs::write(&path, pretty)?;
    Ok(())
}

#[tauri::command]
pub fn config_path() -> AppResult<String> {
    Ok(config_file()?.to_string_lossy().into_owned())
}
