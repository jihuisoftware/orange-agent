#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Observe')]
param(
    [Parameter(ParameterSetName='Observe')]
    [ValidateSet('Consume', 'Contribute')]
    [string]$Mode = 'Contribute',
    [Parameter(ParameterSetName='Observe')]
    [UInt64]$RequiredPackageVolumeBytes = 0,
    [Parameter(ParameterSetName='Observe')]
    [UInt64]$RequiredSystemMemoryBytes = 0,
    [Parameter(ParameterSetName='Observe')]
    [UInt64]$RequiredSingleGpuMemoryBytes = 0,
    [Parameter(ParameterSetName='Policy', Mandatory=$true)]
    [switch]$CheckIsolationFiles,
    [Parameter(ParameterSetName='GroupFiles', Mandatory=$true)]
    [switch]$CheckGroupFiles,
    [Parameter(ParameterSetName='Topology', Mandatory=$true)]
    [string[]]$GroupGpuUuid,
    [Parameter(ParameterSetName='RankAssessment', Mandatory=$true)]
    [string]$AssessGroupFile
)

$ErrorActionPreference = 'Stop'
if (-not $CheckIsolationFiles -and $Mode -eq 'Consume') {
    [ordered]@{
        evidence_version = 2
        mode = 'consume'
        observed_utc = [DateTime]::UtcNow.ToString('o')
        local_worker_required = $false
        wsl_required = $false
    } | ConvertTo-Json
    exit 0
}

function Get-IsolationFiles([object]$Manifest) {
    if ($Manifest.target -cne 'x86_64-pc-windows-gnullvm' -or
        $Manifest.isolation_probe_target -cne 'x86_64-unknown-linux-musl' -or
        $Manifest.source -cnotmatch '^[a-f0-9]{40}$') { throw 'Unexpected isolation package identity.' }
    $folder = Get-Item -LiteralPath (Join-Path $PSScriptRoot 'isolation') -Force
    if (-not $folder.PSIsContainer -or ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'A regular packaged isolation directory is required.'
    }
    $hashes = [ordered]@{}
    foreach ($name in @('wsl.conf','oci-base.json','prepare-inference-policy.py','inspect-target.py','orange-isolation-probe','README.md','release.json')) {
        $file = Get-Item -LiteralPath (Join-Path $folder.FullName $name) -Force
        $key = 'isolation/' + $name
        $expected = $Manifest.sha256.PSObject.Properties[$key]
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $null -eq $expected -or $expected.Value -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid isolation package member.' }
        $actual = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expected.Value -cne $actual) { throw 'Isolation package member SHA-256 mismatch.' }
        $hashes[$key] = $actual
    }
    $release = Get-Content -LiteralPath (Join-Path $folder.FullName 'release.json') -Raw | ConvertFrom-Json
    if ($release.profile_id -cne 'wsl2-reviewed-text-v1' -or $release.observation_version -ne 1 -or
        $release.oci_policy_sha256 -cne $hashes['isolation/oci-base.json'] -or
        $release.linux_probe_sha256 -cne $hashes['isolation/orange-isolation-probe'] -or
        $Manifest.isolation_report_version -ne $release.observation_version) { throw 'Unexpected diagnostic release.' }
    foreach ($disabled in @($release.wasm_enabled,$release.supply_authorized_by_report,$Manifest.wasm_enabled,$Manifest.gpu_supply_from_diagnostic)) {
        if ($disabled -isnot [bool] -or $disabled) { throw 'Unreviewed runtime authority.' }
    }
    return [ordered]@{
        profile = 'wsl2-reviewed-text-v1'
        target = $Manifest.isolation_probe_target
        member_sha256 = $hashes
        report_version = $release.observation_version
        wasm_enabled = $false
        runtime_verified = $false
        supply_authorized = $false
    }
}

