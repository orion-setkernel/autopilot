# Pester 5 tests for the pure logic in register.ps1. Run: ./scripts/check.sh (or Invoke-Pester ./tests).
# register.ps1 runs the OOBE flow as soon as it is executed, so the tests never run it: they parse it and
# load only the named function definitions from its AST.

BeforeAll {
    $script:Wanted = @('Test-GroupTag', 'ConvertTo-SingleQuotedText', 'New-ChildCommand', 'Get-UploaderLog', 'Get-FailureKind', 'Get-WaitMinutes')
    $path = Join-Path (Join-Path $PSScriptRoot '..') 'register.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $path).Path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors) { throw "register.ps1 does not parse: $($parseErrors[0])" }
    $script:Found = @($ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $script:Wanted -contains $n.Name
            }, $false))
    foreach ($def in $script:Found) { . ([scriptblock]::Create($def.Extent.Text)) }

    function Get-ChildAst([string]$Command) {
        $t = $null
        $e = $null
        $parsed = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$t, [ref]$e)
        [pscustomobject]@{ Ast = $parsed; Errors = $e }
    }

    # The string arguments of the first command named $Name (or invoked with & when $Name is '&').
    function Get-CommandArgs($Ast, [string]$Name) {
        $cmd = $Ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and (
                    ($Name -eq '&' -and $n.InvocationOperator -eq 'Ampersand') -or $n.GetCommandName() -eq $Name)
            }, $true) | Select-Object -First 1
        $cmd.CommandElements
    }
}

Describe 'register.ps1 functions' {
    It 'defines every function the tests load' {
        @($script:Found | ForEach-Object Name | Sort-Object -Unique) | Should -Be @($script:Wanted | Sort-Object)
    }
}

Describe 'Test-GroupTag' {
    It 'accepts <tag>' -ForEach @(
        @{ tag = 'corp' }
        @{ tag = 'Order-123_a.b' }
        @{ tag = 'A' }
        @{ tag = ('x' * 250) }
    ) {
        Test-GroupTag $tag | Should -BeTrue
    }

    It 'rejects <name>' -ForEach @(
        @{ name = 'an empty tag'; tag = '' }
        @{ name = 'a null tag'; tag = $null }
        @{ name = '251 characters'; tag = ('x' * 251) }
        @{ name = 'a space'; tag = 'corp tag' }
        @{ name = 'a single-quote breakout'; tag = "corp'; Remove-Item C:\x; '" }
        @{ name = 'a semicolon'; tag = 'corp;calc' }
        @{ name = 'a subexpression'; tag = '$(calc)' }
        @{ name = 'a variable'; tag = '$env:USERNAME' }
        @{ name = 'a double quote'; tag = 'corp"x' }
        @{ name = 'a backtick'; tag = 'corp`x' }
        @{ name = 'a pipe'; tag = 'corp|calc' }
        @{ name = 'a trailing newline'; tag = "corp`n" }
        @{ name = 'a non-ASCII letter that folds to ASCII'; tag = "corp$([char]0x212A)" }
    ) {
        Test-GroupTag $tag | Should -BeFalse
    }
}

Describe 'ConvertTo-SingleQuotedText' {
    It 'leaves text without an apostrophe unchanged' {
        ConvertTo-SingleQuotedText 'C:\Users\Admin\AppData\Local\Temp\setkernel-autopilot.log' |
            Should -BeExactly 'C:\Users\Admin\AppData\Local\Temp\setkernel-autopilot.log'
    }
    It 'doubles each apostrophe' {
        ConvertTo-SingleQuotedText "C:\Users\O'Brien\it's.log" | Should -BeExactly "C:\Users\O''Brien\it''s.log"
    }
}

