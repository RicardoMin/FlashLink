# Windows PowerShell 5.1. Rust supplies only '' (inspect) or a quoted SHA-256
# digest (the connection the user just confirmed). Names are always data.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:PSModulePath = "$PSHOME\Modules"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$target = __TARGET__

function Get-FlashLinkConnectionStamps {
    # MSFT_NetConnectionProfile.InstanceID can just be the adapter GUID.
    # Include the lifetime of the connection so even reconnecting to a
    # same-named Wi-Fi while UAC is up invalidates the user's selection.
    $clsid = [Guid]'DCB00C01-570F-4A9B-8D69-199FDBA5723B'
    $manager = [Activator]::CreateInstance([Type]::GetTypeFromCLSID($clsid))
    foreach ($network in $manager.GetNetworks(1)) { # NLM_ENUM_NETWORK_CONNECTED
        [uint32]$createdLow = 0
        [uint32]$createdHigh = 0
        [uint32]$connectedLow = 0
        [uint32]$connectedHigh = 0
        $network.GetTimeCreatedAndConnected([ref]$createdLow, [ref]$createdHigh, [ref]$connectedLow, [ref]$connectedHigh)
        [pscustomobject]@{
            Name = $network.GetName()
            Stamp = "$createdLow-$createdHigh-$connectedLow-$connectedHigh"
        }
    }
}

function Get-FlashLinkNetworks {
    # Query once per table, not once per adapter. Never let a private VPN,
    # virtual switch, tunnel or disconnected NIC mask a public physical LAN.
    $adapters = @(Get-NetAdapter | Where-Object {
        $_.HardwareInterface -and !$_.Virtual -and $_.Status -eq 'Up' -and
        $_.InterfaceType -in 6, 71 -and $_.InterfaceGuid
    })
    if (!$adapters.Count) { return }
    $addresses = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
        $_.Type -eq 'Unicast' -and $_.AddressState -eq 'Preferred' -and
        !$_.SkipAsSource -and $_.IPAddress -notmatch '^(0\.|127\.|169\.254\.)'
    } | Sort-Object IPAddress)
    $routes = @(Get-NetRoute -AddressFamily IPv4 | Where-Object {
        $_.DestinationPrefix -eq '0.0.0.0/0' -and $_.State -ne 'Dead'
    } | Sort-Object RouteMetric, NextHop)
    $stamps = @(Get-FlashLinkConnectionStamps)
    $profiles = @(Get-NetConnectionProfile)
    foreach ($nic in $adapters) {
        $index = $nic.InterfaceIndex
        $ip = $addresses | Where-Object InterfaceIndex -eq $index | Select-Object -First 1
        if (!$ip) { continue }
        $route = $routes | Where-Object InterfaceIndex -eq $index | Select-Object -First 1
        $metric = if ($route) { [long]$route.InterfaceMetric + $route.RouteMetric } else { [long]::MaxValue }
        $matchesOnNic = @($profiles | Where-Object InterfaceIndex -eq $index)
        $profile = $matchesOnNic | Select-Object -First 1
        $name = [string]$profile.Name
        $alias = [string]$nic.Name
        $stamp = @($stamps | Where-Object { $_.Name.Equals($name) } | Sort-Object Stamp)
        # One NLM network can be shared by multiple physical interfaces.
        $sameName = @($profiles | Where-Object { $_.Name -eq $name })
        $category = switch ([string]$profile.NetworkCategory) {
            'Private' { 'private' }
            'Public' { 'public' }
            'DomainAuthenticated' { 'domain' }
            default { 'unknown' }
        }
        # Fail closed on ambiguous or unusable identities. Never offer a
        # one-click change for a misleading control/bidi character in a name.
        $unsafe = '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]'
        if ($matchesOnNic.Count -ne 1 -or !$profile.InstanceID -or !$name.Trim() -or
            $stamp.Count -ne 1 -or $sameName.Count -ne 1 -or $name -match $unsafe -or $alias -match $unsafe) {
            $category = 'unknown'
        }
        $identity = @($nic.InterfaceGuid, $index, $profile.InstanceID, $name, $alias,
                      $ip.IPAddress, $ip.PrefixLength, $route.NextHop, $stamp[0].Stamp)
        $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $identity -Compress))
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $token = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
        [pscustomobject]@{
            Metric = $metric
            Index = $index
            Profile = $profile
            Data = [pscustomobject]@{
                token = $token
                name = ($name -replace $unsafe, '?')
                adapter = ($alias -replace $unsafe, '?')
                address = [string]$ip.IPAddress
                category = $category
            }
        }
    }
}

$code = 1
try {
    $rows = @(Get-FlashLinkNetworks | Sort-Object Metric, Index)
    if ($target) {
        $selected = @($rows | Where-Object { $_.Data.token -ceq $target })
        if ($selected.Count -ne 1 -or $selected[0].Data.category -ne 'public') {
            [Console]::Out.WriteLine('网络已变化或不再是公用网络，请重新检测并核对。')
            exit 2
        }
        # Use the exact re-queried CIM instance, not a name, wildcard or
        # interface index from the caller. Other adapters remain unchanged.
        $code = 3
        Set-NetConnectionProfile -InputObject $selected[0].Profile -NetworkCategory Private -ErrorAction Stop
        $code = 4
        $rows = @(Get-FlashLinkNetworks | Sort-Object Metric, Index)
        $verified = @($rows | Where-Object { $_.Data.token -ceq $target -and $_.Data.category -eq 'private' })
        if ($verified.Count -ne 1) { throw 'Unconfirmed' }
    }
    $data = @($rows | ForEach-Object { $_.Data })
    [Console]::Out.WriteLine((ConvertTo-Json -InputObject $data -Compress))
    exit 0
} catch {
    $message = switch ($code) {
        3 { '无法设为专用网络，请检查管理员权限或组织策略。' }
        4 { '未能确认网络已切换到专用，请重新检测。' }
        default { '无法读取 Windows 网络配置，请稍后重新检测。' }
    }
    [Console]::Out.WriteLine($message)
    exit $code
}
