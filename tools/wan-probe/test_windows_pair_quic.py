# SPDX-License-Identifier: GPL-3.0-only
"""Local pairing-code matrix. No desktop capture, user credentials or public services.

Pass the flashlink-host test executable, coordinator, native-ice quic_probe,
test_turn_server and a private IPv4 address on this machine. Use --quic-only
for the no-legacy-bridge client. An optional --bridge executable enables
old-host and dual-carrier tests. --legacy-service supplies a pre-extension
coordinator. The 'authorize' test substitutes a local grant for PIN approval.
"""
import argparse
from contextlib import ExitStack
import csv
import ipaddress
import json
import os
from pathlib import Path
import secrets
import select
import socket
import subprocess
import sys
import tempfile

from test_windows_quic import (count_turn, echo, local_ports, local_stun, process,
                               send, wire)


def event(lines, prefix):
    for line in lines:
        if prefix in line:
            return line.split(prefix, 1)[1].strip()
    raise AssertionError(f"missing {prefix} event")


def refused_http(port):
    with socket.socket() as sock:
        sock.settimeout(2)
        try:
            sock.connect(("127.0.0.1", port))
            sock.sendall(b"temporary HTTP must not be exposed to restores")
            if sock.recv(64):
                raise AssertionError("pairing HTTP exposed during restore")
        except ConnectionError:
            pass