function Get-GroupFiles($Root,$Manifest) {
    $names = [ordered]@{
        'local-gpu-topology.v1.json'='urn:orange:local-gpu-topology:v1'
        'local-gpu-rank-assessment.v1.json'='urn:orange:local-gpu-rank-assessment:v1'
        'local-gpu-group-reservation.v1.json'='urn:orange:local-gpu-group-reservation:v1'
    }
    if (($Manifest.gpu_group_inspection_version -isnot [Int32] -and $Manifest.gpu_group_inspection_version -isnot [Int64]) -or $Manifest.gpu_group_inspection_version -ne 1 -or $Manifest.gpu_group_execution_certified -isnot [bool] -or $Manifest.gpu_group_execution_certified) {
        throw 'Unrecognized group inspection contract.'
    }
    $hashes = [ordered]@{}
    foreach ($name in $names.Keys) {
        $member = "gpu-groups/$name"
        $file = Get-Item -LiteralPath (Join-Path $Root $member) -ErrorAction Stop
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -gt 131072) { throw 'Invalid group contract file.' }
        $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $file.FullName).Hash.ToLowerInvariant()
        if ($actual -cne $Manifest.sha256.$member) { throw 'Group contract SHA-256 mismatch.' }
        $contract = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($contract.'$id' -cne $names[$name]) { throw 'Unexpected group contract identifier.' }
        $hashes[$member] = $actual
    }
    return $hashes
}
function Get-GroupMemberList([string[]]$Members) {
    if ($Members.Count -notin @(2,4)) { throw 'Select two or four different physical GPU UUIDs.' }
    $seen = @{}
    foreach ($id in $Members) {
        if ($id -cnotmatch '^GPU-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' -or $id -ceq 'GPU-00000000-0000-0000-0000-000000000000' -or $seen.ContainsKey($id)) {
            throw 'Invalid or repeated physical GPU UUID.'
        }
        $seen[$id]=$true
    }
    return $Members
}
function Read-GroupRequirements([string]$InputFile) {
    if ($InputFile.StartsWith('\\') -or $InputFile.StartsWith('//') -or $InputFile.Contains('::')) { throw 'Expected a local filesystem path.' }
    $file = Get-Item -LiteralPath $InputFile -ErrorAction Stop
    if ($file.PSProvider.Name -cne 'FileSystem') { throw 'Expected filesystem input.' }
    if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -lt 2 -or $file.Length -gt 8192) { throw 'Expected a small local group requirements JSON file.' }
    $stream = [IO.File]::OpenRead($file.FullName)
    try {
        $buffer = New-Object byte[] 8193
        $length = 0
        while ($length -lt $buffer.Length) {
            $n = $stream.Read($buffer,$length,$buffer.Length-$length)
            if ($n -eq 0) { break }
            $length += $n
        }
        if ($length -gt 8192 -or $length -lt 2) { throw 'Group requirements exceed the wire limit.' }
        return [Text.UTF8Encoding]::new($false,$true).GetString($buffer,0,$length)
    } finally { $stream.Dispose() }
}
if ($CheckGroupFiles) {
    $manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'manifest.json') -Raw | ConvertFrom-Json
    $hashes = Get-GroupFiles $PSScriptRoot $manifest
    [ordered]@{evidence_version=1;source=$manifest.source;verified_contracts=$hashes;windows_runtime_verified=$false;group_execution_certified=$false} | ConvertTo-Json -Depth 5
    exit 0
}
if (-not $CheckIsolationFiles -and [Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'Windows x64 is required for this target-machine check.'
}
$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'manifest.json') -Raw | ConvertFrom-Json
$isolationFiles = Get-IsolationFiles $manifest
if ($CheckIsolationFiles) {
    [ordered]@{ evidence_version = 1; source = $manifest.source; isolation_files = $isolationFiles } | ConvertTo-Json -Depth 5
    exit 0
}
$exe = Join-Path $PSScriptRoot 'bin\orange-worker.exe'
$expected = $manifest.sha256.'bin/orange-worker.exe'
$actual = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
if ($manifest.target -ne 'x86_64-pc-windows-gnullvm' -or $actual -cne $expected) {
    throw 'The executable does not match the packaged target and SHA-256.'
}

# Verify the app-local loader dependencies before starting the executable.
$bin = Split-Path -LiteralPath $exe
$expectedDlls = @($manifest.sha256.PSObject.Properties | Where-Object { $_.Name -like 'bin/*.dll' })
foreach ($dll in $expectedDlls) {
    if ($dll.Name -cne 'bin/libunwind.dll') { throw 'Unknown packaged loader dependency.' }
    $path = Join-Path $bin 'libunwind.dll'
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $dll.Value) {
        throw 'Bundled runtime SHA-256 mismatch.'
    }
}
if (@(Get-ChildItem -LiteralPath $bin -Filter '*.dll' -File).Count -ne $expectedDlls.Count) {
    throw 'Unexpected DLL in the executable directory.'
}

