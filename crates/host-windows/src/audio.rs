use crate::lan::audio_wire::{AudioOutput, AudioSession, DisconnectPolicy};
use std::{
    io,
    time::{Duration, Instant},
};

const RECONNECT_GRACE: Duration = Duration::from_secs(18);
const QUALITY_HANDOFF_GRACE: Duration = Duration::from_secs(35);
const DEVICE_RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// Some endpoints apply their master volume before the WASAPI loopback tap, so the
/// captured stream is scaled by the host slider. While the host must stay silent,
/// FlashLink pins such an endpoint to full scale and gives the slider back on release.
const FULL_SCALE: u8 = 100;

trait Mixer {
    type Endpoint: Eq;
    fn default_endpoint(&self) -> io::Result<Self::Endpoint>;
    fn muted(&self, endpoint: &Self::Endpoint) -> io::Result<bool>;
    fn volume(&self, endpoint: &Self::Endpoint) -> io::Result<u8>;
    fn set(&mut self, endpoint: &Self::Endpoint, volume: Option<u8>, muted: bool)
        -> io::Result<()>;
    /// Move only the slider, leaving the endpoint's mute state untouched.
    fn set_level(&mut self, endpoint: &Self::Endpoint, volume: u8) -> io::Result<()>;
}

type SampleKey = ([u8; 32], u64, Instant);

/// One endpoint FlashLink changed while the controller plays alone.
struct Silenced<E> {
    endpoint: E,
    /// The user's slider position before FlashLink pinned the endpoint to full scale.
    level: Option<u8>,
    /// Whether FlashLink muted an endpoint that was audible.
    muted: bool,
    retry_at: Option<Instant>,
}

struct PlaybackPolicy<M: Mixer> {
    mixer: M,
    // Remember only what FlashLink changed, so a release never overrides the user.
    silenced: Vec<Silenced<M::Endpoint>>,
    finished: Option<SampleKey>,
    finish_retry: Option<(SampleKey, Instant)>,
}

impl<M: Mixer> PlaybackPolicy<M> {
    fn new(mixer: M) -> Self {
        Self {
            mixer,
            silenced: Vec::new(),
            finished: None,
            finish_retry: None,
        }
    }

    #[cfg(test)]
    fn update(
        &mut self,
        session: Option<AudioSession>,
        now: Instant,
        stopping: bool,
    ) -> io::Result<()> {
        self.update_with_media(session, now, stopping, || false)
    }

    fn update_with_media(
        &mut self,
        session: Option<AudioSession>,
        now: Instant,
        stopping: bool,
        media_active: impl FnOnce() -> bool,
    ) -> io::Result<()> {
        if stopping {
            // The host is exiting. Try pending device operations one last time.
            self.finish_retry = None;
            for entry in &mut self.silenced {
                entry.retry_at = None;
            }
        }
        let Some(session) = session else {
            self.finish_retry = None;
            return self.release_except(None, now);
        };
        let key = (session.owner, session.id, session.last_seen);
        let grace = if session.handoff {
            QUALITY_HANDOFF_GRACE
        } else {
            RECONNECT_GRACE
        };
        if self.finished == Some(key) {
            return self.release_except(None, now);
        }
        if stopping
            || session.ended
            || (now.saturating_duration_since(session.last_seen) >= grace
                && (session.handoff || !media_active()))
        {
            // A new owner or quality restart may have inherited our temporary mute. Only
            // the latest authenticated session gets to choose the final speaker state.
            if self
                .finish_retry
                .is_some_and(|(failed, retry_at)| failed == key && now < retry_at)
            {
                return Ok(());
            }
            if let Err(error) = self.finish(session) {
                self.finish_retry = Some((key, now + DEVICE_RETRY_INTERVAL));
                return Err(error);
            }
            self.finished = Some(key);
            self.finish_retry = None;
            return self.release_except(None, now);
        }

        self.finished = None;
        self.finish_retry = None;
        if session.sample.output != AudioOutput::Controller {
            return self.release_except(None, now);
        }
        self.silence_default(now)
    }

