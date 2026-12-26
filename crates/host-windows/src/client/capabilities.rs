//! Optional authenticated metadata for a single playing attempt.
use super::*;
use flashlink_client::lifecycle::SessionPhase;
use flashlink_client::session::{AttemptId, Phase};
use flashlink_device::{DeviceInfo, PrivacyState};

impl ClientManager {
    pub fn refresh_capabilities(&self) {
        if let Some(refresh) = &self.state.lock().unwrap().refresh_capabilities {
            // Queue at most one refresh while a slow host is responding.
            let _ = refresh.try_send(());
        }
    }
}

fn playing(request: &Request, attempt: AttemptId) -> bool {
    let view = request.snapshot();
    view.id == attempt && view.phase == SessionPhase::Player(Phase::Playing)
}

fn poll_capabilities(
    request: &Request,
    attempt: AttemptId,
    events: mpsc::Receiver<()>,
    replies: mpsc::Sender<Option<DeviceInfo>>,
    interval: Duration,
    mut probe: impl FnMut(&std::sync::atomic::AtomicBool) -> Option<DeviceInfo>,
) {
    // Remember support for this attempt only. A lost response clears the UI's
    // grant, but must not turn a known dynamic peer into an event-only peer.
    let mut dynamic = false;
    while playing(request, attempt) {
        if events.try_recv() == Err(mpsc::TryRecvError::Disconnected) {
            break;
        }
        let reply = probe(request.cancel_flag());
        match reply.as_ref().map(|info| info.privacy) {
            Some(PrivacyState::Available | PrivacyState::Unavailable) => dynamic = true,
            Some(PrivacyState::Unsupported) => dynamic = false,
            Some(PrivacyState::Unknown) | None => {}
        }
        if !playing(request, attempt) {
            break;
        }
        match events.try_recv() {
            // An explicit refresh supersedes any reply still in flight.
            Ok(()) => continue,
            Err(mpsc::TryRecvError::Disconnected) => break,
            Err(mpsc::TryRecvError::Empty) => {}
        }
        if replies.send(reply).is_err() {
            break;
        }
        if dynamic {
            if events.recv_timeout(interval) == Err(mpsc::RecvTimeoutError::Disconnected) {
                break;
            }
        } else if events.recv().is_err() {
            break;
        }
    }
}

impl SessionContext {
    pub(super) fn watch_capabilities(
        &self,
        gs: &GameStreamClient<'_>,
        host: &PairedHost,
        attempt: AttemptId,
        replies: mpsc::Sender<Option<DeviceInfo>>,
    ) {
        let Some(probe) = gs.capability_probe() else {
            return;
        };
        let (refresh, events) = mpsc::sync_channel(1);
        let request = self.request.clone();
        {
            let mut state = self.state.lock().unwrap();
            if self.cancelled()
                || !playing(&request, attempt)
                || !state.paired.iter().any(|p| p.same_identity(host))
            {
                return;
            }
            state.refresh_capabilities = Some(refresh);
        }
        let _ = thread::Builder::new()
            .name("FlashLink client capabilities".into())
            .spawn(move || {
                poll_capabilities(
                    &request,
                    attempt,
                    events,
                    replies,
                    Duration::from_secs(15),
                    probe,
                );
            });
    }

