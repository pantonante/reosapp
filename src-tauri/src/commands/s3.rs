use serde::Serialize;
use tauri::State;

use crate::commands::config::S3Config;
use crate::s3::{CacheStats, CleanCacheResult, DirEntry, S3Client, SharedS3Manager};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TestConnectionResult {
    pub ok: bool,
    pub sample_objects: usize,
    pub endpoint: String,
    pub bucket: String,
}

#[tauri::command]
pub async fn s3_test_connection(mut s3: S3Config) -> Result<TestConnectionResult, String> {
    s3.resolve_with_keychain(false)?;
    let client = S3Client::from_config(&s3)?;
    let sample_objects = client.test_connection().await?;
    Ok(TestConnectionResult {
        ok: true,
        sample_objects,
        endpoint: client.endpoint().to_string(),
        bucket: client.bucket().to_string(),
    })
}

#[tauri::command]
pub fn s3_storage_root() -> Result<String, String> {
    Ok(crate::s3::S3Manager::cache_files_root()?
        .to_string_lossy()
        .into_owned())
}

#[tauri::command]
pub async fn s3_reset_state(mgr: State<'_, SharedS3Manager>) -> Result<(), String> {
    mgr.reset().await;
    Ok(())
}

#[tauri::command]
pub async fn s3_refresh_index(
    force: Option<bool>,
    mgr: State<'_, SharedS3Manager>,
) -> Result<bool, String> {
    mgr.refresh_if_changed(force.unwrap_or(false)).await
}

#[tauri::command]
pub async fn s3_exists(path: String, mgr: State<'_, SharedS3Manager>) -> Result<bool, String> {
    mgr.exists(&path).await
}

#[tauri::command]
pub async fn s3_read_text(
    path: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<Option<String>, String> {
    mgr.read_text(&path).await
}

#[tauri::command]
pub async fn s3_read_bytes(
    path: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<Option<Vec<u8>>, String> {
    mgr.read_bytes(&path).await
}

#[tauri::command]
pub async fn s3_ensure_cached(
    path: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<Option<String>, String> {
    Ok(mgr
        .ensure_cached_file(&path)
        .await?
        .map(|p| p.to_string_lossy().into_owned()))
}

#[tauri::command]
pub async fn s3_upload_cached_file(
    path: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<(), String> {
    mgr.upload_local_cached_file(&path).await
}

#[tauri::command]
pub async fn s3_write_text(
    path: String,
    content: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<(), String> {
    mgr.write_text(&path, content).await
}

#[tauri::command]
pub async fn s3_write_bytes(
    path: String,
    bytes: Vec<u8>,
    mgr: State<'_, SharedS3Manager>,
) -> Result<(), String> {
    mgr.write_bytes(&path, bytes).await
}

#[tauri::command]
pub async fn s3_ensure_dir(path: String) -> Result<(), String> {
    // Only needed locally when SQLite VACUUM INTO writes `_reos/index.tmp.db` directly to disk.
    let local = crate::s3::S3Manager::resolve_local_path(&path)?;
    tokio::fs::create_dir_all(&local)
        .await
        .map_err(|e| e.to_string())?;
    Ok(())
}

#[tauri::command]
pub async fn s3_list(
    path: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<Vec<DirEntry>, String> {
    mgr.list(&path).await
}

#[tauri::command]
pub async fn s3_modified_at(
    path: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<Option<String>, String> {
    mgr.modified_at(&path).await
}

#[tauri::command]
pub async fn s3_remove(path: String, mgr: State<'_, SharedS3Manager>) -> Result<(), String> {
    mgr.remove(&path).await
}

#[tauri::command]
pub async fn s3_move(
    from: String,
    to: String,
    mgr: State<'_, SharedS3Manager>,
) -> Result<(), String> {
    mgr.move_path(&from, &to).await
}

#[tauri::command]
pub async fn s3_cache_stats(mgr: State<'_, SharedS3Manager>) -> Result<CacheStats, String> {
    mgr.cache_stats().await
}

#[tauri::command]
pub async fn s3_clean_cache(
    target_mb: Option<u64>,
    mgr: State<'_, SharedS3Manager>,
) -> Result<CleanCacheResult, String> {
    let target_bytes = target_mb.unwrap_or(0).saturating_mul(1024 * 1024);
    mgr.evict_to_budget(target_bytes, None).await
}
