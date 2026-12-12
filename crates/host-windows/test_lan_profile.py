"""Run the LAN setup helper on Windows PowerShell with fake CIM objects only."""
import base64
import json
import os
from pathlib import Path
import subprocess
import unittest


SCRIPT = Path(__file__).parent / "assets" / "lan-profile.ps1"
WIFI = "家里的 Wi-Fi 🚀 '[$(throw)]"
FIXTURE = r"""
$testCase = $env:FLASHLINK_CASE
$wifiName = $env:FLASHLINK_WIFI
$wifi = [pscustomobject]@{InterfaceIndex=22; InterfaceGuid='adapter-22'; InterfaceType=71; Name='WLAN'; HardwareInterface=$true; Virtual=$false; Status='Up'}
$wired = [pscustomobject]@{InterfaceIndex=3; InterfaceGuid='adapter-3'; InterfaceType=6; Name='以太网'; HardwareInterface=$true; Virtual=$false; Status='Up'}
$vpn = [pscustomobject]@{InterfaceIndex=5; InterfaceGuid='adapter-5'; InterfaceType=6; Name='VPN'; HardwareInterface=$false; Virtual=$true; Status='Up'}
$wireless = [pscustomobject]@{InterfaceIndex=22; InstanceID='adapter-22'; Name=$wifiName; NetworkCategory='Public'}
$ethernet = [pscustomobject]@{InterfaceIndex=3; InstanceID='adapter-3'; Name='Office'; NetworkCategory='DomainAuthenticated'}
$virtual = [pscustomobject]@{InterfaceIndex=5; InstanceID='adapter-5'; Name='VPN'; NetworkCategory='Private'}
$script:writes = 0
function Get-TestAdapters {
    if ($testCase -eq 'query-error') { throw 'CIM unavailable' }
    if ($testCase -eq 'offline') { $wifi.Status = 'Disconnected' }
    if ($testCase -eq 'changed-nic') { $wifi.InterfaceGuid = 'another-adapter' }
    if ($testCase -eq 'only-wifi') { $wired.Status = 'Disconnected' }
    $wired, $vpn, $wifi
}
function Get-TestAddresses($AddressFamily) {
    foreach ($index in 3, 5, 22) {
        $addr = "192.168.$index.10"
        if ($testCase -eq 'changed-address' -and $index -eq 22) { $addr = '192.168.22.20' }
        if ($testCase -eq 'offline') { $addr = '169.254.3.9' }
        [pscustomobject]@{InterfaceIndex=$index; AddressState='Preferred'; Type='Unicast'; IPAddress=$addr; PrefixLength=24; SkipAsSource=$false}
    }
}
function Get-TestRoutes($AddressFamily) {
    foreach ($index in 3, 5, 22) {
        $metric = @{3=40; 5=1; 22=20}[$index]
        [pscustomobject]@{InterfaceIndex=$index; DestinationPrefix='0.0.0.0/0'; State='Alive'; RouteMetric=$metric; InterfaceMetric=5; NextHop="192.168.$index.1"}
    }
}
function Get-TestProfiles {
    if ($testCase -eq 'already-private') { $wireless.NetworkCategory = 'Private' }
    if ($testCase -eq 'domain') { $wireless.NetworkCategory = 'DomainAuthenticated' }
    if ($testCase -eq 'ambiguous') { $wireless }
    if ($testCase -eq 'shared-network') { $ethernet.Name = $wifiName }
    $ethernet, $virtual, $wireless
}
function Get-TestStamps {
    $stamp = if ($testCase -eq 'reconnected') { 'next-connection' } else { 'first-connection' }
    [pscustomobject]@{Name=$wifiName; Stamp=$stamp}
    [pscustomobject]@{Name='Office'; Stamp='wired'}
}
function Set-TestProfile($InputObject, $NetworkCategory) {
    if ($testCase -notin 'change', 'policy', 'no-effect' -or
        ![object]::ReferenceEquals($InputObject, $wireless) -or
        $NetworkCategory -cne 'Private' -or $script:writes -ne 0) {
        exit 77
    }
    $script:writes++
    if ($testCase -eq 'policy') { throw 'Policy denies this change' }
    if ($testCase -eq 'change') { $InputObject.NetworkCategory = $NetworkCategory }
}
"""


