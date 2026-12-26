# SPDX-License-Identifier: GPL-3.0-only
"""Exercise a debug APK against a local Rust QUIC fixture on a disposable Android emulator.

Run from the repo root after building the debug app, coordinator and quic_probe example.
Use --ice for signed QUIC with native ICE or --turn TEST_TURN_SERVER LOCAL_PRIVATE_IPV4
for forced personal TURN. Without either flag, exercise a fixed QUIC UDP endpoint.
Use --auto-route to select the saved automatic policy and test migration of old
preferences. Add --pair-code for cancellation, code rotation, pinned consent and
a new paired room. --surround 1308, 1320 or 1400 checks 7.1 audio fragments.
With --expect-upgrade, an older host or coordinator must fail before an offer.
Use --mixed-turn TEST_TURN_SERVER LOCAL_PRIVATE_IPV4 for optional TURN recovery,
including direct success, silent checks, interrupted tunnels and degraded video.
--check-live verifies persistent heartbeats on API 29+.
"""
import argparse
import base64
from contextlib import contextmanager, ExitStack
import hashlib
import importlib.util
from pathlib import Path
import queue
import re
import secrets
import select
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time

from test_quic_signer import installed_probe

PACKAGE = "dev.flashlink.test.quictunnel"
RUNNER = "com.limelight.FlashLinkQuicTunnelTest"


@contextmanager
def process(argv, stderr=None, *, env=None):
    with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=stderr, text=True, env=env) as child:
        lines = queue.Queue()

        def read():
            for line in child.stdout:
                lines.put(line.strip())
            lines.put(None)

        threading.Thread(target=read, daemon=True).start()
        try:
            yield child, iter(lambda: lines.get(timeout=90), None)
        finally:
            if child.poll() is None:
                child.terminate()


def local_ports():
    for _ in range(32):
        base = 20000 + secrets.randbelow(22000)
        with ExitStack() as stack:
            try:
                for offset in [-8, -5, 0, 21, 9, 10, 11]:
                    kind = socket.SOCK_DGRAM if offset in (9, 10, 11) else socket.SOCK_STREAM
                    sock = stack.enter_context(socket.socket(socket.AF_INET, kind))
                    sock.bind(("127.0.0.1", base + offset))
                udp = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
                udp.bind(("127.0.0.1", 0))
                quic = udp.getsockname()[1]
                if abs(quic - base) > 21:
                    return base, quic
            except OSError:
                continue
    raise RuntimeError("Could not reserve local test ports")


@contextmanager
def local_stun(mapped=None):
    # Avoid two full STUN timeouts when measuring the real ICE bridges.
    sys.path.insert(0, str(Path("tools/wan-probe").resolve()))
    try:
        from test_stun_candidates import binding_response
    finally:
        sys.path.pop(0)

    class Handler(socketserver.BaseRequestHandler):
        def handle(self):
            request, sock = self.request
            reply = binding_response(request, mapped or self.client_address)
            if reply:
                sock.sendto(reply, self.client_address)

    with socketserver.UDPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield server.server_address[1]
        finally:
            server.shutdown()


@contextmanager
def personal_turn(fixture, ip, observe=None):
    # Only a disposable local TURN server. The executable checks the binding
    # address. Give the emulator the one-use password on a loopback socket,
    # keeping it out of both process arguments and test output.
    password = secrets.token_hex(32)
    with process([fixture.resolve(strict=True), ip]) as (server, lines), socket.socket() as secret:
        server.stdin.write(password + "\n")
        server.stdin.flush()
        port = int(next(lines))
        secret.bind(("127.0.0.1", 0))
        secret.listen(1)
        secret.settimeout(60)
        delivered = threading.Event()

        def serve():
            try:
                with secret.accept()[0] as client:
                    # Keep the emulator's loopback proxy alive until the app
                    # confirms all 64 bytes arrived.
                    client.settimeout(5)
                    client.sendall(password.encode("ascii"))
                    if client.recv(1) == b"1":
                        delivered.set()
                if observe and observe["outage"]:
                    # A second connection to the test-only socket arms the
                    # UDP drop window. The emulator waits for acknowledgement
                    # before timing a reliable write over its existing room.
                    with secret.accept()[0] as trigger:
                        trigger.settimeout(5)
                        observe["drop_until"] = time.monotonic() + 2.0
                        trigger.sendall(b"1")
                        trigger.recv(1)  # Keep the emulator's loopback proxy open until the ACK.
            except OSError:
                pass

        threading.Thread(target=serve, daemon=True).start()
        with ExitStack() as stack:
            if observe is not None:
                port = stack.enter_context(count_turn(ip, port, observe))
            yield ["-e", "turn", f"{ip}:{port}", "-e", "secretPort", str(secret.getsockname()[1])]
        if not delivered.is_set():
            raise AssertionError("emulator did not load local TURN settings")
        server.stdin.write("stop\n")
        server.stdin.flush()
        if server.wait(timeout=5):
            raise RuntimeError("TURN fixture did not exit cleanly")


