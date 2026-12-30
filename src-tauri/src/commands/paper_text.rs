use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::PathBuf;
use std::process::Stdio;
use std::time::UNIX_EPOCH;

use tauri::State;
use tokio::process::Command;

use crate::s3::{S3Manager, SharedS3Manager};

/// Below this many characters we assume the PDF is scanned / image-only and
/// let the chat fall back to handing Claude the PDF itself.
const MIN_USEFUL_CHARS: usize = 1000;

fn cache_dir() -> Option<PathBuf> {
    Some(dirs::home_dir()?.join(".reos").join("cache").join("paper-text"))
}

/// Plain text of a paper's PDF, for the chat's system prompt.
///
/// In S3/B2 mode, checks a stable key-based text cache first so previously
/// extracted papers don't even need their PDF re-downloaded after LRU eviction;
/// on a miss, downloads the PDF into the bounded LRU cache and runs `pdftotext`.
#[tauri::command]
pub async fn paper_text(
    pdf_path: String,
    s3_mgr: State<'_, SharedS3Manager>,
) -> Result<Option<String>, String> {
    let s3_active = S3Manager::active_config()?.is_some();
    let s3_cache_file = if s3_active {
        if let Ok(rel_key) = S3Manager::normalize_key(&pdf_path) {
            let mut hasher = DefaultHasher::new();
            "s3-v1".hash(&mut hasher);
            rel_key.hash(&mut hasher);
            let key = format!("{:016x}", hasher.finish());
            cache_dir().map(|d| d.join(format!("{key}.txt")))
        } else {
            None
        }
    } else {
        None
    };

    if let Some(f) = &s3_cache_file {
        if let Ok(text) = tokio::fs::read_to_string(f).await {
            return Ok(Some(text));
        }
    }

    if s3_active && !tokio::fs::try_exists(&pdf_path).await.unwrap_or(false) {
        let _ = s3_mgr.ensure_cached_file(&pdf_path).await?;
    }

    let meta = match tokio::fs::metadata(&pdf_path).await {
        Ok(m) => m,
        Err(_) => return Ok(None),
    };
    let cache_file = if let Some(f) = s3_cache_file {
        Some(f)
    } else {
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let mut hasher = DefaultHasher::new();
        pdf_path.hash(&mut hasher);
        meta.len().hash(&mut hasher);
        mtime.hash(&mut hasher);
        let key = format!("{:016x}", hasher.finish());
        cache_dir().map(|d| d.join(format!("{key}.txt")))
    };

    if let Some(f) = &cache_file {
        if let Ok(text) = tokio::fs::read_to_string(f).await {
            return Ok(Some(text));
        }
    }

    // No `-layout`: the default mode follows reading order, which keeps
    // two-column papers readable.
    let mut cmd = Command::new("pdftotext");
    cmd.arg("-enc").arg("UTF-8").arg(&pdf_path).arg("-");
    super::claude_env::prepare(&mut cmd);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);

    let output = match cmd.output().await {
        Ok(o) if o.status.success() => o,
        Ok(o) => {
            eprintln!("[paper_text] pdftotext exited {:?} for {pdf_path}", o.status.code());
            return Ok(None);
        }
        Err(e) => {
            eprintln!("[paper_text] pdftotext unavailable: {e}");
            return Ok(None);
        }
    };
    let text = String::from_utf8_lossy(&output.stdout).into_owned();
    if text.trim().chars().count() < MIN_USEFUL_CHARS {
        return Ok(None);
    }

    if let Some(f) = &cache_file {
        if let Some(dir) = f.parent() {
            let _ = tokio::fs::create_dir_all(dir).await;
        }
        let _ = tokio::fs::write(f, &text).await;
    }
    Ok(Some(text))
}
