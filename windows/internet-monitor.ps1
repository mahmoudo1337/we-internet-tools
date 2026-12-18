# ============================================================
# Internet Connection Monitor for Windows
# Same tests and log format as bin/internet-monitor.sh: every
# ~5 seconds it times the router, the ISP's first two routers,
# two internet hosts, DNS (via the router and via 1.1.1.1) and
# an HTTPS request, and appends one line to ~\internet-monitor.log.
# When something fails or ping goes over 200 ms, it saves a
# tracert snapshot to ~\internet-monitor-events.log.
#
# Works in Windows PowerShell 5.1 and PowerShell 7.
# ============================================================

$Interval = 5
$LogFile = Join-Path $HOME 'internet-monitor.log'
$EventLog = Join-Path $HOME 'internet-monitor-events.log'

# Hosts used for testing
$PingHost = '1.1.1.1'
$PingHost2 = '8.8.8.8'
$DnsHost = 'cloudflare.com'
# Tiny page (~200 bytes): times the connection without using much quota
$HttpUrl = 'https://www.cloudflare.com/cdn-cgi/trace'

# Latency (ms) above which a sample counts as degraded
$LatencyThreshold = 200

# Minimum seconds between tracert snapshots
$TraceCooldown = 60

# How often to check public IP (seconds)
$PublicIpInterval = 300

$inv = [Globalization.CultureInfo]::InvariantCulture

# ------------------------------------------------------------
# Default gateway and the adapter it's on
# ------------------------------------------------------------

function Get-DefaultRoute {
    Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
}

# ------------------------------------------------------------
# Ping a host 5 times
# Returns @(loss%, avg ms, max ms) ('N/A' when nothing answered)
# ------------------------------------------------------------

function Get-PingStats([string]$target) {
    $ping = New-Object System.Net.NetworkInformation.Ping
    $times = @()
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $r = $ping.Send($target, 2000)
            if ($r.Status -eq 'Success') { $times += [double]$r.RoundtripTime }
        } catch { }
        if ($i -lt 4) { Start-Sleep -Milliseconds 200 }
    }
    $ping.Dispose()
    if (-not $times.Count) { return @('100', 'N/A', 'N/A') }
    $loss = [math]::Round(100 * (5 - $times.Count) / 5)
    $avg = ($times | Measure-Object -Average).Average
    $max = ($times | Measure-Object -Maximum).Maximum
    @("$loss", $avg.ToString('0.000', $inv), $max.ToString('0.000', $inv))
}

# ------------------------------------------------------------
# Probe the ISP router N hops away, 5 times
# ISP routers ignore direct pings but answer "TTL expired",
# the same probe tracert uses
# Returns @(ip, loss%, avg ms, max ms)
# ------------------------------------------------------------

function Get-HopStats([int]$hop) {
    $ping = New-Object System.Net.NetworkInformation.Ping
    $opts = New-Object System.Net.NetworkInformation.PingOptions($hop, $true)
    $buffer = New-Object byte[] 32
    $times = @()
    $ip = ''
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r = $ping.Send($PingHost, 2000, $buffer, $opts)
            $sw.Stop()
            if ($r.Status -eq 'TtlExpired') {
                # RoundtripTime isn't always filled in for TTL replies
                $ms = if ($r.RoundtripTime -gt 0) { [double]$r.RoundtripTime } else { $sw.Elapsed.TotalMilliseconds }
                $times += $ms
                if (-not $ip) { $ip = $r.Address.ToString() }
            }
        } catch { }
    }
    $ping.Dispose()
    if (-not $times.Count) { return @('N/A', '100', 'N/A', 'N/A') }
    $loss = [math]::Round(100 * (5 - $times.Count) / 5)
    $avg = ($times | Measure-Object -Average).Average
    $max = ($times | Measure-Object -Maximum).Maximum
    @($ip, "$loss", $avg.ToString('0.000', $inv), $max.ToString('0.000', $inv))
}

# ------------------------------------------------------------
# Ask one DNS server directly
# Returns "<ms>ms" or "FAIL" (any answer counts, NXDOMAIN too)
# ------------------------------------------------------------

