<#
  Slide Remote - one-time fix so phones on the same Wi-Fi can reach this computer.
  Started by "Allow phones to connect (run once).bat". Needs administrator
  permission (Windows asks; click Yes).

  What it changes in Windows Firewall:
  1. Turns off "block" rules for Windows PowerShell. Windows adds these when its
     firewall question is cancelled or only one box is ticked, and block rules
     win over allow rules.
  2. Adds one rule named "Slide Remote" that allows TCP ports 8765-8784 (the
     ports Slide Remote uses) on all network types.
  To undo: Windows Security > Firewall & network protection > Advanced settings >
  Inbound Rules > delete "Slide Remote".

  This file must stay plain ASCII (Windows PowerShell 5.1).
#>
$ErrorActionPreference = 'Stop'

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
  Write-Host ''
  Write-Host '  Windows will ask for permission to change the firewall. Click Yes.'
  try {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
  } catch {
    Write-Host ''
    Write-Host '  Permission was not given, so nothing was changed.' -ForegroundColor Yellow
    Write-Host ''
    Read-Host '  Press Enter to close'
  }
  exit
}

Write-Host ''
Write-Host '  Slide Remote - letting phones on your Wi-Fi connect' -ForegroundColor Cyan
Write-Host '  ---------------------------------------------------' -ForegroundColor Cyan
Write-Host ''
try {
  # 1. Block rules for PowerShell (created when the firewall question was cancelled)
  Write-Host '  Checking the firewall (this can take a few seconds)...'
  $blockRules = @(
    Get-NetFirewallApplicationFilter |
      Where-Object { $_.Program -like '*\WindowsPowerShell\v1.0\powershell.exe' } |
      Get-NetFirewallRule |
      Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' -and $_.Enabled -eq 'True' }
  )
  foreach ($r in $blockRules) {
    Disable-NetFirewallRule -Name $r.Name
    Write-Host "  - Turned off a rule that blocked PowerShell ($($r.DisplayName))"
  }

  # 2. Allow Slide Remote's ports on every network type (Private and Public)
  Get-NetFirewallRule -DisplayName 'Slide Remote' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
  New-NetFirewallRule -DisplayName 'Slide Remote' `
    -Description 'Lets phones on the same network use Slide Remote (TCP 8765-8784).' `
    -Direction Inbound -Action Allow -Protocol TCP -LocalPort '8765-8784' -Profile Any | Out-Null
  Write-Host '  - Allowed Slide Remote through the firewall'

  Write-Host ''
  Write-Host '  Done! Phones on your Wi-Fi can now reach this computer.' -ForegroundColor Green
  Write-Host '  Close the black Slide Remote window if it is open, start it again,'
  Write-Host '  and scan the QR code with your phone.'
} catch {
  Write-Host ''
  Write-Host "  Something went wrong: $($_.Exception.Message)" -ForegroundColor Red
  Write-Host '  You can do the same thing by hand: Start > "Allow an app through Windows Firewall"'
  Write-Host '  > Change settings > tick Private AND Public for every "Windows PowerShell" line > OK.'
}
Write-Host ''
Read-Host '  Press Enter to close'
