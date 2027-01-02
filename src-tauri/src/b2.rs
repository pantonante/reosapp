//! Backblaze B2 *native* API client for links saved from an iPhone.
//!
//! The library itself goes through the S3-compatible API (s3.rs). Shortcuts on
//! iOS can't sign S3 requests, so the "Save to ReOS" Shortcut uses the native
//! API, and the Mac uses it too for reading what the Shortcut left behind.
//!
//! Each saved link is an object under `_reos/incoming/` with the URL in its
//! `fileInfo`. The Shortcut makes it by *copying* a tiny seed object rather
//! than uploading: uploads go to a different `pod-*.backblaze.com` host each
//! time, and iOS asks for permission per host; copies stay on one host.

use std::time::Duration;

use reqwest::{Client, StatusCode};
use serde::Serialize;
use serde_json::{json, Value};
use tokio::sync::Mutex;

use crate::commands::config::S3Config;

pub const INCOMING_PREFIX: &str = "_reos/incoming/";
/// Copy source for the Shortcut. Referenced by file ID, so never deleted.
const SEED_PREFIX: &str = "_reos/incoming/seed-";
/// Objects written by the generator's self-test; never shown.
const TEST_PREFIX: &str = "_reos/incoming/test-";

pub const AUTHORIZE_URL: &str = "https://api.backblazeb2.com/b2api/v4/b2_authorize_account";

#[derive(Debug)]
pub enum B2Error {
    /// The token expired or the key may not do this.
    Unauthorized(String),
    Other(String),
}

