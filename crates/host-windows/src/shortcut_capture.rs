//! One foreground Windows shortcut recording strip. The service thread only checks a
//! nonblocking result channel; each TLS request is short-lived.
use crate::{lan::ShortcutOp, management::MediaSession};
use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver, TryRecvError},
        Arc, Weak,
    },
    thread,
    time::{Duration, Instant},
};

// Applies only to closed tickets. A live recording is kept by polling, without a time limit.
const RECENT_TICKET_TTL: Duration = Duration::from_secs(30);
const POLL_GRACE: Duration = Duration::from_secs(4);
const CANCELLED: &str = "SHORTCUT/1 CANCELLED\n";
const WAIT: &str = "SHORTCUT/1 WAIT\n";
const BUSY: &str = "SHORTCUT/1 BUSY\n";
pub(crate) const UNAVAILABLE: &str = "SHORTCUT/1 UNAVAILABLE\n";

#[derive(Clone, Copy, PartialEq, Eq)]
struct Ticket {
    owner: [u8; 32],
    session: u32,
    token: u128,
}

struct Pending {
    ticket: Ticket,
    started: Instant,
    last_poll: Instant,
    cancel: Arc<AtomicBool>,
    result: Receiver<Option<(u8, u8)>>,
    delivered: bool,
}

impl Drop for Pending {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
    }
}

#[derive(Default)]
pub(crate) struct Capture {
    pending: Option<Pending>,
    window: Weak<AtomicBool>,
    // A late/retried START must not reopen a cancelled or consumed recording strip.
    // Keep just recent request identifiers, never the selected keys.
    recent: VecDeque<(Ticket, Instant)>,
}

impl Capture {
    pub(crate) fn active(&self) -> bool {
        self.pending.is_some()
    }

    pub(crate) fn cancel(&mut self) {
        if let Some(p) = self.pending.take() {
            self.remember(p.ticket, Instant::now());
        }
    }

    pub(crate) fn check(&mut self, live: Option<MediaSession>, now: Instant) {
        if let Some(p) = &self.pending {
            if now.saturating_duration_since(p.last_poll) >= POLL_GRACE
                || !live.is_some_and(|s| {
                    s.owner == p.ticket.owner
                        && s.id == p.ticket.session
                        && s.started_by <= p.started
                })
            {
                self.cancel();
            }
        }
    }

    pub(crate) fn request(
        &mut self,
        session: MediaSession,
        op: ShortcutOp,
        token: u128,
        received_at: Instant,
        capture: impl FnOnce(Arc<AtomicBool>, mpsc::Sender<Option<(u8, u8)>>) + Send + 'static,
    ) -> String {
        let now = Instant::now();
        self.check(Some(session), now);
        if received_at < session.started_by {
            return UNAVAILABLE.into();
        }
        let ticket = Ticket {
            owner: session.owner,
            session: session.id,
            token,
        };
        self.recent
            .retain(|(_, at)| now.saturating_duration_since(*at) < RECENT_TICKET_TTL);
        let known = self.recent.iter().any(|(id, _)| *id == ticket);
        let matching = self.pending.as_mut().filter(|p| p.ticket == ticket);
        match op {
            ShortcutOp::Cancel => {
                if matching.is_some() {
                    self.cancel();
                } else if !known {
                    // Independent TLS connections can deliver CANCEL before START.
                    self.remember(ticket, now);
                }
                CANCELLED.into()
            }
            ShortcutOp::Poll => {
                let Some(p) = matching else {
                    return CANCELLED.into();
                };
                if received_at < p.started {
                    return CANCELLED.into();
                }
                p.last_poll = p.last_poll.max(received_at);
                match p.result.try_recv() {
                    Ok(Some((vk, mask))) if !p.delivered => {
                        // Keep the strip visible until the phone confirms or cancels.
                        // Further polls renew the lease without replaying the shortcut.
                        p.delivered = true;
                        format!("SHORTCUT/1 OK {vk} {mask}\n")
                    }
                    Ok(None) => {
                        // Windows declined foreground activation at startup.
                        self.cancel();
                        UNAVAILABLE.into()
                    }
                    Err(TryRecvError::Disconnected) => {
                        self.cancel();
                        CANCELLED.into()
                    }
                    Ok(Some(_)) | Err(TryRecvError::Empty) => WAIT.into(),
                }
            }
            ShortcutOp::Start => {
                if matching.is_some() {
                    return WAIT.into();
                }
                if known {
                    return CANCELLED.into();
                }
                if self.active() || self.window.strong_count() != 0 {
                    return BUSY.into();
                }
                let cancel = Arc::new(AtomicBool::new(false));
                let signal = Arc::clone(&cancel);
                let (output, result) = mpsc::channel();
                if thread::Builder::new()
                    .name("shortcut-recording-strip".into())
                    .spawn(move || {
                        if !signal.load(Ordering::Acquire) {
                            capture(signal, output);
                        }
                    })
                    .is_err()
                {
                    return UNAVAILABLE.into();
                }
                self.window = Arc::downgrade(&cancel);
                self.pending = Some(Pending {
                    ticket,
                    started: received_at,
                    last_poll: received_at,
                    cancel,
                    result,
                    delivered: false,
                });
                WAIT.into()
            }
        }
    }

