//! Advertise a private-LAN hint for Bonjour clients. The existing nonce-bearing
//! UDP query remains the only way to obtain a candidate computer for pairing.
use crate::lan::DISCOVERY_PORT;
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::c_void,
    net::Ipv4Addr,
    ptr::NonNull,
    sync::{Arc, Mutex},
    thread,
    time::Duration,
};

unsafe extern "C" {
    fn flashlink_lan_profiles(
        context: *mut c_void,
        visit: unsafe extern "C" fn(*mut c_void, u32, *const [u8; 16], u32, bool),
    ) -> bool;
    fn flashlink_bonjour_start(index: u32, address: u32, port: u16, nonce: u64) -> *mut c_void;
    fn flashlink_bonjour_failed(record: *const c_void) -> bool;
    fn flashlink_bonjour_stop(record: *mut c_void);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct Interface {
    index: u32,
    network: [u8; 16],
    address: Ipv4Addr,
}

// Only a single, unambiguous private profile per interface may publish. Select
// one address deterministically if the adapter has several IPv4 addresses.
fn eligible(profiles: Vec<(Interface, bool)>) -> BTreeSet<Interface> {
    let mut selected = BTreeMap::<u32, Option<Interface>>::new();
    for (nic, private) in profiles {
        if nic.index == 0 || !nic.address.is_private() {
            continue;
        }
        let entry = selected.entry(nic.index).or_insert(Some(nic));
        if let Some(current) = entry {
            if !private || current.network != nic.network {
                *entry = None;
            } else {
                current.address = current.address.min(nic.address);
            }
        }
    }
    selected.into_values().flatten().collect()
}

fn snapshot() -> BTreeSet<Interface> {
    unsafe extern "C" fn visit(
        context: *mut c_void,
        index: u32,
        network: *const [u8; 16],
        address: u32,
        private: bool,
    ) {
        // The C++ visitor is synchronous and the GUID only lives for this call.
        let rows = unsafe { &mut *context.cast::<Vec<(Interface, bool)>>() };
        rows.push((
            Interface {
                index,
                network: unsafe { *network },
                address: Ipv4Addr::from(address.to_ne_bytes()),
            },
            private,
        ));
    }
    let mut rows = Vec::new();
    if unsafe { flashlink_lan_profiles(std::ptr::from_mut(&mut rows).cast(), visit) } {
        eligible(rows)
    } else {
        // Never keep advertising based on a stale or partial snapshot.
        BTreeSet::new()
    }
}

struct Record(NonNull<c_void>);

// The native owner can be released on either thread. Completion callbacks
// hold independent references and synchronize state changes atomically.
unsafe impl Send for Record {}

impl Record {
    fn start(nic: Interface) -> Option<Self> {
        let nonce = getrandom::u64().ok()?;
        let address = u32::from_ne_bytes(nic.address.octets());
        NonNull::new(unsafe { flashlink_bonjour_start(nic.index, address, DISCOVERY_PORT, nonce) })
            .map(Self)
    }
}

impl Drop for Record {
    fn drop(&mut self) {
        unsafe { flashlink_bonjour_stop(self.0.as_ptr()) };
    }
}

fn reconcile<T>(
    records: &mut BTreeMap<Interface, T>,
    wanted: BTreeSet<Interface>,
    failed: impl Fn(&T) -> bool,
    start: impl Fn(Interface) -> Option<T>,
) {
    records.retain(|key, record| wanted.contains(key) && !failed(record));
    for nic in wanted {
        if let std::collections::btree_map::Entry::Vacant(slot) = records.entry(nic) {
            if let Some(record) = start(nic) {
                slot.insert(record);
            }
        }
    }
}

#[must_use]
pub(crate) struct Publisher(Arc<Mutex<BTreeMap<Interface, Record>>>);

pub(crate) fn publish() -> Publisher {
    let owner = Publisher(Arc::default());
    let weak = Arc::downgrade(&owner.0);
    // Do not run COM on the engine loop or hold any registration alive while
    // waiting for it. Stopping the host also invalidates an in-flight snapshot.
    let _ = thread::Builder::new()
        .name("FlashLink Bonjour".into())
        .spawn(move || {
            while weak.strong_count() > 0 {
                let wanted = snapshot();
                {
                    let Some(owner) = weak.upgrade() else { break };
                    let Ok(mut records) = owner.lock() else { break };
                    reconcile(
                        &mut records,
                        wanted,
                        |record| unsafe { flashlink_bonjour_failed(record.0.as_ptr()) },
                        Record::start,
                    );
                }
                thread::sleep(Duration::from_secs(2));
            }
        });
    owner
}

#[cfg(test)]
mod tests {
    use super::*;

    fn nic(index: u32, network: u8, address: &str) -> Interface {
        Interface {
            index,
            network: [network; 16],
            address: address.parse().unwrap(),
        }
    }

    #[test]
    fn never_advertise_on_unknown_public_or_ambiguous_networks() {
        let wifi = nic(10, 1, "192.168.1.3");
        let ethernet = nic(3, 2, "10.0.0.5");
        let profiles = vec![
            (wifi, true),
            (nic(10, 1, "192.168.1.13"), true),
            (ethernet, true),
            (nic(0, 2, "172.16.0.12"), true),
            (nic(4, 3, "169.254.0.3"), true),
            (nic(5, 4, "203.0.113.7"), true),
            (nic(6, 5, "172.18.0.13"), false),
        ];
        assert_eq!(eligible(profiles), BTreeSet::from([wifi, ethernet]));
        assert!(eligible(vec![(wifi, false), (wifi, true)]).is_empty());
        assert!(eligible(vec![(wifi, true), (wifi, false)]).is_empty());
        let ambiguous = nic(10, 2, "192.168.1.3");
        assert!(eligible(vec![(wifi, true), (ambiguous, true)]).is_empty());
    }

    #[test]
    fn changing_networks_withdraws_stale_records_and_retries_failed_registrations() {
        let wifi = nic(10, 1, "192.168.1.3");
        let changed = nic(10, 2, "192.168.1.3");
        let moved = nic(10, 2, "192.168.1.4");
        let mut records = BTreeMap::new();
        let sync = |records: &mut BTreeMap<Interface, i32>, list: &[Interface], result| {
            reconcile(
                records,
                list.iter().copied().collect(),
                |v| *v < 0,
                |_| result,
            );
        };
        sync(&mut records, &[wifi], None);
        assert!(records.is_empty());
        sync(&mut records, &[wifi], Some(-1));
        sync(&mut records, &[wifi], Some(1));
        sync(&mut records, &[wifi], Some(2));
        assert_eq!(records, BTreeMap::from([(wifi, 1)]));
        sync(&mut records, &[changed], Some(3));
        assert_eq!(records, BTreeMap::from([(changed, 3)]));
        sync(&mut records, &[moved], Some(4));
        assert_eq!(records, BTreeMap::from([(moved, 4)]));
        sync(&mut records, &[], Some(5));
        assert!(records.is_empty());
    }
}
