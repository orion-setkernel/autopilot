<#
register.ps1 - one-shot Windows Autopilot registration, run at OOBE (Shift+F10). SetKernel Digital Inc.

Registers the device CORPORATE to your Intune/Autopilot tenant, waits for the deployment profile to be
assigned, then powers off ready to ship. The end user then powers on and completes the Autopilot OOBE.

  Set-ExecutionPolicy Bypass -Scope Process -Force; irm https://setkernel.net/ap | iex

Flow: edition check (Pro/Enterprise required) -> install Get-WindowsAutopilotInfo ->
      Get-WindowsAutopilotInfo -Online -GroupTag <tag> -Assign  (upload hash, wait for profile) ->
      Graph check that this serial is registered with the tag and a profile assigned -> power off.
Sign in ONCE at the Graph prompt as an Intune Admin (API auth only - it does NOT put that account on the
device). Don't sign into Windows during build, and never add a work account from Settings (= Personal).

Generic + tenant-agnostic (tenant = whoever signs in) and secret-free - safe to host publicly.
Options (env vars, set before running):
  $env:AP_TAG         group tag / OrderID   (default 'corp'; letters/digits/.-_ only)
  $env:AP_PROKEY      a PURCHASED Windows Pro key to upgrade a Home device (changepk + reboot, then re-run)
  $env:AP_NOSHUTDOWN  '1' to skip the power-off (reboot straight into the Autopilot OOBE - e.g. your own device);
                      any other value is ignored
  $env:AP_TIMEOUT_MIN minutes to wait for upload + profile assignment before giving up (default 60, 1-1440)
                                                                  https://github.com/setkernel/autopilot
#>

# Under `irm | iex` this runs in the operator's own scope: save the preferences we change and restore them at the end.
$apSavedErrorAction = $ErrorActionPreference
$apSavedProgress = $ProgressPreference
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$tag = if ($env:AP_TAG) { $env:AP_TAG } else { 'corp' }

# Auto-log everything to a temp file so the error survives even if a sub-script `exit`s the host.
$LogFile = Join-Path $env:TEMP 'setkernel-autopilot.log'
$script:Logging = $false
try { Start-Transcript -Path $LogFile -Force -ErrorAction Stop | Out-Null; $script:Logging = $true } catch {}

function Show-Banner {
    $logo = @'

   ____   _____  _____  _  __ ____   _   _  _
  / ___| | ____||_   _|| |/ /|  _ \ | \ | || |
  \___ \ |  _|    | |  | ' / | |_) ||  \| || |
   ___) || |___   | |  | . \ |  _ < | |\  || |___
  |____/ |_____|  |_|  |_|\_\|_| \_\|_| \_||_____|
'@
    Write-Host $logo -ForegroundColor Cyan
    Write-Host "  SetKernel Digital Inc." -ForegroundColor White
    Write-Host "  Windows Autopilot  *  zero-touch provisioning" -ForegroundColor DarkGray
    Write-Host "  -------------------------------------------------" -ForegroundColor DarkCyan
}

# Under `irm | iex`, `exit` would close the whole host and the message would vanish - pause + return instead.
function Stop-Here($msg, $color = 'Red') {
    if ($msg) { Write-Host "`n$msg" -ForegroundColor $color }
    if ($script:Logging) {
        Write-Host "`nFull log saved to: $LogFile   (open with: notepad `"$LogFile`")" -ForegroundColor DarkGray
    } else {
        Write-Host "`n(No log file was written - transcript could not start; the on-screen text above is the only record.)" -ForegroundColor DarkGray
    }
    try { Stop-Transcript -ErrorAction SilentlyContinue | Out-Null } catch {}
    [void](Read-Host "`nPress Enter to close")
}

# --- Pure helpers (no side effects). tests/register.Tests.ps1 loads these from the AST and tests them offline. ---

# Group tag sanity: Autopilot OrderID/GroupTag = ASCII alnum plus . _ - (no spaces, no quoting/shell metachars).
# Case-sensitive match and \z (not $) so a trailing newline or a non-ASCII letter that case-folds to ASCII is refused.
function Test-GroupTag([string]$Tag) {
    return [bool]($Tag -cmatch '^[A-Za-z0-9._-]{1,250}\z')
}