    fn remember(&mut self, ticket: Ticket, now: Instant) {
        if self.recent.len() == 32 {
            self.recent.pop_front();
        }
        self.recent.push_back((ticket, now));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ShortcutOp::*;

    fn phone(now: Instant) -> MediaSession {
        MediaSession {
            owner: [3; 32],
            id: 8,
            started_by: now,
        }
    }

    fn pending(now: Instant) -> (Capture, mpsc::Sender<Option<(u8, u8)>>, Arc<AtomicBool>) {
        let mut capture = Capture::default();
        let device = phone(now);
        let (output, result) = mpsc::channel();
        let cancel = Arc::new(AtomicBool::new(false));
        let ticket = Ticket {
            owner: device.owner,
            session: device.id,
            token: 1,
        };
        capture.pending = Some(Pending {
            ticket,
            started: now,
            last_poll: now,
            cancel: Arc::clone(&cancel),
            result,
            delivered: false,
        });
        (capture, output, cancel)
    }

    #[test]
    fn only_the_matching_ticket_can_read_one_result() {
        let now = Instant::now();
        let s = phone(now);
        let (mut c, output, signal) = pending(now);
        let mut request = |op, token| c.request(s, op, token, now, |_, _| {});
        assert_eq!(request(Start, 1), WAIT);
        assert_eq!(request(Start, 2), BUSY);
        assert_eq!(request(Poll, 1), WAIT);
        output.send(Some((0, 6))).unwrap();
        assert_eq!(request(Poll, 2), CANCELLED);
        assert_eq!(request(Cancel, 2), CANCELLED);
        assert_eq!(request(Poll, 1), "SHORTCUT/1 OK 0 6\n");
        assert_eq!(request(Poll, 1), WAIT);
        output.send(Some((65, 0))).unwrap();
        assert_eq!(request(Poll, 1), WAIT);
        assert_eq!(request(Start, 3), BUSY);
        assert!(!signal.load(Ordering::Acquire));
        assert_eq!(request(Cancel, 1), CANCELLED);
        assert!(signal.load(Ordering::Acquire));
        assert_eq!(request(Poll, 1), CANCELLED);
        assert_eq!(request(Start, 1), CANCELLED);
    }

    #[test]
    fn foreground_denied_is_unavailable_only_once() {
        let now = Instant::now();
        let (mut c, output, signal) = pending(now);
        output.send(None).unwrap();
        drop(output);
        let mut poll = || c.request(phone(now), Poll, 1, now, |_, _| {});
        assert_eq!(poll(), UNAVAILABLE);
        assert!(signal.load(Ordering::Acquire));
        assert_eq!(poll(), CANCELLED);
    }

    #[test]
    fn closing_the_strip_cancels_before_or_after_delivery() {
        let now = Instant::now();
        for delivered in [false, true] {
            let (mut c, output, signal) = pending(now);
            let mut poll = || c.request(phone(now), Poll, 1, now, |_, _| {});
            if delivered {
                output.send(Some((65, 2))).unwrap();
                assert_eq!(poll(), "SHORTCUT/1 OK 65 2\n");
            }
            drop(output);
            assert_eq!(poll(), CANCELLED);
            assert!(signal.load(Ordering::Acquire));
            assert!(!c.active());
        }
    }

    #[test]
    fn session_change_loss_and_service_exit_discard_results_and_close_the_window() {
        let now = Instant::now();
        let s = phone(now);
        for live in [
            None,
            Some(MediaSession {
                owner: [4; 32],
                ..s
            }),
            Some(MediaSession { id: 9, ..s }),
            Some(phone(now + Duration::from_millis(1))),
        ] {
            let (mut c, output, signal) = pending(now);
            c.check(live, now);
            assert!(signal.load(Ordering::Acquire));
            assert!(output.send(None).is_err());
        }
        let (c, _, signal) = pending(now);
        drop(c);
        assert!(signal.load(Ordering::Acquire));
    }

    #[test]
    fn live_polling_keeps_the_strip_open_until_the_phone_stops() {
        let now = Instant::now();
        let (mut c, _output, signal) = pending(now);
        let later = now + Duration::from_secs(600);
        c.pending.as_mut().unwrap().last_poll = later;
        c.check(Some(phone(now)), later + Duration::from_secs(1));
        assert!(c.active());
        assert!(!signal.load(Ordering::Acquire));
        c.check(Some(phone(now)), later + POLL_GRACE);
        assert!(signal.load(Ordering::Acquire));
        assert_eq!(c.request(phone(now), Start, 1, now, |_, _| {}), CANCELLED);
    }

    #[test]
    fn recording_strip_waits_and_handles_cancel_without_blocking_the_service() {
        let now = Instant::now();
        let mut c = Capture::default();
        let s = phone(now);
        assert_eq!(c.request(s, Cancel, 2, now, |_, _| {}), CANCELLED);
        assert_eq!(c.request(s, Start, 2, now, |_, _| {}), CANCELLED);
        let (tx, rx) = mpsc::channel();
        let (done, wait) = mpsc::channel::<()>();
        assert_eq!(
            c.request(s, Start, 1, now, move |cancel, _output| {
                tx.send(Arc::clone(&cancel)).unwrap();
                let _ = wait.recv_timeout(Duration::from_secs(3));
            }),
            WAIT
        );
        let signal = rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(c.request(s, Poll, 1, now, |_, _| {}), WAIT);
        assert_eq!(c.request(s, Cancel, 1, now, |_, _| {}), CANCELLED);
        assert!(signal.load(Ordering::Acquire));
        drop(done);
    }
}
