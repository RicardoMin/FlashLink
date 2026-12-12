//! Inspect local binds without opening connections or sending discovery packets.
use flashlink_host_core::{lan::DISCOVERY_PORT, ui_protocol::LanStatus};
use std::mem::{offset_of, size_of};
use windows_sys::Win32::{
    Foundation::ERROR_INSUFFICIENT_BUFFER,
    NetworkManagement::IpHelper::*,
    Networking::WinSock::{AF_INET, AF_INET6},
};

struct Endpoint {
    pid: u32,
    port: u16,
}

// OWNER_PID tables consist of a DWORD count followed by aligned rows.
// Read the named fields by offset instead of casting a flexible
// array to a slice. The table can grow between calls.
#[derive(Clone, Copy)]
enum Table {
    Tcp4,
    Tcp6,
    Udp4,
}

fn endpoints(table: Table) -> Option<Vec<Endpoint>> {
    let mut data = vec![0u32; 1024];
    for _ in 0..3 {
        let mut bytes = std::mem::size_of_val(data.as_slice()) as u32;
        let ptr = data.as_mut_ptr().cast();
        // SAFETY: the aligned, writable buffer contains exactly 'bytes' bytes.
        let code = unsafe {
            match table {
                Table::Udp4 => {
                    GetExtendedUdpTable(ptr, &mut bytes, 0, AF_INET as u32, UDP_TABLE_OWNER_PID, 0)
                }
                Table::Tcp4 | Table::Tcp6 => {
                    let family = if matches!(table, Table::Tcp6) {
                        AF_INET6
                    } else {
                        AF_INET
                    };
                    GetExtendedTcpTable(
                        ptr,
                        &mut bytes,
                        0,
                        family as u32,
                        TCP_TABLE_OWNER_PID_LISTENER,
                        0,
                    )
                }
            }
        };
        if code == ERROR_INSUFFICIENT_BUFFER {
            data.resize((bytes as usize).div_ceil(4), 0);
            continue;
        }
        if code != 0 {
            return None;
        }
        macro_rules! read_table {
            ($table:ty, $row:ty, $addr:ident, $words:expr) => {{
                let start = offset_of!($table, table) / 4;
                let addr = offset_of!($row, $addr) / 4;
                let stride = size_of::<$row>() / 4;
                let rows = data
                    .get(start..)?
                    .get(..(data[0] as usize).checked_mul(stride)?)?;
                rows.chunks_exact(stride)
                    // FlashLink binds to 0.0.0.0 or dual-stack [::]. A loopback
                    // control socket must never count as a LAN listener.
                    .filter(|row| row[addr..addr + $words].iter().all(|v| *v == 0))
                    .map(|row| Endpoint {
                        pid: row[offset_of!($row, dwOwningPid) / 4],
                        port: u16::from_be(row[offset_of!($row, dwLocalPort) / 4] as u16),
                    })
                    .collect()
            }};
        }
        return Some(match table {
            Table::Tcp4 => {
                read_table!(MIB_TCPTABLE_OWNER_PID, MIB_TCPROW_OWNER_PID, dwLocalAddr, 1)
            }
            Table::Tcp6 => read_table!(
                MIB_TCP6TABLE_OWNER_PID,
                MIB_TCP6ROW_OWNER_PID,
                ucLocalAddr,
                4
            ),
            Table::Udp4 => {
                read_table!(MIB_UDPTABLE_OWNER_PID, MIB_UDPROW_OWNER_PID, dwLocalAddr, 1)
            }
        });
    }
    None
}

fn owns(table: &[Endpoint], pid: u32, port: u16) -> bool {
    table.iter().any(|row| row.pid == pid && row.port == port)
}

pub(super) fn check(status: &mut LanStatus, base: u16, engine_pid: u32) {
    let host = std::process::id();
    status.base = Some(base);
    status.discovery = endpoints(Table::Udp4).map(|udp| owns(&udp, host, DISCOVERY_PORT));
    let v4 = endpoints(Table::Tcp4);
    let v6 = endpoints(Table::Tcp6);
    let complete = v4.is_some() && v6.is_some();
    let known = |ok| if ok || complete { Some(ok) } else { None };
    let tcp: Vec<_> = v4.into_iter().chain(v6).flatten().collect();
    status.approval = known(owns(&tcp, host, base - 8));
    // The media UDP sockets are only needed during a streaming session.
    status.stream = known(
        [base - 5, base, base + 21]
            .iter()
            .all(|p| owns(&tcp, engine_pid, *p)),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_lan_listeners_owned_by_the_expected_process_count() {
        let tcp = std::net::TcpListener::bind(("0.0.0.0", 0)).unwrap();
        let local = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let udp = std::net::UdpSocket::bind(("0.0.0.0", 0)).unwrap();
        let pid = std::process::id();
        let table = endpoints(Table::Tcp4).unwrap();
        let port = tcp.local_addr().unwrap().port();
        assert!(owns(&table, pid, port));
        assert!(!owns(&table, 0, port));
        assert!(!owns(&table, pid, local.local_addr().unwrap().port()));
        assert!(owns(
            &endpoints(Table::Udp4).unwrap(),
            pid,
            udp.local_addr().unwrap().port()
        ));
        if let Ok(listener) = std::net::TcpListener::bind(("::", 0)) {
            assert!(owns(
                &endpoints(Table::Tcp6).unwrap(),
                pid,
                listener.local_addr().unwrap().port()
            ));
        }
    }
}
