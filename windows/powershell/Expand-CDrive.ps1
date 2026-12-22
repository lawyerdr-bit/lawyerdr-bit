#requires -Version 5.1
#requires -RunAsAdministrator
<#
Windows PowerShell 5.1, 64-bit. Run from C: with all apps closed.
.\Expand-CDrive.ps1                 # read-only plan
.\Expand-CDrive.ps1 -Mode Backup    # copy and verify, no deletion
.\Expand-CDrive.ps1 -Mode Rebuild   # new backup, verify, prompt, rebuild
Only for basic NTFS data, no apps, services, EFS, links or mounted folders.
Before Rebuild, test on a clone and verify a separate restorable disk image.
Retain backup. No automatic rollback. On interruption do not rerun Rebuild.
Use layout.csv and the separate disk image for disaster recovery. Data folders
P4-P7 correspond to the old partitions. P7 is E:. Volume IDs change.
Root System Volume Information and $RECYCLE.BIN are excluded.
Restore any wanted Recycle Bin files before backup.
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
    $end=[long]([math]::Ceiling($end/1MB)*1MB)+$p.Size
    $need+=$p.Size
}
Require ($end+1MB -lt $disk.Size) 'Insufficient capacity.'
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
Write-Host "Disk $n -> backup on disk $($other.Number) at $job. Rebuild would replace P4-P7, grow C: to 408 GiB and restore E: at original size."
if ($Mode -eq 'Plan' -or !$PSCmdlet.ShouldProcess($job,$Mode)) { return }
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
    Require ($i -ne 7 -or ($lines -match '^F\|')) 'No E: files found.'
    [IO.File]::WriteAllLines("$job\P$i.sha256",[string[]]$lines,[Text.Encoding]::UTF8)
    CopyTree $root $folder
    Verify $folder $i
    Verify $root $i
}
$locked=$false
$disabled=$false
$started=$false
try {
    $null=Original 7
    $e | Set-Partition -IsReadOnly $true
    $locked=$true
    Require ((Original 7).IsReadOnly) 'Cannot protect E: against writes.'
    SaveTree 'E:\' 7
    foreach ($i in 4..6) {
        WithMount (Original $i) { SaveTree $mount $i }
    }
    $wim="$job\P4\Recovery\WindowsRE\Winre.wim"
    Require (Test-Path -LiteralPath $wim -PathType Leaf) 'No saved WinRE image.'
    Write-Host "Backup verified: $job"
    if ($Mode -eq 'Backup') { return }
    Write-Warning "P4 through P7 on disk $n will be deleted and recreated. Verify independent full-disk recovery first."
    if ((Read-Host "Type REBUILD $n to continue") -cne "REBUILD $n") { return }
    CheckRE
    foreach ($i in 4..7) {
        $null=Original $i
        Verify "$job\P$i" $i
    }
    Require ((Original 7).IsReadOnly) 'E: protection lost.'
    Verify 'E:\' 7
    Agent /disable
    $disabled=$true
    Require ((Get-FileHash -LiteralPath "$env:windir\System32\Recovery\Winre.wim").Hash -eq (Get-FileHash -LiteralPath $wim).Hash) 'WinRE image changed.'
    Require ((Original 7).IsReadOnly) "E: protection changed."
    (Original 7) | Set-Partition -IsReadOnly $false
    $locked=$false
    $started=$true
    foreach ($i in 7..4) {
        Original $i | Remove-Partition -Confirm:$false
    }
    CheckDisk
    Require ((Get-PartitionSupportedSize -DriveLetter C).SizeMax -ge $target) 'Insufficient contiguous space.'
    Resize-Partition -DriveLetter C -Size $target -Confirm:$false
    Require ((Get-Partition -DriveLetter C).Size -eq $target) 'C: size mismatch.'
    $offset=$c.Offset+$target
    $fresh=@{}
    foreach ($i in 4..7) {
        CheckDisk
        $offset=[long]([math]::Ceiling($offset/1MB)*1MB)
        $size=$parts[$i-1].Size
        $new=New-Partition -DiskNumber $n -Offset $offset -Size $size -GptType $basic
        Require ($new.PartitionNumber -eq $i -and $new.Offset -eq $offset -and $new.Size -eq $size -and $new.Guid -and $new.Guid -notin $parts.Guid) 'Unexpected new partition.'
        $label=if ($i -eq 7) { if ($v.FileSystemLabel) { $v.FileSystemLabel } else { "Data" } } else { 'Windows RE tools' }
        $new | Format-Volume -FileSystem NTFS -NewFileSystemLabel $label -Confirm:$false | Out-Null
        $fresh[$i]=Get-Partition -DiskNumber $n -PartitionNumber $i
        $offset+=$size
    }
    if ($fresh[7].DriveLetter -ne 'E') { $fresh[7] | Set-Partition -NewDriveLetter E }
    Require ((Get-Partition -DriveLetter E).Guid -eq $fresh[7].Guid) 'E: assignment failed.'
    CopyTree "$job\P7" 'E:\'
    Verify 'E:\' 7
    foreach ($i in 6..4) {
        WithMount $fresh[$i] {
            CopyTree "$job\P$i" $mount
            Verify $mount $i
            if ($i -eq 4) { Agent /setreimage /path "$mount\Recovery\WindowsRE" }
        }
        CheckDisk
        Require ((Get-Partition -DiskNumber $n -PartitionNumber $i).Guid -eq $fresh[$i].Guid) 'Partition identity changed.'
        @("select disk $n","select partition $i","set id=$re override",'gpt attributes=0x8000000000000001','exit') | Set-Content "$job\re.txt" -Encoding ASCII
        & "$env:SystemRoot\System32\diskpart.exe" /s "$job\re.txt"
        Require ($LASTEXITCODE -eq 0) 'Recovery flags failed.'
        Update-HostStorageCache
        $r=Get-Partition -DiskNumber $n -PartitionNumber $i
        Require ($r.GptType -eq $re -and $r.NoDefaultDriveLetter) 'Recovery type mismatch.'
    }
    Agent /enable
    $disabled=$false
    CheckRE
    Write-Host "Verified C:, E: contents and WinRE location. Retain $job."
} catch {
    if (!$started) { Write-Warning "Backup or preflight stopped before partition deletion. Do not use this incomplete run for recovery. Check $job." }
    else { Write-Warning "Stop. Do not repeat the rebuild. Inspect $job and layout.csv. Use the independent disk image if needed." }
    throw
} finally {
    if ($locked) {
        $orig=Get-Partition -DriveLetter E
        if ($orig.Guid -eq $e.Guid) { $orig | Set-Partition -IsReadOnly $false }
    }
    if ($disabled -and !$started) { Agent /enable }
    if ($disabled -and $started) { Write-Warning 'Check reagentc /info. WinRE may remain disabled.' }
    if ((Get-Item -LiteralPath $mount -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { Write-Warning "Check remaining mount $mount" }
    else { [IO.Directory]::Delete($mount) }
}
