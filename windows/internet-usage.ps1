# ============================================================
# Internet Usage Logger for Windows
# Same job and log format as bin/internet-usage.sh: signs in to
# the router every minute, reads the internet connection's
# counters from the WAN Information page, signs out, and logs
# how much the whole house downloaded/uploaded in each interval,
# plus this PC's share. Also raises the heavy-use alert and
# rebuilds the dashboard data every few minutes.
#
# Works in Windows PowerShell 5.1 (built into Windows 10/11)
# and PowerShell 7. Needs curl.exe (built in since Windows 10
# version 1803).
#
# Usage: internet-usage.ps1          run the logger
#        internet-usage.ps1 -Test    read the counters once and exit
# ============================================================

param([switch]$Test)

$Interval = 60
$UsageLog = Join-Path $HOME 'internet-usage.log'
$ConfDir = Join-Path $HOME '.config\internet-usage'
$Conf = Join-Path $ConfDir 'router.conf'

# Router address and WAN page; router.conf can override both
$Base = 'https://192.168.1.1'
$WanPage = 'html/bbsp/waninfo/waninfo_tedata.asp'

# This PC's network adapter; empty = the one with the default route
$PcInterface = ''

# Router counters wrap at 2^32
$Wrap = [int64]4294967296

# Fastest the line can go (bytes/s), slightly above sync speed.
# Readings further apart than Wrap / rate may hide a byte wrap.
$MaxDownRate = [int64]13000000
$MaxUpRate = [int64]1400000

# Wait this long after a failed sign-in, so a wrong password
# doesn't get the router admin account locked
$LoginBackoff = 600

# Heavy-use alert: notify when other devices (not this PC)
# download faster than AlertMbps for most of the last few minutes
$AlertMbps = 12
$AlertWindow = 6          # minutes looked at
$AlertMinHigh = 5         # of which this many must be over AlertMbps
$AlertCooldown = 3600     # seconds between alerts

# Rebuild ~\internet-usage-dashboard\data.js this often (seconds)
$Dashboard = Join-Path $PSScriptRoot 'internet-usage-dashboard.ps1'
$DashboardEvery = 300

$Jar = Join-Path $env:TEMP 'internet-usage.cookies'

# ------------------------------------------------------------
# Read router.conf: KEY=value lines, # comments, optional quotes
# ------------------------------------------------------------

function Read-Conf($path) {
    $conf = @{}
    foreach ($line in Get-Content -LiteralPath $path) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
            $value = $Matches[2].Trim()
            if ($value -match '^"(.*)"$' -or $value -match "^'(.*)'$") { $value = $Matches[1] }
            $conf[$Matches[1]] = $value
        }
    }
    $conf
}

if (-not (Test-Path -LiteralPath $Conf)) {
    Write-Error "Missing $Conf - run windows\set-router-login.ps1"
    exit 1
}

