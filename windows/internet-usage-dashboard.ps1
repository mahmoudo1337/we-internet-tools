# ============================================================
# Internet Usage Dashboard for Windows - data generator
# Same output as bin/internet-usage-dashboard.sh: turns
# ~\internet-usage.log into hourly totals per day (this PC vs
# other devices) plus the current WE quota cycle, and writes
# them to ~\internet-usage-dashboard\data.js, which index.html
# in the same folder reads.
#
# Run by internet-usage.ps1 every few minutes; safe to run by
# hand at any time.
# ============================================================

$UsageLog = Join-Path $HOME 'internet-usage.log'
$QuotaConf = Join-Path $HOME '.config\internet-usage\quota.conf'
$OutDir = Join-Path $HOME 'internet-usage-dashboard'

if (-not (Test-Path -LiteralPath $UsageLog)) { exit 0 }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# Keep the page next to its data, updated from the repo
$htmlSrc = Join-Path $PSScriptRoot '..\dashboard\index.html'
$htmlDst = Join-Path $OutDir 'index.html'
if ((Test-Path -LiteralPath $htmlSrc) -and (-not (Test-Path -LiteralPath $htmlDst) -or
        (Get-Item -LiteralPath $htmlSrc).LastWriteTime -gt (Get-Item -LiteralPath $htmlDst).LastWriteTime)) {
    Copy-Item -LiteralPath $htmlSrc -Destination $htmlDst -Force
}

$QuotaGB = 500
$RenewDay = 7
$BaseUsedGB = 0
$BaseTime = ''
if (Test-Path -LiteralPath $QuotaConf) {
    foreach ($line in Get-Content -LiteralPath $QuotaConf) {
        if ($line -match '^\s*([A-Z_]+)=(.*)$') {
            $value = $Matches[2].Trim()
            if ($value -match '^"(.*)"$' -or $value -match "^'(.*)'$") { $value = $Matches[1] }
            switch ($Matches[1]) {
                'QUOTA_GB'     { $QuotaGB = [int]$value }
                'RENEW_DAY'    { $RenewDay = [int]$value }
                'BASE_USED_GB' { $BaseUsedGB = [double]$value }
                'BASE_TIME'    { $BaseTime = $value }
            }
        }
    }
}

$culture = [Globalization.CultureInfo]::InvariantCulture

# Start and end of the current quota cycle (renews at midnight on RenewDay)
$today = (Get-Date).Date
if ($today.Day -ge $RenewDay) {
    $cycleStart = Get-Date -Year $today.Year -Month $today.Month -Day $RenewDay
} else {
    $cycleStart = (Get-Date -Year $today.Year -Month $today.Month -Day $RenewDay).AddMonths(-1)
}
$cycleStart = $cycleStart.Date
$cycleEnd = $cycleStart.AddMonths(1)

# The portal reading only counts within the cycle it was taken in
$countFrom = $cycleStart
$baseGiB = 0.0
if ($BaseTime) {
    $bt = [datetime]::ParseExact($BaseTime, 'yyyy-MM-dd HH:mm:ss', $culture)
    if ($bt -ge $cycleStart -and $bt -lt $cycleEnd) {
        $countFrom = $bt
        $baseGiB = $BaseUsedGB
    }
}

$Wrap = [double]4294967296
$MiB = [double]1048576
# A minute can never carry more than this (bytes/s, with margin)
$MaxDown = 13000000 * 1.2
$MaxUp = 1400000 * 1.2

# hour key "yyyy-MM-dd HH" -> [pcDown, pcUp, othersDown, othersUp, estimated]
$hours = @{}
$script:used = 0.0

function Add-Hour([string]$key, [double]$pd, [double]$pu, [double]$od, [double]$ou, [bool]$est) {
    $h = $hours[$key]
    if (-not $h) { $h = [double[]](0, 0, 0, 0, 0); $hours[$key] = $h }
    $h[0] += $pd; $h[1] += $pu; $h[2] += $od; $h[3] += $ou
    if ($est) { $h[4] = 1 }
}

