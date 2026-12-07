<#
.SYNOPSIS
  Deletes the kind cluster "vehicle-lab" (its node container and everything in it).
  Tested in Windows PowerShell 5.1; written to run in PowerShell 7 too (untested).
#>
$ErrorActionPreference = "Continue"
kind delete cluster --name vehicle-lab 2>&1 | ForEach-Object { "$_" }
Write-Host "Remaining kind clusters:"
$left = kind get clusters 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -and $_ -notmatch "No kind clusters" }
if ($left) { $left } else { Write-Host "  (none)" }
