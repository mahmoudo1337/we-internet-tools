# ============================================================
# Saves the router's admin login for internet-usage.ps1 to
# ~\.config\internet-usage\router.conf, then checks it by
# reading the counters once. The password is encrypted with
# Windows DPAPI, so only your Windows account on this PC can
# read it.
# ============================================================

$confDir = Join-Path $HOME '.config\internet-usage'
$conf = Join-Path $confDir 'router.conf'

$user = Read-Host 'Router admin username'
$pass = Read-Host 'Router admin password' -AsSecureString

New-Item -ItemType Directory -Force -Path $confDir | Out-Null
@(
    "ROUTER_USER=$user"
    "ROUTER_PASS_DPAPI=$(ConvertFrom-SecureString $pass)"
    ''
    '# Optional overrides (defaults shown)'
    '#BASE=https://192.168.1.1'
    '#WAN_PAGE=html/bbsp/waninfo/waninfo_tedata.asp'
    '#PC_INTERFACE=Ethernet'
) | Set-Content -LiteralPath $conf -Encoding ASCII

Write-Output "Saved to $conf"
Write-Output 'Testing...'
& (Join-Path $PSScriptRoot 'internet-usage.ps1') -Test