impl From<B2Error> for String {
    fn from(e: B2Error) -> String {
        match e {
            B2Error::Unauthorized(m) | B2Error::Other(m) => m,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Session {
    http: Client,
    account_id: String,
    api_url: String,
    token: String,
    allowed: Value,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct IncomingLink {
    pub file_name: String,
    pub file_id: String,
    pub url: String,
}

pub fn is_b2_endpoint(endpoint: &str) -> bool {
    endpoint
        .trim()
        .trim_start_matches("https://")
        .trim_end_matches('/')
        .ends_with(".backblazeb2.com")
}

fn field(v: &Value, pointer: &str) -> Result<String, B2Error> {
    v.pointer(pointer)
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| B2Error::Other(format!("Unexpected Backblaze reply: no {pointer}")))
}

/// Backblaze bucket names are case-insensitive.
fn same_bucket(entry: &Value, name: &str) -> bool {
    entry["name"]
        .as_str()
        .is_some_and(|n| n.eq_ignore_ascii_case(name.trim()))
}

async fn read_reply(what: &str, res: reqwest::Response) -> Result<Value, B2Error> {
    let status = res.status();
    let body: Value = res.json().await.unwrap_or(Value::Null);
    if status.is_success() {
        return Ok(body);
    }
    let detail = body["message"].as_str().filter(|m| !m.is_empty());
    let msg = format!(
        "Backblaze {what} failed (HTTP {}): {}",
        status.as_u16(),
        detail.or(body["code"].as_str()).unwrap_or("no details")
    );
    Err(if status == StatusCode::UNAUTHORIZED {
        B2Error::Unauthorized(msg)
    } else {
        B2Error::Other(msg)
    })
}

impl Session {
    pub async fn authorize(url: &str, key_id: &str, key: &str) -> Result<Self, B2Error> {
        let http = Client::builder()
            .timeout(Duration::from_secs(30))
            .build()
            .map_err(|e| B2Error::Other(e.to_string()))?;
        let res = http
            .get(url)
            .basic_auth(key_id, Some(key))
            .send()
            .await
            .map_err(|e| B2Error::Other(format!("Could not reach Backblaze: {e}")))?;
        let body = read_reply("sign-in", res).await?;
        Ok(Self {
            http,
            account_id: field(&body, "/accountId")?,
            api_url: field(&body, "/apiInfo/storageApi/apiUrl")?,
            token: field(&body, "/authorizationToken")?,
            allowed: body["apiInfo"]["storageApi"]["allowed"].clone(),
        })
    }

    async fn call(&self, name: &str, body: Value) -> Result<Value, B2Error> {
        let res = self
            .http
            .post(format!("{}/b2api/v4/{name}", self.api_url))
            .header("Authorization", &self.token)
            .json(&body)
            .send()
            .await
            .map_err(|e| B2Error::Other(format!("Backblaze {name} failed: {e}")))?;
        read_reply(name, res).await
    }

    /// The bucket's ID: from the key's own restriction, else by looking it up.
    async fn bucket_id(&self, bucket: &str) -> Result<String, B2Error> {
        if let Some(buckets) = self.allowed["buckets"].as_array() {
            if let Some(id) = buckets
                .iter()
                .find(|b| same_bucket(b, bucket))
                .and_then(|b| b["id"].as_str())
            {
                return Ok(id.to_string());
            }
        }
        let reply = self
            .call(
                "b2_list_buckets",
                json!({ "accountId": self.account_id, "bucketName": bucket }),
            )
            .await?;
        field(&reply, "/buckets/0/bucketId")
    }

    /// Refuse keys that could do more than drop links, since the key ends up in
    /// plain text inside the Shortcut. Returns the bucket ID.
    fn check_shortcut_key(&self, bucket: &str) -> Result<String, String> {
        let buckets = self.allowed["buckets"].as_array().map(Vec::as_slice);
        let id = match buckets {
            Some([only]) if same_bucket(only, bucket) => only["id"].as_str(),
            _ => None,
        }
        .ok_or_else(|| {
            let found = match buckets {
                None | Some([]) => "all buckets".to_string(),
                Some(list) => list
                    .iter()
                    .map(|b| format!("\"{}\"", b["name"].as_str().unwrap_or("unnamed bucket")))
                    .collect::<Vec<_>>()
                    .join(", "),
            };
            format!(
                "This key has access to {found}. Create a new key with access to only \"{bucket}\"."
            )
        })?;
        let prefix = self.allowed["namePrefix"].as_str().unwrap_or("");
        if prefix != INCOMING_PREFIX {
            return Err(format!(
                "This key must have the file name prefix {INCOMING_PREFIX} (it has {}).",
                if prefix.is_empty() { "none" } else { prefix }
            ));
        }
        let can = |c: &str| {
            self.allowed["capabilities"]
                .as_array()
                .is_some_and(|all| all.iter().any(|x| x == c))
        };
        if !can("writeFiles") || !can("readFiles") {
            return Err("This key must have \"Read and Write\" access.".into());
        }
        Ok(id.to_string())
    }

    async fn upload_seed(&self, bucket_id: &str, stamp: i64) -> Result<String, B2Error> {
        let target = self
            .call("b2_get_upload_url", json!({ "bucketId": bucket_id }))
            .await?;
        let res = self
            .http
            .post(field(&target, "/uploadUrl")?)
            .header("Authorization", field(&target, "/authorizationToken")?)
            .header("X-Bz-File-Name", format!("{SEED_PREFIX}{stamp}"))
            .header("X-Bz-Content-Sha1", "do_not_verify")
            .header("Content-Type", "text/plain")
            .body("Re:OS: used by the Save to ReOS Shortcut. Do not delete.\n")
            .send()
            .await
            .map_err(|e| B2Error::Other(format!("Backblaze upload failed: {e}")))?;
        field(&read_reply("upload", res).await?, "/fileId")
    }

    async fn list_raw(&self, bucket_id: &str) -> Result<Vec<Value>, B2Error> {
        let mut files = Vec::new();
        let mut start = Value::Null;
        loop {
            let mut body = json!({
                "bucketId": bucket_id,
                "prefix": INCOMING_PREFIX,
                "maxFileCount": 1000
            });
            if !start.is_null() {
                body["startFileName"] = start;
            }
            let mut reply = self.call("b2_list_file_names", body).await?;
            if let Some(page) = reply["files"].as_array_mut() {
                files.append(page);
            }
            start = reply["nextFileName"].take();
            if start.is_null() {
                return Ok(files);
            }
        }
    }

    async fn delete(&self, file_name: &str, file_id: &str) -> Result<(), B2Error> {
        self.call(
            "b2_delete_file_version",
            json!({ "fileName": file_name, "fileId": file_id }),
        )
        .await
        .map(|_| ())
    }
}

/// Body of the `b2_copy_file` call that saves a link. The Shortcut builds the
/// same request (see ios_shortcut.rs); the self-test sends this one.
pub fn save_link_body(seed_id: &str, file_name: &str, url: &str) -> Value {
    json!({
        "sourceFileId": seed_id,
        "fileName": file_name,
        "metadataDirective": "REPLACE",
        "contentType": "text/plain",
        "fileInfo": { "url": url }
    })
}

fn to_link(file: &Value) -> Option<IncomingLink> {
    let file_name = file["fileName"].as_str()?;
    if file_name.starts_with(SEED_PREFIX) || file_name.starts_with(TEST_PREFIX) {
        return None;
    }
    Some(IncomingLink {
        file_name: file_name.to_string(),
        file_id: file["fileId"].as_str()?.to_string(),
        url: file["fileInfo"]["url"].as_str()?.to_string(),
    })
}

struct Cached {
    key_id: String,
    bucket: String,
    bucket_id: String,
    session: Session,
}

/// Keeps the library key's sign-in (valid for a day) between checks.
#[derive(Default)]
pub struct Incoming(Mutex<Option<Cached>>);

impl Incoming {
    async fn session(&self, cfg: &S3Config) -> Result<(Session, String), B2Error> {
        let mut slot = self.0.lock().await;
        if let Some(c) = slot.as_ref() {
            if c.key_id == cfg.access_key_id && c.bucket == cfg.bucket {
                return Ok((c.session.clone(), c.bucket_id.clone()));
            }
        }
        let session =
            Session::authorize(AUTHORIZE_URL, &cfg.access_key_id, &cfg.secret_access_key).await?;
        let bucket_id = session.bucket_id(&cfg.bucket).await?;
        *slot = Some(Cached {
            key_id: cfg.access_key_id.clone(),
            bucket: cfg.bucket.clone(),
            bucket_id: bucket_id.clone(),
            session: session.clone(),
        });
        Ok((session, bucket_id))
    }

    async fn forget(&self) {
        *self.0.lock().await = None;
    }

    async fn list_files(&self, cfg: &S3Config) -> Result<Vec<Value>, String> {
        let (session, bucket_id) = self.session(cfg).await?;
        match session.list_raw(&bucket_id).await {
            Err(B2Error::Unauthorized(_)) => {
                self.forget().await;
                let (session, bucket_id) = self.session(cfg).await?;
                Ok(session.list_raw(&bucket_id).await?)
            }
            other => Ok(other?),
        }
    }

    pub async fn list(&self, cfg: &S3Config) -> Result<Vec<IncomingLink>, String> {
        Ok(self.list_files(cfg).await?.iter().filter_map(to_link).collect())
    }

    pub async fn remove(
        &self,
        cfg: &S3Config,
        file_name: &str,
        file_id: &str,
    ) -> Result<(), String> {
        if !file_name.starts_with(INCOMING_PREFIX) || file_name.starts_with(SEED_PREFIX) {
            return Err(format!("Not a saved link: {file_name}"));
        }
        let (session, _) = self.session(cfg).await?;
        match session.delete(file_name, file_id).await {
            Err(B2Error::Unauthorized(_)) => {
                self.forget().await;
                let (session, _) = self.session(cfg).await?;
                Ok(session.delete(file_name, file_id).await?)
            }
            other => Ok(other?),
        }
    }

    /// Check the Shortcut's key, create its seed object, then save a link the
    /// way the phone will and read it back with the library's own key.
    /// Returns the seed's file ID.
    pub async fn prepare_shortcut(
        &self,
        cfg: &S3Config,
        key_id: &str,
        key: &str,
    ) -> Result<String, String> {
        let phone = Session::authorize(AUTHORIZE_URL, key_id, key).await?;
        let bucket_id = phone.check_shortcut_key(&cfg.bucket)?;
        let stamp = chrono::Utc::now().timestamp_millis();
        let seed_id = phone.upload_seed(&bucket_id, stamp).await?;

        let test_name = format!("{TEST_PREFIX}{stamp}");
        let test_url = "https://arxiv.org/abs/1706.03762?a=1&b=%20x";
        let saved = phone
            .call("b2_copy_file", save_link_body(&seed_id, &test_name, test_url))
            .await?;
        let test_id = field(&saved, "/fileId")?;
        let listed = self.list_files(cfg).await;
        let removed = self.remove(cfg, &test_name, &test_id).await;
        let ok = listed?
            .iter()
            .any(|f| f["fileName"] == test_name.as_str() && f["fileInfo"]["url"] == test_url);
        if !ok {
            return Err("The test link was saved but couldn't be read back.".into());
        }
        removed.map_err(|e| format!("Re:OS can't clear saved links with its own key. {e}"))?;
        Ok(seed_id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(allowed: Value) -> Session {
        Session {
            http: Client::new(),
            account_id: "a".into(),
            api_url: "https://api004.backblazeb2.com".into(),
            token: "t".into(),
            allowed,
        }
    }

    #[test]
    fn accepts_only_narrow_shortcut_keys() {
        let good = json!({
            "buckets": [{ "id": "b1", "name": "papers" }],
            "capabilities": ["readFiles", "writeFiles"],
            "namePrefix": INCOMING_PREFIX
        });
        assert_eq!(session(good.clone()).check_shortcut_key("papers").unwrap(), "b1");
        assert_eq!(session(good.clone()).check_shortcut_key("Papers").unwrap(), "b1");
        let err = session(good.clone()).check_shortcut_key("other").unwrap_err();
        assert!(err.contains("\"papers\""), "{err}");
        let all = session(json!({ "buckets": null })).check_shortcut_key("papers").unwrap_err();
        assert!(all.contains("all buckets"), "{all}");

        for (field, value) in [
            ("buckets", Value::Null),
            ("buckets", json!([{ "id": "b1", "name": "papers" }, { "id": "b2", "name": "x" }])),
            ("namePrefix", Value::Null),
            ("namePrefix", json!("_reos/")),
            ("capabilities", json!(["writeFiles"])),
        ] {
            let mut bad = good.clone();
            bad[field] = value;
            assert!(session(bad).check_shortcut_key("papers").is_err(), "{field}");
        }
    }

    #[test]
    fn lists_links_but_not_seeds_or_tests() {
        let file = |name: &str| json!({ "fileName": name, "fileId": "f", "fileInfo": { "url": "https://x.org" } });
        assert_eq!(to_link(&file("_reos/incoming/ab12")).unwrap().url, "https://x.org");
        assert!(to_link(&file("_reos/incoming/seed-1")).is_none());
        assert!(to_link(&file("_reos/incoming/test-1")).is_none());
        assert!(to_link(&json!({ "fileName": "_reos/incoming/z", "fileId": "f", "fileInfo": {} })).is_none());
    }

    #[test]
    fn recognizes_b2_endpoints() {
        assert!(is_b2_endpoint("https://s3.us-west-004.backblazeb2.com/"));
        assert!(is_b2_endpoint("s3.us-west-004.backblazeb2.com"));
        assert!(!is_b2_endpoint("abc.r2.cloudflarestorage.com"));
    }
}