if ($PSCmdlet.ParameterSetName -in @('Topology','RankAssessment')) {
    if (Get-Variable PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) { $PSNativeCommandUseErrorActionPreference = $false }
    $null = Get-GroupFiles $PSScriptRoot $manifest
    if ($PSCmdlet.ParameterSetName -eq 'Topology') {
        $members = @(Get-GroupMemberList $GroupGpuUuid)
        $output = & $exe probe-gpu-topology @members
        $status = $LASTEXITCODE
    } else {
        $requirements = Read-GroupRequirements $AssessGroupFile
        $previousEncoding = $OutputEncoding
        try {
            $OutputEncoding = [Text.UTF8Encoding]::new($false)
            $output = $requirements | & $exe assess-gpu-group
            $status = $LASTEXITCODE
        } finally { $OutputEncoding = $previousEncoding }
    }
    if ($status -notin @(0,2)) { throw 'Worker rejected the group input or could not produce an observation.' }
    $result = ($output -join [Environment]::NewLine) | ConvertFrom-Json
    if ($result.version -ne 1) { throw 'Unrecognized group observation version.' }
    if ($PSCmdlet.ParameterSetName -eq 'Topology') {
        if (($status -eq 0) -ne ($result.status -ceq 'observed')) { throw 'Contradictory topology status.' }
        if ($status -eq 0) {
            $ids = @($result.topology.cards | ForEach-Object { $_.uuid })
            if ($ids.Count -ne $members.Count -or @(Compare-Object $members $ids -CaseSensitive).Count -ne 0) { throw 'Reported members differ from the selected GPU UUIDs.' }
        } elseif ($null -ne $result.topology) { throw 'An unavailable probe cannot return a partial group.' }
    } elseif (($status -eq 0) -ne ($result.decision -ceq 'fits')) { throw 'Contradictory rank assessment status.' }
    [ordered]@{evidence_version=1;source=$manifest.source;observed_utc=[DateTime]::UtcNow.ToString('o');result=$result;group_execution_certified=$false;models_launched=0} | ConvertTo-Json -Depth 12
    exit $status
}
function ConvertTo-ObservedBytes($Value, [UInt64]$Unit) {
    if ($null -eq $Value) { return $null }
    [UInt64]$quantity = 0
    if (-not [UInt64]::TryParse([string]$Value, [Globalization.NumberStyles]::None,
            [CultureInfo]::InvariantCulture, [ref]$quantity)) { return $null }
    $bytes = [decimal]$quantity * [decimal]$Unit
    if ($bytes -gt [decimal][UInt64]::MaxValue) { return $null }
    return [UInt64]$bytes
}

function Get-MemoryCapacityState($FreeBytes, $TotalBytes, [UInt64]$Required) {
    if ($Required -eq 0) { return 'not_requested' }
    if ($null -ne $TotalBytes) {
        if ($TotalBytes -eq 0 -or ($null -ne $FreeBytes -and $FreeBytes -gt $TotalBytes)) { return 'unknown' }
        if ($TotalBytes -lt $Required) { return 'insufficient' }
    }
    if ($null -eq $FreeBytes) { return 'unknown' }
    if ($FreeBytes -lt $Required) { return 'insufficient' }
    return 'sufficient'
}

function Get-ModelMemoryAssessment($OsObservation, $GpuInventory, [UInt64]$RequiredRam, [UInt64]$RequiredGpu) {
    $freeRam = ConvertTo-ObservedBytes $OsObservation.FreePhysicalMemory 1024
    $totalRam = ConvertTo-ObservedBytes $OsObservation.TotalVisibleMemorySize 1024
    $ramState = Get-MemoryCapacityState $freeRam $totalRam $RequiredRam
    $gpuState = 'not_requested'
    if ($RequiredGpu -gt 0) {
        $gpuState = 'unknown'
        if ($GpuInventory.status -ceq 'no_devices_observed') {
            $gpuState = 'no_device'
        } elseif ($GpuInventory.status -ceq 'observed' -and @($GpuInventory.devices).Count -gt 0) {
            $gpuState = 'insufficient'
            foreach ($device in $GpuInventory.devices) {
                $free = ConvertTo-ObservedBytes $device.free_mib 1048576
                $total = ConvertTo-ObservedBytes $device.total_mib 1048576
                $state = Get-MemoryCapacityState $free $total $RequiredGpu
                if ($state -ceq 'sufficient') { $gpuState = $state; break }
                if ($state -ceq 'unknown') { $gpuState = $state }
            }
        }
    }
    $decision = if ('insufficient' -cin @($ramState,$gpuState)) { 'skip_insufficient_memory' }
        elseif ($gpuState -ceq 'no_device') { 'no_device' }
        elseif ('unknown' -cin @($ramState,$gpuState)) { 'unknown' }
        elseif ($ramState -ceq 'not_requested' -and $gpuState -ceq 'not_requested') { 'not_requested' }
        else { 'within_observed_memory' }
    return [ordered]@{
        required_system_memory_bytes = $RequiredRam.ToString([CultureInfo]::InvariantCulture)
        required_single_gpu_memory_bytes = $RequiredGpu.ToString([CultureInfo]::InvariantCulture)
        free_physical_memory_bytes = if ($null -ne $freeRam) { $freeRam.ToString([CultureInfo]::InvariantCulture) } else { $null }
        total_visible_memory_bytes = if ($null -ne $totalRam) { $totalRam.ToString([CultureInfo]::InvariantCulture) } else { $null }
        system_memory = $ramState
        single_gpu_memory = $gpuState
        decision = $decision
    }
}

