# Inspect the effective rules for the current host and engine. A Private rule
# can be configured correctly while the current connection is Public. The
# network profile is reported separately, so ProfileInactive is not a failure.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:PSModulePath = "$PSHOME\Modules"

function Test-FlashLinkPort($values, [int]$port) {
    foreach ($value in $values) {
        if ($value -eq "$port") { return $true }
        if ($value -match '^(\d+)-(\d+)$' -and
            [int]$Matches[1] -le $port -and $port -le [int]$Matches[2]) { return $true }
    }
    return $false
}

function Get-FlashLinkFirewallStatus {
    # Before launch any automatic base may be selected. At runtime only the
    # actual base and the active engine are relevant.
    $bases = [int[]]($env:FLASHLINK_CHECK_BASES -split ',')
    $mode = $env:FLASHLINK_CHECK_SERVICE
    if (!$bases.Count -or ($bases -lt 1032).Count -or ($bases -gt 65514).Count -or
        $mode -notin '0','1','both') { return 'unknown' }
    $gui = $env:FLASHLINK_CHECK_GUI.Replace('/', '\')
    $programs = @{}
    if ($mode -ne '1') { $programs.Stream = $env:FLASHLINK_CHECK_ENGINE.Replace('/', '\') }
    if ($mode -ne '0') {
        $programs.Service = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'FlashLink Stream\sunshine.exe'
    }
    $expected = @{
        'FlashLink.Nearby.UDP' = @{ Program=$gui; Protocol='UDP'; Ports=@(47980) }
        'FlashLink.Approval.TCP' = @{ Program=$gui; Protocol='TCP'; Ports=@($bases | ForEach-Object { $_ - 8 }) }
    }
    foreach ($kind in $programs.Keys) {
        $expected["FlashLink.$kind.TCP"] = @{ Program=$programs[$kind]; Protocol='TCP'; Ports=@($bases | ForEach-Object { ($_-5),$_,($_+21) }) }
        $expected["FlashLink.$kind.UDP"] = @{ Program=$programs[$kind]; Protocol='UDP'; Ports=@($bases | ForEach-Object { ($_+9),($_+10),($_+11) }) }
    }

    $found = @{}
    # Only request associated filters for our rules and possible conflicts.
    # Windows can create a block rule with an arbitrary name for the same EXE.
    foreach ($rule in (Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Enabled True)) {
        $need = $expected[$rule.Name]
        $block = $rule.Action -eq 'Block'
        if ((!$need -and !$block) -or $rule.Profile -notmatch 'Private|Any') { continue }
        $app = ($rule | Get-NetFirewallApplicationFilter).Program
        if (!$app) { return 'unknown' }
        $app = [Environment]::ExpandEnvironmentVariables($app)
        if ($block) {
            $targets = @($expected.Values | Where-Object Program -eq $app)
            if (!$targets.Count) { continue }
            $filter = $rule | Get-NetFirewallPortFilter
            foreach ($target in $targets) {
                if ($filter.Protocol -notin 'Any', $target.Protocol) { continue }
                foreach ($port in $target.Ports) {
                    if ($filter.LocalPort -contains 'Any' -or (Test-FlashLinkPort $filter.LocalPort $port)) {
                        return 'blocked'
                    }
                }
            }
            continue
        }
        if ($rule.Action -ne 'Allow' -or $rule.Profile -ne 'Private' -or $app -ne $need.Program) { continue }
        $filter = $rule | Get-NetFirewallPortFilter
        $address = $rule | Get-NetFirewallAddressFilter
        if ($filter.Protocol -ne $need.Protocol -or ($filter.RemotePort -join ',') -ne 'Any' -or
            ($address.LocalAddress -join ',') -ne 'Any' -or ($address.RemoteAddress -join ',') -ne 'LocalSubnet') { continue }
        $complete = $true
        foreach ($port in $need.Ports) {
            if (!(Test-FlashLinkPort $filter.LocalPort $port)) { $complete = $false }
        }
        if ($complete) { $found[$rule.Name] = $true }
    }
    if ($found.Count -eq $expected.Count) { return 'ready' }
    return 'missing'
}

try { Get-FlashLinkFirewallStatus } catch { 'unknown' }
