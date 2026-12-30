use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use chrono::Utc;
use hmac::{Hmac, Mac};
use quick_xml::events::Event;
use quick_xml::Reader;
use reqwest::{Client, Method, StatusCode};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::{Mutex, RwLock};

use crate::commands::config::{config_dir, load_config_with_secrets, S3Config};

type HmacSha256 = Hmac<Sha256>;

const EMPTY_SHA256: &str = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
const CHANGE_STAMP_KEY: &str = "_reos/external-changes.json";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct S3ObjectMeta {
    pub size: u64,
    pub etag: String,
    pub last_modified: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirEntry {
    pub name: String,
    pub is_directory: bool,
    pub is_file: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CachedFileEntry {
    size: u64,
    etag: String,
    last_accessed_ms: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PersistedIndex {
    bucket: String,
    endpoint: String,
    #[serde(default)]
    last_stamp: Option<String>,
    objects: BTreeMap<String, S3ObjectMeta>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CacheStats {
    pub total_bytes: u64,
    pub pdf_bytes: u64,
    pub other_bytes: u64,
    pub file_count: usize,
    pub pdf_count: usize,
    pub max_bytes: u64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CleanCacheResult {
    pub freed_bytes: u64,
    pub removed_files: usize,
    pub remaining_bytes: u64,
}

/// Normalized S3 endpoint + credentials + SigV4 signing.
#[derive(Debug, Clone)]
pub struct S3Client {
    client: Client,
    endpoint: String,
    host: String,
    region: String,
    bucket: String,
    access_key_id: String,
    secret_access_key: String,
}

impl S3Client {
    pub fn from_config(cfg: &S3Config) -> Result<Self, String> {
        let raw_ep = cfg.endpoint.trim().trim_end_matches('/');
        if raw_ep.is_empty() {
            return Err("S3 endpoint is required".into());
        }
        let endpoint = if raw_ep.starts_with("http://") || raw_ep.starts_with("https://") {
            raw_ep.to_string()
        } else {
            format!("https://{raw_ep}")
        };
        let parsed = url::Url::parse(&endpoint)
            .map_err(|e| format!("Invalid S3 endpoint URL '{endpoint}': {e}"))?;
        let host_str = parsed
            .host_str()
            .ok_or_else(|| format!("S3 endpoint missing host: {endpoint}"))?;
        let host = match parsed.port() {
            Some(port) => format!("{host_str}:{port}"),
            None => host_str.to_string(),
        };

        let region = if !cfg.region.trim().is_empty() {
            cfg.region.trim().to_string()
        } else {
            infer_region(host_str)
        };

        let bucket = cfg.bucket.trim().to_string();
        if bucket.is_empty() {
            return Err("Bucket name is required".into());
        }
        let access_key_id = cfg.access_key_id.trim().to_string();
        let secret_access_key = cfg.secret_access_key.trim().to_string();
        if access_key_id.is_empty() || secret_access_key.is_empty() {
            return Err("Access Key ID and Secret Application Key are required".into());
        }

        let client = Client::builder()
            .timeout(std::time::Duration::from_secs(600))
            .connect_timeout(std::time::Duration::from_secs(20))
            .build()
            .map_err(|e| format!("Failed to build HTTP client: {e}"))?;

        Ok(Self {
            client,
            endpoint: format!("{}://{}", parsed.scheme(), host),
            host,
            region,
            bucket,
            access_key_id,
            secret_access_key,
        })
    }

    pub fn bucket(&self) -> &str {
        &self.bucket
    }

    pub fn endpoint(&self) -> &str {
        &self.endpoint
    }

    fn canonical_path(&self, key: Option<&str>) -> String {
        let mut path = format!("/{}", uri_encode_segment(&self.bucket));
        if let Some(k) = key {
            let trimmed = k.trim_start_matches('/');
            if !trimmed.is_empty() {
                for seg in trimmed.split('/') {
                    path.push('/');
                    path.push_str(&uri_encode_segment(seg));
                }
            }
        }
        path
    }

    fn sign_request(
        &self,
        method: &Method,
        canonical_uri: &str,
        query_params: &[(&str, &str)],
        payload_hash: &str,
        extra_headers: &[(&str, &str)],
        now: chrono::DateTime<Utc>,
    ) -> (String, Vec<(String, String)>) {
        let amz_date = now.format("%Y%m%dT%H%M%SZ").to_string();
        let date_stamp = now.format("%Y%m%d").to_string();

        let canonical_query = build_canonical_query(query_params);

        let mut headers_map: BTreeMap<String, String> = BTreeMap::new();
        headers_map.insert("host".into(), self.host.clone());
        headers_map.insert("x-amz-content-sha256".into(), payload_hash.to_string());
        headers_map.insert("x-amz-date".into(), amz_date.clone());
        for (k, v) in extra_headers {
            headers_map.insert(k.to_ascii_lowercase(), v.trim().to_string());
        }

        let mut canonical_headers = String::new();
        let mut signed_names: Vec<&str> = Vec::new();
        for (k, v) in &headers_map {
            canonical_headers.push_str(k);
            canonical_headers.push(':');
            canonical_headers.push_str(v);
            canonical_headers.push('\n');
            signed_names.push(k.as_str());
        }
        let signed_headers = signed_names.join(";");

        let canonical_request = format!(
            "{}\n{}\n{}\n{}\n{}\n{}",
            method.as_str(),
            canonical_uri,
            canonical_query,
            canonical_headers,
            signed_headers,
            payload_hash
        );

        let credential_scope = format!("{}/{}/s3/aws4_request", date_stamp, self.region);
        let string_to_sign = format!(
            "AWS4-HMAC-SHA256\n{}\n{}\n{}",
            amz_date,
            credential_scope,
            sha256_hex(canonical_request.as_bytes())
        );

        let signing_key = derive_signing_key(&self.secret_access_key, &date_stamp, &self.region);
        let signature = hex::encode(hmac_sha256(&signing_key, string_to_sign.as_bytes()));

        let auth_header = format!(
            "AWS4-HMAC-SHA256 Credential={}/{}, SignedHeaders={}, Signature={}",
            self.access_key_id, credential_scope, signed_headers, signature
        );

        let url = if canonical_query.is_empty() {
            format!("{}{}", self.endpoint, canonical_uri)
        } else {
            format!("{}{}?{}", self.endpoint, canonical_uri, canonical_query)
        };

        let mut req_headers = vec![
            ("Authorization".into(), auth_header),
            ("x-amz-date".into(), amz_date),
            ("x-amz-content-sha256".into(), payload_hash.to_string()),
        ];
        for (k, v) in extra_headers {
            req_headers.push(((*k).to_string(), (*v).to_string()));
        }

        (url, req_headers)
    }

    /// Generate a SigV4 presigned GET URL (valid up to 7 days = 604,800s).
    pub fn presign_get(&self, key: &str, expires_secs: u64) -> String {
        let now = Utc::now();
        let amz_date = now.format("%Y%m%dT%H%M%SZ").to_string();
        let date_stamp = now.format("%Y%m%d").to_string();
        let credential_scope = format!("{}/{}/s3/aws4_request", date_stamp, self.region);
        let credential = format!("{}/{}", self.access_key_id, credential_scope);
        let expires = expires_secs.min(604_800).to_string();

        let canonical_uri = self.canonical_path(Some(key));
        let params = [
            ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
            ("X-Amz-Credential", credential.as_str()),
            ("X-Amz-Date", amz_date.as_str()),
            ("X-Amz-Expires", expires.as_str()),
            ("X-Amz-SignedHeaders", "host"),
        ];
        let canonical_query = build_canonical_query(&params);
        let canonical_headers = format!("host:{}\n", self.host);
        let canonical_request = format!(
            "GET\n{}\n{}\n{}\nhost\nUNSIGNED-PAYLOAD",
            canonical_uri, canonical_query, canonical_headers
        );

        let string_to_sign = format!(
            "AWS4-HMAC-SHA256\n{}\n{}\n{}",
            amz_date,
            credential_scope,
            sha256_hex(canonical_request.as_bytes())
        );
        let signing_key = derive_signing_key(&self.secret_access_key, &date_stamp, &self.region);
        let signature = hex::encode(hmac_sha256(&signing_key, string_to_sign.as_bytes()));

        format!(
            "{}{}?{}&X-Amz-Signature={}",
            self.endpoint, canonical_uri, canonical_query, signature
        )
    }

    pub async fn test_connection(&self) -> Result<usize, String> {
        let uri = self.canonical_path(None);
        let params = [("list-type", "2"), ("max-keys", "5")];
        let (url, headers) =
            self.sign_request(&Method::GET, &uri, &params, EMPTY_SHA256, &[], Utc::now());
        let mut req = self.client.get(&url);
        for (k, v) in headers {
            req = req.header(&k, &v);
        }
        let res = req
            .send()
            .await
            .map_err(|e| format!("Connection failed: {e}"))?;
        let status = res.status();
        let body = res.text().await.unwrap_or_default();
        if !status.is_success() {
            return Err(format_s3_error("Bucket check failed", status, &body));
        }
        let (items, _) = parse_list_objects_xml(&body)?;
        Ok(items.len())
    }

    pub async fn list_objects(
        &self,
        prefix: Option<&str>,
    ) -> Result<BTreeMap<String, S3ObjectMeta>, String> {
        let uri = self.canonical_path(None);
        let mut out = BTreeMap::new();
        let mut token: Option<String> = None;

        loop {
            let mut params: Vec<(&str, &str)> = vec![("list-type", "2"), ("max-keys", "1000")];
            if let Some(p) = prefix {
                if !p.is_empty() {
                    params.push(("prefix", p));
                }
            }
            if let Some(t) = token.as_deref() {
                params.push(("continuation-token", t));
            }

            let (url, headers) =
                self.sign_request(&Method::GET, &uri, &params, EMPTY_SHA256, &[], Utc::now());
            let mut req = self.client.get(&url);
            for (k, v) in headers {
                req = req.header(&k, &v);
            }
            let res = req
                .send()
                .await
                .map_err(|e| format!("S3 list_objects failed: {e}"))?;
            let status = res.status();
            let body = res.text().await.unwrap_or_default();
            if !status.is_success() {
                return Err(format_s3_error("S3 list_objects", status, &body));
            }
            let (items, next_token) = parse_list_objects_xml(&body)?;
            for (k, meta) in items {
                out.insert(k, meta);
            }
            match next_token {
                Some(nt) if !nt.is_empty() => token = Some(nt),
                _ => break,
            }
        }
        Ok(out)
    }

    pub async fn head_object(&self, key: &str) -> Result<Option<S3ObjectMeta>, String> {
        let uri = self.canonical_path(Some(key));
        let (url, headers) =
            self.sign_request(&Method::HEAD, &uri, &[], EMPTY_SHA256, &[], Utc::now());
        let mut req = self.client.head(&url);
        for (k, v) in headers {
            req = req.header(&k, &v);
        }
        let res = req
            .send()
            .await
            .map_err(|e| format!("S3 HEAD '{key}' failed: {e}"))?;
        if res.status() == StatusCode::NOT_FOUND {
            return Ok(None);
        }
        if !res.status().is_success() {
            return Err(format!("S3 HEAD '{key}' returned HTTP {}", res.status()));
        }
        let size = res
            .headers()
            .get(reqwest::header::CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let etag = res
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .trim_matches('"')
            .to_string();
        let last_modified = res
            .headers()
            .get(reqwest::header::LAST_MODIFIED)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        Ok(Some(S3ObjectMeta {
            size,
            etag,
            last_modified,
        }))
    }

    pub async fn get_bytes(&self, key: &str) -> Result<Option<(Vec<u8>, String)>, String> {
        let uri = self.canonical_path(Some(key));
        let (url, headers) =
            self.sign_request(&Method::GET, &uri, &[], EMPTY_SHA256, &[], Utc::now());
        let mut req = self.client.get(&url);
        for (k, v) in headers {
            req = req.header(&k, &v);
        }
        let res = req
            .send()
            .await
            .map_err(|e| format!("S3 GET '{key}' failed: {e}"))?;
        if res.status() == StatusCode::NOT_FOUND {
            return Ok(None);
        }
        let status = res.status();
        if !status.is_success() {
            let body = res.text().await.unwrap_or_default();
            return Err(format_s3_error(&format!("S3 GET '{key}'"), status, &body));
        }
        let etag = res
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .trim_matches('"')
            .to_string();
        let bytes = res
            .bytes()
            .await
            .map_err(|e| format!("S3 read body '{key}' failed: {e}"))?;
        Ok(Some((bytes.to_vec(), etag)))
    }

    /// Stream an object directly to `dest` via an atomic temp file.
    pub async fn download_to_file(
        &self,
        key: &str,
        dest: &Path,
    ) -> Result<Option<(u64, String)>, String> {
        let uri = self.canonical_path(Some(key));
        let (url, headers) =
            self.sign_request(&Method::GET, &uri, &[], EMPTY_SHA256, &[], Utc::now());
        let mut req = self.client.get(&url);
        for (k, v) in headers {
            req = req.header(&k, &v);
        }
        let mut res = req
            .send()
            .await
            .map_err(|e| format!("S3 download '{key}' failed: {e}"))?;
        if res.status() == StatusCode::NOT_FOUND {
            return Ok(None);
        }
        let status = res.status();
        if !status.is_success() {
            let body = res.text().await.unwrap_or_default();
            return Err(format_s3_error(
                &format!("S3 download '{key}'"),
                status,
                &body,
            ));
        }
        let etag = res
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .trim_matches('"')
            .to_string();

        if let Some(parent) = dest.parent() {
            tokio::fs::create_dir_all(parent)
                .await
                .map_err(|e| format!("mkdir failed for {}: {e}", parent.display()))?;
        }
        let tmp = dest.with_extension(format!("reos-part-{}", now_ms()));
        let mut file = tokio::fs::File::create(&tmp)
            .await
            .map_err(|e| format!("create temp file failed: {e}"))?;
        let mut total = 0u64;
        use tokio::io::AsyncWriteExt;
        while let Some(chunk) = res
            .chunk()
            .await
            .map_err(|e| format!("stream chunk failed for '{key}': {e}"))?
        {
            file.write_all(&chunk)
                .await
                .map_err(|e| format!("write temp file failed: {e}"))?;
            total += chunk.len() as u64;
        }
        file.flush()
            .await
            .map_err(|e| format!("flush temp file failed: {e}"))?;
        drop(file);
        tokio::fs::rename(&tmp, dest)
            .await
            .map_err(|e| format!("rename temp file failed: {e}"))?;
        Ok(Some((total, etag)))
    }

    pub async fn put_bytes(
        &self,
        key: &str,
        bytes: Vec<u8>,
        content_type: &str,
    ) -> Result<S3ObjectMeta, String> {
        let size = bytes.len() as u64;
        let payload_hash = sha256_hex(&bytes);
        let uri = self.canonical_path(Some(key));
        let (url, headers) = self.sign_request(
            &Method::PUT,
            &uri,
            &[],
            &payload_hash,
            &[("content-type", content_type)],
            Utc::now(),
        );
        let mut req = self.client.put(&url);
        for (k, v) in headers {
            req = req.header(&k, &v);
        }
        let res = req
            .body(bytes)
            .send()
            .await
            .map_err(|e| format!("S3 PUT '{key}' failed: {e}"))?;
        let status = res.status();
        if !status.is_success() {
            let body = res.text().await.unwrap_or_default();
            return Err(format_s3_error(&format!("S3 PUT '{key}'"), status, &body));
        }
        let etag = res
            .headers()
            .get(reqwest::header::ETAG)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .trim_matches('"')
            .to_string();
        Ok(S3ObjectMeta {
            size,
            etag,
            last_modified: Utc::now().to_rfc3339(),
        })
    }

    pub async fn copy_object(&self, src_key: &str, dst_key: &str) -> Result<S3ObjectMeta, String> {
        let copy_source = self.canonical_path(Some(src_key));
        let uri = self.canonical_path(Some(dst_key));
        let (url, headers) = self.sign_request(
            &Method::PUT,
            &uri,
            &[],
            EMPTY_SHA256,
            &[("x-amz-copy-source", copy_source.as_str())],
            Utc::now(),
        );
        let mut req = self.client.put(&url);
        for (k, v) in headers {
            req = req.header(&k, &v);
        }
        let res = req
            .send()
            .await
            .map_err(|e| format!("S3 COPY '{src_key}' -> '{dst_key}' failed: {e}"))?;
        let status = res.status();
        let body = res.text().await.unwrap_or_default();
        if !status.is_success() {
            return Err(format_s3_error(
                &format!("S3 COPY '{src_key}' -> '{dst_key}'"),
                status,
                &body,
            ));
        }
        let etag = extract_xml_tag(&body, "ETag")
            .unwrap_or_default()
            .trim_matches('"')
            .to_string();
        Ok(S3ObjectMeta {
            size: 0,
            etag,
            last_modified: Utc::now().to_rfc3339(),
        })
    }

    pub async fn delete_object(&self, key: &str) -> Result<(), String> {
        let uri = self.canonical_path(Some(key));
        let (url, headers) =
            self.sign_request(&Method::DELETE, &uri, &[], EMPTY_SHA256, &[], Utc::now());
        let mut req = self.client.delete(&url);
        for (k, v) in headers {
            req = req.header(&k, &v);
        }
        let res = req
            .send()
            .await
            .map_err(|e| format!("S3 DELETE '{key}' failed: {e}"))?;
        if res.status() == StatusCode::NOT_FOUND || res.status().is_success() {
            return Ok(());
        }
        let status = res.status();
        let body = res.text().await.unwrap_or_default();
        Err(format_s3_error(
            &format!("S3 DELETE '{key}'"),
            status,
            &body,
        ))
    }
}

/// Shared Tauri state managing the B2 object index + bounded LRU file cache.
pub struct S3Manager {
    instance_id: String,
    cached_client: RwLock<Option<(S3Client, S3Config)>>,
    index_loaded: RwLock<bool>,
    objects: RwLock<BTreeMap<String, S3ObjectMeta>>,
    last_stamp: RwLock<Option<String>>,
    lru: Mutex<HashMap<String, CachedFileEntry>>,
    /// Keys currently pinned by an active CLI / download session so eviction skips them.
    pinned_prefixes: RwLock<HashSet<String>>,
}

impl Default for S3Manager {
    fn default() -> Self {
        Self::new()
    }
}

impl S3Manager {
    pub fn new() -> Self {
        let instance_id = format!("mac-{}-{}", std::process::id(), now_ms());
        Self {
            instance_id,
            cached_client: RwLock::new(None),
            index_loaded: RwLock::new(false),
            objects: RwLock::new(BTreeMap::new()),
            last_stamp: RwLock::new(None),
            lru: Mutex::new(load_lru_disk()),
            pinned_prefixes: RwLock::new(HashSet::new()),
        }
    }

    pub fn cache_files_root() -> Result<PathBuf, String> {
        Ok(config_dir()
            .map_err(|e| e.to_string())?
            .join("cache")
            .join("files"))
    }

    fn index_file_path() -> Result<PathBuf, String> {
        Ok(config_dir()
            .map_err(|e| e.to_string())?
            .join("cache")
            .join("s3-index.json"))
    }

    pub fn active_config() -> Result<Option<S3Config>, String> {
        let cfg = load_config_with_secrets().map_err(|e| e.to_string())?;
        Ok(cfg.s3.filter(|s| s.is_configured() && !s.secret_access_key.is_empty()))
    }

    pub fn active_client() -> Result<(S3Client, S3Config), String> {
        let s3 = Self::active_config()?
            .ok_or_else(|| "Backblaze B2 / S3 storage is not configured".to_string())?;
        let client = S3Client::from_config(&s3)?;
        Ok((client, s3))
    }

    /// Convert an absolute `~/.reos/cache/files/<key>` or relative `<key>` into a normalized S3 key.
    pub fn normalize_key(path: &str) -> Result<String, String> {
        let root = Self::cache_files_root()?;
        let root_str = root.to_string_lossy();
        let rel = if path == root_str {
            ""
        } else if let Some(stripped) = path.strip_prefix(&format!("{root_str}/")) {
            stripped
        } else if path.starts_with('/') {
            // Fallback for older absolute paths containing /threads/ or /_reos/
            if let Some(idx) = path.find("/threads/") {
                &path[idx + 1..]
            } else if let Some(idx) = path.find("/_reos/") {
                &path[idx + 1..]
            } else {
                path.trim_start_matches('/')
            }
        } else {
            path
        };
        Ok(rel.trim_matches('/').to_string())
    }

    pub fn resolve_local_path(key: &str) -> Result<PathBuf, String> {
        let norm = Self::normalize_key(key)?;
        let root = Self::cache_files_root()?;
        if norm.is_empty() {
            Ok(root)
        } else {
            Ok(root.join(&norm))
        }
    }

    pub async fn get_client(&self) -> Result<(S3Client, S3Config), String> {
        if let Some(pair) = self.cached_client.read().await.as_ref() {
            return Ok(pair.clone());
        }
        let pair = Self::active_client()?;
        *self.cached_client.write().await = Some(pair.clone());
        Ok(pair)
    }

    /// Reset cached client and index when bucket/endpoint/config changes.
    pub async fn reset(&self) {
        *self.cached_client.write().await = None;
        *self.index_loaded.write().await = false;
        self.objects.write().await.clear();
        *self.last_stamp.write().await = None;
    }

    /// Ensure the object index is loaded (from disk cache if matching bucket, otherwise `ListObjectsV2`).
    pub async fn ensure_index(&self, client: &S3Client) -> Result<(), String> {
        if *self.index_loaded.read().await {
            return Ok(());
        }
        if let Ok(path) = Self::index_file_path() {
            if let Ok(raw) = tokio::fs::read_to_string(&path).await {
                if let Ok(persisted) = serde_json::from_str::<PersistedIndex>(&raw) {
                    if persisted.bucket == client.bucket()
                        && persisted.endpoint == client.endpoint()
                        && !persisted.objects.is_empty()
                    {
                        *self.objects.write().await = persisted.objects;
                        *self.last_stamp.write().await = persisted.last_stamp;
                        *self.index_loaded.write().await = true;
                        return Ok(());
                    }
                }
            }
        }
        self.reload_index_from_remote(client).await
    }

    pub async fn reload_index_from_remote(&self, client: &S3Client) -> Result<(), String> {
        let remote = client.list_objects(None).await?;
        let stamp_etag = remote.get(CHANGE_STAMP_KEY).map(|m| m.etag.clone());
        *self.objects.write().await = remote;
        *self.last_stamp.write().await = stamp_etag;
        *self.index_loaded.write().await = true;
        self.persist_index(client).await;
        Ok(())
    }

    async fn persist_index(&self, client: &S3Client) {
        let Ok(path) = Self::index_file_path() else {
            return;
        };
        let snapshot = PersistedIndex {
            bucket: client.bucket().to_string(),
            endpoint: client.endpoint().to_string(),
            last_stamp: self.last_stamp.read().await.clone(),
            objects: self.objects.read().await.clone(),
        };
        if let Ok(json) = serde_json::to_string(&snapshot) {
            if let Some(parent) = path.parent() {
                let _ = tokio::fs::create_dir_all(parent).await;
            }
            let _ = tokio::fs::write(&path, json).await;
        }
    }

    /// Check if `_reos/external-changes.json` moved in B2 (or `force` full list), refreshing the index if needed.
    /// Returns `true` if external changes were detected.
    pub async fn refresh_if_changed(&self, force: bool) -> Result<bool, String> {
        let (client, _) = self.get_client().await?;
        self.ensure_index(&client).await?;

        let head = client.head_object(CHANGE_STAMP_KEY).await?;
        let remote_etag = head.as_ref().map(|h| h.etag.clone());
        let known_etag = self.last_stamp.read().await.clone();

        if !force && remote_etag == known_etag {
            return Ok(false);
        }

        // Check if this stamp was written by our own process instance.
        let mut external = remote_etag != known_etag;
        if external {
            if let Some((bytes, etag)) = client.get_bytes(CHANGE_STAMP_KEY).await? {
                #[derive(Deserialize)]
                #[serde(rename_all = "camelCase")]
                struct Stamp {
                    instance_id: Option<String>,
                }
                if let Ok(parsed) = serde_json::from_slice::<Stamp>(&bytes) {
                    if parsed.instance_id.as_deref() == Some(self.instance_id.as_str()) {
                        external = false;
                        *self.last_stamp.write().await = Some(etag.clone());
                    }
                }
                // Cache the updated external-changes.json locally so readText sees the new updatedAt!
                let _ = self
                    .put_into_local_cache(CHANGE_STAMP_KEY, &bytes, &etag)
                    .await;
            }
        }

        if external || force {
            self.reload_index_from_remote(&client).await?;
        }
        Ok(external)
    }

    pub async fn exists(&self, path: &str) -> Result<bool, String> {
        let (client, _) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let key = Self::normalize_key(path)?;
        if key.is_empty() {
            return Ok(true);
        }
        let objects = self.objects.read().await;
        if objects.contains_key(&key) {
            return Ok(true);
        }
        let prefix = format!("{key}/");
        if objects
            .range(prefix.clone()..)
            .next()
            .is_some_and(|(k, _)| k.starts_with(&prefix))
        {
            return Ok(true);
        }
        // Also check local cache dir for transient files (e.g. index.tmp.db before move).
        let local = Self::resolve_local_path(&key)?;
        Ok(tokio::fs::try_exists(&local).await.unwrap_or(false))
    }

    pub async fn list(&self, path: &str) -> Result<Vec<DirEntry>, String> {
        let (client, _) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let key = Self::normalize_key(path)?;
        let prefix = if key.is_empty() {
            String::new()
        } else {
            format!("{key}/")
        };

        let objects = self.objects.read().await;
        let mut entries: BTreeMap<String, (bool, bool)> = BTreeMap::new(); // name -> (is_dir, is_file)

        for (k, _) in objects.range(prefix.clone()..) {
            if !k.starts_with(&prefix) {
                break;
            }
            let rest = &k[prefix.len()..];
            if rest.is_empty() {
                continue;
            }
            if let Some(slash) = rest.find('/') {
                let dir_name = &rest[..slash];
                if !dir_name.is_empty() {
                    let e = entries.entry(dir_name.to_string()).or_insert((false, false));
                    e.0 = true;
                }
            } else {
                let e = entries.entry(rest.to_string()).or_insert((false, false));
                e.1 = true;
            }
        }

        Ok(entries
            .into_iter()
            .map(|(name, (is_directory, is_file))| DirEntry {
                name,
                is_directory,
                is_file: is_file && !is_directory,
            })
            .collect())
    }

    pub async fn modified_at(&self, path: &str) -> Result<Option<String>, String> {
        let (client, _) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let key = Self::normalize_key(path)?;
        let objects = self.objects.read().await;
        Ok(objects.get(&key).map(|m| m.last_modified.clone()))
    }

    /// Ensure `key` is downloaded in `~/.reos/cache/files/<key>` matching the latest ETag,
    /// touch its LRU timestamp, enforce the cache budget, and return its local path.
    pub async fn ensure_cached_file(&self, path: &str) -> Result<Option<PathBuf>, String> {
        let (client, cfg) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let key = Self::normalize_key(path)?;
        if key.is_empty() {
            return Ok(None);
        }

        let local_path = Self::resolve_local_path(&key)?;
        let expected_etag = {
            let objects = self.objects.read().await;
            objects.get(&key).map(|m| m.etag.clone())
        };

        // Check local cache hit with matching ETag (or unindexed fresh local file).
        if tokio::fs::try_exists(&local_path).await.unwrap_or(false) {
            let mut lru = self.lru.lock().await;
            let hit = match (&expected_etag, lru.get(&key)) {
                (Some(exp), Some(cached)) => exp.is_empty() || cached.etag == *exp,
                (None, _) => true,
                _ => false,
            };
            if hit {
                if let Ok(meta) = tokio::fs::metadata(&local_path).await {
                    lru.insert(
                        key.clone(),
                        CachedFileEntry {
                            size: meta.len(),
                            etag: expected_etag.unwrap_or_default(),
                            last_accessed_ms: now_ms(),
                        },
                    );
                    return Ok(Some(local_path));
                }
            }
        }

        // Cache miss or stale ETag: stream from B2.
        let Some((size, etag)) = client.download_to_file(&key, &local_path).await? else {
            return Ok(None);
        };

        {
            let mut objects = self.objects.write().await;
            objects.insert(
                key.clone(),
                S3ObjectMeta {
                    size,
                    etag: etag.clone(),
                    last_modified: Utc::now().to_rfc3339(),
                },
            );
        }
        {
            let mut lru = self.lru.lock().await;
            lru.insert(
                key.clone(),
                CachedFileEntry {
                    size,
                    etag,
                    last_accessed_ms: now_ms(),
                },
            );
            save_lru_disk(&lru);
        }

        let max_bytes = cfg.max_cache_mb.saturating_mul(1024 * 1024);
        let _ = self.evict_to_budget(max_bytes, Some(&key)).await;

        Ok(Some(local_path))
    }

    pub async fn read_text(&self, path: &str) -> Result<Option<String>, String> {
        let Some(local) = self.ensure_cached_file(path).await? else {
            return Ok(None);
        };
        match tokio::fs::read_to_string(&local).await {
            Ok(s) => Ok(Some(s)),
            Err(e) => Err(format!("Failed reading cached file {}: {e}", local.display())),
        }
    }

    pub async fn read_bytes(&self, path: &str) -> Result<Option<Vec<u8>>, String> {
        let Some(local) = self.ensure_cached_file(path).await? else {
            return Ok(None);
        };
        match tokio::fs::read(&local).await {
            Ok(b) => Ok(Some(b)),
            Err(e) => Err(format!("Failed reading cached file {}: {e}", local.display())),
        }
    }

    pub async fn write_bytes(&self, path: &str, bytes: Vec<u8>) -> Result<(), String> {
        let (client, cfg) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let key = Self::normalize_key(path)?;
        if key.is_empty() {
            return Err("Cannot write empty S3 key".into());
        }

        let content_type = guess_content_type(&key);
        let meta = client.put_bytes(&key, bytes.clone(), content_type).await?;

        self.put_into_local_cache(&key, &bytes, &meta.etag).await?;
        {
            let mut objects = self.objects.write().await;
            objects.insert(key.clone(), meta);
        }

        if key != CHANGE_STAMP_KEY && !key.ends_with(".tmp.db") && key != "_reos/index.db" {
            let _ = self.bump_change_stamp(&client).await;
        }
        self.persist_index(&client).await;

        let max_bytes = cfg.max_cache_mb.saturating_mul(1024 * 1024);
        let _ = self.evict_to_budget(max_bytes, Some(&key)).await;
        Ok(())
    }

    pub async fn write_text(&self, path: &str, content: String) -> Result<(), String> {
        self.write_bytes(path, content.into_bytes()).await
    }

    /// Upload a file that was already written to `~/.reos/cache/files/<key>` via binary fs IPC.
    pub async fn upload_local_cached_file(&self, path: &str) -> Result<(), String> {
        let (client, cfg) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let key = Self::normalize_key(path)?;
        if key.is_empty() {
            return Err("Cannot upload empty S3 key".into());
        }
        let local = Self::resolve_local_path(&key)?;
        let bytes = tokio::fs::read(&local)
            .await
            .map_err(|e| format!("Failed reading staged cache file {}: {e}", local.display()))?;
        let size = bytes.len() as u64;
        let meta = client
            .put_bytes(&key, bytes, guess_content_type(&key))
            .await?;
        {
            let mut lru = self.lru.lock().await;
            lru.insert(
                key.clone(),
                CachedFileEntry {
                    size,
                    etag: meta.etag.clone(),
                    last_accessed_ms: now_ms(),
                },
            );
            save_lru_disk(&lru);
        }
        {
            let mut objects = self.objects.write().await;
            objects.insert(key.clone(), meta);
        }
        if key != CHANGE_STAMP_KEY && !key.ends_with(".tmp.db") && key != "_reos/index.db" {
            let _ = self.bump_change_stamp(&client).await;
        }
        self.persist_index(&client).await;
        let max_bytes = cfg.max_cache_mb.saturating_mul(1024 * 1024);
        let _ = self.evict_to_budget(max_bytes, Some(&key)).await;
        Ok(())
    }

    async fn put_into_local_cache(&self, key: &str, bytes: &[u8], etag: &str) -> Result<(), String> {
        let local = Self::resolve_local_path(key)?;
        if let Some(parent) = local.parent() {
            tokio::fs::create_dir_all(parent)
                .await
                .map_err(|e| e.to_string())?;
        }
        tokio::fs::write(&local, bytes)
            .await
            .map_err(|e| e.to_string())?;
        let mut lru = self.lru.lock().await;
        lru.insert(
            key.to_string(),
            CachedFileEntry {
                size: bytes.len() as u64,
                etag: etag.to_string(),
                last_accessed_ms: now_ms(),
            },
        );
        save_lru_disk(&lru);
        Ok(())
    }

    async fn bump_change_stamp(&self, client: &S3Client) -> Result<(), String> {
        let body = serde_json::json!({
            "updatedAt": Utc::now().to_rfc3339(),
            "source": "reos-mac",
            "instanceId": self.instance_id,
        });
        let bytes = serde_json::to_vec_pretty(&body).map_err(|e| e.to_string())?;
        let meta = client
            .put_bytes(CHANGE_STAMP_KEY, bytes.clone(), "application/json")
            .await?;
        let _ = self
            .put_into_local_cache(CHANGE_STAMP_KEY, &bytes, &meta.etag)
            .await;
        *self.last_stamp.write().await = Some(meta.etag.clone());
        self.objects
            .write()
            .await
            .insert(CHANGE_STAMP_KEY.to_string(), meta);
        Ok(())
    }

    pub async fn remove(&self, path: &str) -> Result<(), String> {
        let (client, _) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let key = Self::normalize_key(path)?;
        if key.is_empty() {
            return Ok(());
        }

        let keys_to_delete: Vec<String> = {
            let objects = self.objects.read().await;
            let mut ks = Vec::new();
            if objects.contains_key(&key) {
                ks.push(key.clone());
            }
            let prefix = format!("{key}/");
            for (k, _) in objects.range(prefix.clone()..) {
                if !k.starts_with(&prefix) {
                    break;
                }
                ks.push(k.clone());
            }
            ks
        };

        for k in &keys_to_delete {
            client.delete_object(k).await?;
        }

        if !keys_to_delete.is_empty() {
            let mut objects = self.objects.write().await;
            for k in &keys_to_delete {
                objects.remove(k);
            }
        }

        // Remove from local cache as well.
        let local = Self::resolve_local_path(&key)?;
        if tokio::fs::try_exists(&local).await.unwrap_or(false) {
            if local.is_dir() {
                let _ = tokio::fs::remove_dir_all(&local).await;
            } else {
                let _ = tokio::fs::remove_file(&local).await;
            }
        }
        {
            let mut lru = self.lru.lock().await;
            let prefix = format!("{key}/");
            lru.retain(|k, _| k != &key && !k.starts_with(&prefix));
            save_lru_disk(&lru);
        }

        if !keys_to_delete.is_empty() && key != CHANGE_STAMP_KEY && !key.ends_with(".tmp.db") {
            let _ = self.bump_change_stamp(&client).await;
            self.persist_index(&client).await;
        }
        Ok(())
    }

    pub async fn move_path(&self, from: &str, to: &str) -> Result<(), String> {
        let (client, cfg) = self.get_client().await?;
        self.ensure_index(&client).await?;
        let src = Self::normalize_key(from)?;
        let dst = Self::normalize_key(to)?;
        if src == dst || src.is_empty() || dst.is_empty() {
            return Ok(());
        }

        // Special case: a local-only temp file written directly to disk (e.g. SQLite VACUUM INTO `_reos/index.tmp.db`).
        let src_local = Self::resolve_local_path(&src)?;
        let in_remote = {
            let objects = self.objects.read().await;
            let prefix = format!("{src}/");
            objects.contains_key(&src)
                || objects
                    .range(prefix.clone()..)
                    .next()
                    .is_some_and(|(k, _)| k.starts_with(&prefix))
        };

        if !in_remote && tokio::fs::try_exists(&src_local).await.unwrap_or(false) && src_local.is_file() {
            let bytes = tokio::fs::read(&src_local)
                .await
                .map_err(|e| format!("Failed reading local temp file {}: {e}", src_local.display()))?;
            let meta = client
                .put_bytes(&dst, bytes, guess_content_type(&dst))
                .await?;
            let dst_local = Self::resolve_local_path(&dst)?;
            if let Some(p) = dst_local.parent() {
                let _ = tokio::fs::create_dir_all(p).await;
            }
            let _ = tokio::fs::rename(&src_local, &dst_local).await;
            {
                let mut objects = self.objects.write().await;
                objects.insert(dst.clone(), meta.clone());
            }
            {
                let mut lru = self.lru.lock().await;
                lru.remove(&src);
                lru.insert(
                    dst.clone(),
                    CachedFileEntry {
                        size: meta.size,
                        etag: meta.etag,
                        last_accessed_ms: now_ms(),
                    },
                );
                save_lru_disk(&lru);
            }
            self.persist_index(&client).await;
            let max_bytes = cfg.max_cache_mb.saturating_mul(1024 * 1024);
            let _ = self.evict_to_budget(max_bytes, None).await;
            return Ok(());
        }

        // Remove anything already at `dst` in B2 first (matching LibraryStorage.move semantics).
        self.remove(&dst).await?;

        let pairs: Vec<(String, String, S3ObjectMeta)> = {
            let objects = self.objects.read().await;
            let mut out = Vec::new();
            if let Some(m) = objects.get(&src) {
                out.push((src.clone(), dst.clone(), m.clone()));
            }
            let prefix = format!("{src}/");
            for (k, m) in objects.range(prefix.clone()..) {
                if !k.starts_with(&prefix) {
                    break;
                }
                let suffix = &k[prefix.len()..];
                out.push((k.clone(), format!("{dst}/{suffix}"), m.clone()));
            }
            out
        };

        // Server-side copy all objects first, then delete old keys so nothing is lost on network failure.
        let mut copied: Vec<(String, S3ObjectMeta)> = Vec::with_capacity(pairs.len());
        for (old_k, new_k, old_meta) in &pairs {
            let mut new_meta = client.copy_object(old_k, new_k).await?;
            new_meta.size = old_meta.size;
            if new_meta.etag.is_empty() {
                new_meta.etag = old_meta.etag.clone();
            }
            copied.push((new_k.clone(), new_meta));
        }
        for (old_k, _, _) in &pairs {
            client.delete_object(old_k).await?;
        }

        {
            let mut objects = self.objects.write().await;
            for (old_k, _, _) in &pairs {
                objects.remove(old_k);
            }
            for (new_k, new_meta) in copied {
                objects.insert(new_k, new_meta);
            }
        }

        // Relocate any locally cached files too without re-downloading.
        let dst_local = Self::resolve_local_path(&dst)?;
        if tokio::fs::try_exists(&src_local).await.unwrap_or(false) {
            if let Some(p) = dst_local.parent() {
                let _ = tokio::fs::create_dir_all(p).await;
            }
            if tokio::fs::try_exists(&dst_local).await.unwrap_or(false) {
                if dst_local.is_dir() {
                    let _ = tokio::fs::remove_dir_all(&dst_local).await;
                } else {
                    let _ = tokio::fs::remove_file(&dst_local).await;
                }
            }
            let _ = tokio::fs::rename(&src_local, &dst_local).await;
        }
        {
            let mut lru = self.lru.lock().await;
            let prefix = format!("{src}/");
            let mut moved_entries = Vec::new();
            lru.retain(|k, v| {
                if k == &src {
                    moved_entries.push((dst.clone(), v.clone()));
                    false
                } else if let Some(suf) = k.strip_prefix(&prefix) {
                    moved_entries.push((format!("{dst}/{suf}"), v.clone()));
                    false
                } else {
                    true
                }
            });
            for (nk, v) in moved_entries {
                lru.insert(nk, v);
            }
            save_lru_disk(&lru);
        }

        let _ = self.bump_change_stamp(&client).await;
        self.persist_index(&client).await;
        Ok(())
    }

    /// Materialize a workspace directory in `~/.reos/cache/files/<rel_dir>` before running `claude`.
    /// When `include_pdfs` is true (e.g. summarizing a single paper folder), downloads `paper.pdf` too;
    /// when false (e.g. thread chat), downloads all lightweight `.json`/`.md`/`.jsonl` files in the thread.
    pub async fn prepare_cli_workspace(
        &self,
        abs_dir: &str,
        explicit_pdfs: &[String],
    ) -> Result<Option<String>, String> {
        if Self::active_config()?.is_none() {
            return Ok(None);
        }
        let (client, _) = self.get_client().await?;
        self.ensure_index(&client).await?;

        let rel_dir = Self::normalize_key(abs_dir)?;
        let local_dir = Self::resolve_local_path(&rel_dir)?;
        tokio::fs::create_dir_all(&local_dir)
            .await
            .map_err(|e| e.to_string())?;

        // Pin this prefix while `claude` runs so eviction doesn't delete files mid-session.
        self.pinned_prefixes.write().await.insert(rel_dir.clone());

        // Single-paper workspace (`threads/<slug>/papers/<arxivId>`) needs `paper.pdf` too.
        let is_paper_dir = rel_dir.contains("/papers/");
        let prefix = if rel_dir.is_empty() {
            String::new()
        } else {
            format!("{rel_dir}/")
        };

        let keys_to_fetch: Vec<String> = {
            let objects = self.objects.read().await;
            let mut ks = Vec::new();
            for (k, _) in objects.range(prefix.clone()..) {
                if !k.starts_with(&prefix) {
                    break;
                }
                let is_pdf = k.to_ascii_lowercase().ends_with(".pdf");
                if is_paper_dir || !is_pdf {
                    ks.push(k.clone());
                }
            }
            ks
        };

        for k in keys_to_fetch {
            let _ = self.ensure_cached_file(&k).await?;
        }
        for pdf in explicit_pdfs {
            let _ = self.ensure_cached_file(pdf).await?;
        }

        Ok(Some(rel_dir))
    }

    /// After `claude` CLI finishes, upload any new or edited files in `rel_dir` back to B2,
    /// unpin the workspace, and clean the cache down to budget.
    pub async fn sync_cli_workspace_back(&self, rel_dir: &str) -> Result<usize, String> {
        self.pinned_prefixes.write().await.remove(rel_dir);
        let Some(cfg) = Self::active_config()? else {
            return Ok(0);
        };
        let client = S3Client::from_config(&cfg)?;
        self.ensure_index(&client).await?;

        let local_dir = Self::resolve_local_path(rel_dir)?;
        if !tokio::fs::try_exists(&local_dir).await.unwrap_or(false) {
            return Ok(0);
        }
        let root = Self::cache_files_root()?;
        let mut uploaded = 0usize;

        for entry in walkdir::WalkDir::new(&local_dir)
            .into_iter()
            .filter_map(Result::ok)
        {
            if !entry.file_type().is_file() {
                continue;
            }
            let path = entry.path();
            let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name.starts_with('.') || name.contains(".reos-part-") {
                continue;
            }
            let Ok(rel) = path.strip_prefix(&root) else {
                continue;
            };
            let key = rel.to_string_lossy().replace('\\', "/");

            let bytes = match tokio::fs::read(path).await {
                Ok(b) => b,
                Err(_) => continue,
            };

            // Skip uploading if unchanged vs cached ETag & size (e.g. unchanged 30 MB paper.pdf).
            let unchanged = {
                let lru = self.lru.lock().await;
                let objects = self.objects.read().await;
                match (lru.get(&key), objects.get(&key)) {
                    (Some(c), Some(o)) if c.size == bytes.len() as u64 && c.etag == o.etag => {
                        // For small non-PDF files (<2 MB), compare md5/content or mtime? Better: check if md5/sha changed or upload small text if modified recently!
                        if key.to_ascii_lowercase().ends_with(".pdf") {
                            true
                        } else {
                            // Compare mtime vs last_accessed_ms or check remote content?
                            // Actually B2 ETag for single-part PUT is MD5; simpler: upload non-PDF if mtime > last_accessed_ms + 50, or compare bytes!
                            let mtime_ms = entry
                                .metadata()
                                .ok()
                                .and_then(|m| m.modified().ok())
                                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                                .map(|d| d.as_millis() as u64)
                                .unwrap_or(0);
                            mtime_ms <= c.last_accessed_ms
                        }
                    }
                    _ => false,
                }
            };
            if unchanged {
                continue;
            }

            let meta = client
                .put_bytes(&key, bytes.clone(), guess_content_type(&key))
                .await?;
            {
                let mut objects = self.objects.write().await;
                objects.insert(key.clone(), meta.clone());
            }
            {
                let mut lru = self.lru.lock().await;
                lru.insert(
                    key.clone(),
                    CachedFileEntry {
                        size: bytes.len() as u64,
                        etag: meta.etag,
                        last_accessed_ms: now_ms(),
                    },
                );
                save_lru_disk(&lru);
            }
            uploaded += 1;
        }

        if uploaded > 0 {
            let _ = self.bump_change_stamp(&client).await;
            self.persist_index(&client).await;
        }

        let max_bytes = cfg.max_cache_mb.saturating_mul(1024 * 1024);
        let _ = self.evict_to_budget(max_bytes, None).await;
        Ok(uploaded)
    }

    /// Reconcile local `~/.reos/cache/files/` directory with LRU tracking and compute stats.
    pub async fn cache_stats(&self) -> Result<CacheStats, String> {
        let max_mb = load_config_with_secrets()
            .ok()
            .and_then(|c| c.s3)
            .map(|s| s.max_cache_mb)
            .unwrap_or(250);
        let max_bytes = max_mb.saturating_mul(1024 * 1024);
        let root = Self::cache_files_root()?;
        if !tokio::fs::try_exists(&root).await.unwrap_or(false) {
            return Ok(CacheStats {
                total_bytes: 0,
                pdf_bytes: 0,
                other_bytes: 0,
                file_count: 0,
                pdf_count: 0,
                max_bytes,
            });
        }

        let mut total_bytes = 0u64;
        let mut pdf_bytes = 0u64;
        let mut file_count = 0usize;
        let mut pdf_count = 0usize;
        let mut lru = self.lru.lock().await;
        let mut seen = HashSet::new();

        for entry in walkdir::WalkDir::new(&root)
            .into_iter()
            .filter_map(Result::ok)
        {
            if !entry.file_type().is_file() {
                continue;
            }
            let Ok(meta) = entry.metadata() else {
                continue;
            };
            let Ok(rel) = entry.path().strip_prefix(&root) else {
                continue;
            };
            let key = rel.to_string_lossy().replace('\\', "/");
            let sz = meta.len();
            total_bytes += sz;
            file_count += 1;
            if key.to_ascii_lowercase().ends_with(".pdf") {
                pdf_bytes += sz;
                pdf_count += 1;
            }
            seen.insert(key.clone());
            lru.entry(key).or_insert_with(|| CachedFileEntry {
                size: sz,
                etag: String::new(),
                last_accessed_ms: meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or_else(now_ms),
            });
        }
        lru.retain(|k, _| seen.contains(k));
        save_lru_disk(&lru);

        Ok(CacheStats {
            total_bytes,
            pdf_bytes,
            other_bytes: total_bytes.saturating_sub(pdf_bytes),
            file_count,
            pdf_count,
            max_bytes,
        })
    }

    /// Evict oldest cached files until total cached bytes <= `target_bytes`.
    /// Heavy binary files (`.pdf`, images, video, `.db`) are evicted before tiny `.json`/`.md` files,
    /// and only files present in the remote B2 index are evicted so unsynced files are never lost.
    pub async fn evict_to_budget(
        &self,
        target_bytes: u64,
        protect_key: Option<&str>,
    ) -> Result<CleanCacheResult, String> {
        let stats = self.cache_stats().await?;
        if stats.total_bytes <= target_bytes {
            return Ok(CleanCacheResult {
                freed_bytes: 0,
                removed_files: 0,
                remaining_bytes: stats.total_bytes,
            });
        }

        let pinned = self.pinned_prefixes.read().await.clone();
        let objects = self.objects.read().await;
        let mut lru = self.lru.lock().await;

        let mut candidates: Vec<(String, u64, u64, u8)> = lru
            .iter()
            .filter_map(|(k, v)| {
                if protect_key == Some(k.as_str()) {
                    return None;
                }
                if pinned
                    .iter()
                    .any(|p| !p.is_empty() && (k == p || k.starts_with(&format!("{p}/"))))
                {
                    return None;
                }
                // Safety: only evict files that exist in Backblaze B2 (or transient temp snapshots).
                if !objects.contains_key(k) && !k.ends_with(".tmp.db") {
                    return None;
                }
                let tier = eviction_tier(k);
                Some((k.clone(), v.size, v.last_accessed_ms, tier))
            })
            .collect();

        // Sort by tier ascending (0 = PDFs first, 1 = media/db, 2 = text/json), then oldest accessed first.
        candidates.sort_by(|a, b| a.3.cmp(&b.3).then_with(|| a.2.cmp(&b.2)));

        let mut current_bytes = stats.total_bytes;
        let mut freed_bytes = 0u64;
        let mut removed_files = 0usize;
        let root = Self::cache_files_root()?;

        for (key, sz, _, _) in candidates {
            if current_bytes <= target_bytes {
                break;
            }
            let local = root.join(&key);
            if tokio::fs::remove_file(&local).await.is_ok() {
                current_bytes = current_bytes.saturating_sub(sz);
                freed_bytes += sz;
                removed_files += 1;
                lru.remove(&key);
                prune_empty_parents(local.parent(), &root);
            }
        }
        save_lru_disk(&lru);

        Ok(CleanCacheResult {
            freed_bytes,
            removed_files,
            remaining_bytes: current_bytes,
        })
    }
}

fn eviction_tier(key: &str) -> u8 {
    let lower = key.to_ascii_lowercase();
    if lower.ends_with(".pdf") {
        0
    } else if lower.ends_with(".json") || lower.ends_with(".md") || lower.ends_with(".jsonl") {
        2
    } else {
        1
    }
}

fn prune_empty_parents(mut dir: Option<&Path>, stop_at: &Path) {
    while let Some(d) = dir {
        if d == stop_at || !d.starts_with(stop_at) {
            break;
        }
        if std::fs::remove_dir(d).is_err() {
            break;
        }
        dir = d.parent();
    }
}

fn load_lru_disk() -> HashMap<String, CachedFileEntry> {
    let Ok(dir) = config_dir() else {
        return HashMap::new();
    };
    let path = dir.join("cache").join("s3-lru.json");
    std::fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn save_lru_disk(map: &HashMap<String, CachedFileEntry>) {
    let Ok(dir) = config_dir() else {
        return;
    };
    let cache_dir = dir.join("cache");
    let _ = std::fs::create_dir_all(&cache_dir);
    if let Ok(json) = serde_json::to_string(map) {
        let _ = std::fs::write(cache_dir.join("s3-lru.json"), json);
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

pub fn infer_region(host: &str) -> String {
    let parts: Vec<&str> = host.split('.').collect();
    // s3.us-west-004.backblazeb2.com -> us-west-004
    if parts.len() >= 4 && parts[0] == "s3" && host.ends_with(".backblazeb2.com") {
        return parts[1].to_string();
    }
    if host.ends_with(".r2.cloudflarestorage.com") {
        return "auto".to_string();
    }
    if parts.len() >= 4 && parts[0] == "s3" && host.ends_with(".amazonaws.com") {
        return parts[1].to_string();
    }
    "us-east-1".to_string()
}

pub fn guess_content_type(key: &str) -> &'static str {
    let lower = key.to_ascii_lowercase();
    if lower.ends_with(".pdf") {
        "application/pdf"
    } else if lower.ends_with(".json") {
        "application/json"
    } else if lower.ends_with(".jsonl") {
        "application/x-ndjson"
    } else if lower.ends_with(".md") {
        "text/markdown; charset=utf-8"
    } else if lower.ends_with(".png") {
        "image/png"
    } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
        "image/jpeg"
    } else if lower.ends_with(".webp") {
        "image/webp"
    } else if lower.ends_with(".gif") {
        "image/gif"
    } else if lower.ends_with(".svg") {
        "image/svg+xml"
    } else if lower.ends_with(".mp4") {
        "video/mp4"
    } else if lower.ends_with(".webm") {
        "video/webm"
    } else if lower.ends_with(".db") {
        "application/vnd.sqlite3"
    } else {
        "application/octet-stream"
    }
}

pub fn uri_encode_segment(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for &b in input.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn build_canonical_query(params: &[(&str, &str)]) -> String {
    if params.is_empty() {
        return String::new();
    }
    let mut encoded: Vec<(String, String)> = params
        .iter()
        .map(|(k, v)| (uri_encode_segment(k), uri_encode_segment(v)))
        .collect();
    encoded.sort();
    encoded
        .into_iter()
        .map(|(k, v)| format!("{k}={v}"))
        .collect::<Vec<_>>()
        .join("&")
}

fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hex::encode(hasher.finalize())
}

fn hmac_sha256(key: &[u8], data: &[u8]) -> Vec<u8> {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts any key length");
    mac.update(data);
    mac.finalize().into_bytes().to_vec()
}

fn derive_signing_key(secret: &str, date_stamp: &str, region: &str) -> Vec<u8> {
    let k_date = hmac_sha256(format!("AWS4{secret}").as_bytes(), date_stamp.as_bytes());
    let k_region = hmac_sha256(&k_date, region.as_bytes());
    let k_service = hmac_sha256(&k_region, b"s3");
    hmac_sha256(&k_service, b"aws4_request")
}

fn extract_xml_tag(xml: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = xml.find(&open)? + open.len();
    let end = xml[start..].find(&close)? + start;
    Some(xml[start..end].trim().to_string())
}

fn format_s3_error(op: &str, status: StatusCode, body: &str) -> String {
    let code = extract_xml_tag(body, "Code").unwrap_or_default();
    let msg = extract_xml_tag(body, "Message").unwrap_or_else(|| {
        let trimmed = body.trim();
        if trimmed.len() > 200 {
            format!("{}…", &trimmed[..200])
        } else {
            trimmed.to_string()
        }
    });
    if !code.is_empty() {
        format!("{op} ({status} {code}): {msg}")
    } else if !msg.is_empty() {
        format!("{op} ({status}): {msg}")
    } else {
        format!("{op} failed with HTTP {status}")
    }
}

fn parse_list_objects_xml(
    xml: &str,
) -> Result<(Vec<(String, S3ObjectMeta)>, Option<String>), String> {
    let mut reader = Reader::from_str(xml);
    let mut items = Vec::new();
    let mut is_truncated = false;
    let mut next_token: Option<String> = None;

    let mut in_contents = false;
    let mut current_tag = String::new();
    let mut key = String::new();
    let mut size = 0u64;
    let mut etag = String::new();
    let mut last_modified = String::new();

    loop {
        match reader.read_event() {
            Ok(Event::Start(e)) => {
                let name = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                if name == "Contents" {
                    in_contents = true;
                    key.clear();
                    size = 0;
                    etag.clear();
                    last_modified.clear();
                } else {
                    current_tag = name;
                }
            }
            Ok(Event::End(e)) => {
                let name = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                if name == "Contents" {
                    in_contents = false;
                    if !key.is_empty() {
                        items.push((
                            key.clone(),
                            S3ObjectMeta {
                                size,
                                etag: etag.trim_matches('"').to_string(),
                                last_modified: last_modified.clone(),
                            },
                        ));
                    }
                }
                current_tag.clear();
            }
            Ok(Event::Text(t)) => {
                let val = String::from_utf8_lossy(t.as_ref()).into_owned();
                if in_contents {
                    match current_tag.as_str() {
                        "Key" => key.push_str(&val),
                        "Size" => size = val.trim().parse().unwrap_or(0),
                        "ETag" => etag.push_str(&val),
                        "LastModified" => last_modified.push_str(&val),
                        _ => {}
                    }
                } else {
                    match current_tag.as_str() {
                        "IsTruncated" => is_truncated = val.trim().eq_ignore_ascii_case("true"),
                        "NextContinuationToken" => {
                            next_token.get_or_insert_with(String::new).push_str(&val);
                        }
                        _ => {}
                    }
                }
            }
            Ok(Event::GeneralRef(r)) => {
                let raw = String::from_utf8_lossy(r.as_ref());
                let resolved: Option<String> = match raw.as_ref() {
                    "quot" => Some("\"".into()),
                    "amp" => Some("&".into()),
                    "apos" => Some("'".into()),
                    "lt" => Some("<".into()),
                    "gt" => Some(">".into()),
                    _ => r.resolve_char_ref().ok().flatten().map(|c| c.to_string()),
                };
                if let Some(ch) = resolved {
                    if in_contents {
                        match current_tag.as_str() {
                            "Key" => key.push_str(&ch),
                            "ETag" => etag.push_str(&ch),
                            "LastModified" => last_modified.push_str(&ch),
                            _ => {}
                        }
                    } else if current_tag == "NextContinuationToken" {
                        next_token.get_or_insert_with(String::new).push_str(&ch);
                    }
                }
            }
            Ok(Event::Eof) => break,
            Err(e) => return Err(format!("Failed parsing S3 XML response: {e}")),
            _ => {}
        }
    }

    Ok((items, if is_truncated { next_token } else { None }))
}

pub type SharedS3Manager = Arc<S3Manager>;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn infers_backblaze_and_r2_regions() {
        assert_eq!(infer_region("s3.us-west-004.backblazeb2.com"), "us-west-004");
        assert_eq!(infer_region("s3.eu-central-003.backblazeb2.com"), "eu-central-003");
        assert_eq!(infer_region("abc123.r2.cloudflarestorage.com"), "auto");
        assert_eq!(infer_region("s3.us-east-2.amazonaws.com"), "us-east-2");
    }

    #[test]
    fn parses_list_objects_v2_xml() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
            <Name>reos-papers</Name>
            <IsTruncated>true</IsTruncated>
            <NextContinuationToken>tok-123</NextContinuationToken>
            <Contents>
                <Key>threads/inbox/papers/2401.01234/paper.pdf</Key>
                <LastModified>2026-12-30T10:00:00.000Z</LastModified>
                <ETag>&quot;deadbeef&quot;</ETag>
                <Size>1234567</Size>
            </Contents>
            <Contents>
                <Key>threads/inbox/meta.json</Key>
                <LastModified>2026-12-30T10:01:00.000Z</LastModified>
                <ETag>"cafebabe"</ETag>
                <Size>189</Size>
            </Contents>
        </ListBucketResult>"#;
        let (items, token) = parse_list_objects_xml(xml).unwrap();
        assert_eq!(token.as_deref(), Some("tok-123"));
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].0, "threads/inbox/papers/2401.01234/paper.pdf");
        assert_eq!(items[0].1.size, 1234567);
        assert_eq!(items[0].1.etag, "deadbeef");
        assert_eq!(items[1].0, "threads/inbox/meta.json");
        assert_eq!(items[1].1.etag, "cafebabe");
    }

    #[test]
    fn generates_valid_presigned_url() {
        let cfg = S3Config {
            enabled: true,
            endpoint: "s3.us-west-004.backblazeb2.com".into(),
            region: String::new(),
            bucket: "my-reos".into(),
            access_key_id: "004keyid".into(),
            secret_access_key: "K004secret".into(),
            has_secret: true,
            max_cache_mb: 250,
        };
        let client = S3Client::from_config(&cfg).unwrap();
        let url = client.presign_get("threads/inbox/papers/2401.01234/paper.pdf", 604800);
        assert!(url.starts_with(
            "https://s3.us-west-004.backblazeb2.com/my-reos/threads/inbox/papers/2401.01234/paper.pdf?"
        ));
        assert!(url.contains("X-Amz-Algorithm=AWS4-HMAC-SHA256"));
        assert!(url.contains("us-west-004%2Fs3%2Faws4_request"));
        assert!(url.contains("X-Amz-Signature="));
    }

    #[test]
    fn prioritizes_pdfs_first_for_eviction() {
        assert_eq!(eviction_tier("threads/inbox/papers/123/paper.pdf"), 0);
        assert_eq!(eviction_tier("threads/inbox/papers/123/figures/fig1.png"), 1);
        assert_eq!(eviction_tier("threads/inbox/papers/123/meta.json"), 2);
        assert_eq!(eviction_tier("threads/inbox/papers/123/summary.md"), 2);
    }
}
