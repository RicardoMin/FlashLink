"""Verify the Windows LAN audit with synthetic NetSecurity rules only."""

import base64
import os
from pathlib import Path
import re
import subprocess
import unittest


SCRIPT = Path(__file__).parent / "assets" / "check-firewall.ps1"

# Keep the fixtures independent of installed applications and local firewall
# settings. A fixture rule carries its associated filter fields on the same object.
HARNESS = r"""
$ErrorActionPreference = 'Stop'
$env:FLASHLINK_CHECK_GUI = "D:\我的 应用 🪟\Application/FlashLink.exe"
$env:FLASHLINK_CHECK_ENGINE = "D:\我的 应用 🪟\Engines/Current/Sunshine/FlashLinkStream.exe"
$env:FLASHLINK_CHECK_SERVICE = 'both'
$env:FLASHLINK_CHECK_BASES = '49000'
$gui = $env:FLASHLINK_CHECK_GUI.Replace('/', '\')
$engine = $env:FLASHLINK_CHECK_ENGINE.Replace('/', '\')
$service = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'FlashLink Stream\sunshine.exe'

function Get-NetFirewallRule($PolicyStore, $Direction, $Enabled) {
    if ($denied) { throw 'access denied' }
    if ($PolicyStore -ne 'ActiveStore') { throw 'wrong store' }
    $rules | Where-Object { $_.Direction -eq $Direction -and $_.Enabled -eq $Enabled }
}
function Get-NetFirewallApplicationFilter { process { $_ } }
function Get-NetFirewallAddressFilter { process { $_ } }
function Get-NetFirewallPortFilter { process { $_ } }

function New-FixtureRule($name, $program, $protocol, $ports) {
    [PSCustomObject]@{
        Name = "FlashLink.$name"; Program = $program; Protocol = $protocol
        LocalPort = $ports; RemotePort = 'Any'; Enabled = 'True'; Direction = 'Inbound'
        Action = 'Allow'; Profile = 'Private'; LocalAddress = 'Any'; RemoteAddress = 'LocalSubnet'
    }
}
$rules = @(
    New-FixtureRule Nearby.UDP $gui UDP '47980'
    New-FixtureRule Approval.TCP $gui TCP @('47981', '48992')
    New-FixtureRule Stream.TCP $engine TCP @('48995', '49000', '49021')
    New-FixtureRule Stream.UDP $engine UDP '49009-49011'
    New-FixtureRule Service.TCP $service TCP @('48995', '49000', '49021')
    New-FixtureRule Service.UDP $service UDP @('49009', '49010', '49011')
)
$check = {
__SCRIPT__
}

function Assert-Audit($label, $expected) {
    $actual = & $check
    if ($actual -isnot [string] -or $actual -ne $expected) {
        throw "$label expected $expected, got '$actual'"
    }
}

Assert-Audit 'all components' ready
$env:FLASHLINK_CHECK_BASES = '49000,49100'
Assert-Audit 'missing fallback ports' missing
$env:FLASHLINK_CHECK_BASES = '49000'
foreach ($case in @(
    @(0, 'Program', 'D:\other\FlashLink.exe'),
    @(0, 'Direction', 'Outbound'),
    @(0, 'Action', 'Bypass'),
    @(0, 'Enabled', 'False'),
    @(0, 'Protocol', 'TCP'),
    @(0, 'Profile', 'Public'),
    @(0, 'Profile', 'Any'),
    @(0, 'RemoteAddress', 'Any'),
    @(1, 'LocalPort', '47981'),
    @(2, 'LocalPort', @('48995', '49000')),
    @(3, 'LocalPort', '49009-49010'),
    @(4, 'Program', $engine),
    @(5, 'Name', 'FlashLink.Stream.UDP')
)) {
    $rule = $rules[$case[0]]
    $field = $case[1]
    $old = $rule.$field
    $rule.$field = $case[2]
    Assert-Audit "$($rule.Name) $field" missing
    $rule.$field = $old
}
$block = New-FixtureRule Other $engine TCP 'Any'
$block.Action = 'Block'
$block.Profile = 'Private, Public'
$rules += $block
Assert-Audit 'engine block' blocked
$env:FLASHLINK_CHECK_SERVICE = '1'
Assert-Audit 'normal engine block irrelevant for system service' ready
$env:FLASHLINK_CHECK_SERVICE = '0'
$block.LocalPort = '49001-49020'
Assert-Audit 'unrelated port' ready
$block.Program = $gui
$block.LocalPort = '47980'
Assert-Audit 'unrelated protocol' ready
$block.Protocol = 'Any'
Assert-Audit 'blocked discovery' blocked
$block.Profile = 'Public'
Assert-Audit 'unrelated profile' ready
$block.Profile = 'Any'
$rules[1].Enabled = 'False'
Assert-Audit 'block takes priority over missing' blocked
$rules[1].Enabled = 'True'
$rules = $rules[0..3]
Assert-Audit 'normal only' ready
$env:FLASHLINK_CHECK_SERVICE = '1'
Assert-Audit 'service required' missing
$denied = $true
Assert-Audit 'read failed' unknown
"""


@unittest.skipUnless(os.name == "nt", "Requires Windows PowerShell 5.1")
class FirewallAuditTest(unittest.TestCase):
    def test_effective_rules(self):
        script = SCRIPT.read_text(encoding="utf-8-sig")
        commands = re.findall(r"\b\w+-NetFirewall\w+", script, flags=re.I)
        self.assertEqual(set(commands), {
            "Get-NetFirewallRule", "Get-NetFirewallApplicationFilter",
            "Get-NetFirewallPortFilter", "Get-NetFirewallAddressFilter",
        })
        encoded = base64.b64encode(HARNESS.replace("__SCRIPT__", script).encode("utf-16-le")).decode()
        ps = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
        result = subprocess.run([ps, "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
                                capture_output=True, creationflags=subprocess.CREATE_NO_WINDOW, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))


if __name__ == "__main__":
    unittest.main()
