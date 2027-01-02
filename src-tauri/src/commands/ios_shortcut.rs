//! Generates the "Save to ReOS" iPhone Shortcut and reads the links it saves.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use base64::Engine;
use serde_json::{json, Value};
use tauri::State;

use crate::b2::{self, Incoming, IncomingLink, INCOMING_PREFIX};
use crate::commands::config::S3Config;
use crate::s3::S3Manager;

/// iOS names the imported Shortcut after the file.
const SHORTCUT_FILE: &str = "Save to ReOS.shortcut";

fn b2_config() -> Result<S3Config, String> {
    S3Manager::active_config()?
        .filter(|c| b2::is_b2_endpoint(&c.endpoint))
        .ok_or_else(|| "Saving from iPhone needs a library stored in Backblaze B2.".to_string())
}

/// Links saved from the iPhone and not dealt with yet.
#[tauri::command]
pub async fn incoming_links(state: State<'_, Incoming>) -> Result<Vec<IncomingLink>, String> {
    let Ok(cfg) = b2_config() else {
        return Ok(Vec::new());
    };
    state.list(&cfg).await
}

#[tauri::command]
pub async fn remove_incoming_link(
    file_name: String,
    file_id: String,
    state: State<'_, Incoming>,
) -> Result<(), String> {
    state.remove(&b2_config()?, &file_name, &file_id).await
}

/// Builds and signs the Shortcut with the given key inside; returns its path.
/// The key is not stored anywhere else.
#[tauri::command]
pub async fn create_ios_shortcut(
    key_id: String,
    key: String,
    state: State<'_, Incoming>,
) -> Result<String, String> {
    let (key_id, key) = (key_id.trim(), key.trim());
    let seed_id = state.prepare_shortcut(&b2_config()?, key_id, key).await?;
    let workflow = shortcut(key_id, key, &seed_id);
    let path = tauri::async_runtime::spawn_blocking(move || write_signed(&workflow))
        .await
        .map_err(|e| e.to_string())??;
    Ok(path.to_string_lossy().into_owned())
}

fn write_signed(workflow: &Value) -> Result<PathBuf, String> {
    // The per-user temp folder: private to this account and cleaned by macOS.
    let dir = std::env::temp_dir().join("reos-shortcut");
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let unsigned = dir.join("unsigned.shortcut");
    let signed = dir.join(SHORTCUT_FILE);
    let result = plist::to_file_xml(&unsigned, workflow)
        .map_err(|e| e.to_string())
        .and_then(|()| sign(&unsigned, &signed));
    let _ = fs::remove_file(&unsigned);
    result.map(|()| signed)
}

fn sign(input: &Path, output: &Path) -> Result<(), String> {
    // people-who-know-me: other people can't import the file unless they have
    // the signer in their contacts, which suits a file holding a key.
    let out = Command::new("/usr/bin/shortcuts")
        .args(["sign", "--mode", "people-who-know-me", "--input"])
        .arg(input)
        .arg("--output")
        .arg(output)
        .output()
        .map_err(|e| format!("Could not run the shortcuts tool: {e}"))?;
    if out.status.success() && output.exists() {
        return Ok(());
    }
    Err(format!(
        "macOS could not sign the Shortcut. Check that this Mac is signed in to iCloud. {}",
        String::from_utf8_lossy(&out.stderr).trim()
    ))
}

// --- Shortcut file format ---