@unittest.skipUnless(os.name == "nt", "Requires Windows PowerShell 5.1")
class LanProfileTest(unittest.TestCase):
    def run_helper(self, case, target="", expected=0, name=WIFI):
        script = SCRIPT.read_text(encoding="utf-8-sig")
        self.assertEqual(script.count("__TARGET__"), 1)
        if target:
            self.assertRegex(target, "^[0-9a-f]{64}$")
        script = script.replace("__TARGET__", f"'{target}'")

        # Remove all live COM and Net* access. Even a failing check must never
        # change a developer's network settings or trigger an actual prompt.
        start = script.index("function Get-FlashLinkConnectionStamps")
        end = script.index("function Get-FlashLinkNetworks", start)
        script = script[:start] + script[end:]
        for source, mock in [
            ("Get-NetAdapter", "Get-TestAdapters"),
            ("Get-NetIPAddress", "Get-TestAddresses"),
            ("Get-NetRoute", "Get-TestRoutes"),
            ("Get-NetConnectionProfile", "Get-TestProfiles"),
            ("Get-FlashLinkConnectionStamps", "Get-TestStamps"),
            ("Set-NetConnectionProfile", "Set-TestProfile"),
        ]:
            self.assertEqual(script.count(source), 1)
            script = script.replace(source, mock)
        self.assertNotRegex(script.lower(), r"(?:get|set)-net|createinstance|ciminstance|invoke-")

        powershell = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
        encoded = base64.b64encode((FIXTURE + script).encode("utf-16-le")).decode()
        self.assertLess(len(encoded), 32500)
        run = subprocess.run([powershell, "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
                             env=dict(os.environ, FLASHLINK_CASE=case, FLASHLINK_WIFI=name),
                             capture_output=True, creationflags=subprocess.CREATE_NO_WINDOW, timeout=30)
        text = run.stdout.decode("utf-8-sig").strip()
        self.assertEqual(run.returncode, expected, (case, text, run.stderr.decode(errors="replace")))
        if expected:
            self.assertTrue(text)
            return text
        return json.loads(text)

    def test_metrics_and_physical_links(self):
        wifi, office = self.run_helper("inspect")
        self.assertEqual(set(wifi), {"name", "adapter", "category", "address", "token"})
        self.assertEqual((wifi["name"], wifi["adapter"], wifi["category"], wifi["address"]),
                         (WIFI, "WLAN", "public", "192.168.22.10"))
        self.assertRegex(wifi["token"], "^[0-9a-f]{64}$")
        self.assertEqual(office["category"], "domain")
        self.assertNotEqual(wifi["token"], office["token"])
        self.assertEqual(self.run_helper("only-wifi"), [wifi])
        self.assertEqual(self.run_helper("offline"), [])
        self.assertEqual(self.run_helper("ambiguous")[0]["category"], "unknown")
        self.assertEqual(self.run_helper("inspect", name="a\u202eb")[0]["category"], "unknown")

    def test_precise_private_transition(self):
        wifi, office = self.run_helper("inspect")
        self.assertEqual(self.run_helper("change", wifi["token"]),
                         [dict(wifi, category="private"), office])
        self.run_helper("domain", wifi["token"], expected=2)
        self.run_helper("already-private", wifi["token"], expected=2)
        self.run_helper("inspect", office["token"], expected=2)

    def test_changed_identity_requires_new_consent(self):
        token = self.run_helper("inspect")[0]["token"]
        for case in ["offline", "changed-nic", "reconnected", "changed-address", "ambiguous", "shared-network"]:
            with self.subTest(case=case):
                self.run_helper(case, token, expected=2)
        self.run_helper("inspect", token, expected=2, name="咖啡店")

    def test_errors_do_not_claim_success(self):
        token = self.run_helper("inspect")[0]["token"]
        self.run_helper("query-error", expected=1)
        self.run_helper("policy", token, expected=3)
        self.run_helper("no-effect", token, expected=4)


if __name__ == "__main__":
    unittest.main()
