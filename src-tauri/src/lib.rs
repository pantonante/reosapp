mod b2;
mod commands;
mod error;
pub mod s3;

use std::sync::Arc;
#[cfg(debug_assertions)]
use tauri::Manager;

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let s3_mgr: s3::SharedS3Manager = Arc::new(s3::S3Manager::new());
    let s3_for_setup = s3_mgr.clone();

    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_shell::init())
        .plugin(tauri_plugin_http::init())
        .plugin(tauri_plugin_fs::init())
        .plugin(
            tauri_plugin_sql::Builder::default()
                .build(),
        )
        .manage(commands::chat::ChatRegistry::default())
        .manage(s3_mgr)
        .manage(b2::Incoming::default())
        .setup(move |app| {
            commands::config::ensure_config_dir().map_err(|e| e.to_string())?;
            // Enforce configured local cache budget on startup so cache never grows unboundedly.
            tauri::async_runtime::spawn(async move {
                if let Ok(Some(cfg)) = s3::S3Manager::active_config() {
                    if let Ok(client) = s3::S3Client::from_config(&cfg) {
                        let _ = s3_for_setup.ensure_index(&client).await;
                        let max_bytes = cfg.max_cache_mb.saturating_mul(1024 * 1024);
                        let _ = s3_for_setup.evict_to_budget(max_bytes, None).await;
                    }
                }
            });
            #[cfg(debug_assertions)]
            {
                let window = app.get_webview_window("main").unwrap();
                window.open_devtools();
            }
            #[cfg(not(debug_assertions))]
            let _ = app;
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            commands::config::load_config,
            commands::config::save_config,
            commands::config::config_path,
            commands::rebuild_cache::rebuild_cache,
            commands::chat::chat_stream,
            commands::chat::chat_cancel,
            commands::paper_text::paper_text,
            commands::extract::extract_pdf_metadata,
            commands::extract::extract_webpage_metadata,
            commands::propose_threads::propose_thread_assignments,
            commands::finder::reveal_in_finder,
            commands::share::airdrop_drive_link,
            commands::share::airdrop_file,
            commands::ios_shortcut::incoming_links,
            commands::ios_shortcut::remove_incoming_link,
            commands::ios_shortcut::create_ios_shortcut,
            commands::s3::s3_test_connection,
            commands::s3::s3_storage_root,
            commands::s3::s3_reset_state,
            commands::s3::s3_refresh_index,
            commands::s3::s3_exists,
            commands::s3::s3_read_text,
            commands::s3::s3_read_bytes,
            commands::s3::s3_ensure_cached,
            commands::s3::s3_upload_cached_file,
            commands::s3::s3_write_text,
            commands::s3::s3_write_bytes,
            commands::s3::s3_ensure_dir,
            commands::s3::s3_list,
            commands::s3::s3_modified_at,
            commands::s3::s3_remove,
            commands::s3::s3_move,
            commands::s3::s3_cache_stats,
            commands::s3::s3_clean_cache,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
