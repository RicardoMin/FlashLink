// SPDX-License-Identifier: GPL-3.0-only
//! Fragment only audio UDP packets that exceed the current QUIC DATAGRAM
//! budget. Each fragment is independently unreliable. Never delay other
//! packets for a missing fragment, including subsequent audio.
use crate::{UdpRoute, MAX_UDP_DATAGRAM};
use bytes::{Buf, BufMut, Bytes, BytesMut};
use std::time::{Duration, Instant};

// The receiving Moonlight AudioStream buffer accepts 1400 bytes, including
// RTP / FEC headers and encryption padding. The first fragment plus its
// header fits even the minimum budget admitted by the paired READY exchange.
const MAX_AUDIO: usize = 1400;
const PART: usize = 1024;
const TAG: u8 = 0x80 | UdpRoute::Audio as u8;
const HEADER: usize = 8;
const WINDOW: usize = 16;
const LIFETIME: Duration = Duration::from_millis(40);

pub(crate) struct Sender {
    enabled: bool,
    serial: u32,
    current: Option<Bytes>,
    tail: Option<Bytes>,
}

impl Sender {
    pub(crate) fn new(enabled: bool) -> Self {
        Self {
            enabled,
            serial: 0,
            current: None,
            tail: None,
        }
    }

    /// Called once on dequeue, never on a preempted retry. Keep a single
    /// logical audio queue item and let control traffic preempt either part.
    pub(crate) fn prepare(&mut self, packet: &Bytes, budget: Option<usize>) {
        self.current = None;
        self.tail = None;
        if !self.enabled || budget.is_none_or(|n| n >= packet.len() || n < PART + HEADER) {
            return;
        }
        let payload = &packet[1..];
        if payload.len() > MAX_AUDIO {
            return;
        }
        let encode = |index: u8, data: &[u8]| {
            let mut part = BytesMut::with_capacity(HEADER + data.len());
            part.put_u8(TAG);
            part.put_u32(self.serial);
            part.put_u16(payload.len() as u16);
            part.put_u8(index);
            part.put_slice(data);
            part.freeze()
        };
        self.current = Some(encode(0, &payload[..PART]));
        self.tail = Some(encode(1, &payload[PART..]));
        self.serial = self.serial.wrapping_add(1);
    }

    pub(crate) fn packet<'a>(&'a self, route: UdpRoute, original: &'a Bytes) -> &'a Bytes {
        match (route, &self.current) {
            (UdpRoute::Audio, Some(part)) => part,
            _ => original,
        }
    }

    pub(crate) fn advance(&mut self) -> bool {
        self.current = self.tail.take();
        self.current.is_some()
    }
}

struct Entry {
    serial: u32,
    started: Instant,
    // Keep the serial after completion or expiry to reject late duplicates.
    part: Option<Bytes>,
}

#[derive(Default)]
struct Window {
    latest: Option<u32>,
    entries: [Option<Entry>; WINDOW],
}

impl Window {
    fn accept(&mut self, packet: Bytes, now: Instant) -> Result<Option<Bytes>, ()> {
        if packet.len() <= HEADER {
            return Err(());
        }
        let mut head = &packet[1..];
        let serial = head.get_u32();
        let total = usize::from(head.get_u16());
        let index = head.get_u8();
        if !(PART + 1..=MAX_AUDIO).contains(&total)
            || index > 1
            || head.len() != if index == 0 { PART } else { total - PART }
        {
            return Err(());
        }

        // Compare modulo 2^32. Slots may be replaced only by newer packets.
        match self.latest {
            Some(latest) if serial.wrapping_sub(latest) as i32 <= 0 => {
                if latest.wrapping_sub(serial) >= WINDOW as u32 {
                    return Ok(None);
                }
            }
            _ => self.latest = Some(serial),
        }
        let slot = &mut self.entries[serial as usize % WINDOW];
        let Some(entry) = slot.as_mut().filter(|entry| entry.serial == serial) else {
            *slot = Some(Entry {
                serial,
                started: now,
                // Don't retain a potentially much larger Quinn receive buffer.
                part: Some(Bytes::copy_from_slice(&packet)),
            });
            return Ok(None);
        };
        let Some(previous) = entry.part.take() else {
            return Ok(None);
        };
        if now.duration_since(entry.started) >= LIFETIME {
            return Ok(None);
        }
        if previous == packet {
            entry.part = Some(previous);
            return Ok(None);
        }
        if previous[5..7] != packet[5..7] || previous[7] == index {
            return Err(());
        }
        let (first, last) = if index == 0 {
            (packet, previous)
        } else {
            (previous, packet)
        };
        let mut whole = BytesMut::with_capacity(total);
        whole.extend_from_slice(&first[HEADER..]);
        whole.extend_from_slice(&last[HEADER..]);
        Ok(Some(whole.freeze()))
    }
}

/// Decode both directions identically. A fragment cannot select another
/// destination, and the unextended ALPN never accepts a fragment tag.
pub(crate) struct Decoder(Option<Window>);

impl Decoder {
    pub(crate) fn new(enabled: bool) -> Self {
        Self(enabled.then(Window::default))
    }

