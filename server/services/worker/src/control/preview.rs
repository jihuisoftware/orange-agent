//! Best-effort side channel. Neither the generation loop nor lease renewal
//! waits for this client. A missing or old gateway receives no text.
use super::*;
use crate::execution_journal::ExecutionRecord;
use orange_protocol::personal_stream::PREVIEW_LIMIT;
use tokio::sync::watch;

pub(crate) struct Publisher(tokio::task::JoinHandle<()>);
impl Drop for Publisher {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl ControlConnection {
    pub(crate) fn preview(
        &self,
        record: &ExecutionRecord,
    ) -> Option<(Publisher, watch::Sender<String>)> {
        if !self.supports_output()
            || !self.is_current_locally()
            || record.state != "running"
            || record.assignment.session_id != self.identity.session_id
            || record.assignment.transcription_input.is_some()
        {
            return None;
        }
        let ack = record.ack().ok()?;
        let attempt = ack.lease.as_ref()?.attempt_id.clone();
        let mut frame = worker::TextPreviewRequest {
            version: 1,
            session_id: self.identity.session_id.clone(),
            accepted: Some(ack),
            supervisor_instance_id: record.grant.as_ref()?.supervisor_instance.clone(),
            sequence: 0,
            text: String::new(),
        };
        let mut client = self.input_client.clone();
        let (send, mut rx) = watch::channel(String::new());
        let task = tokio::spawn(async move {
            loop {
                let pending = client.publish_text_preview(frame.clone());
                let Ok(Ok(reply)) = tokio::time::timeout(Duration::from_secs(2), pending).await
                else {
                    return;
                };
                let reply = reply.into_inner();
                if reply.version != 1
                    || reply.attempt_id != attempt
                    || reply.sequence != frame.sequence
                {
                    return;
                }
                if frame.sequence != 0 {
                    tokio::time::sleep(Duration::from_millis(220)).await;
                }
                if rx.changed().await.is_err() {
                    return;
                }
                let next = rx.borrow_and_update().clone();
                if !next.starts_with(&frame.text)
                    || next.len() <= frame.text.len()
                    || next.len() > PREVIEW_LIMIT
                {
                    return;
                }
                frame.sequence += 1;
                frame.text = next;
            }
        });
        Some((Publisher(task), send))
    }
}