    fn silence_default(&mut self, now: Instant) -> io::Result<()> {
        let current = self.mixer.default_endpoint()?;
        let was_muted = self.mixer.muted(&current)?;
        // Muting does not attenuate a loopback capture, but a low host slider does on
        // endpoints that apply their master volume before the tap. Pin it while the host
        // is silent so the controller hears the unscaled mix, and remember the slider.
        let level = self.mixer.volume(&current)?;
        let pin = (level != FULL_SCALE).then_some(FULL_SCALE);
        if !was_muted || pin.is_some() {
            self.mixer.set(&current, pin, true)?;
        }
        let cleanup = self.release_except(Some(&current), now);
        if !was_muted || pin.is_some() {
            match self
                .silenced
                .iter()
                .position(|entry| entry.endpoint == current)
            {
                Some(index) => {
                    // Keep the slider recorded before this session, but remember that a
                    // mute applied now is ours and has to be undone on release.
                    let entry = &mut self.silenced[index];
                    entry.muted |= !was_muted;
                    if entry.level.is_none() {
                        entry.level = pin.map(|_| level);
                    }
                    entry.retry_at = None;
                }
                None => self.silenced.push(Silenced {
                    endpoint: current,
                    level: pin.map(|_| level),
                    muted: !was_muted,
                    retry_at: None,
                }),
            }
        }
        cleanup
    }

    fn confirm_silence(&mut self, now: Instant) -> io::Result<()> {
        self.silence_default(now)?;
        let current = self.mixer.default_endpoint()?;
        if self.mixer.muted(&current)? {
            Ok(())
        } else {
            Err(io::Error::other("default playback endpoint is not muted"))
        }
    }

    fn finish(&mut self, session: AudioSession) -> io::Result<()> {
        let current = self.mixer.default_endpoint()?;
        let sample = session.sample;
        // A pinned endpoint has to give the slider back before the end policy applies,
        // unless that policy writes a level of its own.
        let pinned = self
            .silenced
            .iter()
            .find(|entry| entry.endpoint == current)
            .and_then(|entry| entry.level);
        let (level, muted) = match sample.disconnect {
            DisconnectPolicy::Mute => (pinned, true),
            DisconnectPolicy::Sync => (Some(sample.volume), sample.muted || sample.volume == 0),
        };
        self.mixer.set(&current, level, muted)?;
        // The end policy replaces our temporary mute on this endpoint in one operation.
        self.silenced.retain(|entry| entry.endpoint != current);
        Ok(())
    }

    fn release_except(&mut self, keep: Option<&M::Endpoint>, now: Instant) -> io::Result<()> {
        let mut failure = None;
        self.silenced.retain_mut(|entry| {
            if Some(&entry.endpoint) == keep {
                entry.retry_at = None;
                return true;
            }
            if entry.retry_at.is_some_and(|deadline| now < deadline) {
                return true;
            }
            // Undo only our own changes: a mute the user had already set stays.
            let released = if entry.muted {
                self.mixer.set(&entry.endpoint, entry.level, false)
            } else if let Some(level) = entry.level {
                self.mixer.set_level(&entry.endpoint, level)
            } else {
                Ok(())
            };
            match released {
                Ok(()) => false,
                Err(error) => {
                    failure = Some(error);
                    entry.retry_at = Some(now + DEVICE_RETRY_INTERVAL);
                    true
                }
            }
        });
        failure.map_or(Ok(()), Err)
    }
}

#[cfg(windows)]
mod windows {
    use super::*;
    use crate::{lan::Nearby, service::Event};
    use std::{ffi::c_void, ptr, slice, sync::mpsc::Sender};

    extern "C" {
        fn flashlink_audio_default(id: *mut *mut u16, length: *mut usize) -> i32;
        fn flashlink_audio_get_mute(id: *const u16, muted: *mut i32) -> i32;
        fn flashlink_audio_get_volume(id: *const u16, percent: *mut i32) -> i32;
        fn flashlink_audio_set(id: *const u16, percent: i32, muted: i32) -> i32;
        fn flashlink_audio_set_level(id: *const u16, percent: i32) -> i32;
        fn flashlink_media_active(engine_pid: u32, audio_port: u16) -> i32;
        fn flashlink_media_idle(engine_pid: u32, audio_port: u16) -> i32;
    }

    fn checked(hr: i32) -> io::Result<()> {
        if hr >= 0 {
            Ok(())
        } else {
            Err(io::Error::other(format!(
                "Core Audio HRESULT 0x{:08X}",
                hr as u32
            )))
        }
    }