$c = Read-Conf $Conf
$RouterUser = $c['ROUTER_USER']
if ($c['ROUTER_PASS_DPAPI']) {
    # Encrypted for this Windows user by set-router-login.ps1
    $secure = ConvertTo-SecureString $c['ROUTER_PASS_DPAPI']
    $RouterPass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR(
        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
} else {
    $RouterPass = $c['ROUTER_PASS']
}
if ($c['BASE']) { $Base = $c['BASE'] }
if ($c['WAN_PAGE']) { $WanPage = $c['WAN_PAGE'] }
if ($c['PC_INTERFACE']) { $PcInterface = $c['PC_INTERFACE'] }

# ------------------------------------------------------------
# Read router counters: sign in, fetch WAN page, sign out
# Returns @(txPkts, txBytes, rxPkts, rxBytes) or $null
# ------------------------------------------------------------

function Read-Router {
    Remove-Item -LiteralPath $Jar -ErrorAction SilentlyContinue

    $token = (& curl.exe -sk --max-time 10 -X POST "$Base/asp/GetRandCount.asp") -join '' -replace '[^0-9a-fA-F]', ''
    if (-not $token) { return $null }

    $passB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($RouterPass))
    & curl.exe -sk --max-time 10 -c $Jar -b 'Cookie=body:Language:english:id=-1' `
        --data-urlencode "UserName=$RouterUser" `
        --data-urlencode "PassWord=$passB64" `
        --data-urlencode 'Language=english' `
        --data-urlencode "x.X_HW_Token=$token" `
        -o NUL "$Base/login.cgi" | Out-Null

    $page = (& curl.exe -sk --max-time 15 -b $Jar "$Base/$WanPage") -join "`n"

    $logoutToken = ''
    if ($page -match 'id="hwonttoken" value="([0-9a-fA-F]{16,})"') { $logoutToken = $Matches[1] }
    & curl.exe -sk --max-time 10 -b $Jar --data-urlencode "x.X_HW_Token=$logoutToken" `
        -o NUL "$Base/logout.cgi?RequestFile=html/logout.html" | Out-Null
    Remove-Item -LiteralPath $Jar -ErrorAction SilentlyContinue

    # WANStats("domain","txPkts","txBytes","txErr","txDrop","rxPkts","rxBytes",...)
    # The internet connection is the busiest one
    $best = $null
    foreach ($m in [regex]::Matches($page, 'new WANStats\(([^)]*)\)')) {
        $f = $m.Groups[1].Value.Replace('"', '').Split(',')
        if ($f.Count -lt 7) { continue }
        $rxPkts = [int64]0
        if (-not [int64]::TryParse($f[5].Trim(), [ref]$rxPkts)) { continue }
        if ($rxPkts -gt 0 -and ($null -eq $best -or $rxPkts -gt $best[2])) {
            $best = @([int64]$f[1].Trim(), [int64]$f[2].Trim(), $rxPkts, [int64]$f[6].Trim())
        }
    }
    $best
}

# ------------------------------------------------------------
# Read this PC's counters (64-bit, no wrap)
# Returns @(sentBytes, receivedBytes)
# ------------------------------------------------------------

function Get-PcAdapter {
    if ($PcInterface) { return $PcInterface }
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object RouteMetric, InterfaceMetric | Select-Object -First 1
    if ($route) { $route.InterfaceAlias } else { '' }
}

function Read-Pc {
    $alias = Get-PcAdapter
    if ($alias) {
        $s = Get-NetAdapterStatistics -Name $alias -ErrorAction SilentlyContinue
        if ($s) { return @([int64]$s.SentBytes, [int64]$s.ReceivedBytes) }
    }
    @([int64]0, [int64]0)
}

# ------------------------------------------------------------
# Bytes moved between two router readings
# Returns @(bytes, flag); flag is:
#   ok    - exact
#   est   - readings too far apart to rule out byte wraps;
#           wrap count estimated from the packet counter
#   reset - router restarted or reconnected; counts only
#           traffic since the restart
# ------------------------------------------------------------

function Get-BytesDelta([int64]$ob, [int64]$nb, [int64]$op, [int64]$np, [int64]$secs, [int64]$rate, [int64]$bpp) {
    if ($np -ge $op) {
        $pkts = $np - $op
    } elseif ($op -gt $Wrap - 500000000) {
        $pkts = $np + $Wrap - $op          # packet counter wrapped
    } else {
        return @($nb, 'reset')
    }

    $mod = (($nb - $ob) % $Wrap + $Wrap) % $Wrap

    if ($rate * $secs -lt $Wrap) { return @($mod, 'ok') }

    $est = $pkts * $bpp
    $k = [int64][math]::Floor(($est - $mod + $Wrap / 2) / $Wrap)
    if ($k -lt 0) { $k = 0 }
    @(($mod + $k * $Wrap), 'est')
}

function Get-PcDelta([int64]$old, [int64]$new) {
    if ($old -gt 0 -and $new -ge $old) { $new - $old } else { [int64]0 }
}

# ------------------------------------------------------------
# Heavy-use alert
# Keeps a 0/1 string of recent minutes in $script:HighMinutes
# ------------------------------------------------------------

$script:HighMinutes = ''
$script:LastAlert = 0
$script:Notify = $null

function Show-Alert([string]$title, [string]$text) {
    if (-not $script:Notify) {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $script:Notify = New-Object System.Windows.Forms.NotifyIcon
        $script:Notify.Icon = [System.Drawing.SystemIcons]::Information
        $script:Notify.Text = 'Internet usage logger'
        $script:Notify.Visible = $true
    }
    $script:Notify.ShowBalloonTip(15000, $title, $text, [System.Windows.Forms.ToolTipIcon]::Warning)
}

function Test-Alert([int64]$down, [int64]$pcDown, [int64]$secs, [int64]$now) {
    $others = [math]::Max([int64]0, $down - $pcDown)
    $mbps = [int64][math]::Floor($others * 8 / $secs / 1000000)
    $high = if ($mbps -ge $AlertMbps) { '1' } else { '0' }

    $script:HighMinutes += $high
    if ($script:HighMinutes.Length -gt $AlertWindow) { $script:HighMinutes = $script:HighMinutes.Substring(1) }

    $count = ($script:HighMinutes.ToCharArray() | Where-Object { $_ -eq '1' }).Count
    if ($count -ge $AlertMinHigh -and $now - $script:LastAlert -ge $AlertCooldown) {
        $script:LastAlert = $now
        $gbPerHour = [math]::Floor($mbps * 45 / 100)
        Show-Alert "Heavy internet use: $mbps Mbps" ("Other devices have been downloading fast for $AlertWindow minutes " +
            "(~$gbPerHour GB/hour). If OSN is playing on the TV, fully close and reopen the app.")
    }
}

# ------------------------------------------------------------
# Test mode
# ------------------------------------------------------------

if ($Test) {
    $r = Read-Router
    if (-not $r) {
        Write-Output 'FAILED: could not read the counters (wrong login, or someone signed in to the router?)'
        exit 1
    }
    Write-Output "OK: download $($r[3]) bytes / $($r[2]) packets, upload $($r[1]) bytes / $($r[0]) packets"
    Write-Output "This PC's adapter: $(Get-PcAdapter)"
    exit 0
}

# ------------------------------------------------------------
# Main loop
# ------------------------------------------------------------

$prev = $null
$lastDashboard = 0

# Average bytes per packet, refined from exact intervals
$bppDown = [int64]1000
$bppUp = [int64]300

while ($true) {

    $now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $r = Read-Router
    $pc = Read-Pc

    if (-not $r) {
        Write-Warning "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') could not read router counters, retrying in ${LoginBackoff}s"
        Start-Sleep -Seconds $LoginBackoff
        continue
    }

    if ($prev) {
        $secs = $now - $prev.Time

        $d = Get-BytesDelta $prev.RxBytes $r[3] $prev.RxPkts $r[2] $secs $MaxDownRate $bppDown
        $u = Get-BytesDelta $prev.TxBytes $r[1] $prev.TxPkts $r[0] $secs $MaxUpRate $bppUp
        $down = [int64]$d[0]; $up = [int64]$u[0]

        if ($d[1] -eq 'reset' -or $u[1] -eq 'reset') {
            $flag = 'reset'
        } elseif ($d[1] -eq 'est' -or $u[1] -eq 'est') {
            $flag = 'est'
        } else {
            $flag = 'ok'
            # Refine bytes-per-packet from busy exact intervals
            $pkts = $r[2] - $prev.RxPkts
            if ($pkts -ge 1000) { $bppDown = [int64][math]::Floor(($bppDown * 4 + $down / $pkts) / 5) }
            $pkts = $r[0] - $prev.TxPkts
            if ($pkts -ge 1000) { $bppUp = [int64][math]::Floor(($bppUp * 4 + $up / $pkts) / 5) }
        }

        $pcDown = Get-PcDelta $prev.PcRx $pc[1]
        $pcUp = Get-PcDelta $prev.PcTx $pc[0]

        $stamp = [DateTimeOffset]::FromUnixTimeSeconds($now).LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss')
        Add-Content -LiteralPath $UsageLog -Encoding ASCII -Value (
            "$stamp secs=$secs down=$down up=$up pc_down=$pcDown pc_up=$pcUp $flag")

        # Only exact one-minute readings count towards the alert;
        # a gap (PC asleep) starts the window over
        if ($flag -eq 'ok' -and $secs -le $Interval * 2) {
            Test-Alert $down $pcDown $secs $now
        } else {
            $script:HighMinutes = ''
        }

        if ($now - $lastDashboard -ge $DashboardEvery) {
            $shell = (Get-Process -Id $PID).Path
            Start-Process -FilePath $shell -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Dashboard`"")
            $lastDashboard = $now
        }
    }

    $prev = @{
        Time = $now
        TxPkts = $r[0]; TxBytes = $r[1]; RxPkts = $r[2]; RxBytes = $r[3]
        PcTx = $pc[0]; PcRx = $pc[1]
    }

    Start-Sleep -Seconds $Interval
}
