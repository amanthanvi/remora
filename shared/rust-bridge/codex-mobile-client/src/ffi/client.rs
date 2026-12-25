use crate::MobileClient;
use crate::ffi::ClientError;
use crate::ffi::shared::{blocking_async, shared_mobile_client, shared_runtime};
use crate::next_request_id;
use crate::types;
use codex_app_server_protocol as upstream;
use std::collections::HashSet;
use std::sync::Arc;

mod catalog;

use catalog::{
    append_cached_models_for_failed_runtimes, append_missing_amp_mode_models,
    is_mobile_hidden_skill, normalize_model_info_for_runtime, runtime_exposes_model_choices,
    shape_plugin_list,
};

async fn rpc<T: serde::de::DeserializeOwned>(
    client: &MobileClient,
    server_id: &str,
    request: upstream::ClientRequest,
) -> Result<T, ClientError> {
    client
        .request_typed_for_server(server_id, request)
        .await
        .map_err(|error| ClientError::Rpc(error.to_string()))
}

async fn rpc_runtime<T: serde::de::DeserializeOwned>(
    client: &MobileClient,
    server_id: &str,
    runtime_kind: types::AgentRuntimeKind,
    request: upstream::ClientRequest,
) -> Result<T, ClientError> {
    client
        .request_typed_for_server_runtime(server_id, runtime_kind, request)
        .await
        .map_err(|error| ClientError::Rpc(error.to_string()))
}

fn is_stale_thread_error(err: &str) -> bool {
    let lower = err.to_ascii_lowercase();
    lower.contains("thread not found")
        || lower.contains("conversation not found")
        || lower.contains("unknown thread")
        || lower.contains("no such thread")
}

fn convert_params<M, U>(params: M) -> Result<U, ClientError>
where
    M: TryInto<U, Error = crate::RpcClientError>,
{
    params
        .try_into()
        .map_err(|error| ClientError::Serialization(error.to_string()))
}

macro_rules! req {
    ($server_id:expr, $variant:ident, $params:expr) => {
        upstream::ClientRequest::$variant {
            request_id: upstream::RequestId::Integer(next_request_id()),
            params: $params,
        }
    };
}

mod remote_content;

pub(crate) use remote_content::exec_command_simple;
use remote_content::{WireFuzzyFileSearchResponse, resolve_image_view_bytes};

fn apply_thread_goal_to_store(
    client: &MobileClient,
    key: &types::ThreadKey,
    goal: Option<upstream::ThreadGoal>,
) -> Option<types::AppThreadGoal> {
    match goal {
        Some(goal) => {
            let goal = types::AppThreadGoal::from(goal);
            client.app_store.apply_thread_goal(key, goal.clone());
            Some(goal)
        }
        None => {
            client.app_store.clear_thread_goal(key);
            None
        }
    }
}

async fn hydrate_thread_goal_if_available(
    client: &MobileClient,
    server_id: &str,
    key: &types::ThreadKey,
) {
    let response: Result<upstream::ThreadGoalGetResponse, ClientError> = rpc_runtime(
        client,
        server_id,
        "codex".to_string(),
        req!(
            server_id,
            ThreadGoalGet,
            upstream::ThreadGoalGetParams {
                thread_id: key.thread_id.clone(),
            }
        ),
    )
    .await;
    match response {
        Ok(response) => {
            apply_thread_goal_to_store(client, key, response.goal);
        }
        Err(error) => {
            tracing::debug!(
                server_id,
                thread_id = key.thread_id,
                %error,
                "thread goal hydration skipped"
            );
        }
    }
}

#[derive(uniffi::Object)]
pub struct AppClient {
    pub(crate) inner: Arc<MobileClient>,
    pub(crate) rt: Arc<tokio::runtime::Runtime>,
}

