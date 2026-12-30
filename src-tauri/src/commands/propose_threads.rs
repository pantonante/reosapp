use std::collections::HashSet;
use std::process::Stdio;

use serde::{Deserialize, Serialize};
use tokio::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThreadCatalogEntry {
    pub id: String,
    pub path_label: String,
    pub question: String,
    pub paper_count: usize,
    #[serde(default)]
    pub sample_titles: Vec<String>,
    #[serde(default)]
    pub top_tags: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InboxPaperEntry {
    pub id: String,
    pub arxiv_id: String,
    pub title: String,
    #[serde(default)]
    pub authors: Vec<String>,
    #[serde(default)]
    pub abstract_text: String,
    #[serde(default)]
    pub categories: Vec<String>,
    #[serde(default)]
    pub tags: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProposeThreadsArgs {
    pub threads: Vec<ThreadCatalogEntry>,
    pub papers: Vec<InboxPaperEntry>,
    #[serde(default)]
    pub model: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProposedNewThread {
    pub key: String,
    pub title: String,
    pub question: String,
    pub parent_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThreadProposal {
    pub paper_id: String,
    /// "existing" | "new"
    pub kind: String,
    pub thread_id: Option<String>,
    pub alternative_thread_id: Option<String>,
    pub new_thread: Option<ProposedNewThread>,
    pub reason: String,
    pub context_note: String,
}

fn build_prompt(args: &ProposeThreadsArgs) -> Result<String, String> {
    let threads_json = serde_json::to_string_pretty(&args.threads).map_err(|e| e.to_string())?;
    let papers_json = serde_json::to_string_pretty(&args.papers).map_err(|e| e.to_string())?;

    Ok(format!(
        r#"You are organizing academic papers from a researcher's Re:OS Inbox into their research threads.

Below is the researcher's current thread hierarchy (`existing_threads`) and the unfiled Inbox papers (`inbox_papers`).
Note that `pathLabel` shows `Parent › Sub-thread` when a thread is nested under a parent.

For EVERY paper in `inbox_papers`, propose the single best placement:
1. Prefer `"kind": "existing"` whenever an existing thread or sub-thread genuinely covers the paper's core topic.
   - Pick a specific sub-thread when the paper directly matches that sub-thread's scope; pick the parent thread when it addresses the broader parent theme.
   - If there is a plausible second-best existing thread, put its `id` in `"alternativeThreadId"` (otherwise `null`).
2. Propose `"kind": "new"` ONLY when none of the existing threads fit well.
   - Set `newThread.parentId` to an existing root thread's `id` if it belongs as a new sub-thread under an existing investigation, or `null` if it opens a distinct top-level investigation.
   - If multiple Inbox papers belong in the SAME proposed new thread, give them the exact same `newThread.key`, `newThread.title`, `newThread.question`, and `newThread.parentId`.
   - Keep `newThread.title` short and crisp (2-5 words) and `newThread.question` to one guiding research question.
3. Write `"reason"`: 1 short, concrete sentence explaining why this placement fits (no filler).
4. Write `"contextNote"`: 1 concise, practical sentence summarizing what this paper brings to the thread (saved if the user accepts).

Return ONLY a raw, valid JSON object matching this exact schema — no markdown fences, no commentary:
{{
  "proposals": [
    {{
      "paperId": "<exact id from inbox_papers>",
      "kind": "existing",
      "threadId": "<exact id from existing_threads or null>",
      "alternativeThreadId": "<exact id from existing_threads or null>",
      "newThread": null,
      "reason": "One short sentence on why it fits.",
      "contextNote": "One practical sentence on what the paper contributes."
    }},
    {{
      "paperId": "<exact id from inbox_papers>",
      "kind": "new",
      "threadId": null,
      "alternativeThreadId": "<optional fallback existing thread id or null>",
      "newThread": {{
        "key": "new-1",
        "title": "Short Thread Title",
        "question": "Guiding research question this thread investigates?",
        "parentId": "<existing parent thread id or null>"
      }},
      "reason": "Why none of the existing threads fit and why a new thread/sub-thread makes sense.",
      "contextNote": "One practical sentence on what the paper contributes."
    }}
  ]
}}

<existing_threads>
{threads_json}
</existing_threads>

<inbox_papers>
{papers_json}
</inbox_papers>"#
    ))
}

fn parse_proposals(
    raw_output: &str,
    valid_thread_ids: &HashSet<String>,
    expected_paper_ids: &[String],
) -> Result<Vec<ThreadProposal>, String> {
    let start = raw_output
        .find('{')
        .ok_or_else(|| format!("No JSON object found in Claude response:\n{raw_output}"))?;
    let end = raw_output
        .rfind('}')
        .ok_or_else(|| format!("Incomplete JSON object in Claude response:\n{raw_output}"))?;
    let json_slice = &raw_output[start..=end];

    let root: serde_json::Value = serde_json::from_str(json_slice)
        .map_err(|e| format!("Failed to parse proposal JSON: {e}\n--- raw ---\n{json_slice}"))?;

    let arr = root
        .get("proposals")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "Proposal JSON missing 'proposals' array".to_string())?;

    let fallback_tid = valid_thread_ids.iter().next().cloned();
    let mut by_paper = Vec::with_capacity(arr.len());

    for (idx, item) in arr.iter().enumerate() {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let paper_id = obj
            .get("paperId")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .trim()
            .to_string();
        if paper_id.is_empty() {
            continue;
        }

        let raw_kind = obj
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("existing")
            .to_ascii_lowercase();

        let thread_id = obj
            .get("threadId")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|id| valid_thread_ids.contains(*id))
            .map(str::to_string);

        let alternative_thread_id = obj
            .get("alternativeThreadId")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|id| valid_thread_ids.contains(*id) && Some(*id) != thread_id.as_deref())
            .map(str::to_string);

        let new_thread = obj
            .get("newThread")
            .and_then(|v| v.as_object())
            .and_then(|nt| {
                let title = nt
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or_default()
                    .trim()
                    .to_string();
                if title.is_empty() {
                    return None;
                }
                let key = nt
                    .get("key")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("new-{}", idx + 1));
                let question = nt
                    .get("question")
                    .and_then(|v| v.as_str())
                    .unwrap_or_default()
                    .trim()
                    .to_string();
                let parent_id = nt
                    .get("parentId")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|id| valid_thread_ids.contains(*id))
                    .map(str::to_string);
                Some(ProposedNewThread {
                    key,
                    title,
                    question,
                    parent_id,
                })
            });

        let (kind, final_tid, final_new) = if (raw_kind == "new" || raw_kind == "new_thread" || raw_kind == "new_subthread")
            && new_thread.is_some()
        {
            ("new".to_string(), None, new_thread)
        } else if let Some(tid) = thread_id {
            ("existing".to_string(), Some(tid), None)
        } else if let Some(nt) = new_thread {
            ("new".to_string(), None, Some(nt))
        } else if let Some(fb) = fallback_tid.clone() {
            ("existing".to_string(), Some(fb), None)
        } else {
            (
                "new".to_string(),
                None,
                Some(ProposedNewThread {
                    key: format!("new-{}", idx + 1),
                    title: "General Research".into(),
                    question: String::new(),
                    parent_id: None,
                }),
            )
        };

        let reason = obj
            .get("reason")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .trim()
            .to_string();
        let context_note = obj
            .get("contextNote")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .trim()
            .to_string();

        by_paper.push(ThreadProposal {
            paper_id,
            kind,
            thread_id: final_tid,
            alternative_thread_id,
            new_thread: final_new,
            reason,
            context_note,
        });
    }

    // Keep ordering consistent with `expected_paper_ids`.
    let order_map: std::collections::HashMap<&str, usize> = expected_paper_ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();
    by_paper.sort_by_key(|p| order_map.get(p.paper_id.as_str()).copied().unwrap_or(usize::MAX));

    Ok(by_paper)
}