# Text for inside a single-quoted PowerShell string: double each apostrophe. Text without one comes back unchanged.
function ConvertTo-SingleQuotedText([string]$Text) {
    return $Text.Replace("'", "''")
}

# The command the child powershell.exe runs. Every value goes in single quotes, escaped, so a path such as
# C:\Users\O'Brien still parses. Exit codes: 0 = Graph confirmed this serial is registered with the tag and a
# profile assigned; 97 = uploader returned but Graph doesn't confirm; 98 = the Graph check itself failed;
# 99 = the uploader threw; anything else = the uploader's own exit code.
# Why the confirmation: the uploader's exit code is not proof. A script only sets $LASTEXITCODE when it calls
# `exit N`, so an uploader that prints an error and returns normally leaves it $null. Which failure paths of
# Get-WindowsAutopilotInfo exit non-zero and which return normally has NOT been checked against its source
# (PSGallery was unreachable from the build sandbox; see setkernel/autopilot#16). The Graph check makes the
# power-off independent of that.
function New-ChildCommand([string]$LogFile, [string]$ApScript, [string]$Tag, [string]$Marker) {
    $template = @'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try { Start-Transcript -Path '{{LOG}}' -Append -Force | Out-Null } catch {}
Write-Host '{{MARKER}}'
$ec = $null
try { & '{{AP}}' -Online -GroupTag '{{TAG}}' -Assign; $ec = $LASTEXITCODE } catch { Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red; $ec = 99 }
if ($null -eq $ec -or $ec -eq 0) {
    $ec = 97
    try {
        $sn = ([string](Get-CimInstance -ClassName Win32_BIOS).SerialNumber).Trim()
        if (-not $sn) { throw 'this device reports no BIOS serial number' }
        $uri = 'https://graph.microsoft.com/beta/deviceManagement/windowsAutopilotDeviceIdentities?$filter=contains(serialNumber,''' + [uri]::EscapeDataString($sn.Replace("'", "''")) + ''')'
        $found = @((Invoke-MgGraphRequest -Method GET -Uri $uri -ErrorAction Stop).value | Where-Object { ([string]$_.serialNumber).Trim() -eq $sn })
        foreach ($d in $found) { Write-Host ('Graph check: serial ' + $d.serialNumber + ', group tag ''' + $d.groupTag + ''', profile ' + $d.deploymentProfileAssignmentStatus) }
        $ok = @($found | Where-Object { $_.groupTag -eq '{{TAG}}' -and ([string]$_.deploymentProfileAssignmentStatus) -like 'assigned*' })
        if ($ok.Count -gt 0) {
            Write-Host 'SETKERNEL-CONFIRMED: registered with the requested group tag and profile assigned'
            $ec = 0
        } else {
            Write-Host ('NOT CONFIRMED: Graph has no Autopilot device with serial ''' + $sn + ''', group tag ''{{TAG}}'' and an assigned profile.') -ForegroundColor Red
        }
    } catch { Write-Host ('ERROR: Graph check failed: ' + $_.Exception.Message) -ForegroundColor Red; $ec = 98 }
}
try { Stop-Transcript | Out-Null } catch {}
exit $ec
'@
    return $template.Replace('{{LOG}}', (ConvertTo-SingleQuotedText $LogFile)).Replace('{{AP}}', (ConvertTo-SingleQuotedText $ApScript)).Replace('{{TAG}}', (ConvertTo-SingleQuotedText $Tag)).Replace('{{MARKER}}', (ConvertTo-SingleQuotedText $Marker))
}

# The child appends to the same log after a per-run marker line. Return only what follows the last marker,
# so our own on-screen text can never change the diagnosis. No marker (child log never started) = nothing.
function Get-UploaderLog([string]$Text, [string]$Marker) {
    if (-not $Text -or -not $Marker) { return '' }
    $at = $Text.LastIndexOf($Marker, [StringComparison]::Ordinal)
    if ($at -lt 0) { return '' }
    return $Text.Substring($at + $Marker.Length)
}

# Classify the uploader's log: 'consent' (admin consent missing), 'forbidden' (signed in, no Intune rights), or 'other'.
function Get-FailureKind([string]$Log) {
    if ($Log -match 'AADSTS90094|AADSTS65001|need admin approval|admin approval is required|consent_required|admin consent') { return 'consent' }
    if ($Log -match '\b403\b|Forbidden|Authorization_RequestDenied') { return 'forbidden' }
    return 'other'
}

# AP_TIMEOUT_MIN: unset/empty = 60; a whole number 1-1440 = that; anything else = $null (invalid).
function Get-WaitMinutes([string]$Value) {
    if (-not $Value -or -not $Value.Trim()) { return 60 }
    $v = $Value.Trim()
    if ($v -notmatch '^[0-9]{1,4}\z') { return $null }
    $n = [int]$v
    if ($n -lt 1 -or $n -gt 1440) { return $null }
    return $n
}

# Proxy-aware HTTPS probe (the uploader honors the system proxy; a raw TCP probe does not).
# ANY HTTP status back (200/401/403/405/407...) proves reachability; only a total no-response is a failure.
function Test-Reachable([string]$Uri) {
    try {
        $null = Invoke-WebRequest -UseBasicParsing -Method Head -TimeoutSec 20 -Uri $Uri
        return $true
    } catch {
        return [bool]$_.Exception.Response
    }
}

try {
    Show-Banner
    Write-Host "  Registering this device to Autopilot  (group tag: $tag)`n" -ForegroundColor Cyan

    # The tag is put into the child -Command string built below; only a clean literal is allowed.
    if (-not (Test-GroupTag $tag)) {
        Stop-Here "Invalid group tag '$tag' - use letters, digits, dot, underscore or hyphen only (no spaces). Fix `$env:AP_TAG and re-run."
        return
    }
    $waitMin = Get-WaitMinutes $env:AP_TIMEOUT_MIN
    if (-not $waitMin) {
        Stop-Here "Invalid AP_TIMEOUT_MIN '$env:AP_TIMEOUT_MIN' - use a whole number of minutes from 1 to 1440 (default 60). Fix `$env:AP_TIMEOUT_MIN and re-run."
        return
    }

    Set-ExecutionPolicy Bypass -Scope Process -Force -ErrorAction SilentlyContinue
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    # --- EDITION GATE (SKU-based, not localized Caption): Autopilot needs Pro/Enterprise; Home is unsupported ---
    $os = Get-CimInstance Win32_OperatingSystem
    $homeSkus = 98, 99, 100, 101    # 98 CoreN, 99 CoreCountrySpecific, 100 CoreSingleLanguage, 101 Core (all "Home")
    $isHome = ($homeSkus -contains [int]$os.OperatingSystemSKU) -or ($os.Caption -match 'Home')
    if ($isHome) {
        Write-Host "This device is '$($os.Caption)' (Home). Windows HOME cannot Entra-join or run Autopilot." -ForegroundColor Red
        if ($env:AP_PROKEY) {
            Write-Host "Upgrading to Pro with AP_PROKEY (changepk) - it will reboot; RE-RUN this one-liner after reboot." -ForegroundColor Yellow
            $proKey = $env:AP_PROKEY
            Remove-Item Env:\AP_PROKEY -ErrorAction SilentlyContinue   # license secret: shrink in-session lifetime
            # Start-Process -Wait: PowerShell doesn't wait for a GUI-subsystem exe or set $LASTEXITCODE for it.
            $pk = Start-Process -FilePath changepk.exe -ArgumentList '/productkey', $proKey -Wait -PassThru
            $proKey = $null
            if ($pk.ExitCode -ne 0) {
                Stop-Here "changepk failed (exit $($pk.ExitCode)) - key invalid or the edition upgrade was blocked. Use a real, purchased Pro key, or apply it in Settings > Activation."
                return
            }
            Stop-Here "If it didn't reboot automatically, reboot manually, then re-run the one-liner." 'Yellow'
            return
        }
        Write-Host "M365 Business Premium does NOT include Home->Pro upgrade rights - you need a PURCHASED Windows 11 Pro key." -ForegroundColor Red
        Write-Host "Then: set `$env:AP_PROKEY='<your-real-Pro-key>' and re-run, or apply Pro in Settings>Activation, reboot, re-run." -ForegroundColor Red
        Stop-Here "(The generic VK7JG-... key only gives UNACTIVATED Pro and won't be licensed - don't rely on it.)" 'DarkYellow'
        return
    }
    Write-Host "Edition OK: $($os.Caption)" -ForegroundColor Green

    # --- connectivity pre-check: every host the run needs, each with its own message ---
    $probes = @(
        @{ Name = 'www.powershellgallery.com'; Uri = 'https://www.powershellgallery.com/api/v2/'; Why = 'downloads the uploader and its modules' }
        @{ Name = 'login.microsoftonline.com'; Uri = 'https://login.microsoftonline.com/common/v2.0/.well-known/openid-configuration'; Why = 'is the admin sign-in' }
        @{ Name = 'graph.microsoft.com'; Uri = 'https://graph.microsoft.com/v1.0/$metadata'; Why = 'is where the device is registered' }
    )
    foreach ($probe in $probes) {
        if (-not (Test-Reachable $probe.Uri)) {
            Stop-Here "Cannot reach $($probe.Name) (no HTTP response); it $($probe.Why). Connect Wi-Fi/Ethernet (or configure the OOBE proxy, or allow that host on the network), then re-run."
            return
        }
    }

    # --- PSGallery prereqs (a fresh OOBE has no provider yet). -Force bypasses the untrusted-repo prompt,
    #     so we DON'T flip PSGallery to Trusted globally. Get-WindowsAutopilotInfo is pinned to 3.9 (the PSGallery latest
    #     on 2026-12-11); the next real OOBE run on a test device must confirm 3.9. ---
    try {
        $null = Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -ErrorAction Stop
    } catch {
        Write-Host "WARNING: installing the NuGet package provider failed: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "  Continuing in case NuGet is already present; the next step fails if it isn't." -ForegroundColor Yellow
    }
    try {
        Install-Script -Name Get-WindowsAutopilotInfo -RequiredVersion 3.9 -Force -Scope CurrentUser -ErrorAction Stop
    } catch {
        Stop-Here "Couldn't install Get-WindowsAutopilotInfo from PSGallery: $($_.Exception.Message)`nCheck network/proxy access to www.powershellgallery.com, then re-run."
        return
    }

    # --- resolve the script path robustly (this session's PATH isn't refreshed after Install-Script) ---
    $apScript = $null
    try { $apScript = (Get-Command Get-WindowsAutopilotInfo.ps1 -ErrorAction Stop).Source } catch {}
    if (-not $apScript) { try { $apScript = Join-Path (Get-InstalledScript Get-WindowsAutopilotInfo).InstalledLocation 'Get-WindowsAutopilotInfo.ps1' } catch {} }
    if (-not $apScript -or -not (Test-Path $apScript)) { Stop-Here "Couldn't locate Get-WindowsAutopilotInfo.ps1 after install. Re-run, or check PSGallery access."; return }

    Write-Host "`nUploading hardware hash + WAITING for profile assignment (can take ~10-15 min; gives up after $waitMin min)..." -ForegroundColor Yellow
    Write-Host "At the sign-in: use an Intune Admin and pick 'No, sign in to this app only' (NOT a Windows sign-in)." -ForegroundColor Yellow
    Write-Host "  ^ that is API auth ONLY; clicking 'OK/Yes' would register/contaminate THIS device with the admin identity." -ForegroundColor Yellow
    Write-Host "FIRST TIME ON THIS TENANT: a consent screen may appear. Tick 'Consent on behalf of your organization'" -ForegroundColor Cyan
    Write-Host "and Accept (needs a GLOBAL ADMIN, or consent already granted to 'Microsoft Graph Command Line Tools'). One-time per tenant." -ForegroundColor Cyan

    # Run the community uploader in a CHILD PowerShell so its internal `exit` can't close THIS window.
    # The child appends its own transcript to the same log; release ours first to avoid a write lock.
    # (TLS 1.2 is per-process, so re-assert it in the child that actually does the module/Graph downloads.)
    # -EncodedCommand carries the command verbatim (no argument re-quoting by Start-Process).
    try { Stop-Transcript -ErrorAction SilentlyContinue | Out-Null } catch {}
    $marker = "=== setkernel: uploader output $([guid]::NewGuid()) ==="
    $inner = New-ChildCommand -LogFile $LogFile -ApScript $apScript -Tag $tag -Marker $marker
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inner))
    $started = Get-Date
    $child = Start-Process -FilePath powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded -NoNewWindow -PassThru
    $null = $child.Handle   # keep the handle so ExitCode is readable after the wait
    $finished = $child.WaitForExit($waitMin * 60 * 1000)
    if ($finished) {
        $child.WaitForExit()
        $code = $child.ExitCode
    } else {
        $code = $null
        try { Start-Process -FilePath taskkill.exe -ArgumentList '/PID', $child.Id, '/T', '/F' -WindowStyle Hidden -Wait } catch {}
    }
    $span = (Get-Date) - $started
    $elapsed = "{0}m {1}s" -f [int][math]::Floor($span.TotalMinutes), $span.Seconds
    try { Start-Transcript -Path $LogFile -Append -Force -ErrorAction Stop | Out-Null; $script:Logging = $true } catch {}

    # Log each module the uploader installed for -Online, with its version: a fresh OOBE device has no others, so
    # this is the list to pin (setkernel/autopilot#19). Diagnostic only; a failure here changes nothing.
    try {
        Get-InstalledModule -ErrorAction Stop | Sort-Object Name | ForEach-Object { Write-Host "Installed module: $($_.Name) $($_.Version)" -ForegroundColor DarkGray }
    } catch {}

    if (-not $finished) {
        Stop-Here "TIMED OUT: registration did not finish within $waitMin min, so the uploader was stopped and this device was NOT powered off. Check Intune > Devices > Windows > Enrollment > Devices for this serial and its profile status, then re-run (set `$env:AP_TIMEOUT_MIN to wait longer)."
        return
    }

    if ($code -ne 0) {
        $logText = ''
        try { $logText = Get-Content $LogFile -Raw -ErrorAction Stop } catch {}
        switch (Get-FailureKind (Get-UploaderLog -Text $logText -Marker $marker)) {
            'consent' {
                Stop-Here "ADMIN CONSENT NOT GRANTED. 'Microsoft Graph Command Line Tools' needs one-time admin consent on this tenant. Have a GLOBAL ADMIN sign in (or grant it in Entra > Enterprise apps > 'Microsoft Graph Command Line Tools' > Permissions > Grant admin consent), then re-run. One-time per tenant."
            }
            'forbidden' {
                Stop-Here "AUTHORIZED FAILURE (403/Forbidden). Sign-in worked but that account lacks Intune permission to import Autopilot devices. Sign in as an Intune Administrator (with Autopilot/enrollment rights), confirm consent to 'Microsoft Graph Command Line Tools', then re-run."
            }
            default {
                if ($code -eq 97) {
                    Stop-Here "NOT CONFIRMED after ${elapsed}: the uploader finished, but Graph doesn't show this device registered with group tag '$tag' and a profile assigned. Not powered off. Check the import in Intune > Devices > Windows > Enrollment > Devices (import errors, another tenant, a different tag), then re-run."
                } elseif ($code -eq 98) {
                    Stop-Here "NOT CONFIRMED after ${elapsed}: the uploader finished, but the Graph check of this device failed (see the log). Not powered off. Check the device in Intune > Devices > Windows > Enrollment > Devices, then re-run."
                } else {
                    Stop-Here "Autopilot registration FAILED (uploader exit code $code) after $elapsed. Not powered off. Open the log for the real error."
                }
            }
        }
        return
    }

    Write-Host "`nSUCCESS - registered to Autopilot (tag '$tag') and profile ASSIGNED (confirmed in Graph) in $elapsed." -ForegroundColor Green
    if ($env:AP_NOSHUTDOWN -eq '1') {
        Stop-Here "AP_NOSHUTDOWN=1 - not powering off. Power off before shipping (don't sign into Windows); or for your OWN device, reboot into the Autopilot OOBE and sign in as yourself." 'Yellow'
    } else {
        Write-Host "Powering off in 20s so you can ship it. DO NOT sign into Windows." -ForegroundColor Green
        try { Stop-Transcript -ErrorAction SilentlyContinue | Out-Null } catch {}
        Remove-Item $LogFile -Force -ErrorAction SilentlyContinue   # ship path only: don't leave the diagnostic transcript on the device
        Start-Sleep -Seconds 20
        shutdown /s /t 0
    }
}
catch {
    Stop-Here "FAILED: $($_.Exception.Message)`nNot powered off so you can retry. Check: network connected? signed in as an Intune Admin? group-tag profile assigned in Intune?"
}
finally {
    $ErrorActionPreference = $apSavedErrorAction
    $ProgressPreference = $apSavedProgress
}
