# Exercise the packaged arithmetic with explicit observations; the host need not have WMI or a GPU.
param([Parameter(Mandatory=$true)][string]$Preflight)
$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $Preflight).Path, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { throw 'PowerShell parser rejected the inventory script.' }
foreach ($name in @('ConvertTo-ObservedBytes','Get-MemoryCapacityState','Get-ModelMemoryAssessment')) {
    $functions = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
    }, $false))
    if ($functions.Count -ne 1) { throw "Missing unique production function $name" }
    . ([ScriptBlock]::Create($functions[0].Extent.Text))
}
function Check-Case($Os, $Devices, $InventoryState, $Ram, $Gpu, $ExpectedRam, $ExpectedGpu, $Decision) {
    $inventory = [pscustomobject]@{status=$InventoryState; devices=$Devices}
    $r = Get-ModelMemoryAssessment $Os $inventory $Ram $Gpu
    if ($r.system_memory -cne $ExpectedRam -or $r.single_gpu_memory -cne $ExpectedGpu -or $r.decision -cne $Decision) {
        throw "Unexpected assessment: $($r | ConvertTo-Json -Compress)"
    }
    return $r
}
$os = [pscustomobject]@{FreePhysicalMemory=1024; TotalVisibleMemorySize=2048}
$one = [pscustomobject]@{free_mib='2'; total_mib='8'}
$partial = [pscustomobject]@{free_mib=$null; total_mib='8'}
$small = [pscustomobject]@{free_mib=$null; total_mib='1'}
$r = Check-Case $os @($one) 'observed' 1048576 2097152 'sufficient' 'sufficient' 'within_observed_memory'
if ($r.free_physical_memory_bytes -cne '1048576' -or $r.total_visible_memory_bytes -cne '2097152') {throw 'Wrong WMI byte units'}
$null = Check-Case $os @($one) 'observed' 1048577 2097152 'insufficient' 'sufficient' 'skip_insufficient_memory'
$null = Check-Case $os @($one,$one) 'observed' 0 2097153 'not_requested' 'insufficient' 'skip_insufficient_memory'
$null = Check-Case $os @($one,$partial) 'observed' 0 2097153 'not_requested' 'unknown' 'unknown'
$null = Check-Case $os @($partial,$one) 'observed' 0 2097152 'not_requested' 'sufficient' 'within_observed_memory'
$null = Check-Case $null @($small) 'observed' 1 2097152 'unknown' 'insufficient' 'skip_insufficient_memory'
$null = Check-Case $os @() 'no_devices_observed' 1 1 'sufficient' 'no_device' 'no_device'
$null = Check-Case $os @() 'driver_query_failed' 1 1 'sufficient' 'unknown' 'unknown'
$null = Check-Case $null @() 'driver_query_failed' 0 0 'not_requested' 'not_requested' 'not_requested'
$null = Check-Case ([pscustomobject]@{FreePhysicalMemory=3; TotalVisibleMemorySize=2}) @() 'observed' 1 0 'unknown' 'not_requested' 'unknown'
$r = Check-Case ([pscustomobject]@{FreePhysicalMemory='8796093022209'}) @() 'observed' ([UInt64]'9007199254742017') 0 'insufficient' 'not_requested' 'skip_insufficient_memory'
if ($r.free_physical_memory_bytes -cne '9007199254742016') { throw 'Lost integer precision above 2^53' }
$null = Check-Case ([pscustomobject]@{FreePhysicalMemory=[UInt64]::MaxValue}) @() 'observed' 1 0 'unknown' 'not_requested' 'unknown'
'PASS single-device capacity, byte boundaries, incomplete observations and independent consumer mode'
