use std::process::Stdio;

use serde::{Deserialize, Serialize};
use tauri::State;
use tokio::process::Command;

use crate::s3::{S3Manager, SharedS3Manager};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtractPdfArgs {
    pub pdf_path: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtractWebpageArgs {
    pub url: String,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ExtractedMetadata {
    pub title: String,
    pub authors: Vec<String>,
    pub year: String,
    #[serde(rename = "abstract")]
    pub abstract_text: String,
}

/// Parse the JSON object Claude returned into `ExtractedMetadata`.
///
/// We parse into a tolerant `serde_json::Value` rather than deserializing
/// directly into a struct: the model occasionally emits the same key twice
/// (e.g. a duplicate `year`), which serde's struct deserializer rejects with
/// "duplicate field". Reading fields off a `Value` keeps the last occurrence
/// and never fails on duplicates.
fn parse_metadata(json_str: &str) -> Result<ExtractedMetadata, String> {
    let value: serde_json::Value = serde_json::from_str(json_str)
        .map_err(|e| format!("failed to parse claude JSON: {e}\n--- json ---\n{json_str}"))?;

    let obj = value
        .as_object()
        .ok_or_else(|| format!("claude JSON was not an object:\n{json_str}"))?;

    let title = obj
        .get("title")
        .and_then(|v| v.as_str())
        .unwrap_or_default()
        .to_string();

    let authors = obj
        .get("authors")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();

    let year = match obj.get("year") {
        Some(serde_json::Value::String(s)) => s.clone(),
        Some(serde_json::Value::Number(n)) => n.to_string(),
        _ => String::new(),
    };

    let abstract_text = obj
        .get("abstract")
        .and_then(|v| v.as_str())
        .unwrap_or_default()
        .to_string();

    Ok(ExtractedMetadata {
        title,
        authors,
        year,
        abstract_text,
    })
}

#[tauri::command]
pub async fn extract_pdf_metadata(
    args: ExtractPdfArgs,
    s3_mgr: State<'_, SharedS3Manager>,
) -> Result<ExtractedMetadata, String> {
    if !std::path::Path::new(&args.pdf_path).exists() && S3Manager::active_config()?.is_some() {
        let _ = s3_mgr.ensure_cached_file(&args.pdf_path).await?;
    }
    if !std::path::Path::new(&args.pdf_path).exists() {
        return Err(format!("PDF not found at: {}", args.pdf_path));
    }

    let prompt = format!(
        "Read the PDF at \"{}\" and extract the following metadata. Return ONLY a valid JSON object with these fields, no other text:\n{{\n  \"title\": \"the paper title\",\n  \"authors\": [\"author1\", \"author2\"],\n  \"year\": \"publication year as string\",\n  \"abstract\": \"the paper abstract\"\n}}\n\nIf you cannot find a field, use an empty string for strings or empty array for authors. Do not include any markdown formatting or code blocks, just raw JSON.",
        args.pdf_path
    );

    let mut cmd = Command::new("claude");
    cmd.arg("-p")
        .arg("--allowedTools")
        .arg("Read")
        .arg("--output-format")
        .arg("text")
        .arg("--")
        .arg(&prompt);

    super::claude_env::prepare(&mut cmd);

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    eprintln!("[extract_pdf_metadata] running claude on: {}", args.pdf_path);

    let output = cmd.output().await.map_err(|e| {
        format!("failed to spawn `claude` CLI: {e}. Ensure it is installed and on PATH.")
    })?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let code = output.status.code().unwrap_or(-1);
        eprintln!("[extract_pdf_metadata] claude exited code={code}, stderr={stderr}");
        return Err(format!("Claude CLI exited with status {code}: {stderr}"));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);

    // Claude sometimes wraps the JSON in prose or fenced blocks despite the
    // instruction; salvage the JSON object by slicing between the first '{'
    // and the last '}'.
    let start = stdout
        .find('{')
        .ok_or_else(|| format!("no JSON object found in claude output:\n{stdout}"))?;
    let end = stdout
        .rfind('}')
        .ok_or_else(|| format!("no JSON object close found in claude output:\n{stdout}"))?;
    let json_str = &stdout[start..=end];

    parse_metadata(json_str)
}

#[tauri::command]
pub async fn extract_webpage_metadata(
    args: ExtractWebpageArgs,
) -> Result<ExtractedMetadata, String> {
    let url = args.url.trim();
    if url.is_empty() {
        return Err("URL is empty".into());
    }

    let prompt = format!(
        "Fetch the webpage at \"{url}\" using WebFetch and extract metadata. Return ONLY a valid JSON object with these fields, no other text:\n{{\n  \"title\": \"the page or article title\",\n  \"authors\": [\"author1\", \"author2\"],\n  \"year\": \"publication year as string (e.g. \\\"2025\\\")\",\n  \"abstract\": \"a 2-4 sentence summary of the page content\"\n}}\n\nIf a field is not available, use an empty string (or empty array for authors). For non-academic pages without explicit authors, leave authors empty. The abstract should be your own concise summary if the page does not have an explicit abstract. Do not include any markdown formatting, code blocks, or commentary — just raw JSON."
    );

    let mut cmd = Command::new("claude");
    cmd.arg("-p")
        .arg("--allowedTools")
        .arg("WebFetch")
        .arg("--output-format")
        .arg("text")
        .arg("--")
        .arg(&prompt);

    super::claude_env::prepare(&mut cmd);

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    eprintln!("[extract_webpage_metadata] running claude on: {url}");

    let output = cmd.output().await.map_err(|e| {
        format!("failed to spawn `claude` CLI: {e}. Ensure it is installed and on PATH.")
    })?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let code = output.status.code().unwrap_or(-1);
        eprintln!("[extract_webpage_metadata] claude exited code={code}, stderr={stderr}");
        return Err(format!("Claude CLI exited with status {code}: {stderr}"));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);

    let start = stdout
        .find('{')
        .ok_or_else(|| format!("no JSON object found in claude output:\n{stdout}"))?;
    let end = stdout
        .rfind('}')
        .ok_or_else(|| format!("no JSON object close found in claude output:\n{stdout}"))?;
    let json_str = &stdout[start..=end];

    parse_metadata(json_str)
}
