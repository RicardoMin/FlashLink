//! macOS CoreAudio playback policy integration shared with `flashlink-host-core`.
#[cfg(target_os = "macos")]
use crate::native::CoreAudioMixer;
#[cfg(target_os = "macos")]
use crate::service::Event;
#[cfg(target_os = "macos")]
use flashlink_host_core::audio_policy::PlaybackPolicy;
#[cfg(target_os = "macos")]
use flashlink_host_core::audio_wire::PlaybackTarget;
#[cfg(target_os = "macos")]
use flashlink_host_core::lan::Nearby;
#[cfg(target_os = "macos")]
use flashlink_host_core::management::Api;
#[cfg(target_os = "macos")]
use std::path::Path;
#[cfg(target_os = "macos")]
use std::sync::mpsc::Sender;
#[cfg(target_os = "macos")]
use std::time::{Duration, Instant};

#[cfg(target_os = "macos")]
pub struct Playback<'a> {
    nearby: &'a Nearby,
    api: &'a Api,
    ui: &'a Sender<Event>,
    policy: PlaybackPolicy<CoreAudioMixer>,
    error_reported: bool,
}

#[cfg(target_os = "macos")]
impl<'a> Playback<'a> {
    pub fn new(
        nearby: &'a Nearby,
        api: &'a Api,
        ui: &'a Sender<Event>,
        profile_dir: &Path,
    ) -> Self {
        let mut policy = PlaybackPolicy::new(CoreAudioMixer);
        if let Err(e) = policy.load_owned(profile_dir, |&id| id != 0) {
            let _ = ui.send(Event::Status(format!("无法读取待恢复的音频设备：{e}")));
        }
        Self {
            nearby,
            api,
            ui,
            policy,
            error_reported: false,
        }
    }

    fn update(&mut self, stopping: bool) {
        let now = Instant::now();
        let active_sessions = self.api.media_sessions().ok();
        let has_media = active_sessions
            .as_ref()
            .is_some_and(|sessions| !sessions.is_empty());
        let online_viewers = active_sessions.map(|sessions| {
            sessions
                .into_iter()
                .map(|s| (s.owner, s.started_by))
                .collect()
        });
        let mut online_once = Some(online_viewers);
        let result = self.nearby.apply_audio(
            now,
            stopping,
            || has_media,
            || online_once.take().flatten(),
            |target| match target {
                PlaybackTarget::Prepare => self.policy.confirm_silence(),
                PlaybackTarget::Session(session) => {
                    self.policy
                        .update_with_media(session, now, stopping, || has_media)
                }
            },
        );
        let result = self.policy.save_owned(&[]).and(result);
        if let Err(e) = &result {
            if !self.error_reported {
                let _ = self.ui.send(Event::Status(format!(
                    "无法设置 Mac 播放设备的音量或静音状态：{e}"
                )));
            }
        }
        self.error_reported = result.is_err() || self.policy.has_pending_retry();
    }

    pub fn poll(&mut self) {
        self.update(false);
    }

    pub fn poll_interval(&self) -> Duration {
        Duration::from_millis(if self.policy.controller_capture {
            150
        } else {
            650
        })
    }
}

#[cfg(target_os = "macos")]
impl Drop for Playback<'_> {
    fn drop(&mut self) {
        self.update(true);
    }
}