#[tauri::command]
pub async fn propose_thread_assignments(
    args: ProposeThreadsArgs,
) -> Result<Vec<ThreadProposal>, String> {
    if args.papers.is_empty() {
        return Ok(Vec::new());
    }

    let prompt = build_prompt(&args)?;
    let model = args
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("sonnet");

    let mut cmd = Command::new("claude");
    cmd.arg("-p")
        .arg("--tools")
        .arg("")
        .arg("--model")
        .arg(model)
        .arg("--output-format")
        .arg("text")
        .arg("--")
        .arg(&prompt);

    super::claude_env::prepare(&mut cmd);

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    eprintln!(
        "[propose_thread_assignments] asking claude ({model}) for {} paper(s) across {} thread(s)",
        args.papers.len(),
        args.threads.len()
    );

    let output = cmd.output().await.map_err(|e| {
        format!("Failed to spawn `claude` CLI: {e}. Ensure Claude Code is installed and signed in.")
    })?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let code = output.status.code().unwrap_or(-1);
        return Err(format!("Claude CLI exited with status {code}: {}", stderr.trim()));
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    let valid_ids: HashSet<String> = args.threads.iter().map(|t| t.id.clone()).collect();
    let expected_papers: Vec<String> = args.papers.iter().map(|p| p.id.clone()).collect();
    parse_proposals(&stdout, &valid_ids, &expected_papers)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_existing_and_new_thread_proposals() {
        let mut valid = HashSet::new();
        valid.insert("t1".to_string());
        valid.insert("t2".to_string());
        let raw = r#"Here is the JSON:
        {
          "proposals": [
            {
              "paperId": "p1",
              "kind": "existing",
              "threadId": "t1",
              "alternativeThreadId": "t2",
              "newThread": null,
              "reason": "Matches VLA post-training.",
              "contextNote": "RL fine-tuning for flow policies."
            },
            {
              "paperId": "p2",
              "kind": "new",
              "threadId": null,
              "alternativeThreadId": "bogus-id",
              "newThread": {
                "key": "new-audio",
                "title": "Acoustic Sensing",
                "question": "Can contact microphones replace tactile skins?",
                "parentId": "t2"
              },
              "reason": "Opens acoustic sensing.",
              "contextNote": "Contact mic fingertip array."
            }
          ]
        }"#;
        let parsed = parse_proposals(raw, &valid, &["p1".into(), "p2".into()]).unwrap();
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].kind, "existing");
        assert_eq!(parsed[0].thread_id.as_deref(), Some("t1"));
        assert_eq!(parsed[0].alternative_thread_id.as_deref(), Some("t2"));
        assert_eq!(parsed[1].kind, "new");
        assert_eq!(parsed[1].alternative_thread_id, None);
        assert_eq!(
            parsed[1].new_thread.as_ref().unwrap().parent_id.as_deref(),
            Some("t2")
        );
    }
}
