#!/usr/bin/env bash
# Offline checks: parse register.ps1, refuse syntax Windows PowerShell 5.1 can't run, lint it with
# PSScriptAnalyzer and run the Pester tests in tests/ (each of those two when installed).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v pwsh >/dev/null 2>&1 || { echo "check: pwsh is not installed" >&2; exit 1; }
read -r -d '' script <<'PS' || true
$failed = $false
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path register.ps1), [ref]$tokens, [ref]$errors)
if ($errors) { $errors | ForEach-Object { Write-Error $_.ToString() }; exit 1 }
"check: register.ps1 parses"

# register.ps1 runs under Windows PowerShell 5.1 at OOBE, but pwsh 7 parses syntax 5.1 rejects.
# Always run (no module needed): flag every construct newer than 5.1.
$newer = $ast.FindAll({
    param($n)
    ($n.GetType().Name -in 'TernaryExpressionAst', 'PipelineChainAst') -or
    ($n -is [System.Management.Automation.Language.BinaryExpressionAst] -and $n.Operator -eq 'QuestionQuestion') -or
    ($n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Operator -eq 'QuestionQuestionEquals') -or
    (($n -is [System.Management.Automation.Language.MemberExpressionAst] -or $n -is [System.Management.Automation.Language.IndexExpressionAst]) -and $n.NullConditional) -or
    ($n -is [System.Management.Automation.Language.PipelineAst] -and $n.Background) -or
    ($n -is [System.Management.Automation.Language.ScriptBlockAst] -and $n.CleanBlock)
}, $true)
if ($newer) {
    $newer | ForEach-Object { Write-Error ("register.ps1:{0}: not Windows PowerShell 5.1 syntax: {1}" -f $_.Extent.StartLineNumber, $_.Extent.Text) }
    $failed = $true
} else {
    "check: register.ps1 uses only Windows PowerShell 5.1 syntax"
}

if (Get-Module -ListAvailable PSScriptAnalyzer) {
    $findings = @(Invoke-ScriptAnalyzer -Path register.ps1 -Severity Error)
    $compat = @{ IncludeRules = @('PSUseCompatibleSyntax'); Rules = @{ PSUseCompatibleSyntax = @{ Enable = $true; TargetVersions = @('5.1') } } }
    $findings += @(Invoke-ScriptAnalyzer -Path register.ps1 -Settings $compat)
    if ($findings) { $findings | Format-Table -AutoSize | Out-String | Write-Error; $failed = $true }
    else { "check: PSScriptAnalyzer found no errors and no syntax newer than 5.1 (PSUseCompatibleSyntax)" }
} else {
    "check: PSScriptAnalyzer not installed; lint skipped (Install-Module PSScriptAnalyzer -Scope CurrentUser)"
}

if (Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -ge 5 }) {
    Import-Module Pester -MinimumVersion 5.0.0
    $cfg = New-PesterConfiguration
    $cfg.Run.Path = 'tests'
    $cfg.Run.PassThru = $true
    $cfg.Output.Verbosity = 'Detailed'
    $result = Invoke-Pester -Configuration $cfg
    if ($result.Result -ne 'Passed') { Write-Error "Pester: $($result.FailedCount) failed, result $($result.Result)"; $failed = $true }
    else { "check: Pester tests passed ($($result.PassedCount))" }
} else {
    "check: Pester 5 not installed; tests skipped (Install-Module Pester -MinimumVersion 5.0.0 -Scope CurrentUser)"
}

if ($failed) { exit 1 }
PS
pwsh -NoProfile -NonInteractive -Command "$script"
echo "check: ok"