    struct CoreAudio;
    impl Mixer for CoreAudio {
        type Endpoint = Vec<u16>;
        fn default_endpoint(&self) -> io::Result<Self::Endpoint> {
            let mut id = ptr::null_mut();
            let mut len = 0;
            unsafe {
                checked(flashlink_audio_default(&mut id, &mut len))?;
                let owned = slice::from_raw_parts(id, len).to_vec();
                windows_sys::Win32::System::Com::CoTaskMemFree(id.cast::<c_void>());
                Ok(owned)
            }
        }
        fn muted(&self, endpoint: &Self::Endpoint) -> io::Result<bool> {
            let mut muted = 0;
            checked(unsafe { flashlink_audio_get_mute(endpoint.as_ptr(), &mut muted) })?;
            Ok(muted != 0)
        }
        fn volume(&self, endpoint: &Self::Endpoint) -> io::Result<u8> {
            let mut percent = 0;
            checked(unsafe { flashlink_audio_get_volume(endpoint.as_ptr(), &mut percent) })?;
            Ok(percent.clamp(0, 100) as u8)
        }
        fn set_level(&mut self, endpoint: &Self::Endpoint, volume: u8) -> io::Result<()> {
            checked(unsafe { flashlink_audio_set_level(endpoint.as_ptr(), i32::from(volume)) })
        }
        fn set(
            &mut self,
            endpoint: &Self::Endpoint,
            volume: Option<u8>,
            muted: bool,
        ) -> io::Result<()> {
            checked(unsafe {
                flashlink_audio_set(
                    endpoint.as_ptr(),
                    volume.map_or(-1, i32::from),
                    i32::from(muted),
                )
            })
        }
    }

    pub struct Playback<'a> {
        nearby: &'a Nearby,
        api: &'a crate::management::Api,
        engine_pid: u32,
        audio_port: u16,
        ui: &'a Sender<Event>,
        policy: PlaybackPolicy<CoreAudio>,
        error_reported: bool,
    }

    impl<'a> Playback<'a> {
        pub fn new(
            nearby: &'a Nearby,
            api: &'a crate::management::Api,
            ui: &'a Sender<Event>,
            engine_pid: u32,
            base: u16,
        ) -> Self {
            Self {
                nearby,
                api,
                engine_pid,
                audio_port: base + 11,
                ui,
                policy: PlaybackPolicy::new(CoreAudio),
                error_reported: false,
            }
        }

        fn update(&mut self, stopping: bool) {
            use crate::lan::audio_wire::PlaybackTarget;
            let now = Instant::now();
            let pid = self.engine_pid;
            let port = self.audio_port;
            let snapshot = std::cell::OnceCell::new();
            let media_active =
                || *snapshot.get_or_init(|| unsafe { flashlink_media_active(pid, port) != 0 });
            let result = self.nearby.apply_audio(
                now,
                stopping,
                media_active,
                || {
                    self.api.media_sessions().ok().map(|sessions| {
                        sessions
                            .into_iter()
                            .map(|s| (s.owner, s.started_by))
                            .collect()
                    })
                },
                |target| match target {
                    PlaybackTarget::Prepare => self.policy.confirm_silence(now),
                    PlaybackTarget::Session(session) => {
                        self.policy
                            .update_with_media(session, now, stopping, media_active)
                    }
                },
            );
            if let Err(e) = &result {
                if !self.error_reported {
                    let _ = self.ui.send(Event::Status(format!(
                        "无法设置电脑播放设备的音量或静音状态：{e}"
                    )));
                }
            }
            // A skipped retry has no new error, but the previous failure is still pending.
            self.error_reported = result.is_err()
                || self.policy.finish_retry.is_some()
                || self
                    .policy
                    .silenced
                    .iter()
                    .any(|entry| entry.retry_at.is_some());
        }

        pub fn poll(&mut self) {
            self.update(false);
        }

        pub fn media_idle(&self) -> bool {
            unsafe { flashlink_media_idle(self.engine_pid, self.audio_port) != 0 }
        }
    }

    impl Drop for Playback<'_> {
        fn drop(&mut self) {
            self.update(true);
        }
    }

    #[test]
    fn media_socket_must_belong_to_the_current_engine() {
        let socket = std::net::UdpSocket::bind(("127.0.0.1", 0)).unwrap();
        let port = socket.local_addr().unwrap().port();
        let pid = std::process::id();
        unsafe {
            assert_ne!(flashlink_media_active(pid, port), 0);
            assert_eq!(flashlink_media_active(0, port), 0);
            drop(socket);
            assert_eq!(flashlink_media_active(pid, port), 0);
        }
    }
}

