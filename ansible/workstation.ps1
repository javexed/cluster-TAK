<#
.SYNOPSIS
  Windows, for a cluster on private names: the console's names in the hosts file, and its root
  CA in the computer's Trusted Root store, so Edge, Chrome and Firefox (120 and later) trust the
  pages without a warning. The same as workstation.yml does on Linux and macOS.

.DESCRIPTION
  workstation.yml writes this script to a folder with the names (infra-tak.json) and, with the
  console's own CA, its root (root.crt):

    ansible-playbook -i inventory/hosts.yml workstation.yml -e workstation_bundle=/mnt/c/Users/me/infra-tak

  Then, in an administrator PowerShell (Windows PowerShell 5.1 or PowerShell 7):

    powershell -ExecutionPolicy Bypass -File C:\Users\me\infra-tak\workstation.ps1           # add
    powershell -ExecutionPolicy Bypass -File C:\Users\me\infra-tak\workstation.ps1 -Remove   # take out

  Running it again changes nothing. A new root (the cluster rebuilt) replaces the one it added
  before: it finds its own by the friendly name "infra-TAK <domain>".

.PARAMETER Bundle
  The folder with infra-tak.json and root.crt; this script's own folder by default.
.PARAMETER Remove
  Take the names and the root out again.
.PARAMETER HostsFile
  The hosts file; Windows' own by default.
#>
[CmdletBinding()]
param(
  [string]$Bundle = $PSScriptRoot,
  [switch]$Remove,
  [string]$HostsFile = (Join-Path $env:SystemRoot 'System32\drivers\etc\hosts')
)
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 has no $IsWindows; PowerShell 7 elsewhere has it false.
$onWindows = ($PSVersionTable.PSEdition -eq 'Desktop') -or $IsWindows
if ($onWindows) {
  $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
  if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run it in an administrator PowerShell: the hosts file and the computer''s Trusted Root store need it.'
  }
}

$conf = Get-Content -Raw -LiteralPath (Join-Path $Bundle 'infra-tak.json') | ConvertFrom-Json
$domain = $conf.domain
$begin = "# BEGIN infra-TAK $domain (cluster-TAK workstation.ps1)"
$end = "# END infra-TAK $domain (cluster-TAK workstation.ps1)"
# The block under this repository's old name, from before the rename: taken out too.
$oldBegin = "# BEGIN infra-TAK $domain (infra-TAK-deploy workstation.ps1)"
$oldEnd = "# END infra-TAK $domain (infra-TAK-deploy workstation.ps1)"
$changed = @()

# ---- The hosts file: our block, between its two markers, replaced or taken out.
$before = @()
if (Test-Path -LiteralPath $HostsFile) { $before = @(Get-Content -LiteralPath $HostsFile) }
$after = New-Object System.Collections.Generic.List[string]
$inBlock = $false
foreach ($line in $before) {
  if ($line -eq $begin -or $line -eq $oldBegin) { $inBlock = $true; continue }
  if ($inBlock) { if ($line -eq $end -or $line -eq $oldEnd) { $inBlock = $false }; continue }
  $after.Add($line)
}
if (-not $Remove) {
  $after.Add($begin)
  foreach ($e in $conf.names) { $after.Add("$($e.address)  $($e.name)") }
  $after.Add($end)
}
if (($after -join "`n") -ne ($before -join "`n")) {
  Set-Content -LiteralPath $HostsFile -Value $after -Encoding ascii
  $changed += "hosts file ($HostsFile)"
  if ($onWindows) { Clear-DnsClientCache }
}

# ---- The root, in the computer's Trusted Root store (LocalMachine\Root).
$rootFile = Join-Path $Bundle 'root.crt'
$friendly = "infra-TAK $domain"
if ($onWindows) {
  $store = 'Cert:\LocalMachine\Root'
  $ours = @(Get-ChildItem $store | Where-Object { $_.FriendlyName -eq $friendly })
  $want = $null
  if (-not $Remove -and (Test-Path -LiteralPath $rootFile)) {
    $want = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $rootFile
  }
  # Ours that is not the one wanted: an older root, or all of them on -Remove (or with no root,
  # a CA the browsers already trust).
  foreach ($c in $ours) {
    if ($null -eq $want -or $c.Thumbprint -ne $want.Thumbprint) {
      Remove-Item -LiteralPath (Join-Path $store $c.Thumbprint)
      $changed += "removed root $($c.Thumbprint)"
    }
  }
  if ($null -ne $want) {
    $path = Join-Path $store $want.Thumbprint
    if (-not (Test-Path -LiteralPath $path)) {
      Import-Certificate -FilePath $rootFile -CertStoreLocation $store | Out-Null
      $changed += "added root $($want.Thumbprint)"
    }
    $c = Get-Item -LiteralPath $path
    if ($c.FriendlyName -ne $friendly) { $c.FriendlyName = $friendly }
  }
} elseif (Test-Path -LiteralPath $rootFile) {
  Write-Warning 'Not Windows: the hosts file only, no root.'
}

if ($changed.Count -eq 0) { Write-Output 'No change.' } else { $changed | ForEach-Object { Write-Output "Changed: $_" } }
if (-not $Remove) {
  Write-Output ('Open: ' + (($conf.names | ForEach-Object { "https://$($_.name)" }) -join '  '))
  if ($changed -match 'added root') { Write-Output 'Restart the browser once, for the new root.' }
}
