use std::process::Command;

use crate::s3::S3Manager;

/// Extended attribute Google Drive for desktop sets on every synced file,
/// holding the Drive item ID.
const DRIVE_ITEM_ID_XATTR: &str = "com.google.drivefs.item-id#S";

fn drive_item_id(path: &str) -> Result<String, String> {
    let out = Command::new("xattr")
        .arg("-p")
        .arg(DRIVE_ITEM_ID_XATTR)
        .arg(path)
        .output()
        .map_err(|e| e.to_string())?;
    let id = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if !out.status.success() || id.is_empty() {
        return Err("This PDF has no shareable cloud link (configure Backblaze B2 / S3 or sync to Drive)".to_string());
    }
    Ok(id)
}

fn shareable_pdf_url(path: &str) -> Result<String, String> {
    if let Ok((client, _)) = S3Manager::active_client() {
        let key = S3Manager::normalize_key(path)?;
        if !key.is_empty() {
            // 7-day SigV4 presigned GET URL — works even when the PDF is evicted locally!
            return Ok(client.presign_get(&key, 7 * 86_400));
        }
    }
    Ok(format!(
        "https://drive.google.com/file/d/{}/view",
        drive_item_id(path)?
    ))
}

enum AirDropItem {
    Link(String),
    File(String),
}

fn open_airdrop(app: &tauri::AppHandle, item: AirDropItem) -> Result<(), String> {
    #[cfg(target_os = "macos")]
    app.run_on_main_thread(move || {
        use objc2_app_kit::{NSSharingService, NSSharingServiceNameSendViaAirDrop};
        use objc2_foundation::{NSArray, NSString, NSURL};
        let ns_url = match item {
            AirDropItem::Link(link) => NSURL::URLWithString(&NSString::from_str(&link)),
            AirDropItem::File(path) => Some(NSURL::fileURLWithPath(&NSString::from_str(&path))),
        };
        let Some(ns_url) = ns_url else {
            return;
        };
        let items = NSArray::from_retained_slice(&[ns_url]);
        let Some(service) =
            NSSharingService::sharingServiceNamed(unsafe { NSSharingServiceNameSendViaAirDrop })
        else {
            return;
        };
        // performWithItems takes an untyped NSArray; NSURL is a valid item.
        unsafe { service.performWithItems(items.cast_unchecked()) };
    })
    .map_err(|e| e.to_string())?;
    #[cfg(not(target_os = "macos"))]
    let _ = (app, item);
    Ok(())
}

/// Opens the macOS AirDrop sheet with a shareable link to the PDF at `path`
/// (a 7-day presigned Backblaze B2 / S3 URL when S3 mode is active, or a Google Drive link).
#[tauri::command]
pub fn airdrop_drive_link(app: tauri::AppHandle, path: String) -> Result<String, String> {
    let url = shareable_pdf_url(&path)?;
    open_airdrop(&app, AirDropItem::Link(url.clone()))?;
    Ok(url)
}

/// Opens the macOS AirDrop sheet with the file itself.
#[tauri::command]
pub fn airdrop_file(app: tauri::AppHandle, path: String) -> Result<(), String> {
    if !std::path::Path::new(&path).is_file() {
        return Err("That file is gone. Create it again.".to_string());
    }
    open_airdrop(&app, AirDropItem::File(path))
}