#[cfg(windows)]
pub use windows::Playback;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lan::audio_wire::AudioSample;

    struct Speakers {
        default: usize,
        outputs: [(u8, bool); 2],
        writes: Vec<(usize, Option<u8>, bool)>,
        unavailable: bool,
        missing_endpoint: Option<usize>,
    }

    impl Mixer for Speakers {
        type Endpoint = usize;
        fn default_endpoint(&self) -> io::Result<usize> {
            if self.unavailable {
                Err(io::Error::other("unplugged"))
            } else {
                Ok(self.default)
            }
        }
        fn muted(&self, id: &usize) -> io::Result<bool> {
            Ok(self.outputs[*id].1)
        }
        fn volume(&self, id: &usize) -> io::Result<u8> {
            Ok(self.outputs[*id].0)
        }
        fn set_level(&mut self, id: &usize, level: u8) -> io::Result<()> {
            self.writes.push((*id, Some(level), self.outputs[*id].1));
            if self.missing_endpoint == Some(*id) {
                return Err(io::Error::other("endpoint unplugged"));
            }
            self.outputs[*id].0 = level;
            Ok(())
        }
        fn set(&mut self, id: &usize, level: Option<u8>, muted: bool) -> io::Result<()> {
            self.writes.push((*id, level, muted));
            if self.missing_endpoint == Some(*id) {
                return Err(io::Error::other("endpoint unplugged"));
            }
            if let Some(level) = level {
                self.outputs[*id].0 = level;
            }
            self.outputs[*id].1 = muted;
            Ok(())
        }
    }

    fn setup(now: Instant) -> (PlaybackPolicy<Speakers>, AudioSession) {
        let mixer = Speakers {
            default: 0,
            outputs: [(75, false), (42, false)],
            writes: vec![],
            unavailable: false,
            missing_endpoint: None,
        };
        let session = AudioSession {
            owner: [1; 32],
            id: 1,
            last_seen: now,
            ended: false,
            handoff: false,
            sample: AudioSample {
                output: AudioOutput::Controller,
                disconnect: DisconnectPolicy::Sync,
                volume: 33,
                muted: false,
            },
        };
        (PlaybackPolicy::new(mixer), session)
    }

    #[test]
    fn route_changes_release_only_mutes_created_by_flashlink() {
        let now = Instant::now();
        let (mut policy, mut session) = setup(now);
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        policy.mixer.default = 1;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs, [(75, false), (FULL_SCALE, true)]);
        session.sample.output = AudioOutput::Both;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[1], (42, false));
        policy.mixer.outputs[1].1 = true;
        session.sample.output = AudioOutput::Controller;
        policy.update(Some(session), now, false).unwrap();
        session.sample.output = AudioOutput::Host;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[1], (42, true));
        policy.update(None, now, false).unwrap();
        assert_eq!(policy.mixer.outputs[1], (42, true));
    }

    #[test]
    fn exiting_applies_last_volume_or_mute_without_an_intermediate_unmute() {
        let now = Instant::now();
        for (disconnect, volume, muted, output) in [
            (DisconnectPolicy::Mute, 33, false, (75, true)),
            (DisconnectPolicy::Sync, 33, false, (33, false)),
            (DisconnectPolicy::Sync, 33, true, (33, true)),
            (DisconnectPolicy::Sync, 0, false, (0, true)),
        ] {
            let (mut policy, mut session) = setup(now);
            policy.update(Some(session), now, false).unwrap();
            session.sample.disconnect = disconnect;
            session.sample.volume = volume;
            session.sample.muted = muted;
            session.ended = true;
            policy.update(Some(session), now, false).unwrap();
            assert_eq!(policy.mixer.outputs[0], output);
            assert_eq!(policy.mixer.writes.len(), 2);
            // A repeat or normal application shutdown must not override manual changes.
            policy.mixer.outputs[0] = (80, false);
            policy.update(Some(session), now, true).unwrap();
            assert_eq!(policy.mixer.outputs[0], (80, false));
        }
    }

    #[test]
    fn reconnect_and_quality_change_keep_the_live_route_until_their_deadlines() {
        let now = Instant::now();
        for (handoff, grace) in [(false, RECONNECT_GRACE), (true, QUALITY_HANDOFF_GRACE)] {
            let (mut policy, mut session) = setup(now);
            session.handoff = handoff;
            policy.update(Some(session), now, false).unwrap();
            policy
                .update(Some(session), now + grace - Duration::from_secs(1), false)
                .unwrap();
            assert_eq!(policy.mixer.writes.len(), 1);
            policy.update(Some(session), now + grace, false).unwrap();
            assert_eq!(policy.mixer.outputs[0], (33, false));
            session.id += 1;
            session.last_seen = now + grace;
            session.handoff = false;
            policy.update(Some(session), now + grace, false).unwrap();
            assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
            policy.update(None, now + grace, false).unwrap();
            assert_eq!(policy.mixer.outputs[0], (33, false));
        }
    }

    #[test]
    fn a_stalled_heartbeat_does_not_end_an_active_media_stream() {
        let now = Instant::now();
        let (mut policy, session) = setup(now);
        policy
            .update_with_media(Some(session), now, false, || panic!("fresh heartbeat"))
            .unwrap();
        let later = now + RECONNECT_GRACE + Duration::from_secs(60);
        policy
            .update_with_media(Some(session), later, false, || true)
            .unwrap();
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        assert_eq!(policy.mixer.writes.len(), 1);
        policy
            .update_with_media(Some(session), later, false, || false)
            .unwrap();
        assert_eq!(policy.mixer.outputs[0], (33, false));
        policy
            .update_with_media(Some(session), later, false, || panic!("already finished"))
            .unwrap();
        assert_eq!(policy.mixer.writes.len(), 2);
    }

    #[test]
    fn cancelled_prepare_releases_only_its_mute_and_never_replays_an_old_finish() {
        let now = Instant::now();
        let (mut policy, mut session) = setup(now);
        session.ended = true;
        policy.update(Some(session), now, false).unwrap();
        policy.mixer.outputs[0] = (60, false);
        policy.silence_default(now).unwrap();
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        policy.update(None, now, false).unwrap();
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (60, false));
    }

    #[test]
    fn disconnect_policy_survives_a_long_outage_without_retrying_every_poll() {
        for (choice, expected) in [
            (DisconnectPolicy::Mute, (42, true)),
            (DisconnectPolicy::Sync, (33, false)),
        ] {
            let start = Instant::now();
            let (mut policy, mut session) = setup(start);
            session.sample.disconnect = choice;
            session.ended = true;
            policy.mixer.default = 1;
            policy.mixer.missing_endpoint = Some(1);
            assert!(policy.update(Some(session), start, false).is_err());
            let later = start + Duration::from_secs(30);
            assert!(policy.update(Some(session), later, false).is_err());
            policy.mixer.missing_endpoint = None;
            policy
                .update(Some(session), later + Duration::from_millis(650), false)
                .unwrap();
            assert_eq!(policy.mixer.writes.len(), 2);
            policy
                .update(Some(session), later + DEVICE_RETRY_INTERVAL, false)
                .unwrap();
            assert_eq!(policy.mixer.outputs[1], expected);
            policy.mixer.outputs[1] = (90, false);
            policy
                .update(Some(session), later + Duration::from_secs(40), false)
                .unwrap();
            assert_eq!(policy.mixer.outputs[1], (90, false));
        }
    }

    #[test]
    fn a_new_live_session_supersedes_an_unapplied_final_volume() {
        let start = Instant::now();
        let (mut policy, mut session) = setup(start);
        session.ended = true;
        policy.mixer.unavailable = true;
        assert!(policy.update(Some(session), start, false).is_err());
        policy.mixer.unavailable = false;
        session.id += 1;
        session.ended = false;
        session.sample.output = AudioOutput::Both;
        let later = start + Duration::from_secs(30);
        session.last_seen = later;
        policy.update(Some(session), later, false).unwrap();
        assert!(policy.mixer.writes.is_empty());
        session.ended = true;
        session.sample.volume = 65;
        policy.update(Some(session), later, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (65, false));
    }

    #[test]
    fn unplugged_speaker_releases_its_temporary_mute_when_it_returns() {
        let start = Instant::now();
        let (mut policy, mut session) = setup(start);
        policy.update(Some(session), start, false).unwrap();
        policy.mixer.default = 1;
        policy.mixer.missing_endpoint = Some(0);
        assert!(policy.update(Some(session), start, false).is_err());
        session.ended = true;
        session.sample.disconnect = DisconnectPolicy::Mute;
        let later = start + Duration::from_secs(30);
        assert!(policy.update(Some(session), later, false).is_err());
        let writes = policy.mixer.writes.len();
        policy.mixer.missing_endpoint = None;
        policy
            .update(Some(session), later + Duration::from_millis(650), false)
            .unwrap();
        assert_eq!(policy.mixer.writes.len(), writes);
        policy
            .update(Some(session), later + DEVICE_RETRY_INTERVAL, false)
            .unwrap();
        assert_eq!(policy.mixer.outputs, [(75, false), (42, true)]);
    }

    #[test]
    fn final_state_retries_device_switch_and_graceful_host_exit() {
        let now = Instant::now();
        let (mut policy, mut session) = setup(now);
        session.sample.output = AudioOutput::Host;
        policy.update(Some(session), now, false).unwrap();
        assert!(policy.mixer.writes.is_empty());
        session.ended = true;
        policy.mixer.unavailable = true;
        assert!(policy.update(Some(session), now, false).is_err());
        policy.mixer.unavailable = false;
        policy.mixer.default = 1;
        policy
            .update(Some(session), now + DEVICE_RETRY_INTERVAL, false)
            .unwrap();
        assert_eq!(policy.mixer.outputs, [(75, false), (33, false)]);

        session.id += 1;
        session.ended = false;
        session.sample.disconnect = DisconnectPolicy::Mute;
        policy.update(Some(session), now, true).unwrap();
        assert_eq!(policy.mixer.outputs[1], (33, true));
    }

    #[test]
    fn controller_only_pins_the_slider_so_a_loopback_tap_cannot_scale_the_stream() {
        let now = Instant::now();
        let (mut policy, mut session) = setup(now);
        policy.update(Some(session), now, false).unwrap();
        // An endpoint that applies its master volume before the loopback tap would
        // otherwise scale the captured stream by the host slider.
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        session.sample.output = AudioOutput::Both;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (75, false));
    }

    #[test]
    fn a_default_device_change_pins_the_new_endpoint_and_restores_the_old_slider() {
        let now = Instant::now();
        let (mut policy, session) = setup(now);
        policy.update(Some(session), now, false).unwrap();
        policy.mixer.default = 1;
        policy.update(Some(session), now, false).unwrap();
        // Both endpoints capture at full scale, so switching the default device
        // (privacy mode) cannot change the level the controller hears.
        assert_eq!(policy.mixer.outputs, [(75, false), (FULL_SCALE, true)]);
        policy.update(None, now, false).unwrap();
        assert_eq!(policy.mixer.outputs, [(75, false), (42, false)]);
    }

    #[test]
    fn a_user_muted_endpoint_keeps_its_mute_while_flashlink_pins_the_slider() {
        let now = Instant::now();
        let (mut policy, mut session) = setup(now);
        policy.mixer.outputs[0].1 = true;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        session.sample.output = AudioOutput::Host;
        policy.update(Some(session), now, false).unwrap();
        // Only the slider FlashLink moved comes back; the user's own mute stays.
        assert_eq!(policy.mixer.outputs[0], (75, true));
    }

    #[test]
    fn a_later_mute_of_a_tracked_endpoint_is_still_released() {
        let now = Instant::now();
        let (mut policy, mut session) = setup(now);
        policy.mixer.outputs[0].1 = true;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        // Something unmuted the endpoint again, so FlashLink mutes it a second time.
        policy.mixer.outputs[0].1 = false;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        session.sample.output = AudioOutput::Host;
        policy.update(Some(session), now, false).unwrap();
        // That second mute is ours too, so the release has to undo it.
        assert_eq!(policy.mixer.outputs[0], (75, false));
    }

    #[test]
    fn an_endpoint_already_at_full_scale_is_only_muted() {
        let now = Instant::now();
        let (mut policy, session) = setup(now);
        policy.mixer.outputs[0].0 = FULL_SCALE;
        policy.update(Some(session), now, false).unwrap();
        assert_eq!(policy.mixer.outputs[0], (FULL_SCALE, true));
        assert_eq!(policy.mixer.writes, vec![(0, None, true)]);
    }

    #[test]
    fn a_mute_policy_disconnect_returns_the_pinned_slider() {
        let now = Instant::now();
        let (mut policy, mut session) = setup(now);
        policy.update(Some(session), now, false).unwrap();
        session.ended = true;
        session.sample.disconnect = DisconnectPolicy::Mute;
        policy.update(Some(session), now, false).unwrap();
        // "Keep the computer silent" still keeps the user's slider position.
        assert_eq!(policy.mixer.outputs[0], (75, true));
    }
}