@contextmanager
def count_turn(ip, port, counts):
    # Only forward the disposable emulator's traffic to the local fixture.
    # Count successful Allocate replies without retaining credentials or data.
    class Handler(socketserver.BaseRequestHandler):
        def handle(self):
            packet, sock = self.request
            if time.monotonic() < counts.get("drop_until", 0):
                if self.client_address == (ip, port):
                    counts["drop_down"] += 1
                elif self.client_address == self.server.peer:
                    counts["drop_up"] += 1
                return
            if self.client_address == (ip, port):
                if not self.server.peer:
                    return
                if packet.startswith(b"\x01\x03"):
                    counts["allocations"] += 1
                sock.sendto(packet, self.server.peer)
            elif self.client_address[0] == ip:
                self.server.peer = self.client_address
                counts["requests"] += 1
                sock.sendto(packet, (ip, port))

    with socketserver.UDPServer((ip, 0), Handler) as proxy:
        proxy.peer = None
        threading.Thread(target=proxy.serve_forever, args=(0.05,), daemon=True).start()
        try:
            yield proxy.server_address[1]
        finally:
            proxy.shutdown()


def silent_answer(fixture, service, sink, base):
    # The normal coordinator verifies both signatures. This host signs a
    # single reachable socket that deliberately never answers an ICE check.
    offer = service.post(service.signed("wait-offer", str(service.now)), 200)
    if offer["client"] != service.client[0] or not offer["data"].startswith("FlashLink-QUIC/1 offer quic-v2 ice-udp\r\n"):
        raise AssertionError("expected a signed direct ICE offer")
    ip, port = sink.getsockname()
    answer = (f"FlashLink-QUIC/1 answer quic-v2 ice-udp {fixture.digest(offer['data'])} {base}\r\n"
              f"a=ice-ufrag:{secrets.token_hex(2)}\r\na=ice-pwd:{secrets.token_hex(11)}\r\n"
              f"a=candidate:1 1 UDP 2130706431 {ip} {port} typ host\r\n"
              "a=end-of-candidates\r\na=ice-options:ice2\r\n")
    service.post(service.signed("answer", answer, offer["session"]), 204)
    sink.settimeout(8)
    if not sink.recv(4096).startswith(b"\x00\x01"):
        raise AssertionError("no direct ICE binding request")
    return offer["session"][:12]


def pair_codes(listener, host, events):
    # No code or credential in adb arguments, output, or logs.
    with listener.accept()[0] as control:
        control.settimeout(90)
        for action, request, response in [(b"C", "close-pair", "pair closed"), (b"A", "authorize", "registered")]:
            host.stdin.write("pair\n")
            host.stdin.flush()
            match = re.fullmatch(r"pair ([A-Z2-9]{8})", next(events))
            if not match:
                raise AssertionError("host did not return a fresh one-time code")
            control.sendall(match[1].encode("ascii"))
            if control.recv(1) != action:
                raise AssertionError("client did not confirm pairing route")
            host.stdin.write(request + "\n")
            host.stdin.flush()
            if next(events) != response:
                raise AssertionError("host did not apply pairing lifecycle change")
            control.sendall(b"1")
            # Keep the emulator's loopback proxy alive until the last byte is received.
            if control.recv(1) != b"1":
                raise AssertionError("client did not receive host status")