function Get-OptionalFeatureObservation([string]$Name) {
    try {
        $feature = Get-CimInstance -ClassName Win32_OptionalFeature -Filter "Name = '$Name'" -OperationTimeoutSec 5
        if ($null -eq $feature) { return 'not_reported' }
        switch ($feature.InstallState) {
            1 { return 'enabled' }
            2 { return 'disabled' }
            3 { return 'absent' }
            default { return 'unknown' }
        }
    } catch {
        return 'query_unavailable'
    }
}

$observations = [ordered]@{ isolation_files = $isolationFiles }
$assessMemory = $RequiredSystemMemoryBytes -gt 0 -or $RequiredSingleGpuMemoryBytes -gt 0
$os = $null
try {
    $properties = @('Version','BuildNumber','OSArchitecture')
    if ($assessMemory) { $properties += 'FreePhysicalMemory','TotalVisibleMemorySize' }
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -Property $properties -OperationTimeoutSec 5
    $observations.os_version = $os.Version
    $observations.build_number = $os.BuildNumber
    $observations.os_architecture = $os.OSArchitecture
} catch {
    $observations.os_query = 'unavailable'
}
try {
    $machine = Get-CimInstance -ClassName Win32_ComputerSystem -Property HypervisorPresent -OperationTimeoutSec 5
    $observations.hypervisor_present = $machine.HypervisorPresent
} catch {
    $observations.hypervisor_present = $null
}
try {
    $volume = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($PSScriptRoot))
    $observations.package_volume_free_bytes = $volume.AvailableFreeSpace.ToString([CultureInfo]::InvariantCulture)
} catch {
    $observations.package_volume_free_bytes = $null
}
$observations.required_package_volume_bytes = $RequiredPackageVolumeBytes.ToString([CultureInfo]::InvariantCulture)
$observations.package_volume_sufficient = if ($RequiredPackageVolumeBytes -eq 0 -or $null -eq $observations.package_volume_free_bytes) {
    $null
} else { [UInt64]$observations.package_volume_free_bytes -ge $RequiredPackageVolumeBytes }
$observations.wsl_optional_feature = Get-OptionalFeatureObservation 'Microsoft-Windows-Subsystem-Linux'
$observations.virtual_machine_platform_feature = Get-OptionalFeatureObservation 'VirtualMachinePlatform'

$wslLines = & $exe probe-wsl
$wslCode = $LASTEXITCODE
$wsl = ($wslLines -join [Environment]::NewLine) | ConvertFrom-Json
if ($wsl.version -ne 1 -or $wslCode -notin @(0, 2) -or
    ($wslCode -eq 0 -and ($wsl.status -ne 'observed' -or $null -eq $wsl.distributions)) -or
    ($wslCode -eq 2 -and ($wsl.status -eq 'observed' -or $null -ne $wsl.distributions))) {
    throw 'Unexpected WSL observation.'
}
$observations.wsl_registrations = $wsl
$outputLines = & $exe probe-gpu
$status = $LASTEXITCODE
$inventory = ($outputLines -join [Environment]::NewLine) | ConvertFrom-Json
if ($inventory.version -ne 1 -or $inventory.os -ne 'windows' -or $inventory.architecture -ne 'x86_64') {
    throw 'The executing Worker did not return the expected Windows inventory schema.'
}
if (($status -eq 0 -and ($inventory.status -ne 'observed' -or @($inventory.devices).Count -lt 1)) -or
    ($status -eq 2 -and ($inventory.status -eq 'observed' -or @($inventory.devices).Count -ne 0)) -or
    ($status -notin @(0, 2))) {
    throw 'Unexpected inventory status or device count.'
}

$reportVersion = 2
if ($assessMemory) {
    $reportVersion = 3
    $assessment = Get-ModelMemoryAssessment $os $inventory $RequiredSystemMemoryBytes $RequiredSingleGpuMemoryBytes
    $observations.model_memory = $assessment
    if ($assessment.decision -ceq 'skip_insufficient_memory') { $status = 3 }
    elseif ($assessment.decision -cin @('unknown','no_device')) { $status = 2 }
}

[ordered]@{
    evidence_version = $reportVersion
    mode = 'contribute'
    source = $manifest.source
    executable_sha256 = $actual
    observed_utc = [DateTime]::UtcNow.ToString('o')
    environment = $observations
    inventory = $inventory
    inference_verified = $false
    reclamation_verified = $false
} | ConvertTo-Json -Depth 7
exit $status