impl Default for AppClient {
    fn default() -> Self {
        Self::new()
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl AppClient {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self {
            inner: shared_mobile_client(),
            rt: shared_runtime(),
        }
    }

    // ── Agent metadata cache ─────────────────────────────────────────────
    //
    // Populated whenever remote runtime inspection succeeds. Platforms read
    // from here to render agent labels, icons,
    // BETA badges, sort order, and capability-driven UI (e.g. Amp's
    // reasoning-effort lock) without baking knowledge of specific
    // agents into Swift / Kotlin.

    /// Look up the cached metadata for a single agent by `name`. Returns
    /// `None` when no probe has populated it yet (cold start) or when
    /// the remote host doesn't ship that agent.
    pub fn agent_metadata(&self, name: String) -> Option<crate::store::AppAgentMetadata> {
        self.inner.agent_metadata.get(&name)
    }

    /// All cached agents in presentation-sort order. Empty list on
    /// cold start.
    pub fn all_agent_metadata(&self) -> Vec<crate::store::AppAgentMetadata> {
        self.inner.agent_metadata.all_sorted()
    }

    // ── Thread lifecycle ─────────────────────────────────────────────────

    pub async fn start_thread(
        &self,
        server_id: String,
        params: types::AppStartThreadRequest,
    ) -> Result<types::ThreadKey, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let mut params = params;
            let runtime_kind = c.runtime_for_thread_start(
                &server_id,
                params.agent_runtime_kind.clone(),
                params.model.as_deref(),
            );
            params.developer_instructions = crate::widget_guidelines::with_generative_ui_preamble(
                &params.dynamic_tools,
                params.developer_instructions,
            );
            let params = convert_params::<_, upstream::ThreadStartParams>(params)?;
            let response: upstream::ThreadStartResponse = rpc_runtime(
                c.as_ref(),
                &server_id,
                runtime_kind.clone(),
                req!(server_id, ThreadStart, params),
            )
            .await?;
            let key = c
                .apply_thread_start_response(&server_id, &response)
                .map_err(ClientError::Serialization)?;
            c.note_thread_runtime(key.clone(), runtime_kind);
            Ok(key)
        })
    }

    pub async fn resume_thread(
        &self,
        server_id: String,
        params: types::AppResumeThreadRequest,
    ) -> Result<types::ThreadKey, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            // Resume requests don't carry `dynamic_tools` (the server
            // remembers them from start). The preamble was injected at
            // start_thread; developer_instructions persist server-side
            // across turns, so no re-injection needed here.
            let params = convert_params::<_, upstream::ThreadResumeParams>(params)?;
            let response: upstream::ThreadResumeResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadResume, params),
            )
            .await?;
            let key = c
                .apply_thread_resume_response(&server_id, &response)
                .map_err(ClientError::Serialization)?;
            hydrate_thread_goal_if_available(c.as_ref(), &server_id, &key).await;
            Ok(key)
        })
    }

    /// Register the directory where Slingshot controller enrollment
    /// credentials are persisted. Platforms should pass their private
    /// preferences/application-support directory at launch.
    pub fn set_slingshot_credentials_directory(&self, directory: String) {
        let mut guard = self
            .inner
            .slingshot_credentials_directory
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = if directory.is_empty() {
            None
        } else {
            Some(directory)
        };
    }

    pub async fn fork_thread(
        &self,
        server_id: String,
        params: types::AppForkThreadRequest,
    ) -> Result<types::ThreadKey, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let params = convert_params::<_, upstream::ThreadForkParams>(params)?;
            let response: upstream::ThreadForkResponse =
                rpc(c.as_ref(), &server_id, req!(server_id, ThreadFork, params)).await?;
            c.apply_thread_fork_response(&server_id, &response)
                .map_err(ClientError::Serialization)
        })
    }

    pub async fn archive_thread(
        &self,
        server_id: String,
        params: types::AppArchiveThreadRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::ThreadArchiveResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadArchive, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn rename_thread(
        &self,
        server_id: String,
        params: types::AppRenameThreadRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::ThreadSetNameResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadSetName, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn get_thread_goal(
        &self,
        server_id: String,
        params: types::AppThreadGoalGetRequest,
    ) -> Result<Option<types::AppThreadGoal>, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let thread_id = params.thread_id.clone();
            let response: upstream::ThreadGoalGetResponse = rpc_runtime(
                c.as_ref(),
                &server_id,
                "codex".to_string(),
                req!(server_id, ThreadGoalGet, params.into()),
            )
            .await?;
            let key = types::ThreadKey {
                server_id,
                thread_id,
            };
            Ok(apply_thread_goal_to_store(c.as_ref(), &key, response.goal))
        })
    }

    pub async fn set_thread_goal(
        &self,
        server_id: String,
        params: types::AppThreadGoalSetRequest,
    ) -> Result<types::AppThreadGoal, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let thread_id = params.thread_id.clone();
            let response: upstream::ThreadGoalSetResponse = rpc_runtime(
                c.as_ref(),
                &server_id,
                "codex".to_string(),
                req!(server_id, ThreadGoalSet, params.into()),
            )
            .await?;
            let key = types::ThreadKey {
                server_id,
                thread_id,
            };
            let goal = types::AppThreadGoal::from(response.goal);
            c.app_store.apply_thread_goal(&key, goal.clone());
            Ok(goal)
        })
    }

    pub async fn clear_thread_goal(
        &self,
        server_id: String,
        params: types::AppThreadGoalClearRequest,
    ) -> Result<bool, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let thread_id = params.thread_id.clone();
            let response: upstream::ThreadGoalClearResponse = rpc_runtime(
                c.as_ref(),
                &server_id,
                "codex".to_string(),
                req!(server_id, ThreadGoalClear, params.into()),
            )
            .await?;
            if response.cleared {
                let key = types::ThreadKey {
                    server_id,
                    thread_id,
                };
                c.app_store.clear_thread_goal(&key);
            }
            Ok(response.cleared)
        })
    }

    pub async fn list_threads(
        &self,
        server_id: String,
        params: types::AppListThreadsRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let requested_runtime_kinds = params.runtime_kinds.clone();
            let has_requested_runtime_kinds = requested_runtime_kinds.is_some();
            let drain_all_pages = params.cursor.is_none()
                && params.limit.is_none()
                && params
                    .search_term
                    .as_deref()
                    .map(str::trim)
                    .unwrap_or_default()
                    .is_empty()
                && !params.use_state_db_only;
            let params: upstream::ThreadListParams = params.into();
            let session = c
                .get_session(&server_id)
                .map_err(|error| ClientError::Rpc(error.to_string()))?;
            let available_runtime_kinds = session.runtime_kinds();
            tracing::info!(
                "list_threads: resolve runtimes server_id={} requested={:?} available={:?} search_term={:?} use_state_db_only={} limit={:?} cursor={:?}",
                server_id,
                requested_runtime_kinds,
                available_runtime_kinds,
                params.search_term,
                params.use_state_db_only,
                params.limit,
                params.cursor
            );
            let mut runtime_kinds = match requested_runtime_kinds {
                Some(requested) if !requested.is_empty() => requested
                    .into_iter()
                    .filter(|kind| kind == "codex" || available_runtime_kinds.contains(kind))
                    .collect::<Vec<_>>(),
                _ => available_runtime_kinds,
            };
            if !has_requested_runtime_kinds && !runtime_kinds.contains(&"codex".to_string()) {
                runtime_kinds.push("codex".to_string());
            }
            runtime_kinds.sort();
            runtime_kinds.dedup();
            tracing::info!(
                "list_threads: fanout start server_id={} runtime_kinds={:?}",
                server_id,
                runtime_kinds
            );

            // Fan out per-runtime concurrently. The previous sequential loop
            // exhausted Codex's full cursor pagination before non-Codex runtimes
            // ever got their first page, so a Codex inbox with many threads
            // would starve the other providers — the user would see only
            // Codex threads while other runtimes were silently waiting their
            // turn. By spawning each runtime's pagination as its own future
            // and joining them, every provider's first page lands in
            // parallel and the UI gets representative threads from each
            // immediately.
            let mut codex_visited = false;
            let mut tasks = Vec::new();
            for runtime_kind in runtime_kinds {
                if runtime_kind == "codex" {
                    if codex_visited {
                        continue;
                    }
                    codex_visited = true;
                }

                let client = std::sync::Arc::clone(c);
                let server_id = server_id.clone();
                let initial_params = params.clone();
                tasks.push(async move {
                    let mut request_params = initial_params;
                    let mut ids = Vec::new();
                    let mut completed = true;
                    tracing::info!(
                        "list_threads: runtime start server_id={} runtime={:?} initial_limit={:?} search_term={:?} use_state_db_only={}",
                        server_id,
                        runtime_kind,
                        request_params.limit,
                        request_params.search_term,
                        request_params.use_state_db_only
                    );
                    loop {
                        // 10s per-page timeout: a stalled agent (e.g.
                        // opencode mid-restart) must not wedge the join.
                        let response: upstream::ThreadListResponse =
                            match tokio::time::timeout(
                                std::time::Duration::from_secs(10),
                                rpc_runtime::<upstream::ThreadListResponse>(
                                    client.as_ref(),
                                    &server_id,
                                    runtime_kind.clone(),
                                    req!(server_id, ThreadList, request_params.clone()),
                                ),
                            )
                            .await
                            {
                                Ok(Ok(response)) => response,
                                Ok(Err(error)) => {
                                    tracing::warn!(
                                        "list_threads: thread/list failed for runtime {:?} on server {}: {}",
                                        runtime_kind, server_id, error
                                    );
                                    completed = false;
                                    break;
                                }
                                Err(_) => {
                                    tracing::warn!(
                                        "list_threads: thread/list timed out after 10s for runtime {:?} on server {}",
                                        runtime_kind, server_id
                                    );
                                    completed = false;
                                    break;
                                }
                            };
                        tracing::info!(
                            "list_threads: runtime page server_id={} runtime={:?} count={} next_cursor_present={}",
                            server_id,
                            runtime_kind,
                            response.data.len(),
                            response.next_cursor.is_some()
                        );
                        let page = client.upsert_thread_list_page_for_runtime(
                            &server_id,
                            runtime_kind.clone(),
                            &response.data,
                        );
                        ids.extend(page.into_iter().map(|thread| thread.id));
                        let Some(next_cursor) = response.next_cursor else {
                            break;
                        };
                        if !drain_all_pages {
                            break;
                        }
                        request_params.cursor = Some(next_cursor);
                    }
                    tracing::info!(
                        "list_threads: runtime complete server_id={} runtime={:?} completed={} upserted_ids={}",
                        server_id,
                        runtime_kind,
                        completed,
                        ids.len()
                    );
                    (runtime_kind, ids, completed)
                });
            }

            let results = futures::future::join_all(tasks).await;
            tracing::info!(
                "list_threads: fanout complete server_id={} results={:?}",
                server_id,
                results
                    .iter()
                    .map(|(runtime, ids, completed)| (runtime.clone(), ids.len(), *completed))
                    .collect::<Vec<_>>()
            );
            // Only prune if every runtime finished cleanly. A partial
            // result (one runtime timed out / errored) means we don't
            // know its true thread set yet, and `finalize_thread_list_sync`
            // would delete unseen threads from healthy runtimes too —
            // wiping pi/opencode threads from the store on a transient
            // codex failure. Skip pruning in that case; the next refresh
            // reconciles when the failing runtime recovers.
            let all_completed = results.iter().all(|(_, _, ok)| *ok);
            if all_completed && drain_all_pages {
                let mut all_thread_ids = Vec::new();
                for (_, ids, _) in results {
                    all_thread_ids.extend(ids);
                }
                c.finalize_thread_list_sync(&server_id, all_thread_ids);
            } else if !all_completed {
                tracing::warn!(
                    "list_threads: skipping finalize prune — partial fan-out result on server {}",
                    server_id
                );
            }
            Ok(())
        })
    }

    pub async fn read_thread(
        &self,
        server_id: String,
        params: types::AppReadThreadRequest,
    ) -> Result<types::ThreadKey, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let response: upstream::ThreadReadResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadRead, params.into()),
            )
            .await?;
            let key = c
                .apply_thread_read_response(&server_id, &response)
                .map_err(ClientError::Serialization)?;
            hydrate_thread_goal_if_available(c.as_ref(), &server_id, &key).await;
            Ok(key)
        })
    }

    pub async fn list_thread_turns(
        &self,
        server_id: String,
        params: types::AppListThreadTurnsRequest,
    ) -> Result<types::AppListThreadTurnsResponse, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let params = convert_params::<_, upstream::ThreadTurnsListParams>(params)?;
            let response: upstream::ThreadTurnsListResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadTurnsList, params),
            )
            .await?;
            Ok(response.into())
        })
    }

    // ── Turn ─────────────────────────────────────────────────────────────

    pub async fn interrupt_turn(
        &self,
        server_id: String,
        params: types::AppInterruptTurnRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::TurnInterruptResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, TurnInterrupt, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn list_collaboration_modes(
        &self,
        server_id: String,
    ) -> Result<Vec<types::AppCollaborationModePreset>, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            c.server_collaboration_mode_list(&server_id)
                .await
                .map_err(|e| ClientError::Rpc(e.to_string()))
        })
    }

    // ── Realtime / voice ─────────────────────────────────────────────────

    pub async fn start_realtime_session(
        &self,
        server_id: String,
        params: types::AppStartRealtimeSessionRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let thread_id = params.thread_id.clone();
            let params = convert_params::<_, upstream::ThreadRealtimeStartParams>(params)?;
            let response: Result<upstream::ThreadRealtimeStartResponse, ClientError> = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadRealtimeStart, params.clone()),
            )
            .await;
            if let Err(error) = response {
                if !is_stale_thread_error(&error.to_string()) {
                    return Err(error);
                }
                c.force_refresh_thread_authoritative(&server_id, &thread_id)
                    .await
                    .map_err(|recover_error| ClientError::Rpc(recover_error.to_string()))?;
                let _: upstream::ThreadRealtimeStartResponse = rpc(
                    c.as_ref(),
                    &server_id,
                    req!(server_id, ThreadRealtimeStart, params),
                )
                .await?;
            }
            Ok(())
        })
    }

    pub async fn append_realtime_audio(
        &self,
        server_id: String,
        params: types::AppAppendRealtimeAudioRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::ThreadRealtimeAppendAudioResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadRealtimeAppendAudio, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn append_realtime_text(
        &self,
        server_id: String,
        params: types::AppAppendRealtimeTextRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::ThreadRealtimeAppendTextResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadRealtimeAppendText, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn stop_realtime_session(
        &self,
        server_id: String,
        params: types::AppStopRealtimeSessionRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::ThreadRealtimeStopResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadRealtimeStop, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn resolve_realtime_handoff(
        &self,
        server_id: String,
        params: types::AppResolveRealtimeHandoffRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::ThreadRealtimeResolveHandoffResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadRealtimeResolveHandoff, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn finalize_realtime_handoff(
        &self,
        server_id: String,
        params: types::AppFinalizeRealtimeHandoffRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::ThreadRealtimeFinalizeHandoffResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ThreadRealtimeFinalizeHandoff, params.into()),
            )
            .await?;
            Ok(())
        })
    }

    // ── Review ───────────────────────────────────────────────────────────

    pub async fn start_review(
        &self,
        server_id: String,
        params: types::AppStartReviewRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let params = convert_params::<_, upstream::ReviewStartParams>(params)?;
            let _: upstream::ReviewStartResponse =
                rpc(c.as_ref(), &server_id, req!(server_id, ReviewStart, params)).await?;
            Ok(())
        })
    }

    /// Shape the current thread's trusted file-change and turn-diff items into
    /// one bounded, row-oriented review model. Native callers never provide a
    /// raw patch, cwd, or file identity.
    pub async fn diff_review(
        &self,
        thread_key: types::ThreadKey,
    ) -> crate::source_review::DiffReviewResult {
        crate::source_review::diff_review_for_thread(self.inner.as_ref(), thread_key).await
    }

    /// Resolve a thread's authoritative workspace in Rust and request a
    /// bounded read of one workspace-relative path. This currently returns a
    /// typed capability-unavailable result because the connected app-server's
    /// absolute-path filesystem method cannot enforce root confinement.
    pub async fn source_preview(
        &self,
        thread_key: types::ThreadKey,
        relative_path: String,
    ) -> crate::source_review::SourcePreviewResult {
        crate::source_review::source_preview_for_thread(
            self.inner.as_ref(),
            thread_key,
            relative_path,
        )
        .await
    }

    // ── Models & features ────────────────────────────────────────────────

    pub async fn refresh_models(
        &self,
        server_id: String,
        params: types::AppRefreshModelsRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let runtime_kinds = c
                .get_session(&server_id)
                .map_err(|error| ClientError::Rpc(error.to_string()))?
                .runtime_kinds();
            let params: upstream::ModelListParams = params.into();
            let mut models = Vec::new();
            let mut seen_model_ids = HashSet::new();
            let mut failed_runtime_kinds = HashSet::new();
            for runtime_kind in runtime_kinds {
                if !runtime_exposes_model_choices(&runtime_kind) {
                    continue;
                }
                let mut request_params = params.clone();
                loop {
                    let page: upstream::ModelListResponse = match rpc_runtime(
                        c.as_ref(),
                        &server_id,
                        runtime_kind.clone(),
                        req!(server_id, ModelList, request_params.clone()),
                    )
                    .await
                    {
                        Ok(page) => page,
                        Err(error) if runtime_kind == "amp" => {
                            tracing::warn!(
                                "model/list failed for Amp runtime on server {}: {}; using built-in Amp modes",
                                server_id,
                                error
                            );
                            append_missing_amp_mode_models(&mut models);
                            break;
                        }
                        Err(error) => {
                            failed_runtime_kinds.insert(runtime_kind.clone());
                            tracing::warn!(
                                "model/list failed for runtime {} on server {}: {}; skipping runtime",
                                runtime_kind,
                                server_id,
                                error
                            );
                            break;
                        }
                    };
                    for model in page.data {
                        let mut model_info = types::ModelInfo::from(model);
                        if !normalize_model_info_for_runtime(&mut model_info, runtime_kind.clone())
                        {
                            continue;
                        }
                        let dedupe_key = (runtime_kind.clone(), model_info.id.clone());
                        if seen_model_ids.insert(dedupe_key) {
                            models.push(model_info);
                        }
                    }
                    let Some(next_cursor) = page.next_cursor else {
                        break;
                    };
                    request_params.cursor = Some(next_cursor);
                }
                if runtime_kind == "amp" {
                    append_missing_amp_mode_models(&mut models);
                }
            }
            if !failed_runtime_kinds.is_empty() {
                let cached_models = c
                    .app_store
                    .snapshot()
                    .servers
                    .get(&server_id)
                    .and_then(|server| server.available_models.clone());
                if let Some(cached_models) = cached_models {
                    append_cached_models_for_failed_runtimes(
                        &mut models,
                        &mut seen_model_ids,
                        &cached_models,
                        &failed_runtime_kinds,
                    );
                }
            }
            c.app_store.update_server_models(&server_id, Some(models));
            Ok(())
        })
    }

    pub async fn list_experimental_features(
        &self,
        server_id: String,
        params: types::AppListExperimentalFeaturesRequest,
    ) -> Result<Vec<types::ExperimentalFeature>, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let response: upstream::ExperimentalFeatureListResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ExperimentalFeatureList, params.into()),
            )
            .await?;
            Ok(response.data.into_iter().map(Into::into).collect())
        })
    }

    pub async fn list_skills(
        &self,
        server_id: String,
        params: types::AppListSkillsRequest,
    ) -> Result<Vec<types::SkillMetadata>, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let response: upstream::SkillsListResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, SkillsList, params.into()),
            )
            .await?;
            Ok(response
                .data
                .into_iter()
                .flat_map(|entry| entry.skills.into_iter().map(Into::into))
                .filter(|skill| !is_mobile_hidden_skill(skill))
                .collect())
        })
    }

    pub async fn list_plugins(
        &self,
        server_id: String,
        params: types::AppListPluginsRequest,
    ) -> Result<Vec<types::PluginSummary>, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let upstream_params = convert_params::<_, upstream::PluginListParams>(params)?;
            let response: upstream::PluginListResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, PluginList, upstream_params),
            )
            .await?;
            Ok(shape_plugin_list(response))
        })
    }

    // ── Account ──────────────────────────────────────────────────────────

    pub async fn login_account(
        &self,
        server_id: String,
        params: types::AppLoginAccountRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::LoginAccountResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, LoginAccount, params.into()),
            )
            .await?;
            c.sync_server_account(&server_id)
                .await
                .map_err(|error| ClientError::Rpc(error.to_string()))
        })
    }

    pub async fn logout_account(&self, server_id: String) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let _: upstream::LogoutAccountResponse =
                rpc(c.as_ref(), &server_id, req!(server_id, LogoutAccount, None)).await?;
            c.sync_server_account_after_logout(&server_id)
                .await
                .map_err(|error| ClientError::Rpc(error.to_string()))
        })
    }

    pub async fn refresh_rate_limits(&self, server_id: String) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let response: upstream::GetAccountRateLimitsResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, GetAccountRateLimits, None),
            )
            .await?;
            c.apply_account_rate_limits_response(&server_id, "codex".to_string(), &response);
            Ok(())
        })
    }

    pub async fn refresh_account(
        &self,
        server_id: String,
        params: types::AppRefreshAccountRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let response: upstream::GetAccountResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, GetAccount, params.into()),
            )
            .await?;
            c.apply_account_response(&server_id, &response);
            Ok(())
        })
    }

    pub async fn auth_status(
        &self,
        server_id: String,
        params: types::AuthStatusRequest,
    ) -> Result<types::AuthStatus, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let response: upstream::GetAuthStatusResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, GetAuthStatus, params.into()),
            )
            .await?;
            Ok(response.into())
        })
    }

    // ── Utilities ────────────────────────────────────────────────────────

    pub async fn exec_command(
        &self,
        server_id: String,
        params: types::AppExecCommandRequest,
    ) -> Result<types::CommandExecResult, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let params = convert_params::<_, upstream::CommandExecParams>(params)?;
            let response: upstream::CommandExecResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, OneOffCommandExec, params),
            )
            .await?;
            Ok(response.into())
        })
    }

    pub async fn resolve_image_view(
        &self,
        server_id: String,
        path: String,
    ) -> Result<types::ResolvedImageViewResult, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            resolve_image_view_bytes(c.as_ref(), &server_id, &path).await
        })
    }

    pub async fn write_config_value(
        &self,
        server_id: String,
        params: types::AppWriteConfigValueRequest,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let params = convert_params::<_, upstream::ConfigValueWriteParams>(params)?;
            let _: upstream::ConfigWriteResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, ConfigValueWrite, params),
            )
            .await?;
            Ok(())
        })
    }

    pub async fn search_files(
        &self,
        server_id: String,
        params: types::AppSearchFilesRequest,
    ) -> Result<Vec<types::FileSearchResult>, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let response: WireFuzzyFileSearchResponse = rpc(
                c.as_ref(),
                &server_id,
                req!(server_id, FuzzyFileSearch, params.into()),
            )
            .await?;
            Ok(response.files.into_iter().map(Into::into).collect())
        })
    }

    pub async fn start_remote_ssh_oauth_login(
        &self,
        server_id: String,
    ) -> Result<String, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            c.start_remote_ssh_oauth_login(&server_id)
                .await
                .map_err(|error| ClientError::Rpc(error.to_string()))
        })
    }

    // ── Directory browsing ──────────────────────────────────────────────

    /// Resolve the home directory on a remote server.
    ///
    /// Tries POSIX `$HOME` first, falls back to Windows `%USERPROFILE%`.
    /// Returns `"/"` if both fail.
    pub async fn resolve_remote_home(&self, server_id: String) -> Result<String, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            // Try POSIX
            if let Ok(resp) = exec_command_simple(
                c.as_ref(),
                &server_id,
                &["/usr/bin/env", "sh", "-lc", r#"printf %s "$HOME""#],
                Some("/tmp"),
            )
            .await
                && resp.exit_code == 0
            {
                let home = resp.stdout.trim().to_string();
                if !home.is_empty() {
                    return Ok(home);
                }
            }
            // Fallback: Windows
            if let Ok(resp) = exec_command_simple(
                c.as_ref(),
                &server_id,
                &["cmd.exe", "/c", "echo", "%USERPROFILE%"],
                None,
            )
            .await
                && resp.exit_code == 0
            {
                let home = resp.stdout.trim().to_string();
                if !home.is_empty() && home != "%USERPROFILE%" {
                    return Ok(home);
                }
            }
            Ok("/".to_string())
        })
    }

    /// List subdirectories in a remote directory.
    ///
    /// Auto-detects Windows vs POSIX from the path format and runs the
    /// appropriate command. Returns sorted directory names.
    pub async fn list_remote_directory(
        &self,
        server_id: String,
        path: String,
    ) -> Result<types::DirectoryListResult, ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let requested_path = {
                let p = path.trim();
                if p.is_empty() {
                    "/".to_string()
                } else {
                    crate::remote_path::normalize_thread_cwd(p).unwrap_or_else(|| p.to_string())
                }
            };
            let rp = crate::remote_path::RemotePath::parse(&requested_path);
            let normalized = rp.as_str().to_string();
            let is_windows = rp.is_windows();

            let (command, cwd): (Vec<&str>, &str) = if is_windows {
                // `dir /b /ad` in cwd — avoids path quoting issues
                (vec!["cmd.exe", "/c", "dir", "/b", "/ad"], &normalized)
            } else {
                (vec!["/usr/bin/env", "ls", "-1ap", &normalized], &normalized)
            };

            let resp = exec_command_simple(c.as_ref(), &server_id, &command, Some(cwd)).await?;

            if resp.exit_code != 0 {
                let msg = resp.stderr.trim();
                return Err(ClientError::Rpc(if msg.is_empty() {
                    format!("listing failed with exit code {}", resp.exit_code)
                } else {
                    msg.to_string()
                }));
            }

            let directories = crate::remote_path::parse_directory_listing(&resp.stdout, is_windows);
            Ok(types::DirectoryListResult {
                directories,
                path: normalized,
            })
        })
    }

    /// Create a directory on a remote server. Creates intermediate parents
    /// as needed. No-op (returns Ok) if the directory already exists.
    pub async fn create_remote_directory(
        &self,
        server_id: String,
        path: String,
    ) -> Result<(), ClientError> {
        blocking_async!(self.rt, self.inner, |c| {
            let requested_path = crate::remote_path::normalize_thread_cwd(path.trim())
                .unwrap_or_else(|| path.trim().to_string());
            if requested_path.is_empty() {
                return Err(ClientError::Rpc("path is empty".to_string()));
            }
            let rp = crate::remote_path::RemotePath::parse(&requested_path);
            let normalized = rp.as_str().to_string();
            let is_windows = rp.is_windows();

            // `mkdir -p` on POSIX is idempotent. On Windows we fall back to
            // PowerShell `New-Item -Force` which mirrors that behavior and
            // handles intermediate parents.
            let command: Vec<&str> = if is_windows {
                vec![
                    "powershell",
                    "-NoProfile",
                    "-Command",
                    "New-Item",
                    "-ItemType",
                    "Directory",
                    "-Force",
                    "-Path",
                    &normalized,
                ]
            } else {
                vec!["/usr/bin/env", "mkdir", "-p", &normalized]
            };

            let resp = exec_command_simple(c.as_ref(), &server_id, &command, None).await?;
            if resp.exit_code != 0 {
                let msg = resp.stderr.trim();
                return Err(ClientError::Rpc(if msg.is_empty() {
                    format!("mkdir failed with exit code {}", resp.exit_code)
                } else {
                    msg.to_string()
                }));
            }
            Ok(())
        })
    }

    // ── Local codex (direct-dist Mac) ────────────────────────────────────

    /// Attach to an existing `codex app-server` on `127.0.0.1:{port}`, or
    /// spawn one using the bundled binary resolver. The returned record
    /// carries enough data to drive `connect_remote_server` on the Swift
    /// side; if `handle` is present the caller must hold it (and call
    /// `stop()` on app termination) to keep the child alive.
    pub async fn attach_or_spawn_local_server(
        &self,
        port: u16,
        codex_home: Option<String>,
    ) -> Result<LocalServerConnection, ClientError> {
        let rt = Arc::clone(&self.rt);
        let codex_home = codex_home.map(std::path::PathBuf::from);
        let attach = rt
            .spawn(async move {
                crate::local_server::attach_or_spawn_local_server(port, codex_home).await
            })
            .await
            .map_err(|err| ClientError::Rpc(format!("task join error: {err}")))?
            .map_err(|err| ClientError::Transport(err.to_string()))?;

        let codex_path = attach
            .codex_path
            .as_ref()
            .map(|p| p.to_string_lossy().into_owned());
        let handle = attach
            .handle
            .map(|h| Arc::new(LocalServerProcessHandle::new(h)));

        Ok(LocalServerConnection {
            host: "127.0.0.1".to_string(),
            port: attach.port,
            websocket_url: format!("ws://127.0.0.1:{}", attach.port),
            attached_to_existing: attach.attached_to_existing,
            codex_path,
            handle,
        })
    }
}