def exercise(adb, args, folder, offset=0, packet_size=None, live=None):
    if args.check_live and args.ice:
        live = "persistent"
    spec = importlib.util.spec_from_file_location("wire", "tools/wan-probe/server/test_paired_transport.py")
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)
    server = fixture.identity(folder, "server")[1]
    silent = fixture.Exchange(folder, 0) if args.mixed == "ice_no_response" else None
    host = silent.host[1] if silent else fixture.identity(folder, "host")[1]
    base, quic = local_ports()
    runner = [*adb, "shell", "am", "instrument", "-w", "-e", "mode"]
    component = f"{PACKAGE}/{RUNNER}"
    result = subprocess.check_output([*runner, "certificate", component], text=True, timeout=60)
    der = re.search(r"temporary_der=([A-Za-z0-9+/=]+)", result)
    if not der:
        raise RuntimeError("Could not initialize temporary emulator identity")
    client_der = base64.b64decode(der[1], validate=True)
    (folder / "client.pem").write_text(ssl.DER_cert_to_PEM_cert(client_der))
    command = [args.coordinator.resolve(), "--https", "127.0.0.1:0", "--cert", folder / "server.pem",
               "--key", folder / "server.key"]
    with process(command, subprocess.STDOUT) as (_, logs), ExitStack() as stack:
        # Simulated NAT observations use loopback values, always filtered
        # from the production signed candidate list. Real ICE remains intact.
        observed = ("127.0.0.1", 45001) if args.mixed else None
        stun = stack.enter_context(local_stun(observed))
        if args.mixed:
            other = observed if args.mapping == "same" else ("127.0.0.1", 45002)
            alternate = stack.enter_context(local_stun(other))
        turn_args = []
        counts = {"requests": 0, "allocations": 0, "outage": bool(silent), "drop_up": 0, "drop_down": 0}
        if args.turn:
            fixture_path, ip = args.turn
            turn_args = stack.enter_context(personal_turn(Path(fixture_path), ip, counts if args.mixed else None))
            # A separate endpoint from the host STUN fixture. The forced
            # relay client must never contact this address, even on failure.
            forbidden = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            forbidden.bind(("127.0.0.1", 0))
        port = int(next(logs).rsplit(":", 1)[1])
        device = subprocess.check_output([*adb, "reverse", "tcp:0", f"tcp:{port}"], text=True).strip()
        if not device.isdecimal():
            raise RuntimeError("Could not create HTTPS mapping")
        try:
            command = [args.host.resolve(), folder, str(port), f"127.0.0.1:{quic}", str(base)]
            if args.ice:
                command.extend(["--pair-ice" if args.pair_code else "--ice", str(stun)])
                if args.mixed:
                    command.append(str(alternate))
            host_cmd = command

            def start_host():
                child, events = rooms.enter_context(process(host_cmd))
                if "registered" not in events:
                    raise RuntimeError("Host did not register")
                return child

            with ExitStack() as rooms:
                previous_ids = set()
                previous_trace = ""
                if args.pair_code:
                    windows, events = rooms.enter_context(process(host_cmd))
                    if next(events) != "listening":
                        raise RuntimeError("Unpaired host did not start")
                    listener = rooms.enter_context(socket.socket())
                    listener.bind(("127.0.0.1", 0))
                    listener.listen(1)
                    listener.settimeout(30)
                elif silent:
                    sink = rooms.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
                    sink.bind((ip, 0))
                    silent.port, silent.now = port, int(time.time()) - 3
                    silent.client = (hashlib.sha256(client_der).hexdigest(), der[1], None)
                    silent.roster = f"{base}\n{silent.client[0]}"
                    silent.poll(fixture.POLL_ONLY)
                else:
                    windows = start_host()
                if offset:
                    time.sleep(offset)
                modes = [("badpin", "rejected")]
                if args.expect_upgrade:
                    modes.append(("unsupported", "rejected"))
                else:
                    if turn_args and not args.mixed and not args.pair_code:
                        modes.append(("badturn", "rejected"))
                    mode = "mixed" if args.mixed else "turn" if turn_args else "ice" if args.ice else "direct"
                    modes.append((mode, "revoked"))
                for mode, expected in modes:
                    command = [*runner, mode, "-e", "port", device, "-e", "quic", str(quic), "-e", "base",
                               str(base), "-e", "host", host, "-e", "server", host if mode == "badpin" else server,
                               "-e", "ice", "1" if args.ice else "0",
                               "-e", "stun", str(forbidden.getsockname()[1] if turn_args and not args.mixed else stun), *turn_args]
                    if args.mixed:
                        command.extend(["-e", "mixed", args.mixed, "-e", "alternate", str(alternate),
                                        "-e", "mapping", args.mapping])
                    if args.ipv6_turn:
                        command.extend(["-e", "ipv6Turn", "1"])
                    if packet_size:
                        command.extend(["-e", "packetSize", str(packet_size)])
                    if args.auto_route:
                        command.extend(["-e", "autoRoute", "1"])
                    if live and expected == "revoked":
                        command.extend(["-e", "live", live])
                    pairing = args.pair_code and expected == "revoked"
                    if pairing:
                        command.extend(["-e", "pairPort", str(listener.getsockname()[1])])
                    if args.surround and mode != "badpin":
                        command.extend(["-e", "surround", str(args.surround)])
                    command.append(component)
                    with process(command) as (probe, lines):
                        if pairing:
                            try:
                                pair_codes(listener, windows, events)
                            except Exception:
                                print([line for line in lines if line.startswith("INSTRUMENTATION_RESULT: error=")])
                                raise
                        if silent and mode == "mixed":
                            previous_ids.add(silent_answer(fixture, silent, sink, base))
                            if counts["requests"]:
                                raise AssertionError("TURN contacted before direct ICE checks")
                            windows = start_host()
                        seen = []
                        for line in lines:
                            seen.append(line)
                            if line.startswith("INSTRUMENTATION_STATUS: pair="):
                                print(line, flush=True)
                            if line == "INSTRUMENTATION_STATUS: cut=direct":
                                if args.mixed != "direct_lost" or previous_ids or counts["requests"]:
                                    raise AssertionError("unexpected interruption or early allocation")
                                # Terminate only the local, short-lived probe. No
                                # graceful CLOSE or roster change reaches Android.
                                windows.terminate()
                                windows.wait(timeout=5)
                                previous_trace = (folder / f"probe-{windows.pid}" / "wan-diagnostics.log").read_text("utf-8")
                                if "bridge_ready path=ice_direct transport=quic-v2" not in previous_trace:
                                    raise AssertionError("host never admitted direct path")
                                previous_ids.update(re.findall(r"id=([0-9a-f]+) event=offer_verified", previous_trace))
                                windows = start_host()
                            if line.startswith("INSTRUMENTATION_STATUS: echo="):
                                print(line, flush=True)
                                windows.stdin.write("revoke\n")
                                windows.stdin.flush()
                        result = next((s for s in seen if s.startswith("INSTRUMENTATION_RESULT: result=")), "")
                        if not result.startswith(f"INSTRUMENTATION_RESULT: result={expected}") or \
                                "INSTRUMENTATION_CODE: -1" not in seen or probe.wait(timeout=5):
                            raise AssertionError((mode, seen))
                        print(mode, result, flush=True)
                        if mode == "mixed" and args.mixed in ("direct", "direct_degraded"):
                            # A successful bitrate correction keeps the original
                            # room. Continued loss should lead to one TURN room.
                            echo, = (s for s in seen if s.startswith("INSTRUMENTATION_STATUS: echo="))
                            fields = dict(part.split("=", 1) for part in echo.split() if "=" in part)
                            direct = args.mixed == "direct"
                            if (fields.get("adaptive_action") != ("stay" if direct else "relay")
                                    or fields.get("adaptive_sets") != ("1" if direct else "2")
                                    or fields.get("path") != ("ice_direct" if direct else "personal_turn")):
                                raise AssertionError("adaptive decision did not match the final path")
                        if mode == "badpin" and counts["requests"]:
                            raise AssertionError("rejected coordinator contacted TURN")
                windows.stdin.write("quit\n")
                windows.stdin.flush()
                if windows.wait(timeout=10):
                    raise RuntimeError("Host did not exit cleanly")
                report = folder / f"probe-{windows.pid}" / "wan-diagnostics.log"
                if args.expect_upgrade:
                    if report.exists() and "offer_verified" in report.read_text(encoding="utf-8"):
                        raise AssertionError("unsupported host received an offer")
                    return
                trace = report.read_text(encoding="utf-8")
                if args.pair_code:
                    temporary = {line.split(" id=")[1].split()[0] for line in trace.splitlines()
                                 if "event=pair_offer_verified" in line}
                    if len(temporary) != 2 or "transport=bridge-v1" in trace:
                        raise AssertionError("expected two independent pairing rooms")
                    pair_path = "personal_turn" if turn_args else "ice_direct"
                    if any(f" id={room} event=bridge_ready path={pair_path} transport=quic-v2" not in trace
                           for room in temporary):
                        raise AssertionError("pairing room did not use the requested QUIC path")
                    trace = "\n".join(line for line in trace.splitlines()
                                      if not any(f" id={room} " in line for room in temporary))
                ids = {line.split(" id=")[1].split()[0] for line in trace.splitlines() if "offer_verified" in line}
                switched = bool(silent) or args.mixed in ("direct_degraded", "direct_lost")
                if ids & previous_ids or len(ids | previous_ids) != (2 if switched else 1):
                    raise AssertionError("unexpected signed room count")
                waits = (previous_trace + trace).count("event=offer_received_by_wait") + int(bool(silent))
                print(f"host offers={len(ids | previous_ids)} offers_by_wait={waits}", flush=True)
                path = "ice_direct" if args.ice else "direct_udp"
                if args.mixed:
                    print(f"turn requests={counts['requests']} allocations={counts['allocations']}", flush=True)
                    if args.mixed == "direct" and counts["requests"]:
                        raise AssertionError("direct QUIC contacted TURN")
                    if switched:
                        path = "personal_turn"
                        if counts["allocations"] != 1:
                            raise AssertionError("expected one TURN allocation after handoff")
                    if silent:
                        print(f"outage_ms=2000 drop_up={counts['drop_up']} drop_down={counts['drop_down']}", flush=True)
                        if not counts["drop_up"] or not counts["drop_down"] or counts["allocations"] != 1:
                            raise AssertionError("short outage was not bidirectional or allocated another relay")
                    if not silent and f"ice_mapping={args.mapping}" not in previous_trace + trace:
                        raise AssertionError("unexpected host ICE mapping")
                elif turn_args:
                    if select.select([forbidden], [], [], 0)[0]:
                        raise AssertionError("forced relay client contacted STUN")
                    path = "personal_turn"
                stats = [line.split("quic_stats ", 1)[1] for line in trace.splitlines() if "quic_stats " in line]
                # Independent check on Windows for 100 padded, 32 KiB frames + short frame header.
                video = {None: 100, 1024: 3400, 1136: 3100}[packet_size]
                # One capability query, two TCP echo sockets, one extra
                # reliable stream for the outage case and any live reports.
                streams = 3 + int(bool(silent)) + {None: 0, "persistent": 1, "legacy": 21}[live]
                expected = (f"tcp_streams={streams} video_tx={video} video_rx={video} audio_tx=100 audio_rx=100 "
                            "control_tx=100 control_rx=100")
                if args.mixed == "direct_degraded":
                    if "bridge_ready path=ice_direct transport=quic-v2" not in trace or len(stats) != 2:
                        raise AssertionError("missing original direct session")
                    # The first room carried only the two TCP echo sockets.
                    stats.remove(expected.replace(f"tcp_streams={streams}", "tcp_streams=2"))
                if (f"path={path} transport=quic-v2 fallback=none" not in trace or stats != [expected]
                        or "transport=bridge-v1" in trace):
                    raise AssertionError("Host did not report the expected QUIC path and counters exclusively")
                print("host", stats[0], flush=True)
                if args.auto_route:
                    # After a quality handoff both rooms use the same host
                    # process. Read telemetry only from the final signed path.
                    matching = {line.split(" id=")[1].split()[0] for line in trace.splitlines()
                                if f"event=bridge_ready path={path} transport=quic-v2" in line}
                    if len(matching) != 1:
                        raise AssertionError("missing or ambiguous final room")
                    prefix = f" id={matching.pop()} event="
                    final_trace = "\n".join(line for line in trace.splitlines() if prefix in line)
                    metrics = re.search(r"quic_metrics family=ipv[46] mtu=([0-9]+) datagram=([0-9]+) "
                                        r"rtt_us=[0-9]+ lost=[0-9]+ control_drop=0 audio_drop=0 "
                                        r"control_peak=[0-9]+ audio_peak=[0-9]+ video_peak=[0-9]+ "
                                        r"(?:control_wait_us=[0-9]+ audio_wait_us=[0-9]+ video_wait_us=[0-9]+ video_drop=0 "
                                        r"|video_wait_us=[0-9]+ )"
                                        r"video_full=0 video_expired=0 video_oversize=0 video_congestion=0$", final_trace, re.M)
                    if not metrics or int(metrics[1]) < 1200 or int(metrics[2]) < 1101:
                        raise AssertionError("missing or invalid host QUIC metrics")
                    print("host", metrics[0], flush=True)
                return waits
        finally:
            subprocess.run([*adb, "reverse", "--remove", f"tcp:{device}"], check=True)