    pub(super) fn apply_capabilities(
        &self,
        host: &PairedHost,
        attempt: AttemptId,
        reply: Option<DeviceInfo>,
    ) {
        let mut state = self.state.lock().unwrap();
        if self.cancelled()
            || !playing(&self.request, attempt)
            || state.session.host_id.as_deref() != Some(&host.id)
            || state.session.attempt_id != Some(attempt.generation())
            || state.session.device == reply
        {
            return;
        }
        let Some(saved) = state.paired.iter().find(|p| p.same_identity(host)) else {
            return;
        };
        if let Some(info) = reply
            .as_ref()
            .filter(|d| saved.device.as_ref() != Some(&d.identity()))
        {
            if let Ok(paired) = PairedHostStore::new(&self.client_dir).remember_device(host, info) {
                state.paired = paired;
            }
        }
        // A failed refresh clears availability, never the last verified icon.
        state.session.device = reply.filter(|_| state.paired.iter().any(|p| p.same_identity(host)));
        drop(state);
        (self.on_change)();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_known_dynamic_host_retries_after_a_missed_refresh() {
        let request = Request::default();
        let mut player = request.next_attempt();
        let attempt = player.id();
        player.event(attempt, session::Event::FirstFrame);
        let (refresh, events) = mpsc::sync_channel(1);
        let (replies, results) = mpsc::channel();
        let available = Some(DeviceInfo::windows(PrivacyState::Available, "none"));
        let unknown = Some(DeviceInfo::windows(PrivacyState::Unknown, "unavailable"));
        let answers = [
            None, // No reply from an old host: wait for an explicit refresh.
            available.clone(),
            None, // Drop the grant immediately and retry without a UI event.
            unknown.clone(),
            available.clone(),
            Some(DeviceInfo::macos()), // Explicitly unsupported: stop polling.
        ];
        thread::scope(|scope| {
            let task = scope.spawn(|| {
                let mut answers = answers.into_iter();
                poll_capabilities(&request, attempt, events, replies, Duration::ZERO, |_| {
                    answers.next().expect("unexpected extra probe")
                });
            });
            let receive = || results.recv_timeout(Duration::from_secs(5)).unwrap();
            assert_eq!(receive(), None);
            assert_eq!(
                results.recv_timeout(Duration::from_millis(50)),
                Err(mpsc::RecvTimeoutError::Timeout)
            );
            refresh.send(()).unwrap();
            assert_eq!(receive(), available);
            assert_eq!(receive(), None);
            assert_eq!(receive(), unknown);
            assert_eq!(receive(), available);
            assert_eq!(receive(), Some(DeviceInfo::macos()));
            assert_eq!(
                results.recv_timeout(Duration::from_millis(50)),
                Err(mpsc::RecvTimeoutError::Timeout)
            );
            drop(refresh);
            task.join().unwrap();
        });
    }

    #[test]
    fn refresh_and_cancellation_discard_in_flight_replies() {
        let request = Request::default();
        let mut player = request.next_attempt();
        let attempt = player.id();
        player.event(attempt, session::Event::FirstFrame);
        let (refresh, events) = mpsc::sync_channel(1);
        let (replies, results) = mpsc::channel();
        let mut calls = 0;
        poll_capabilities(&request, attempt, events, replies, Duration::ZERO, |_| {
            calls += 1;
            match calls {
                1 => refresh.try_send(()).unwrap(),
                2 => request.cancel(),
                _ => panic!("probe after cancellation"),
            }
            Some(DeviceInfo::windows(PrivacyState::Available, "none"))
        });
        assert_eq!(calls, 2);
        assert_eq!(results.try_recv(), Err(mpsc::TryRecvError::Disconnected));
    }

    #[test]
    fn only_the_playing_attempt_can_report_capabilities_for_a_saved_identity() {
        let root =
            std::env::temp_dir().join(format!("flashlink-device-{}", random_hex(8).unwrap()));
        let manager = ClientManager::new(root.join("DemoHost"), None, || {});
        let host = PairedHost {
            id: "a".repeat(64),
            name: "小明的 Home PC".into(),
            uuid: "one".into(),
            address: "192.168.1.50".into(),
            port: 47989,
            remote_address: None,
            cert_pem: "saved certificate".into(),
            device: None,
            last_route: None,
            last_path: None,
            last_transport: None,
            last_connected_unix: 0,
        };
        let (tx, rx) = mpsc::channel();
        manager.start_session(Retry::after_commit(host.id.clone()), None, move |ctx| {
            tx.send(ctx).unwrap();
        });
        let ctx = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        ctx.persist_paired(host.clone()).unwrap();
        let waiting = DeviceInfo::windows(PrivacyState::Unavailable, "heartbeat_required");
        let ready = DeviceInfo::windows(PrivacyState::Available, "none");
        let mut player = ctx.request.next_attempt();
        let attempt = player.id();
        ctx.update_session(|s| {
            s.host_id = Some(host.id.clone());
            s.attempt_id = Some(attempt.generation());
        });
        ctx.apply_capabilities(&host, attempt, Some(ready.clone()));
        assert!(manager.snapshot().session.device.is_none());
        assert_eq!(
            player.event(attempt, session::Event::FirstFrame),
            Some(Phase::Playing)
        );
        manager.rename_paired(&host.id, "客厅 PC").unwrap();
        ctx.apply_capabilities(&host, attempt, Some(waiting.clone()));
        let snapshot = manager.snapshot();
        assert_eq!(snapshot.session.step.as_deref(), Some("playing"));
        assert_eq!(snapshot.session.can_cancel, Some(true));
        assert_eq!(snapshot.session.attempt_id, Some(attempt.generation()));
        assert_eq!(snapshot.session.device, Some(waiting));
        assert_eq!(snapshot.paired[0].name, "客厅 PC");
        assert_eq!(snapshot.paired[0].device, Some(ready.identity()));
        let store = PairedHostStore::new(&manager.client_dir);
        assert_eq!(
            store.find(&host.id).unwrap().unwrap().device,
            Some(ready.identity())
        );

        ctx.apply_capabilities(&host, attempt, Some(ready.clone()));
        assert_eq!(manager.snapshot().session.device, Some(ready.clone()));
        ctx.apply_capabilities(&host, attempt, None);
        assert!(manager.snapshot().session.device.is_none());
        assert_eq!(manager.snapshot().paired[0].device, Some(ready.identity()));

        ctx.apply_capabilities(&host, attempt, Some(ready.clone()));
        let mut next = ctx.request.next_attempt();
        let current = next.id();
        assert_ne!(attempt, current);
        assert!(manager.snapshot().session.device.is_none());
        assert_eq!(
            next.event(current, session::Event::FirstFrame),
            Some(Phase::Playing)
        );
        ctx.update_session(|s| {
            s.device = None;
            s.attempt_id = Some(current.generation());
        });
        ctx.apply_capabilities(&host, current, Some(DeviceInfo::macos()));
        ctx.apply_capabilities(&host, attempt, Some(ready.clone()));
        let mut stale = host.clone();
        stale.cert_pem = "another certificate".into();
        ctx.apply_capabilities(&stale, current, Some(ready.clone()));
        assert_eq!(manager.snapshot().session.device, Some(DeviceInfo::macos()));
        manager.dispatch(ClientAction::RemovePaired {
            id: host.id.clone(),
        });
        ctx.apply_capabilities(&host, current, Some(ready));
        assert!(manager.snapshot().session.device.is_none());
        assert!(store.load().unwrap().is_empty());
        manager.shutdown();
        std::fs::remove_dir_all(root).unwrap();
    }
}
