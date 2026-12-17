use std::sync::Arc;

use serde::Deserialize;
use serde_json::{Value, json};

use super::Gateway;
use crate::observability::journal::Source;
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};
use crate::storage::visual_state::{VisualState, VisualStateError, VisualStateStore};

impl Gateway {
    fn visual_state_store(&self) -> Result<&VisualStateStore, RpcError> {
        self.visual_state
            .as_ref()
            .ok_or_else(|| RpcError::new(RpcCode::Internal, "Visual state is unavailable"))
    }

    pub(crate) async fn read_visual_state(
        &self,
        thread_id: &str,
        title: &str,
    ) -> Result<VisualState, RpcError> {
        self.visual_state_store()?
            .read(thread_id, title)
            .await
            .map_err(Self::visual_state_error)
    }

    pub(crate) async fn write_visual_state(
        self: &Arc<Self>,
        thread_id: &str,
        title: &str,
        json: &str,
    ) -> Result<VisualState, RpcError> {
        let result = self
            .visual_state_store()?
            .write(thread_id, title, json)
            .await;
        if matches!(result, Err(VisualStateError::HostFull { .. })) {
            self.journal.runtime(
                "visual_state",
                json!({"outcome":"host_full", "threadId":thread_id}),
            );
        }
        let state = result.map_err(Self::visual_state_error)?;
        let notification = json!({
            "method": "visual/state/changed",
            "params": {"threadId": thread_id, "title": title, "revision": state.revision}
        });
        if crate::providers::antigravity::is_antigravity_thread_id(thread_id) {
            self.ingest_antigravity_notification(notification).await;
        } else {
            self.broadcast_json_awaiting_capacity(&notification, Source::Gateway)
                .await;
        }
        Ok(state)
    }

    pub(super) async fn visual_state_rpc(
        self: &Arc<Self>,
        method: &str,
        params: Value,
    ) -> RpcResult {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct Read {
            thread_id: String,
            title: String,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct Write {
            thread_id: String,
            title: String,
            json: String,
        }
        match method {
            "visual/state/read" => {
                let Read { thread_id, title } = super::rpc_methods::decode_params(params)?;
                Ok(json!(self.read_visual_state(&thread_id, &title).await?))
            }
            "visual/state/write" => {
                let Write {
                    thread_id,
                    title,
                    json,
                } = super::rpc_methods::decode_params(params)?;
                Ok(json!(
                    self.write_visual_state(&thread_id, &title, &json).await?
                ))
            }
            _ => Err(RpcError::new(
                RpcCode::MethodNotFound,
                "Unknown visual state method",
            )),
        }
    }

    fn visual_state_error(error: VisualStateError) -> RpcError {
        let code = match error {
            VisualStateError::InvalidTitle | VisualStateError::InvalidJson => {
                RpcCode::InvalidParams
            }
            VisualStateError::TooLarge { .. }
            | VisualStateError::ThreadFull { .. }
            | VisualStateError::HostFull { .. } => RpcCode::Capacity,
            VisualStateError::Unavailable(_) => RpcCode::Internal,
        };
        RpcError::new(code, error.to_string())
    }

    pub(super) async fn copy_visual_state(&self, source: &str, target: &str) {
        if let Some(store) = &self.visual_state
            && let Err(error) = store.copy_thread(source, target).await
        {
            self.journal.runtime("visual_state", json!({"outcome":"fork_copy_failed", "sourceThreadId":source, "threadId":target, "error":error.to_string()}));
        }
    }
}
