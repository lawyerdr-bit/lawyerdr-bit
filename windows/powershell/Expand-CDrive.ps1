#requires -Version 5.1
#requires -RunAsAdministrator
<#
Windows PowerShell 5.1 x64. Run from C: after closing Steam.
.\Expand-CDrive.ps1 -Mode Plan       # read only, also the default
.\Expand-CDrive.ps1 -Mode Backup     # ONLY recovery P4-P6, never E:
.\Expand-CDrive.ps1 -Mode Rebuild    # fresh recovery backup then typed confirmation
Single supported GPT layout: EFI/MSR/C:/WinRE/Recovery/Recovery/E:.
Rebuild permanently deletes E: and all three recovery partitions. No game
files, saves, mods, screenshots or other E: data will be copied or restored.
Save them separately. Check the recovery copies for OEM content. Keep an
independent tested full disk image and boot media. No automatic rollback.
Test on a clone first. Never retry after a partial rebuild.
#>
[CmdletBinding(SupportsShouldProcess)]
param([ValidateSet('Plan','Backup','Rebuild')][string]$Mode='Plan')
$ErrorActionPreference='Stop'
$target=408GB
$re='{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'
$basic='{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
function Require($ok,$why) { if (!$ok) { throw $why } }
function Agent {
    $out = & "$env:SystemRoot\System32\reagentc.exe" @args
    Require ($LASTEXITCODE -eq 0) ($out -join ' ')
    $out -join [Environment]::NewLine
}
function CheckRE {
    $loc="harddisk$n\partition4\Recovery\WindowsRE"
    Require ((Agent /info) -match ([regex]::Escape($loc)+'\s*(\r?\n|$)')) 'Expected active WinRE on partition 4.'
}
function CheckDisk {
    $now=Get-Disk -Number $n
    Require ($now.Guid -eq $disk.Guid -and $now.UniqueId -eq $disk.UniqueId -and (Get-Partition -DriveLetter C).Guid -eq $c.Guid) 'System disk changed.'
    Require ((Get-Volume -DriveLetter $letter).UniqueId -eq $dest.UniqueId -and (Get-Partition -DriveLetter $letter).DiskNumber -eq $other.Number) 'Backup disk changed.'
}
function Original($i) {
    CheckDisk
    $cur=Get-Partition -DiskNumber $n -PartitionNumber $i
    $old=$parts[$i-1]
    Require ($cur.Guid -eq $old.Guid -and $cur.Offset -eq $old.Offset -and $cur.Size -eq $old.Size -and $cur.GptType -eq $old.GptType -and !$cur.IsBoot -and !$cur.IsSystem) "Partition $i changed."
    $cur
}
$excludedRoots = @('System Volume Information', '$RECYCLE.BIN')
function CopyTree($src,$dst) {
    $skip = foreach ($name in $excludedRoots) { Join-Path $src $name }
    & "$env:SystemRoot\System32\robocopy.exe" $src $dst /E /COPYALL /DCOPY:DAT /B /XJ /R:1 /W:2 /XD @skip /NP /NFL /NDL /LOG+:"$job\copy.log"
    Require ($LASTEXITCODE -in 0,1) "Unexpected robocopy result $LASTEXITCODE. Inspect copy.log."
}
# Reject ambiguous paths, unreadable items and file types that cannot be validated.
function Inventory($root,$rel='') {
    $dir=if ($rel) { Join-Path $root $rel } else { $root }
    foreach ($item in (Get-ChildItem -LiteralPath $dir -Force)) {
        if (!$rel -and $item.Name -in $excludedRoots) { continue }
        $path=if ($rel) { "$rel\$($item.Name)" } else { $item.Name }
        Require (!( $item.Attributes -band [IO.FileAttributes]'ReparsePoint,Encrypted,Offline,SparseFile')) "Unsupported item $path"
        if ($item.PSIsContainer) {
            "D|$path"
            Inventory $root $path
        } else {
            $streams=@(Get-Item -LiteralPath $item.FullName -Force -Stream *)
            Require ($streams.Stream -contains ':$DATA') "Missing data stream $path"
            foreach ($stream in $streams) {
                $file=$item.FullName
                if ($stream.Stream -ne ':$DATA') {
                    Require ($stream.Length -le 16MB) "Large named stream $path"
                    $bytes=[byte[]]@(Get-Content -LiteralPath $file -Force -Stream $stream.Stream -Encoding Byte -ReadCount 1)
                    Require ($bytes.Length -eq $stream.Length) "Incomplete stream $path"
                    $h=[IO.MemoryStream]::new($bytes)
                } else { $h=[IO.File]::OpenRead($file) }
                try { $hash=(Get-FileHash -InputStream $h -Algorithm SHA256).Hash } finally { $h.Dispose() }
                Require ($hash.Length -eq 64) "Cannot hash $path"
                "F|$path|$($stream.Stream)|$($stream.Length)|$hash"
            }
        }
    }
}
function Verify($root,$i) {
    $list=@(Inventory $root | Sort-Object -CaseSensitive)
    $ref=@(Get-Content -LiteralPath "$job\P$i.sha256" -Encoding UTF8)
    Require ($ref.Count -eq $list.Count) "Count mismatch P$i"
    for ($j=0;$j -lt $list.Count;$j++) {
        Require ([string]::Equals($ref[$j],$list[$j],[StringComparison]::Ordinal)) "Mismatch P$i at $($ref[$j])"
    }
}
Require ($env:SystemDrive -eq 'C:' -and [Environment]::Is64BitProcess -and $PWD.Drive.Name -eq 'C') 'Run elevated from C: in 64-bit Windows PowerShell.'
$c=Get-Partition -DriveLetter C
$n=$c.DiskNumber
$disk=Get-Disk -Number $n
$parts=@(Get-Partition -DiskNumber $n | Sort-Object Offset)
$e=$parts[6]
Require ($disk.Guid -and $disk.UniqueId -and $disk.PartitionStyle -eq 'GPT' -and $disk.HealthStatus -eq 'Healthy' -and !$disk.IsReadOnly -and $disk.Size -eq 1000204886016) 'Unexpected disk or health.'
Require (($parts.PartitionNumber -join ',') -eq '1,2,3,4,5,6,7' -and $c.IsBoot -and $parts[2].Guid -eq $c.Guid -and $c.Size -ge 388GB -and $c.Size -lt 389GB -and $e.DriveLetter -eq 'E' -and $e.GptType -eq $basic -and $e.Size -gt 518GB -and $e.Size -lt 519GB) 'Unexpected C:/E: layout.'
$need=8GB
$end=$c.Offset+$target
foreach ($i in 4..7) {
    $p=$parts[$i-1]
    Require ($p.Guid -and !$p.IsReadOnly -and !$p.IsSystem -and !$p.IsBoot -and !($p.AccessPaths -match '^[A-Z]:\\.+')) "Unsupported P$i"
    if ($i -lt 7) { Require ($p.GptType -eq $re -and $p.Size -lt 2GB -and $p.DriveLetter -notmatch '[A-Z]') "Unexpected recovery P$i" }
    
    if ($i -lt 7) { $need+=$p.Size }
}
Require ($parts[0].GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -and $parts[1].GptType -eq '{e3c9e316-0b5c-4db8-817d-f92df00215ae}') 'Unexpected EFI/MSR.'
$reStart=[long]([math]::Ceiling($end/1MB)*1MB)
$dataStart=$reStart+2GB
# E: is recreated empty. Reserve 1 MiB for the end of the GPT disk.
$available = [long]$disk.Size - [long]$dataStart - 1MB
$dataSize = [long]([math]::Floor($available / 1MB) * 1MB)
$freeC = [long](Get-Volume -DriveLetter C).SizeRemaining
Write-Host ("C: free {0:N0} MiB. Planned C: 408 GiB, WinRE 2 GiB, new E: {1:N2} GiB (old E: {2:N2} GiB)." -f ($freeC/1MB),($dataSize/1GB),($e.Size/1GB))
Require ($dataSize -ge 1GB) ("Disk {0} cannot fit C: 408 GiB, WinRE 2 GiB and a usable E:. Space left for E: {1:N0} MiB. Script minimum 1024 MiB." -f $n,($dataSize/1MB))
# Only Rebuild stages the recovery image on C:. Plan and Backup use a separate disk for recovery files.
if ($freeC -le 3GB) { Write-Warning 'Low C: space. Rebuild checks the actual WinRE image size before disabling recovery.' }
Require (Test-Path -LiteralPath 'E:\SteamLibrary\steamapps' -PathType Container) 'Expected Steam library missing.'
Require (!(Get-CimInstance Win32_Service | Where-Object PathName -match '^"?E:\\')) 'Service installed on E:.'
CheckRE
foreach ($l in 'C','E') {
    $v=Get-Volume -DriveLetter $l
    Require ($v.FileSystem -eq 'NTFS' -and $v.HealthStatus -eq 'Healthy' -and (Get-BitLockerVolume -MountPoint "$($l):").VolumeStatus -eq 'FullyDecrypted') "Check NTFS health or encryption on $l"
}
Require (!(Get-CimInstance Win32_PageFileUsage | Where-Object Name -like 'E:\*')) 'E: contains a page file.'
${letter}=$null
foreach ($dest in (Get-Volume | Sort-Object SizeRemaining -Descending)) {
    if ($dest.DriveLetter -notmatch '^[A-Z]$' -or $dest.DriveType -ne 'Fixed' -or $dest.FileSystem -ne 'NTFS' -or $dest.HealthStatus -ne 'Healthy' -or $dest.SizeRemaining -lt $need) { continue }
    $bp=@(Get-Partition -DriveLetter $dest.DriveLetter -ErrorAction SilentlyContinue)
    if ($bp.Count -ne 1 -or $bp[0].DiskNumber -eq $n -or $bp[0].IsReadOnly) { continue }
    $other=Get-Disk -Number $bp[0].DiskNumber
    if ($other.UniqueId -and $other.UniqueId -ne $disk.UniqueId -and $other.BusType -in 'SATA','NVMe','SAS','ATA','USB' -and $other.HealthStatus -eq 'Healthy' -and !$other.IsReadOnly) {
        $letter=$dest.DriveLetter
        break
    }
}
Require ($letter -and $letter -eq $dest.DriveLetter) "Need a separate fixed NTFS disk with $([math]::Ceiling($need/1GB)) GiB free."
$job="$($letter):\BRS-$(New-Guid)"
Write-Host "Disk $n ($($disk.FriendlyName)), E: $((Get-Volume -DriveLetter E).FileSystemLabel), GUID $($e.Guid)"
Write-Host "Recovery-only backup on disk $($other.Number): $job"
Write-Warning "Rebuild ERASES E: and P4-P6. C: 408 GiB, WinRE 2 GiB, empty E: SteamLibrary $([math]::Round($dataSize/1GB,2)) GiB."
Get-ChildItem -LiteralPath 'E:\' -Force | Select-Object Name,Attributes | Format-Table | Out-Host
if ($Mode -eq 'Plan' -or !$PSCmdlet.ShouldProcess("Disk $n, recovery backup $job",$Mode)) { return }
CheckDisk
New-Item -ItemType Directory -Path $job | Out-Null
& "$env:SystemRoot\System32\icacls.exe" $job /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F'
Require ($LASTEXITCODE -eq 0) 'Cannot secure backup folder.'
$parts | Select-Object DiskNumber,PartitionNumber,Offset,Size,Guid,GptType,DriveLetter | Export-Csv "$job\layout.csv" -NoTypeInformation
$mount="C:\BRS-$(New-Guid)"
New-Item -ItemType Directory -Path $mount | Out-Null
function WithMount($part,[scriptblock]$action) {
    $part | Add-PartitionAccessPath -AccessPath "$mount\"
    try {
        $mp=Get-Partition -DiskNumber $n -PartitionNumber $part.PartitionNumber
        Require ($mp.Guid -eq $part.Guid -and $mp.AccessPaths -contains "$mount\") 'Mount identity mismatch.'
        $vol=$mp | Get-Volume
        Require ($vol.FileSystem -eq 'NTFS' -and $vol.HealthStatus -eq 'Healthy') 'Wrong recovery mount.'
        & $action
    } finally { $part | Remove-PartitionAccessPath -AccessPath "$mount\" }
}
function SaveTree($root,$i) {
    Write-Host "Hashing, copying and checking P$i"
    $folder="$job\P$i"
    New-Item -ItemType Directory -Path $folder | Out-Null
    $lines=@(Inventory $root | Sort-Object -CaseSensitive)
    [IO.File]::WriteAllLines("$job\P$i.sha256",[string[]]$lines,[Text.Encoding]::UTF8)
    CopyTree $root $folder
    Verify $folder $i
    Verify $root $i
}
function NewChecked($number,$start,$bytes,$label,$drive) {
    CheckDisk
    $p=New-Partition -DiskNumber $n -Offset $start -Size $bytes -GptType $basic -DriveLetter $drive
    Require ($p.Guid -and $p.Guid -notin $parts.Guid -and $p.PartitionNumber -eq $number -and $p.Offset -eq $start -and $p.Size -eq $bytes -and (Get-Partition -DriveLetter $drive).Guid -eq $p.Guid) 'Unexpected new partition. Refusing format.'
    $p | Format-Volume -FileSystem NTFS -NewFileSystemLabel $label -Confirm:$false | Out-Null
    $v=Get-Volume -DriveLetter $drive
    Require ($v.FileSystem -eq 'NTFS' -and $v.FileSystemLabel -eq $label -and $v.HealthStatus -eq 'Healthy') 'Format check failed.'
    $p
}
$started=$false
$disabled=$false
try {
    foreach ($i in 4..6) {
        WithMount (Original $i) { SaveTree $mount $i }
    }
    $wim="$job\P4\Recovery\WindowsRE\Winre.wim"
    Require (Test-Path -LiteralPath $wim -PathType Leaf) 'Missing saved WinRE image.'
    $hash=(Get-FileHash -LiteralPath $wim -Algorithm SHA256).Hash
    Require ($hash.Length -eq 64 -and (Get-Item -LiteralPath $wim -Force).Length -lt 1600MB) 'Check WinRE size and hash.'
    & "$env:SystemRoot\System32\dism.exe" /English /Get-ImageInfo "/ImageFile:$wim" /Index:1
    Require ($LASTEXITCODE -eq 0) 'Cannot inspect WinRE image.'
    Write-Host "Recovery backup verified: $job. E: was NOT backed up."
    if ($Mode -eq 'Backup') { return }
    Require (!(Get-Process -Name steam,steamwebhelper -ErrorAction SilentlyContinue)) 'Exit Steam completely.'
    $tempLetter=90..82 | ForEach-Object { [char]$_ } | Where-Object { !(Get-PSDrive -Name "$_" -ErrorAction SilentlyContinue) } | Select-Object -First 1
    Require ($tempLetter -match '[R-Z]') 'No free temporary drive letter.'
    Write-Warning "Disk $n will lose ALL files on E: and all three old recovery partitions. Verify separate disk image, local saves and recovery contents."
    $phrase="ERASE E ON DISK $n"
    if ((Read-Host "Type $phrase to confirm the backups and permanent deletion") -cne $phrase) { return }
    CheckRE
    foreach ($i in 4..6) { Verify "$job\P$i" $i }
    Require ((Original 7).DriveLetter -eq 'E' -and (Get-Partition -DriveLetter E).Guid -eq $e.Guid) 'E: changed.'
    # Recheck immediately before staging WinRE. Allow 512 MiB extra for working files.
    $stageBytes = [long](Get-Item -LiteralPath $wim -Force).Length + 512MB
    $freeC = [long](Get-Volume -DriveLetter C).SizeRemaining
    Require ($freeC -ge $stageBytes) ("Rebuild stopped before disabling WinRE. C: has {0} MiB free. Free at least {1} additional MiB for the recovery image and working files." -f ([math]::Floor($freeC/1MB)),([math]::Ceiling(($stageBytes-$freeC)/1MB)))
    Agent /disable
    $disabled=$true
    $local="$env:SystemRoot\System32\Recovery\Winre.wim"
    Require ((Get-FileHash -LiteralPath $local).Hash -eq $hash -and (Get-FileHash -LiteralPath $wim).Hash -eq $hash) 'WinRE safety copy mismatch.'
    foreach ($i in 4..7) { $null=Original $i }
    $started=$true
    foreach ($i in 7..4) {
        Original $i | Remove-Partition -Confirm:$false
    }
    Update-HostStorageCache
    CheckDisk
    Require ((Get-PartitionSupportedSize -DriveLetter C).SizeMax -ge $target) 'C: cannot expand.'
    Resize-Partition -DriveLetter C -Size $target -Confirm:$false
    Require ((Get-Partition -DriveLetter C).Size -eq $target) 'C: size mismatch.'
    $new=NewChecked 4 $reStart 2GB 'Windows RE tools' $tempLetter
    $root="$($tempLetter):\"
    $folder=Join-Path $root 'Recovery\WindowsRE'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $copy=Join-Path $folder 'Winre.wim'
    Copy-Item -LiteralPath $wim -Destination $copy -Force
    Require ((Get-FileHash -LiteralPath $copy).Hash -eq $hash) 'WinRE copy mismatch.'
    Agent /setreimage /path $folder
    $new | Remove-PartitionAccessPath -AccessPath $root
    CheckDisk
    Require ((Get-Partition -DiskNumber $n -PartitionNumber 4).Guid -eq $new.Guid) 'New recovery partition changed.'
    $dp="$env:SystemRoot\Temp\BRS-$(New-Guid).txt"
    @("select disk $n",'select partition 4',"set id=$re override",'gpt attributes=0x8000000000000001','exit') | Set-Content -LiteralPath $dp -Encoding ASCII
    & "$env:SystemRoot\System32\diskpart.exe" /s $dp
    Require ($LASTEXITCODE -eq 0) 'Recovery flags failed.'
    Update-HostStorageCache
    $r=Get-Partition -DiskNumber $n -PartitionNumber 4
    Require ($r.Guid -eq $new.Guid -and $r.GptType -eq $re -and $r.NoDefaultDriveLetter) 'Recovery partition validation failed.'
    Agent /enable
    CheckRE
    $disabled=$false
    $steam=NewChecked 5 $dataStart $dataSize 'SteamLibrary' 'E'
    CheckRE
    Require ((Get-Partition -DriveLetter E).Guid -eq $steam.Guid -and (Get-Partition -DriveLetter C).Size -eq 408GB) 'Final layout mismatch.'
    Write-Host "C: 408 GiB. WinRE registered on P4. E: empty NTFS SteamLibrary. Keep $job."
} catch {
    if ($started) { Write-Warning "Partial rebuild possible. Do not rerun. Inspect Disk Management and reagentc /info. Recovery copies: $job" }
    else { Write-Warning "Stopped before deleting partitions. Inspect $job." }
    throw
} finally {
    if ($disabled -and !$started) { Agent /enable }
    if ($disabled -and $started) { Write-Warning 'WinRE may be disabled.' }
    if (!((Get-Item -LiteralPath $mount -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { [IO.Directory]::Delete($mount) }
}
