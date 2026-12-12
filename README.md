# autopilot — one-command Windows Autopilot registration

A single PowerShell script you run at **OOBE** to register a Windows device to **your** Intune/Autopilot
tenant as **Corporate**, wait for the deployment profile to assign, then power off ready to ship. The end
user powers on and completes the Autopilot OOBE. Generic + tenant-agnostic (the tenant is whoever signs in
at the Graph prompt) and **secret-free**, so it's safe to host publicly.

<sub>A **SetKernel Digital Inc.** tool · [setkernel.net](https://setkernel.net)</sub>

## Use it
At a clean OOBE → **Shift+F10** → `powershell` →
```powershell
Set-ExecutionPolicy Bypass -Scope Process -Force; irm https://setkernel.net/ap | iex
```
Sign in **once** at the Graph prompt as an **Intune Admin** (API auth only — it does *not* put that account
on the device). The script uploads the hardware hash with a group tag, **waits until the Autopilot profile
is assigned**, checks in Microsoft Graph that the device is registered with that tag and its profile assigned,
then powers off. Ship it. If anything fails or can't be confirmed, it stays on and shows the log path.

> Don't sign into Windows yourself during build, and never add a work account from *Settings → Access work
> or school* (that enrolls **Personal**). The device must enroll through the **Autopilot OOBE** so it's Corporate.

### Options (env vars, set before running)
| Var | Purpose | Default |
| --- | --- | --- |
| `AP_TAG` | group tag / Autopilot OrderID (drives the dynamic-group → profile assignment) | `corp` |
| `AP_PROKEY` | a **purchased** Windows Pro key to upgrade a Home device (`changepk` + reboot, then re-run) | — |
| `AP_NOSHUTDOWN` | `1` = don't power off (reboot straight into the Autopilot OOBE — handy for your own device); any other value is ignored | — |
| `AP_TIMEOUT_MIN` | minutes to wait for the upload and profile assignment before giving up without powering off (whole number, 1–1440) | `60` |

## Prerequisites in your tenant
1. An **Autopilot deployment profile** assigned to a **dynamic device group** whose rule matches the tag, e.g.
   `(device.devicePhysicalIds -any (_ -eq "[OrderID]:corp"))`. (Group-tag assignment is far more reliable than "All Devices".)
2. **Windows Pro/Enterprise** — Home can't Entra-join/Autopilot, and M365 Business Premium does **not** grant Home→Pro.
3. (Recommended) **Block personal Windows enrollment** in Intune enrollment restrictions, so only corporate/Autopilot can enroll.

## Short URL (this repo → `setkernel.net/ap`)
A Cloudflare **Redirect Rule** — `setkernel.net/ap` → 302 → this repo's raw `register.ps1` on `main`. `irm` follows
the redirect. The rule is managed as code in
[`setkernel-cloudflare`](https://github.com/setkernel/setkernel-cloudflare) (`stacks/edge/rulesets.tf`,
`setkernel_net_redirects`), so pinning the served revision is a change there. (An earlier Cloudflare Worker for the
same path was removed from this repo on 2026-10-06; the redirect rule runs before Workers, so it never served.)

## Hardening before fleet rollout
This runs **elevated, at the most privileged moment** (OOBE), via `irm | iex`. Once the script is final and you've
validated a working run, pin the supply chain so a single push or a PSGallery update can't change what the fleet executes:
1. **Serve an immutable revision**, not `main`. In the redirect rule's `target_url` use a specific commit SHA or tag
   (`…/setkernel/autopilot/<commit-sha>/register.ps1`) and bump it deliberately per release.
2. **Verify a SHA-256** in the one-liner instead of bare `irm | iex` (it runs a `.ps1` file, so it keeps the
   `Set-ExecutionPolicy` step: OOBE's default policy blocks script files):
   ```powershell
   Set-ExecutionPolicy Bypass -Scope Process -Force; $f="$env:TEMP\reg.ps1"; irm https://setkernel.net/ap -OutFile $f; if((Get-FileHash $f -Algorithm SHA256).Hash -ne '<PINNED-SHA256>'){throw 'hash mismatch'}; & $f
   ```
3. **Pin the uploader version** — done: `register.ps1` installs `Get-WindowsAutopilotInfo` with `-RequiredVersion 3.9` (the PSGallery latest on 2026-12-11). 3.9 is not yet confirmed: the next real OOBE run on a test device must validate it. The modules the uploader installs for `-Online` are not pinned yet. To get the list, run the next test-device OOBE with `$env:AP_NOSHUTDOWN='1'` (a successful shipping run deletes the log): the log then has one `Installed module: <name> <version>` line for each module the uploader installed.
4. Restrict who can push to `main` and who can edit the `setkernel.net` zone.
