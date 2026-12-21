<#
.SYNOPSIS
Grow C: to 400-408 GiB. Never shrink it.
.EXAMPLE
.\Expand-CDrive.ps1 -WhatIf
.EXAMPLE
.\Expand-CDrive.ps1
.DESCRIPTION
Run from elevated 64-bit Windows PowerShell with Storage and BitLocker cmdlets.
Back up the whole disk first. On GPT, if needed, stage and verify a replacement
WinRE partition before removing the old one. Only approve removal for a dedicated
Windows recovery partition with no vendor tools or other data. No automatic rollback.
#>
# Blue Ridge Systems Consulting
[CmdletBinding(SupportsShouldProcess)]
param()
#requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
$reType = '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'
function Invoke-ReAgent {
    $output = & reagentc.exe @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($output -join ' ') }
    $output -join [Environment]::NewLine
}
function Assert-ReLocation($part) {
    $info = Invoke-ReAgent /info
    $location = "harddisk$($part.DiskNumber)\partition$($part.PartitionNumber)\Recovery\WindowsRE"
    if ($info -notmatch ([regex]::Escape($location) + '\s*(\r?\n|$)')) {
        throw "Cannot verify active WinRE at $location. $info"
    }
}
function Get-Limit {
    [long](Get-PartitionSupportedSize -DriveLetter C).SizeMax
}
if ($env:SystemDrive -ne 'C:' -or ![Environment]::Is64BitProcess) { throw 'Requires Windows on C: and 64-bit PowerShell.' }
if (!$WhatIfPreference) { Update-HostStorageCache }
$c = Get-Partition -DriveLetter C
if ($c.Size -ge 408GB) { Write-Host 'C: already meets or exceeds 408 GiB.'; return }
$d = Get-Disk -Number $c.DiskNumber
$v = Get-Volume -DriveLetter C
if ($d.IsOffline -or $d.IsReadOnly -or $d.HealthStatus -ne 'Healthy' -or $v.HealthStatus -ne 'Healthy' -or $v.FileSystem -ne 'NTFS') { throw 'Requires healthy writable disk and healthy NTFS C:.' }
$active = $null
$target = [Math]::Min([long]408GB,(Get-Limit))
if ($target -lt 400GB) {
    if ($d.PartitionStyle -ne 'GPT' -or !$c.IsBoot -or !$d.UniqueId) { throw 'Automatic WinRE relocation requires a GPT boot disk with a unique ID.' }
    $after = @(Get-Partition -DiskNumber $d.Number | Where-Object Offset -gt $c.Offset)
    $old = $after[0]
    if ($after.Count -ne 1 -or $old.GptType -ne $reType -or !$old.Guid -or ($old.DriveLetter -match '[A-Za-z]') -or $old.IsSystem -or $old.IsBoot -or $old.Size -gt 4GB) {
        throw 'Expected only a small, dedicated GPT recovery partition after C:. No changes.'
    }
    Assert-ReLocation $old
    $bl = Get-BitLockerVolume -MountPoint C:
    if ($bl.VolumeStatus -ne 'FullyDecrypted') { throw 'Encrypted or transitioning C: detected. Automatic recovery relocation skipped.' }
    $reserve = [long]([Math]::Ceiling([Math]::Max([long]2GB,[long]$old.Size) / 1MB) * 1MB)
    $start = [long]([Math]::Floor(($d.Size - $reserve - 1MB) / 1MB) * 1MB)
    $target = [Math]::Min([long]408GB,[long]($start - $c.Offset))
    if ($start -lt ($old.Offset + $old.Size) -or $target -lt 400GB) { throw 'Insufficient trailing space for both C: and replacement WinRE.' }
    $plan = "Create WinRE at offset $start on disk $($d.Number), switch WinRE, delete partition $($old.PartitionNumber), grow C: to $($target / 1GB) GiB"
    if (!$PSCmdlet.ShouldProcess($plan,'Change disk layout')) { return }
    Write-Warning $plan
    if ((Read-Host 'Confirm a full backup and that the old recovery partition has no other needed data. Type MOVE') -cne 'MOVE') { return }
    $work = Join-Path $env:SystemRoot ('WinRE-Backup-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $work | Out-Null
    Write-Host "Recovery backup directory: $work"
    $disabled = $false
    try {
        $new = New-Partition -DiskNumber $d.Number -Offset $start -Size $reserve -AssignDriveLetter
        if ($new.DriveLetter -notmatch '[A-Za-z]' -or !$new.Guid -or $new.Offset -ne $start) { throw 'Unexpected replacement partition.' }
        $new | Format-Volume -FileSystem NTFS -NewFileSystemLabel 'Windows RE tools' -Confirm:$false | Out-Null
        $root = "$($new.DriveLetter):\"
        $folder = Join-Path $root 'Recovery\WindowsRE'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        Assert-ReLocation $old
        Invoke-ReAgent /disable
        $disabled = $true
        $wim = Join-Path $env:SystemRoot 'System32\Recovery\Winre.wim'
        $hash = (Get-FileHash -LiteralPath $wim).Hash
        foreach ($dir in @($work,$folder)) {
            $copy = Join-Path $dir 'Winre.wim'
            Copy-Item -LiteralPath $wim -Destination $copy -Force
            if ((Get-FileHash -LiteralPath $copy).Hash -ne $hash) { throw 'WinRE image verification failed.' }
        }
        if ((Get-Volume -DriveLetter $new.DriveLetter).SizeRemaining -lt 250MB) { throw 'Insufficient WinRE free space.' }
        Invoke-ReAgent /setreimage /path $folder
        $new | Remove-PartitionAccessPath -AccessPath $root
        $dp = Join-Path $work 'recovery.txt'
        @("select disk $($d.Number)","select partition $($new.PartitionNumber)","set id=$reType override",'gpt attributes=0x8000000000000001','exit') | Set-Content $dp -Encoding ASCII
        & diskpart.exe /s $dp
        if ($LASTEXITCODE -ne 0) { throw 'DiskPart failed.' }
        Update-HostStorageCache
        $check = Get-Partition -DiskNumber $d.Number -PartitionNumber $new.PartitionNumber
        if ($check.Guid -ne $new.Guid -or $check.GptType -ne $reType -or !$check.NoDefaultDriveLetter) { throw 'Replacement recovery partition validation failed.' }
        Invoke-ReAgent /enable
        $disabled = $false
        Assert-ReLocation $check
        $remove = Get-Partition -DiskNumber $d.Number -PartitionNumber $old.PartitionNumber
        if ($remove.Guid -ne $old.Guid -or $remove.GptType -ne $reType -or $remove.Offset -ne $old.Offset -or (Get-Disk -Number $d.Number).UniqueId -ne $d.UniqueId) { throw 'Original disk layout changed.' }
        $remove | Remove-Partition -Confirm:$false
        Update-HostStorageCache
        $active = Get-Partition -DiskNumber $d.Number | Where-Object Guid -eq $new.Guid
        Assert-ReLocation $active
    } catch {
        if ($disabled) { try { Invoke-ReAgent /enable } catch { Write-Warning 'WinRE may be disabled.' } }
        Write-Warning "Stop and inspect reagentc /info and Disk Management before retrying. Check $work for backup files."
        throw
    }
    $target = [Math]::Min($target,(Get-Limit))
    if ($target -lt 400GB) { throw 'WinRE moved but C: still cannot reach 400 GiB.' }
}
if ($target -le $c.Size) { Write-Host 'C: already at maximum available size.'; return }
if ($PSCmdlet.ShouldProcess('C:',"Expand to $($target / 1GB) GiB")) {
    Resize-Partition -DriveLetter C -Size $target -Confirm:$false
    $final = Get-Partition -DriveLetter C
    if ($final.Size -lt 400GB -or $final.Size -gt 408GB) { throw 'Check final partition size.' }
    if ($active) { Assert-ReLocation $active }
    Write-Host "C: now $($final.Size / 1GB) GiB"
}