enum Part<'a> {
    Text(&'a str),
    /// Output of an earlier action, by its UUID.
    Output(&'a str),
    /// What was shared with the Shortcut.
    Input,
}
use Part::{Input, Output, Text};

fn output(uuid: &str) -> Value {
    json!({ "Type": "ActionOutput", "OutputUUID": uuid, "OutputName": uuid })
}

/// An action input that is a single variable.
fn attachment(value: Value) -> Value {
    json!({ "Value": value, "WFSerializationType": "WFTextTokenAttachment" })
}

/// Text with variables in it: each one is a U+FFFC placeholder in the string,
/// keyed by its UTF-16 range.
fn text(parts: &[Part]) -> Value {
    let mut string = String::new();
    let mut ranges = serde_json::Map::new();
    for part in parts {
        let variable = match part {
            Text(s) => {
                string.push_str(s);
                continue;
            }
            Output(uuid) => output(uuid),
            Input => json!({ "Type": "ExtensionInput" }),
        };
        ranges.insert(format!("{{{}, 1}}", string.encode_utf16().count()), variable);
        string.push('\u{FFFC}');
    }
    let mut value = json!({ "string": string });
    if !ranges.is_empty() {
        value["attachmentsByRange"] = ranges.into();
    }
    json!({ "Value": value, "WFSerializationType": "WFTextTokenString" })
}

fn dictionary(items: Vec<Value>) -> Value {
    json!({
        "Value": { "WFDictionaryFieldValueItems": items },
        "WFSerializationType": "WFDictionaryFieldValue"
    })
}

fn text_item(key: &str, value: &[Part]) -> Value {
    json!({ "WFItemType": 0, "WFKey": text(&[Text(key)]), "WFValue": text(value) })
}

fn dictionary_item(key: &str, items: Vec<Value>) -> Value {
    json!({
        "WFItemType": 1,
        "WFKey": text(&[Text(key)]),
        "WFValue": { "Value": dictionary(items), "WFSerializationType": "WFDictionaryFieldValue" }
    })
}

fn action(id: &str, params: Value) -> Value {
    json!({
        "WFWorkflowActionIdentifier": format!("is.workflow.actions.{id}"),
        "WFWorkflowActionParameters": params
    })
}

fn get_value(uuid: &str, key: &str, from: &str) -> Value {
    action(
        "getvalueforkey",
        json!({
            "UUID": uuid,
            "WFInput": attachment(output(from)),
            "WFGetDictionaryValueType": "Value",
            "WFDictionaryKey": key
        }),
    )
}

/// If / Otherwise / End If on "has any value".
fn if_has_value(group: &str, of: &str, then: Vec<Value>, otherwise: Vec<Value>) -> Vec<Value> {
    let marker = |mode: u8| {
        action(
            "conditional",
            json!({ "GroupingIdentifier": group, "WFControlFlowMode": mode }),
        )
    };
    let mut start = marker(0);
    let params = &mut start["WFWorkflowActionParameters"];
    params["WFCondition"] = json!(100);
    params["WFInput"] = json!({ "Type": "Variable", "Variable": attachment(output(of)) });
    let mut out = vec![start];
    out.extend(then);
    out.push(marker(1));
    out.extend(otherwise);
    out.push(marker(2));
    out
}

fn alert(message: &[Part]) -> Value {
    action(
        "alert",
        json!({
            "WFAlertActionTitle": "Not saved to ReOS",
            "WFAlertActionMessage": text(message),
            "WFAlertActionCancelButtonShown": false
        }),
    )
}

fn shortcut(key_id: &str, key: &str, seed_id: &str) -> Value {
    const LINKS: &str = "5E0A0001-0000-4000-8000-000000000001";
    const LINK: &str = "5E0A0001-0000-4000-8000-000000000002";
    const URL: &str = "5E0A0001-0000-4000-8000-000000000003";
    const HASH: &str = "5E0A0001-0000-4000-8000-000000000004";
    const AUTH: &str = "5E0A0001-0000-4000-8000-000000000005";
    const API_INFO: &str = "5E0A0001-0000-4000-8000-000000000006";
    const STORAGE: &str = "5E0A0001-0000-4000-8000-000000000007";
    const API_URL: &str = "5E0A0001-0000-4000-8000-000000000008";
    const TOKEN: &str = "5E0A0001-0000-4000-8000-000000000009";
    const SAVED: &str = "5E0A0001-0000-4000-8000-00000000000A";
    const FILE_ID: &str = "5E0A0001-0000-4000-8000-00000000000B";
    const IF_LINK: &str = "5E0A0001-0000-4000-8000-0000000000F1";
    const IF_SAVED: &str = "5E0A0001-0000-4000-8000-0000000000F2";

    let basic = format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode(format!("{key_id}:{key}"))
    );

    let mut save = vec![
        action("gettext", json!({ "UUID": URL, "WFTextActionText": text(&[Output(LINK)]) })),
        // Named by hash, so saving the same page twice makes one entry.
        action(
            "hash",
            json!({ "UUID": HASH, "WFInput": attachment(output(URL)), "WFHashType": "SHA256" }),
        ),
        action(
            "downloadurl",
            json!({
                "UUID": AUTH,
                "WFURL": b2::AUTHORIZE_URL,
                "WFHTTPMethod": "GET",
                "ShowHeaders": true,
                "WFHTTPHeaders": dictionary(vec![text_item("Authorization", &[Text(&basic)])])
            }),
        ),
        get_value(API_INFO, "apiInfo", AUTH),
        get_value(STORAGE, "storageApi", API_INFO),
        get_value(API_URL, "apiUrl", STORAGE),
        get_value(TOKEN, "authorizationToken", AUTH),
        // Same request as b2::save_link_body.
        action(
            "downloadurl",
            json!({
                "UUID": SAVED,
                "WFURL": text(&[Output(API_URL), Text("/b2api/v4/b2_copy_file")]),
                "WFHTTPMethod": "POST",
                "ShowHeaders": true,
                "WFHTTPHeaders": dictionary(vec![text_item("Authorization", &[Output(TOKEN)])]),
                "WFHTTPBodyType": "JSON",
                "WFJSONValues": dictionary(vec![
                    text_item("sourceFileId", &[Text(seed_id)]),
                    text_item("fileName", &[Text(INCOMING_PREFIX), Output(HASH)]),
                    text_item("metadataDirective", &[Text("REPLACE")]),
                    text_item("contentType", &[Text("text/plain")]),
                    dictionary_item("fileInfo", vec![text_item("url", &[Output(URL)])]),
                ])
            }),
        ),
        get_value(FILE_ID, "fileId", SAVED),
    ];
    save.extend(if_has_value(
        IF_SAVED,
        FILE_ID,
        vec![action(
            "notification",
            json!({
                "WFNotificationActionTitle": "Saved to ReOS",
                "WFNotificationActionBody": text(&[Output(URL)])
            }),
        )],
        vec![alert(&[Text("Backblaze replied: "), Output(SAVED)])],
    ));

    let mut actions = vec![
        // A text field: Shortcuts silently drops a bare variable (`attachment`) here.
        action("detect.link", json!({ "UUID": LINKS, "WFInput": text(&[Input]) })),
        action(
            "getitemfromlist",
            json!({
                "UUID": LINK,
                "WFInput": attachment(output(LINKS)),
                "WFItemSpecifier": "First Item"
            }),
        ),
    ];
    actions.extend(if_has_value(
        IF_LINK,
        LINK,
        save,
        vec![alert(&[Text("No link found. Share a web page, or copy a link first.")])],
    ));

    json!({
        "WFWorkflowClientVersion": "2605.0.5",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {
            "WFWorkflowIconStartColor": 463140863,
            "WFWorkflowIconGlyphNumber": 59511
        },
        "WFWorkflowImportQuestions": [],
        "WFWorkflowTypes": ["ActionExtension"],
        "WFWorkflowInputContentItemClasses": [
            "WFURLContentItem",
            "WFSafariWebPageContentItem",
            "WFStringContentItem"
        ],
        // Run from the home screen or Siri: use the copied link.
        "WFWorkflowNoInputBehavior": {
            "Name": "WFWorkflowNoInputBehaviorGetClipboard",
            "Parameters": {}
        },
        "WFWorkflowHasShortcutInputVariables": true,
        "WFWorkflowActions": actions
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn placeholders_use_utf16_offsets() {
        let t = text(&[Text("é𝛼"), Output("X"), Text("/"), Output("Y")]);
        let ranges = t["Value"]["attachmentsByRange"].as_object().unwrap();
        assert_eq!(ranges["{3, 1}"]["OutputUUID"], "X");
        assert_eq!(ranges["{5, 1}"]["OutputUUID"], "Y");
    }

    #[test]
    fn link_detection_gets_the_shared_input_as_text() {
        let wf = shortcut("id", "key", "seed");
        let input = &wf["WFWorkflowActions"][0]["WFWorkflowActionParameters"]["WFInput"];
        assert_eq!(input["WFSerializationType"], "WFTextTokenString");
        assert_eq!(
            input["Value"]["attachmentsByRange"]["{0, 1}"]["Type"],
            "ExtensionInput"
        );
    }

    /// Every variable must point at an action that ran before it.
    #[test]
    fn variables_refer_to_earlier_actions() {
        fn refs(v: &Value, out: &mut Vec<String>) {
            match v {
                Value::Object(m) => {
                    if let Some(id) = m.get("OutputUUID").and_then(Value::as_str) {
                        out.push(id.to_string());
                    }
                    m.values().for_each(|x| refs(x, out));
                }
                Value::Array(a) => a.iter().for_each(|x| refs(x, out)),
                _ => {}
            }
        }
        let wf = shortcut("id", "key", "seed");
        let mut seen = Vec::new();
        for a in wf["WFWorkflowActions"].as_array().unwrap() {
            let params = &a["WFWorkflowActionParameters"];
            let mut used = Vec::new();
            refs(params, &mut used);
            for id in used {
                assert!(seen.contains(&id), "{id} used before it is set");
            }
            if let Some(id) = params["UUID"].as_str() {
                seen.push(id.to_string());
            }
        }
        assert_eq!(seen.len(), 11);
    }

    /// Writes an unsigned copy with dummy credentials to $SHORTCUT_OUT, to inspect.
    #[test]
    #[ignore]
    fn dumps_unsigned() {
        if let Ok(out) = std::env::var("SHORTCUT_OUT") {
            plist::to_file_xml(out, &shortcut("id", "key", "seed")).unwrap();
        }
    }

    /// Needs macOS signed in to iCloud: `cargo test -- --ignored signs`.
    #[test]
    #[ignore]
    fn signs_with_the_system_tool() {
        let path = write_signed(&shortcut("id", "key", "seed")).unwrap();
        assert!(fs::read(&path).unwrap().starts_with(b"AEA1"));
        assert!(!path.with_file_name("unsigned.shortcut").exists());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }
}