    pub(crate) fn decode(&mut self, mut bytes: Bytes) -> Result<Option<(UdpRoute, Bytes)>, ()> {
        if bytes.len() < 2 || bytes.len() > MAX_UDP_DATAGRAM + 1 {
            return Err(());
        }
        if bytes[0] == TAG {
            let whole = self.0.as_mut().ok_or(())?.accept(bytes, Instant::now())?;
            Ok(whole.map(|payload| (UdpRoute::Audio, payload)))
        } else {
            let route = UdpRoute::from_wire(bytes.get_u8()).ok_or(())?;
            Ok(Some((route, bytes)))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BUDGET: usize = 1162;
    const AUDIO: UdpRoute = UdpRoute::Audio;

    fn audio(len: usize) -> Bytes {
        let mut bytes = vec![AUDIO as u8];
        bytes.extend((0..len).map(|i| (i ^ (i >> 8)) as u8));
        bytes.into()
    }

    fn split(id: u32) -> (Bytes, Bytes) {
        let mut sender = Sender::new(true);
        sender.serial = id;
        sender.prepare(&audio(1308), Some(BUDGET));
        (sender.current.unwrap(), sender.tail.unwrap())
    }

    #[test]
    fn legacy_and_small_packets_keep_original_wire_bytes() {
        let mut old = Sender::new(false);
        let mut new = Sender::new(true);
        for n in [24, BUDGET - 1, BUDGET, 1308, MAX_AUDIO, MAX_AUDIO + 1] {
            let packet = audio(n);
            old.prepare(&packet, Some(BUDGET));
            assert_eq!(old.packet(AUDIO, &packet), &packet);
            assert!(!old.advance());
            new.prepare(&packet, Some(BUDGET));
            if (BUDGET..=MAX_AUDIO).contains(&n) {
                let mut decoder = Decoder::new(true);
                let first = new.packet(AUDIO, &packet).clone();
                assert_eq!(first.len(), HEADER + PART);
                assert_eq!(Decoder::new(false).decode(first.clone()), Err(()));
                assert_eq!(decoder.decode(first), Ok(None));
                // Control can preempt without consuming the pending tail.
                assert_eq!(new.packet(UdpRoute::Control, &packet), &packet);
                assert!(new.advance());
                let last = new.packet(AUDIO, &packet).clone();
                assert_eq!(last.len(), HEADER + n - PART);
                assert_eq!(decoder.decode(last), Ok(Some((AUDIO, packet.slice(1..)))));
            } else {
                assert_eq!(new.packet(AUDIO, &packet), &packet);
            }
            assert!(!new.advance());
        }
    }

    #[test]
    fn loss_reordering_duplicates_wrap_and_expiry_are_independent() {
        let mut rx = Window::default();
        let now = Instant::now();
        let (lost, late) = split(u32::MAX);
        let (a, b) = split(0);
        assert_eq!(rx.accept(lost.clone(), now), Ok(None));
        assert_eq!(rx.accept(b.clone(), now), Ok(None));
        assert_eq!(rx.accept(b.clone(), now), Ok(None));
        assert_eq!(rx.accept(a.clone(), now), Ok(Some(audio(1308).slice(1..))));
        assert_eq!(rx.accept(a, now), Ok(None));
        assert_eq!(rx.accept(b, now), Ok(None));
        // A duplicate cannot restart the incomplete packet's lifetime.
        assert_eq!(rx.accept(lost.clone(), now + LIFETIME / 2), Ok(None));
        assert_eq!(rx.accept(late, now + LIFETIME), Ok(None));
        assert_eq!(rx.accept(lost, now + LIFETIME), Ok(None));
    }

    #[test]
    fn evicted_packets_cannot_displace_a_newer_incomplete_packet() {
        let mut rx = Window::default();
        let now = Instant::now();
        for serial in 0..=WINDOW as u32 {
            assert_eq!(rx.accept(split(serial).0, now), Ok(None));
        }
        assert_eq!(rx.accept(split(0).1, now), Ok(None));
        assert_eq!(rx.accept(split(0).0, now), Ok(None));
        assert_eq!(
            rx.accept(split(WINDOW as u32).1, now),
            Ok(Some(audio(1308).slice(1..)))
        );
    }

    #[test]
    fn malformed_or_conflicting_parts_never_form_a_udp_packet() {
        let mut rx = Decoder::new(true);
        let (a, b) = split(1);
        for n in 0..a.len() {
            assert_eq!(rx.decode(a.slice(..n)), Err(()));
        }
        for (pos, value) in [(0, 0x80), (0, 0x81), (5, 0xff), (5, 0), (7, 2)] {
            let mut bad = a.to_vec();
            bad[pos] = value;
            assert_eq!(rx.decode(bad.into()), Err(()));
        }
        assert_eq!(rx.decode(b.slice(..b.len() - 1)), Err(()));
        assert_eq!(rx.decode(a.clone()), Ok(None));
        let mut bad = a.to_vec();
        bad[HEADER] ^= 1;
        assert_eq!(rx.decode(bad.into()), Err(()));
        assert_eq!(rx.decode(b), Ok(None));
        // Both pieces are individually valid but the totals differ.
        let (a, b) = split(2);
        let mut bad = a.to_vec();
        bad[6] ^= 1;
        assert_eq!(rx.decode(bad.into()), Ok(None));
        assert_eq!(rx.decode(b), Err(()));
        let control = Bytes::from_static(&[1, 42]);
        assert_eq!(
            rx.decode(control.clone()),
            Ok(Some((UdpRoute::Control, control.slice(1..))))
        );
    }
}