def trial(args, case, folder):
    server = wire.identity(folder, "server")[0]
    peer = wire.Exchange(folder, 0)
    base, endpoint = local_ports()
    counts = {"requests": 0, "allocations": 0}
    coordinator = args.legacy_service if case in ("legacy_signal", "only_signal") else args.coordinator
    command = [coordinator, "--https", "127.0.0.1:0", "--cert", folder / "server.pem",
               "--key", folder / "server.key"]
    with process(command, subprocess.STDOUT) as (_, logs), ExitStack() as stack:
        port = int(next(logs).rsplit(":", 1)[1])
        stun = stack.enter_context(local_stun())
        host_args = [args.host, folder, str(port), f"127.0.0.1:{endpoint}", str(base)]
        if case in ("dual", "compat", "legacy_signal"):
            host_args.extend([args.bridge, str(stun), "pair-compat"])
        elif case in ("legacy", "no_common"):
            host_args.extend([args.bridge, str(stun), "pair-legacy"])
        else:
            host_args.extend(["--pair-ice", str(stun)])
        host, events = stack.enter_context(process(host_args))
        if next(events) != "listening":
            raise AssertionError("temporary host did not start")
        if case == "restore":
            send(host, "authorize")
            event(events, "registered")
        if case == "bad_roster":
            send(host, "bad-roster")
        send(host, "pair")
        code = event(events, "pair ")
        if case in ("only_signal", "bad_roster"):
            if code != "unavailable":
                raise AssertionError(f"{case} should publish no code")
            send(host, "quit")
            if host.wait(timeout=12):
                raise AssertionError("host shutdown failed")
            return "unavailable", "", "", 0
        if len(code) != 8:
            raise AssertionError("host did not register a pairing code")

        forced = case in ("relay", "badturn")
        if forced or case == "backup":
            turn, lines = stack.enter_context(process([args.turn, args.ip]))
            password = secrets.token_hex(32)
            send(turn, password)
            relay_port = stack.enter_context(count_turn(args.ip, int(next(lines)), counts))
            (folder / "turn.json").write_text(json.dumps({
                "host": args.ip, "port": relay_port, "username": "flashlink-test",
                "password": "wrong" if case == "badturn" else password,
                "enabled": True, "relay_only": forced,
            }))
        if forced:
            forbidden = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            forbidden.bind(("127.0.0.1", 0))
            stun = forbidden.getsockname()[1]
        profile = folder / "client-profile.json"
        profile.write_text(json.dumps({
            "url": f"https://127.0.0.1:{port}", "stun": f"stun:127.0.0.1:{stun}",
            "certSha256": peer.host[0] if case == "badpin" else server,
            "caPem": (folder / ("host.pem" if case == "badpin" else "server.pem")).read_text(),
        }))
        env = dict(os.environ, FLASHLINK_TEST_CASE=case, FLASHLINK_TEST_DIR=str(folder),
                   FLASHLINK_WAN_CONFIG=str(profile))
        env.pop("FLASHLINK_TEST_BRIDGE", None)
        if args.bridge and not args.quic_only:
            env["FLASHLINK_TEST_BRIDGE"] = str(args.bridge.resolve())
        client, results = stack.enter_context(process(
            [args.client, "windows_pair_code_probe", "--ignored", "--nocapture"], env=env))
        if case == "badcode":
            code = ("B" if code.startswith("A") else "A") + code[1:]
        send(client, code)
        result = event(results, "pair_probe ")
        reject = case in ("badturn", "badpin", "badcode", "cancel", "compat_only", "no_common")
        if reject:
            if result != "rejected":
                raise AssertionError(case)
            path, transport, ready = "", result, ""
        else:
            status, ready, local, transport, path = result.split()
            local = int(local)
            if status != "ready" or local == base:
                raise AssertionError("expected a separate client loopback block")
            if case == "restore":
                refused_http(local)
            else:
                echo(local, True, 128, 4)
            echo(local - 5, True, 128, 4)
            if case in ("authorize", "revoke"):
                send(host, "authorize")
                event(events, "registered")
            if case == "revoke":
                # A fresh grant must be revocable during the three-second
                # window that drains the final HTTP response.
                send(host, "revoke")
                send(client, "closed")
            elif case in ("authorize", "restore"):
                send(client, "authorize")
                paired = int(event(results, "pair_probe paired "))
                echo(paired + 21, True, 128, 4)
                for offset in (9, 10, 11):
                    echo(paired + offset, False, 128, 4)
                send(client, "close")
            elif case == "roster_lost":
                send(host, "bad-roster")
                send(client, "closed")
            elif transport == "quic-v2":
                send(host, "close-pair")
                event(events, "pair closed")
                send(client, "closed")
            else:
                send(client, "close")
        if client.wait(timeout=20):
            raise AssertionError(f"client failed in {case}")
        if forced and select.select([forbidden], [], [], 0)[0]:
            raise AssertionError("forced TURN unexpectedly used STUN")
        if case == "badturn" and not counts["requests"]:
            raise AssertionError("invalid credential test did not reach TURN")
        if counts["allocations"] != int(case == "relay") or (not forced and counts["requests"]):
            raise AssertionError((case, counts))
        send(host, "quit")
        if host.wait(timeout=12):
            raise AssertionError("host shutdown failed")
        return transport, path, ready, counts["allocations"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for binary in ("client", "coordinator", "host", "turn"):
        parser.add_argument(binary, type=Path)
    parser.add_argument("ip", help="private IPv4 on this machine for the disposable TURN listener")
    parser.add_argument("--quic-only", action="store_true")
    parser.add_argument("--bridge", type=Path)
    parser.add_argument("--legacy-service", type=Path)
    parser.add_argument("--cases", nargs="+")
    args = parser.parse_args()
    cases = ["direct", "authorize", "restore", "revoke", "backup", "relay", "badturn", "badpin",
             "badcode", "cancel", "compat_only", "bad_roster", "roster_lost"]
    if args.bridge:
        cases.extend(["dual", "no_common"] if args.quic_only else ["dual", "legacy", "compat"])
    if args.legacy_service:
        if not args.bridge and not args.quic_only:
            parser.error("--legacy-service requires --bridge or --quic-only")
        cases.append("only_signal" if args.quic_only else "legacy_signal")
    if args.cases and set(args.cases).difference(cases):
        parser.error(f"expected one or more of {cases}")
    ip = ipaddress.IPv4Address(args.ip)
    if not ip.is_private or ip.is_loopback or ip.is_unspecified:
        parser.error("expected a private interface on this machine")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as test:
        test.bind((args.ip, 0))
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["case", "transport", "path", "ready_ms", "allocations"])
    for case in args.cases or cases:
        with tempfile.TemporaryDirectory() as tmp:
            writer.writerow([case, *trial(args, case, Path(tmp))])
            sys.stdout.flush()


if __name__ == "__main__":
    main()