def compare_heartbeats(adb, args):
    hosts = [("legacy", args.live_heartbeats), ("persistent", args.host)]
    for number in range(1, args.rounds + 1):
        for live, host in (hosts if number % 2 else reversed(hosts)):
            trial = argparse.Namespace(**vars(args))
            trial.host = host
            print(f"round={number} live={live}", flush=True)
            with tempfile.TemporaryDirectory() as tmp:
                exercise(adb, trial, Path(tmp), live=live)


def compare_mixed(adb, args):
    fixture, ip = args.mixed_turn
    for number in range(1, args.rounds + 1):
        for mode in ["direct", "ice_no_response", "direct_lost", "direct_degraded"]:
            trial = argparse.Namespace(**vars(args))
            trial.mixed = mode
            trial.mapping = "changed" if mode in ("ice_no_response", "direct_lost") else "same"
            trial.ice = True
            trial.auto_route = True
            trial.turn = (fixture, ip)
            print(f"round={number} mode={mode} mapping={trial.mapping}", flush=True)
            with tempfile.TemporaryDirectory() as tmp:
                exercise(adb, trial, Path(tmp))


def compare_packets(adb, args):
    old_host, fixture, ip = args.compare_packets
    for number in range(1, args.rounds + 1):
        order = [(Path(old_host), 1024), (args.host, 1136)]
        for path in ("direct_udp", "ice_direct", "personal_turn"):
            for host, size in (order if number % 2 else reversed(order)):
                trial = argparse.Namespace(**vars(args))
                trial.host = host
                trial.ice = path != "direct_udp"
                trial.turn = (fixture, ip) if path == "personal_turn" else None
                print(f"round={number} path={path} expected_packet_size={size}", flush=True)
                with tempfile.TemporaryDirectory() as tmp:
                    exercise(adb, trial, Path(tmp), packet_size=size)