/// Owning wrapper around a spawned `codex app-server` process. Exposed
/// to Swift/Kotlin as a UniFFI Object so the platform can hold it for the
/// lifetime of the app and call `stop()` on termination.
#[derive(uniffi::Object)]
pub struct LocalServerProcessHandle {
    inner: tokio::sync::Mutex<Option<crate::local_server::LocalServerHandle>>,
}

impl LocalServerProcessHandle {
    fn new(handle: crate::local_server::LocalServerHandle) -> Self {
        Self {
            inner: tokio::sync::Mutex::new(Some(handle)),
        }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalServerProcessHandle {
    /// Gracefully stop the spawned codex process. No-op if already stopped
    /// or if the handle represents an attached (not spawned) connection.
    pub async fn stop(&self) {
        let maybe = {
            let mut guard = self.inner.lock().await;
            guard.take()
        };
        if let Some(handle) = maybe {
            handle.stop().await;
        }
    }
}

/// Result of `AppClient::attach_or_spawn_local_server`.
#[derive(uniffi::Record)]
pub struct LocalServerConnection {
    /// Always `127.0.0.1` for a local codex. Included for symmetry with
    /// `connect_remote_server` on the Swift side.
    pub host: String,
    pub port: u16,
    pub websocket_url: String,
    /// `true` when we found an existing listener and did not spawn; in
    /// that case `handle` is `None`.
    pub attached_to_existing: bool,
    /// Resolved path to the `codex` binary when we spawned; `None` when
    /// we attached to an existing listener.
    pub codex_path: Option<String>,
    /// Lifetime handle for the spawned child. `None` when we attached.
    /// The caller must hold this (e.g. in the AppDelegate) and invoke
    /// `stop()` during `applicationWillTerminate`.
    pub handle: Option<Arc<LocalServerProcessHandle>>,
}
