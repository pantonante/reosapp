use std::process::Command;
use tauri::State;

use crate::s3::{S3Manager, SharedS3Manager};

#[tauri::command]
pub async fn reveal_in_finder(
    path: String,
    s3_mgr: State<'_, SharedS3Manager>,
) -> Result<(), String> {
    if !std::path::Path::new(&path).exists() && S3Manager::active_config()?.is_some() {
        let _ = s3_mgr.ensure_cached_file(&path).await?;
    }
    #[cfg(target_os = "macos")]
    {
        Command::new("open")
            .arg("-R")
            .arg(&path)
            .status()
            .map_err(|e| e.to_string())?;
        return Ok(());
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (path, s3_mgr);
        Err("reveal_in_finder is only implemented on macOS".to_string())
    }
}