def compare_wait(adb, args):
    # Keep the APK and transport fixed. Only change the two signaling peers.
    old_coordinator, old_host = args.compare_wait

    def run(number, coordinator, host, offset=0):
        trial = argparse.Namespace(**vars(args))
        trial.ice = True
        if coordinator == "old":
            trial.coordinator = old_coordinator
        if host == "old":
            trial.host = old_host
        print(f"round={number} coordinator={coordinator} host={host} mode=ice offset_s={offset}", flush=True)
        with tempfile.TemporaryDirectory() as tmp:
            waits = exercise(adb, trial, Path(tmp), offset)
        # Late arrivals may legitimately land between a timeout and the next heartbeat.
        if not offset and waits != int(coordinator == host == "new"):
            raise AssertionError("unexpected signed wait count in fresh registration trial")

    offsets = args.wait_offsets or [0] * args.rounds
    for number, offset in enumerate(offsets, 1):
        for version in (("old", "new") if number % 2 else ("new", "old")):
            run(number, version, version, offset)
    if not args.wait_offsets:
        run(0, "old", "new")
        run(0, "new", "old")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("emulator")
    parser.add_argument("output", type=Path)
    parser.add_argument("coordinator", type=Path)
    parser.add_argument("host", type=Path)
    parser.add_argument("--auto-route", action="store_true",
                        help="use the paired automatic setting with signed ICE")
    parser.add_argument("--check-live", action="store_true",
                        help="check persistent heartbeats in the final ICE or personal TURN room")
    parser.add_argument("--pair-code", action="store_true",
                        help="exercise cancellation, fresh code, sidecar and a separate paired room")
    parser.add_argument("--surround", type=int, choices=(1308, 1320, 1400),
                        help="select 7.1 audio and check 100 large audio packet echoes")
    parser.add_argument("--expect-upgrade", action="store_true",
                        help="reject missing QUIC or 7.1 capabilities before any signed offer")
    paths = parser.add_mutually_exclusive_group()
    paths.add_argument("--ice", action="store_true", help="force signed ICE + QUIC without a configured UDP address")
    paths.add_argument("--turn", nargs=2, metavar=("TEST_TURN_SERVER", "LOCAL_PRIVATE_IPV4"),
                        help="exercise forced QUIC TURN")
    paths.add_argument("--mixed-turn", nargs=2, metavar=("TEST_TURN_SERVER", "LOCAL_PRIVATE_IPV4"),
                        help="exercise optional QUIC TURN recovery")
    parser.add_argument("--ipv6-turn", action="store_true", help="use an IPv6 loopback listener for --turn")
    paths.add_argument("--live-heartbeats", type=Path, metavar="OLD_HOST",
                        help="compare paired heartbeat reuse with a host lacking the live ALPN")
    paths.add_argument("--compare-packets", nargs=3, metavar=("OLD_HOST", "TEST_TURN_SERVER", "LOCAL_PRIVATE_IPV4"),
                        help="compare QUIC video packet sizes on fixed UDP, ICE and forced private TURN")
    paths.add_argument("--compare-wait", nargs=2, type=Path, metavar=("OLD_COORDINATOR", "OLD_HOST"),
                        help="compare signaling with --ice on both versions, then test mixed versions")
    timing = parser.add_mutually_exclusive_group()
    timing.add_argument("--rounds", type=int, default=1, help="number of independent paired trials for comparisons")
    timing.add_argument("--wait-offsets", type=float, nargs="+", metavar="SECONDS",
                        help="run one --compare-wait pair per extra delay after registration, skip mixed versions")
    args = parser.parse_args()
    args.mixed = None
    if args.expect_upgrade and (not args.ice or args.pair_code or args.check_live):
        parser.error("--expect-upgrade requires --ice without --pair-code or --check-live")
    if args.pair_code or args.surround or args.expect_upgrade:
        if not (args.ice or args.turn):
            parser.error("choose --ice or --turn with automatic transport")
        args.auto_route = True
    if args.ipv6_turn and not args.turn:
        parser.error("--ipv6-turn requires --turn")
    if args.turn or args.mixed_turn:
        args.ice = True
    if args.check_live and not args.ice:
        parser.error("--check-live requires --ice, --turn or --mixed-turn")
    if args.auto_route and not args.ice:
        parser.error("--auto-route requires --ice, --turn or --mixed-turn")
    if args.wait_offsets and (not args.compare_wait or not all(0 <= t <= 9 for t in args.wait_offsets)):
        parser.error("--wait-offsets requires --compare-wait and delays between 0 and 9 seconds")
    comparison = (args.compare_wait or args.compare_packets or args.live_heartbeats or args.mixed_turn)
    if args.rounds < 1 or (args.rounds != 1 and not comparison):
        parser.error("--rounds must be positive and requires a comparison")
    with installed_probe(parser, args, PACKAGE, RUNNER) as adb:
        if args.mixed_turn:
            return compare_mixed(adb, args)
        if args.live_heartbeats:
            return compare_heartbeats(adb, args)
        if args.compare_packets:
            return compare_packets(adb, args)
        if args.compare_wait:
            return compare_wait(adb, args)
        with tempfile.TemporaryDirectory() as tmp:
            exercise(adb, args, Path(tmp))


if __name__ == "__main__":
    main()
