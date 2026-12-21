<#
.SYNOPSIS
Expands C: using adjacent unallocated space, up to 408 GB.
.DESCRIPTION
Requires elevated Windows PowerShell and the Storage module. Changes the
partition and filesystem only if at least 400 GB total is attainable.
Never shrinks C: or moves other partitions. Back up before running.
.EXAMPLE
.\Expand-CDrive.ps1
#>
# Blue Ridge Systems Consulting
$ErrorActionPreference = "Stop"
try {
    $Drive = "C"
    $Minimum = 400GB
    $Maximum = 408GB
    $Admin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $Admin) {
        throw "Run PowerShell as Administrator."
    }
    Write-Host "Scanning disk configuration..." -ForegroundColor Cyan
    Update-HostStorageCache
    $Partition = Get-Partition -DriveLetter $Drive
    $Supported = Get-PartitionSupportedSize -DriveLetter $Drive
    $Current = $Partition.Size
    $Target = [Math]::Min([Int64]$Maximum, [Int64]$Supported.SizeMax)
    Write-Host "Current Size   : $([Math]::Round($Current / 1GB, 2)) GB"
    Write-Host "Maximum Size   : $([Math]::Round($Supported.SizeMax / 1GB, 2)) GB"
    Write-Host "Target Size    : $([Math]::Round($Target / 1GB, 2)) GB"
    if ($Current -ge $Maximum) {
        Write-Host "C: is already 408 GB or larger." -ForegroundColor Green
        return
    }
    if ($Target -lt $Minimum) {
        Write-Host "Insufficient adjacent unallocated space." -ForegroundColor Yellow
        Write-Host "Check virtual disk capacity or recovery partition placement."
        Get-Partition -DiskNumber $Partition.DiskNumber |
            Format-Table PartitionNumber, DriveLetter, Type, Size
        return
    }
    if ($Target -le $Current) {
        Write-Host "C: is already at its maximum available size." -ForegroundColor Green
        return
    }
    Write-Host "Expanding C:..." -ForegroundColor Cyan
    Resize-Partition -DriveLetter $Drive -Size $Target -Confirm:$false
    $Final = Get-Partition -DriveLetter $Drive
    Write-Host "Expansion completed successfully!" -ForegroundColor Green
    Write-Host "Final Size     : $([Math]::Round($Final.Size / 1GB, 2)) GB"
    Write-Host "Space Added    : $([Math]::Round(($Final.Size - $Current) / 1GB, 2)) GB"
    Get-Volume -DriveLetter $Drive |
        Format-Table DriveLetter, FileSystem, HealthStatus,
        @{N="Size (GB)";E={[Math]::Round($_.Size/1GB,2)}},
        @{N="Free (GB)";E={[Math]::Round($_.SizeRemaining/1GB,2)}}
}
catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
