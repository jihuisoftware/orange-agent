# Validate the exact packaged PowerShell input boundary without executing a Windows binary on a different OS.
param([Parameter(Mandatory=$true)][string]$Preflight,[Parameter(Mandatory=$true)][string]$Directory)
$ErrorActionPreference='Stop'
$tokens=$null
$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Resolve-Path -LiteralPath $Preflight).Path,[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw 'Packaged PowerShell could not be parsed.' }
foreach ($name in @('Get-GroupMemberList','Read-GroupRequirements')) {
    $matches=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name},$false))
    if ($matches.Count -ne 1) { throw 'Expected one reviewed function.' }
    . ([ScriptBlock]::Create($matches[0].Extent.Text))
}
function Expect-Refusal([ScriptBlock]$Action) {
    try { $null = & $Action } catch { return }
    throw 'An invalid group input was accepted.'
}
$a='GPU-34000000-0000-4000-8000-000000000001'
$b='GPU-34000000-0000-4000-8000-000000000002'
$c='GPU-34000000-0000-4000-8000-000000000003'
$d='GPU-34000000-0000-4000-8000-000000000004'
if (@(Get-GroupMemberList @($b,$a)).Count -ne 2 -or @(Get-GroupMemberList @($d,$b,$a,$c)).Count -ne 4) { throw 'Exact member count lost.' }
Expect-Refusal {Get-GroupMemberList @($a)}
Expect-Refusal {Get-GroupMemberList @($a,$b,$c)}
Expect-Refusal {Get-GroupMemberList @($a,$a)}
Expect-Refusal {Get-GroupMemberList @($a,'--load-module')}
Expect-Refusal {Get-GroupMemberList @($a,'GPU-00000000-0000-0000-0000-000000000000')}
Expect-Refusal {Read-GroupRequirements '\\unselected.example\private\group.json'}
$path=Join-Path $Directory 'group.json'
$text='{"required_mib":"9007199254740993"}'
[IO.File]::WriteAllText($path,$text,[Text.UTF8Encoding]::new($false))
if ((Read-GroupRequirements $path) -cne $text) { throw 'Requirements changed before reaching Rust.' }
[IO.File]::WriteAllBytes($path,[byte[]](0xff,0xfe,0xfd))
Expect-Refusal {Read-GroupRequirements $path}
[IO.File]::WriteAllBytes($path,(New-Object byte[] 8193))
Expect-Refusal {Read-GroupRequirements $path}
[ordered]@{member_counts=@(2,4);preserved_input=$true;invalid_cases=8;windows_runtime_verified=$false} | ConvertTo-Json -Compress