Describe 'New-ChildCommand' {
    It 'parses and passes <name> through as literals' -ForEach @(
        @{ name = 'plain paths'
           log = 'C:\Users\Admin\AppData\Local\Temp\setkernel-autopilot.log'
           ap = 'C:\Users\Admin\Documents\WindowsPowerShell\Scripts\Get-WindowsAutopilotInfo.ps1' }
        @{ name = 'paths with spaces'
           log = 'C:\Users\Jane Doe\AppData\Local\Temp\setkernel-autopilot.log'
           ap = 'C:\Users\Jane Doe\OneDrive - Contoso\Documents\WindowsPowerShell\Scripts\Get-WindowsAutopilotInfo.ps1' }
        @{ name = 'paths with apostrophes'
           log = "C:\Users\O'Brien\AppData\Local\Temp\setkernel-autopilot.log"
           ap = "C:\Users\O'Brien\Documents\WindowsPowerShell\Scripts\Get-Windows'AutopilotInfo.ps1" }
        @{ name = 'paths with $ and ;'
           log = 'C:\Users\a$b;c\setkernel-autopilot.log'
           ap = 'C:\Users\a$(calc)\Get-WindowsAutopilotInfo.ps1' }
    ) {
        $marker = '=== marker 1234 ==='
        $child = Get-ChildAst (New-ChildCommand -LogFile $log -ApScript $ap -Tag 'corp' -Marker $marker)
        $child.Errors | Should -BeNullOrEmpty

        $uploader = Get-CommandArgs $child.Ast '&'
        $uploader[0].Value | Should -BeExactly $ap
        $uploader[0].StringConstantType | Should -Be 'SingleQuoted'
        ($uploader | ForEach-Object { $_.Extent.Text }) -join ' ' | Should -Match "-Online -GroupTag 'corp' -Assign$"

        $transcript = Get-CommandArgs $child.Ast 'Start-Transcript'
        $transcript[2].Value | Should -BeExactly $log

        (Get-CommandArgs $child.Ast 'Write-Host')[1].Value | Should -BeExactly $marker
    }

    It 'checks the requested tag in the Graph confirmation' {
        New-ChildCommand -LogFile 'C:\t.log' -ApScript 'C:\a.ps1' -Tag 'Order-9' -Marker 'm' |
            Should -Match "groupTag -eq 'Order-9'"
    }

    It 'exits 0 only on the confirmation path' {
        $text = New-ChildCommand -LogFile 'C:\t.log' -ApScript 'C:\a.ps1' -Tag 'corp' -Marker 'm'
        ([regex]::Matches($text, '\$ec = 0\b')).Count | Should -Be 1
        $text | Should -Match 'SETKERNEL-CONFIRMED'
        $text | Should -Match 'exit \$ec\s*$'
    }
}

Describe 'Get-UploaderLog' {
    It 'returns only the text after the last marker' {
        $log = "parent: Forbidden words 403`nMARK`nold child`nMARK`nchild output`n"
        Get-UploaderLog -Text $log -Marker 'MARK' | Should -BeExactly "`nchild output`n"
    }
    It 'returns nothing when the marker is missing' {
        Get-UploaderLog -Text 'parent text with 403 Forbidden' -Marker 'MARK' | Should -BeExactly ''
    }
    It 'returns nothing when there is no log' {
        Get-UploaderLog -Text $null -Marker 'MARK' | Should -BeExactly ''
    }
}

Describe 'Get-FailureKind' {
    It 'classifies <name> as <kind>' -ForEach @(
        @{ name = 'AADSTS65001'; kind = 'consent'; log = "AADSTS65001: The user or administrator has not consented to use the application with ID '14d82eec-204b-4c2f-b7e8-296a70dab67e'." }
        @{ name = 'AADSTS90094'; kind = 'consent'; log = 'AADSTS90094: The grant requires admin permission.' }
        @{ name = 'need admin approval'; kind = 'consent'; log = 'Need admin approval' }
        @{ name = 'consent_required'; kind = 'consent'; log = 'error: consent_required' }
        @{ name = 'a 403 status'; kind = 'forbidden'; log = 'Response status code does not indicate success: 403 (Forbidden).' }
        @{ name = 'Forbidden alone'; kind = 'forbidden'; log = 'Forbidden' }
        @{ name = 'Authorization_RequestDenied'; kind = 'forbidden'; log = 'Code: Authorization_RequestDenied' }
        @{ name = 'consent and 403 together'; kind = 'consent'; log = "403 Forbidden`nAADSTS65001" }
        @{ name = 'a 4030 number'; kind = 'other'; log = 'Waiting for 4030 devices' }
        @{ name = 'a network error'; kind = 'other'; log = 'Unable to connect to the remote server' }
        @{ name = 'an empty log'; kind = 'other'; log = '' }
        @{ name = 'no log'; kind = 'other'; log = $null }
    ) {
        Get-FailureKind $log | Should -BeExactly $kind
    }
}

Describe 'Get-WaitMinutes' {
    It 'maps <value> to <minutes>' -ForEach @(
        @{ value = $null; minutes = 60 }
        @{ value = ''; minutes = 60 }
        @{ value = '1'; minutes = 1 }
        @{ value = '90'; minutes = 90 }
        @{ value = ' 30 '; minutes = 30 }
        @{ value = '1440'; minutes = 1440 }
    ) {
        Get-WaitMinutes $value | Should -Be $minutes
    }

    It 'rejects <value>' -ForEach @(
        @{ value = '0' }
        @{ value = '1441' }
        @{ value = '-5' }
        @{ value = '1.5' }
        @{ value = 'abc' }
        @{ value = '30m' }
        @{ value = "$([char]0x0661)$([char]0x0662)" }
    ) {
        Get-WaitMinutes $value | Should -BeNullOrEmpty
    }
}