function Get-DnsQuery([string]$server, [string]$name) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        Resolve-DnsName -Name $name -Server $server -DnsOnly -QuickTimeout -ErrorAction Stop | Out-Null
    } catch {
        # 9003 = name does not exist, 9501 = no records: the server still answered
        $code = $_.Exception.NativeErrorCode
        if ($code -ne 9003 -and $code -ne 9501) { return 'FAIL' }
    }
    '{0}ms' -f [math]::Round($sw.Elapsed.TotalMilliseconds)
}

# ------------------------------------------------------------
# Hop-by-hop snapshot, runs in the background
# ------------------------------------------------------------

$lastTrace = 0

function Save-Trace([string]$stamp, [string]$reason) {
    Add-Content -LiteralPath $EventLog -Encoding ASCII -Value "===== $stamp | $reason | tracert $PingHost"
    Start-Process -FilePath 'cmd.exe' -WindowStyle Hidden -ArgumentList @(
        '/c', "tracert -d -h 15 -w 1000 $PingHost >> `"$EventLog`" & echo. >> `"$EventLog`"")
}

# ------------------------------------------------------------
# Initial information
# ------------------------------------------------------------

$route = Get-DefaultRoute
$header = @(
    ''
    '============================================================'
    ' Internet Connection Monitor (Windows)'
    " Started: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')"
    " Interface: $($route.InterfaceAlias)"
    " Gateway: $($route.NextHop)"
    " ISP hops: 2 and 3 on the route to $PingHost (TTL-expired probes)"
    " Ping targets: $PingHost $PingHost2"
    " DNS target: $DnsHost"
    " HTTP target: $HttpUrl"
    " Interval: ${Interval}s"
    " Log file: $LogFile"
    " Event log: $EventLog"
    '============================================================'
    ''
)
$header | Add-Content -LiteralPath $LogFile -Encoding ASCII
$header | Write-Host

$lastPublicIp = ''
$lastPublicIpCheck = 0

# ------------------------------------------------------------
# Main loop
# ------------------------------------------------------------

while ($true) {

    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff zzz'

    # Re-detect each loop: at startup the network may not be up yet
    $route = Get-DefaultRoute
    $gateway = if ($route) { $route.NextHop } else { '' }
    $interface = if ($route) { $route.InterfaceAlias } else { '' }

    # --------------------------------------------------------
    # Ping tests: gateway, ISP first hops, internet
    # --------------------------------------------------------

    $gw = if ($gateway) { Get-PingStats $gateway } else { @('100', 'N/A', 'N/A') }
    $hop2 = Get-HopStats 2
    $hop3 = Get-HopStats 3
    $p1 = Get-PingStats $PingHost
    $p2 = Get-PingStats $PingHost2

    $gatewayResult = if ($gw[1] -eq 'N/A') { 'FAIL' } else { 'OK' }
    $pingResult = if ($p1[1] -eq 'N/A') { 'FAIL' } else { 'OK' }

    # --------------------------------------------------------
    # DNS test through the system resolver
    # --------------------------------------------------------

    $dnsResult = 'FAIL'
    $dnsLatency = 'N/A'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        Resolve-DnsName -Name $DnsHost -DnsOnly -QuickTimeout -ErrorAction Stop | Out-Null
        $dnsResult = 'OK'
        $dnsLatency = $sw.Elapsed.TotalMilliseconds.ToString('0.00', $inv) + 'ms'
    } catch { }

    # --------------------------------------------------------
    # DNS split test
    # Router: unique name so it must ask WE's DNS servers
    # 1.1.1.1: bypasses the router and WE's DNS entirely
    # --------------------------------------------------------

    $dnsRouter = if ($gateway) { Get-DnsQuery $gateway "nocache-$([DateTime]::Now.Ticks).$DnsHost" } else { 'FAIL' }
    $dnsPublic = Get-DnsQuery $PingHost $DnsHost

    # --------------------------------------------------------
    # HTTPS test
    # --------------------------------------------------------

    $httpResult = 'FAIL'
    $httpStatus = 'N/A'; $connectTime = 'N/A'; $ttfb = 'N/A'; $httpTime = 'N/A'
    $out = (& curl.exe -4 -s -o NUL -w '%{http_code} %{time_connect} %{time_starttransfer} %{time_total}' `
        --connect-timeout 5 --max-time 10 $HttpUrl 2>$null) -join ''
    if ($out) {
        $f = $out.Trim().Split(' ')
        if ($f.Count -ge 4) {
            $httpStatus = $f[0]; $connectTime = $f[1]; $ttfb = $f[2]; $httpTime = $f[3]
            if ($httpStatus -match '^[23]') { $httpResult = 'OK' }
        }
    }

    # --------------------------------------------------------
    # Determine overall status
    # --------------------------------------------------------

    $overall = 'OK'
    $reason = ''
    if ($gatewayResult -ne 'OK') { $overall = 'FAIL'; $reason += 'gateway ' }
    if ($pingResult -ne 'OK') { $overall = 'FAIL'; $reason += 'internet-ping ' }
    if ($dnsResult -ne 'OK') { $overall = 'FAIL'; $reason += 'dns ' }
    if ($dnsRouter -eq 'FAIL') { $reason += 'dns-router ' }
    if ($dnsPublic -eq 'FAIL') { $reason += 'dns-1111 ' }
    if ($httpResult -ne 'OK') { $overall = 'FAIL'; $reason += 'https ' }
    if ($p1[0] -ne '100' -and [double]$p1[0] -gt 0) { $reason += 'packet-loss ' }
    if ($p1[1] -ne 'N/A' -and [double]::Parse($p1[1], $inv) -gt $LatencyThreshold) { $reason += 'high-latency ' }

    # --------------------------------------------------------
    # Hop-by-hop snapshot when degraded
    # --------------------------------------------------------

    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    if ($reason -and $now - $lastTrace -ge $TraceCooldown) {
        Save-Trace $stamp $reason.Trim()
        $lastTrace = $now
    }

    # --------------------------------------------------------
    # Public IP
    # --------------------------------------------------------

    $ipChange = ''
    if ($now - $lastPublicIpCheck -ge $PublicIpInterval) {
        $currentIp = ((& curl.exe -4 -s --max-time 5 https://api.ipify.org 2>$null) -join '').Trim()
        if ($currentIp) {
            if ($lastPublicIp -and $currentIp -ne $lastPublicIp) {
                $ipChange = " PUBLIC_IP_CHANGED:$lastPublicIp->$currentIp"
            }
            $lastPublicIp = $currentIp
        } else {
            $ipChange = ' PUBLIC_IP_CHECK_FAILED'
        }
        $lastPublicIpCheck = $now
    }

    # --------------------------------------------------------
    # Interface statistics
    # --------------------------------------------------------

    $rx = 'N/A'; $tx = 'N/A'
    if ($interface) {
        $s = Get-NetAdapterStatistics -Name $interface -ErrorAction SilentlyContinue
        if ($s) { $rx = $s.ReceivedBytes; $tx = $s.SentBytes }
    }

    # --------------------------------------------------------
    # Output
    # --------------------------------------------------------

    $line = "$stamp | STATUS=$overall | " +
        "GATEWAY=$gatewayResult LATENCY=$($gw[1])ms MAX=$($gw[2])ms LOSS=$($gw[0])% | " +
        "HOP2=$($hop2[0]) AVG=$($hop2[2])ms MAX=$($hop2[3])ms LOSS=$($hop2[1])% | " +
        "HOP3=$($hop3[0]) AVG=$($hop3[2])ms MAX=$($hop3[3])ms LOSS=$($hop3[1])% | " +
        "PING=$pingResult AVG=$($p1[1])ms MAX=$($p1[2])ms LOSS=$($p1[0])% | " +
        "PING2 AVG=$($p2[1])ms MAX=$($p2[2])ms LOSS=$($p2[0])% | " +
        "DNS=$dnsResult LATENCY=$dnsLatency DNS_ROUTER=$dnsRouter DNS_1111=$dnsPublic | " +
        "HTTPS=$httpResult STATUS=$httpStatus CONNECT=${connectTime}s TTFB=${ttfb}s TOTAL=${httpTime}s | " +
        "INTERFACE=$interface RX=$rx TX=$tx$ipChange"
    if ($reason) { $line += " | ISSUES=$reason" }

    Add-Content -LiteralPath $LogFile -Encoding ASCII -Value $line

    $color = if ($overall -eq 'OK' -and -not $reason) { 'Green' } elseif ($overall -eq 'OK') { 'Yellow' } else { 'Red' }
    Write-Host $line -ForegroundColor $color

    Start-Sleep -Seconds $Interval
}