# Add one log row to its hour (or spread it over the hours it
# covers, for long gaps while the PC was asleep)
function Add-Row($row) {
    $pd = [math]::Min($row.PcDown, $row.Down); $od = $row.Down - $pd
    $pu = [math]::Min($row.PcUp, $row.Up);     $ou = $row.Up - $pu

    if ($row.End -gt $countFrom) { $script:used += $row.Down + $row.Up }

    if ($row.Secs -le 120) {
        Add-Hour $row.End.ToString('yyyy-MM-dd HH', $culture) $pd $pu $od $ou ($row.Flag -ne 'ok')
        return
    }
    $t = $row.End.AddSeconds(-$row.Secs)
    while ($t -lt $row.End) {
        $next = $t.Date.AddHours($t.Hour + 1)
        if ($next -gt $row.End) { $next = $row.End }
        $f = ($next - $t).TotalSeconds / $row.Secs
        Add-Hour $t.ToString('yyyy-MM-dd HH', $culture) ($pd * $f) ($pu * $f) ($od * $f) ($ou * $f) $true
        $t = $next
    }
}

$pattern = '^(\S+ \S+) secs=(\d+) down=(\d+) up=(\d+) pc_down=(\d+) pc_up=(\d+) (\w+)'
$buf = $null
$last = ''

foreach ($line in [IO.File]::ReadLines($UsageLog)) {
    if ($line -notmatch $pattern) { continue }
    $row = @{
        End = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $culture)
        Secs = [double]$Matches[2]; Down = [double]$Matches[3]; Up = [double]$Matches[4]
        PcDown = [double]$Matches[5]; PcUp = [double]$Matches[6]; Flag = $Matches[7]
    }

    # Router counter glitch: one impossible minute right after a
    # bogus one, the two summing to the real traffic + 2^32
    if ($buf -and $row.Secs -le 120 -and $buf.Secs -le 120) {
        if ($row.Down -gt $row.Secs * $MaxDown -and $buf.Down + $row.Down -ge $Wrap) {
            $row.Down = $buf.Down + $row.Down - $Wrap; $buf.Down = 0
        }
        if ($row.Up -gt $row.Secs * $MaxUp -and $buf.Up + $row.Up -ge $Wrap) {
            $row.Up = $buf.Up + $row.Up - $Wrap; $buf.Up = 0
        }
    }

    if ($buf) { Add-Row $buf }
    $buf = $row
    $last = $Matches[1]
}
if ($buf) { Add-Row $buf }

# days: { "yyyy-MM-dd": [ [pcDown, pcUp, othersDown, othersUp, estimated] x 24 ] } in MiB
$byDay = @{}
foreach ($key in $hours.Keys) {
    $day = $key.Substring(0, 10)
    if (-not $byDay[$day]) { $byDay[$day] = New-Object 'string[]' 24 }
    $h = $hours[$key]
    $byDay[$day][[int]$key.Substring(11, 2)] = '[{0},{1},{2},{3},{4}]' -f `
        [math]::Round($h[0] / $MiB), [math]::Round($h[1] / $MiB),
        [math]::Round($h[2] / $MiB), [math]::Round($h[3] / $MiB), [int]$h[4]
}

$sb = New-Object Text.StringBuilder
[void]$sb.Append('window.USAGE = {')
[void]$sb.AppendFormat($culture, '"generated":"{0}","lastReading":"{1}",', (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $culture), $last)
[void]$sb.AppendFormat($culture, '"quota":{{"limitGB":{0},"renewDay":{1},"cycleStart":"{2}","cycleEnd":"{3}","baseGiB":{4},"usedGiB":{5:0.00}}},',
    $QuotaGB, $RenewDay, $cycleStart.ToString('yyyy-MM-dd', $culture), $cycleEnd.ToString('yyyy-MM-dd', $culture),
    $baseGiB, ($baseGiB + $script:used / 1073741824))
[void]$sb.Append('"days":{')
$first = $true
foreach ($day in ($byDay.Keys | Sort-Object)) {
    if (-not $first) { [void]$sb.Append(',') }
    $first = $false
    $cells = foreach ($c in $byDay[$day]) { if ($c) { $c } else { 'null' } }
    [void]$sb.Append('"' + $day + '":[' + ($cells -join ',') + ']')
}
[void]$sb.Append('}};')

$tmp = Join-Path $OutDir 'data.js.tmp'
[IO.File]::WriteAllText($tmp, $sb.ToString())
Move-Item -LiteralPath $tmp -Destination (Join-Path $OutDir 'data.js') -Force
