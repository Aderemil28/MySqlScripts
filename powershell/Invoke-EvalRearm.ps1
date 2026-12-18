<#
.SYNOPSIS
    Checks and rearms the Windows Server evaluation license on a set of lab servers,
    one server at a time, rebooting each and waiting for it to come back.

.DESCRIPTION
    Meant for test labs built on Windows Server evaluation media, such as an AG or
    distributed AG lab with a domain controller.

    Without -Execute it only reports, for every server: OS build, license status,
    days left and rearms left. Nothing is changed.

    With -Execute it rearms each server in the order given in -ComputerName, reboots it
    and waits for PowerShell remoting to come back before moving to the next one.
    If the machine running the script is in the list, it is rearmed and rebooted last.

    Before rearming it stops if any server is below -MinUBR or has no rearms left, and
    asks before continuing if the servers are on different builds.
    Any rearm failure stops the run.

    WHY THIS EXISTS
    The evaluation license lasts 180 days. Once it expires, the Windows License
    Monitoring Service (wlms.exe) shuts the server down about every hour
    (System log Event ID 1074: "The license period for this installation of Windows
    has expired. The operating system is shutting down.").
    On Windows Server 2019, slmgr /rearm failed with 0x80041008 (Invalid parameter)
    on build 17763.9487 and worked once the servers had the December 2026 cumulative
    update (17763.9625). Patch first, then rearm.

    ======================================================================
    STEP BY STEP (about two weeks before the 180 days run out)
    ======================================================================

    STEP 1 - Check the current state (changes nothing)
        On a management server or the DC, open PowerShell as Administrator:
            .\Invoke-EvalRearm.ps1 -ComputerName DC01,SQLNODE01,SQLNODE02
        Note Build, DaysLeft and Rearms for each server.

    STEP 2 - Patch every server to the current cumulative update
        For AG nodes use Invoke-AGPatching.ps1 from this folder (secondary first,
        planned failover, then the old primary). For other servers, on each one:
            a. Run: sconfig
            b. Option 6 (Install updates) > All updates, install, reboot.
        If Windows Update does not offer the latest CU, download the .msu from
        https://www.catalog.update.microsoft.com, copy it to a share, then:
            wusa \\FileServer\Share\<KB>.msu /quiet /norestart
            shutdown /r /t 0
        If a server has already expired, start the install right after it boots,
        so it finishes before wlms shuts it down.

    STEP 3 - Confirm every server is on the same patched build
        Run STEP 1 again. Build should be the same on every row.

    STEP 4 - Rearm
        List AG secondaries first, then primaries, then the DC:
            .\Invoke-EvalRearm.ps1 -ComputerName SQLNODE02,SQLNODE01,DC01 -Execute
        Rebooting a primary triggers an automatic failover if the AG is set up for it.
        If the script runs on the DC, your session drops when the DC restarts last.

    STEP 5 - Confirm
        Run STEP 1 again. Every server should show Status = Licensed and
        DaysLeft = 180. If one shows a short grace period, run on that server:
            slmgr /ato

    STEP 6 - Check the availability groups
        Run Get-AGStatusReport.ps1 from this folder, or this on each primary:

            SELECT ag.name AS ag_name, ar.replica_server_name, ars.role_desc,
                   ars.connected_state_desc, ars.synchronization_health_desc
            FROM sys.dm_hadr_availability_replica_states ars
            JOIN sys.availability_replicas ar ON ars.replica_id = ar.replica_id
            JOIN sys.availability_groups ag ON ar.group_id = ag.group_id
            ORDER BY ag.name, ars.role_desc;

        All replicas should be CONNECTED and HEALTHY. A distributed AG may show
        NOT_HEALTHY for a few minutes while the async link catches up.
        Fail AGs back to their usual primaries if they moved.

    ======================================================================
    TROUBLESHOOTING
    ======================================================================
    0x80041008 Invalid parameter   Server is not on the latest CU. Patch it (STEP 2).
    0xC004D302                     A rearm is already done and waiting for a reboot. Reboot it.
    0xC004D307                     No rearms left. License the server or rebuild it.
    Status = Notification          License has expired. wlms will keep shutting it down.

.PARAMETER ComputerName
    Servers to check or rearm, in the order they should be rearmed.

.PARAMETER Execute
    Rearm and reboot. Without it the script only reports.

.PARAMETER MinUBR
    Lowest update build revision (the number after 17763.) allowed before rearming.
    The default 9625 is for Windows Server 2019. For Server 2022 or 2025 the numbers are
    different: set it to the UBR of the CU you patched to.

.PARAMETER RebootTimeoutSeconds
    How long to wait for each server to come back after its reboot.

.EXAMPLE
    .\Invoke-EvalRearm.ps1 -ComputerName DC01,SQLNODE01,SQLNODE02,SQLNODE03,SQLNODE04

    Report only.

.EXAMPLE
    .\Invoke-EvalRearm.ps1 -ComputerName SQLNODE02,SQLNODE04,SQLNODE01,SQLNODE03,DC01 -Execute

    Rearm and reboot secondaries, then primaries, then the DC.

.NOTES
    Requires: PowerShell remoting to every server, local admin rights, elevated session.
    Changes:  Only with -Execute (slmgr /rearm and a reboot per server).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string[]]$ComputerName,

    [switch]$Execute,

    [int]$MinUBR = 9625,

    [int]$RebootTimeoutSeconds = 900
)

function Get-EvalLicense {
    param([string[]]$Computers)
    Invoke-Command -ComputerName $Computers -ScriptBlock {
        $dlv = cscript //nologo $env:windir\system32\slmgr.vbs /dlv
        function Get-Val($label) {
            ($dlv | Where-Object { $_ -match "^$label" } | Select-Object -First 1) -replace "^$label\s*:?\s*", ''
        }
        $cv      = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $expires = Get-Val 'Timebased activation expiration'
        $days    = if ($expires -match '\((\d+) day') { [int]$Matches[1] } else { 0 }
        $rearms  = Get-Val 'Remaining Windows rearm count'
        [pscustomobject]@{
            Server   = $env:COMPUTERNAME
            Build    = "$($cv.CurrentBuild).$($cv.UBR)"
            UBR      = [int]$cv.UBR
            Status   = Get-Val 'License Status'
            DaysLeft = $days
            Rearms   = if ($rearms -match '^\d+$') { [int]$rearms } else { -1 }
        }
    } | Select-Object Server, Build, UBR, Status, DaysLeft, Rearms
}

Write-Host "`n=== Current license state ===" -ForegroundColor Cyan
$state = Get-EvalLicense -Computers $ComputerName
$state | Format-Table Server, Build, Status, DaysLeft, Rearms -AutoSize

if (-not $Execute) {
    Write-Host "Report only. Add -Execute to rearm and reboot." -ForegroundColor Yellow
    return
}

# Pre-flight checks
$blocked = $state | Where-Object { $_.UBR -lt $MinUBR -or $_.Rearms -lt 1 }
if ($blocked) {
    Write-Host "Stopping. These servers are below build .$MinUBR or have no rearms left:" -ForegroundColor Red
    $blocked | Format-Table Server, Build, Rearms -AutoSize
    return
}

$builds = $state.Build | Sort-Object -Unique
if (@($builds).Count -gt 1) {
    Write-Host "Servers are on different builds ($($builds -join ', ')). Patch them to the same CU first." -ForegroundColor Yellow
    if ((Read-Host 'Continue anyway? (y/n)') -ne 'y') { return }
}

# The machine running the script goes last
$local = $ComputerName | Where-Object { $_ -eq $env:COMPUTERNAME -or $_ -in 'localhost', '.' }
$order = @($ComputerName | Where-Object { $_ -notin $local })
if ($local) { $order += @($local) }

foreach ($server in $order) {
    Write-Host "`n--- $server ---" -ForegroundColor Cyan
    $isLocal = $server -in $local

    $out = (Invoke-Command -ComputerName $server -ScriptBlock {
        cscript //nologo $env:windir\system32\slmgr.vbs /rearm
    }) -join ' '
    Write-Host $out

    if ($out -notmatch 'successfully|0xC004D302') {
        Write-Host "Rearm failed on $server. Stopping. See TROUBLESHOOTING in Get-Help." -ForegroundColor Red
        return
    }

    if ($isLocal) {
        Write-Host "All other servers are done. Restarting this machine now. Run the script again without -Execute once it is back." -ForegroundColor Yellow
        Restart-Computer -Force
    }
    else {
        Restart-Computer -ComputerName $server -Force -Wait -For PowerShell -Timeout $RebootTimeoutSeconds
        Write-Host "$server is back up." -ForegroundColor Green
    }
}

Write-Host "`n=== License state after rearm ===" -ForegroundColor Cyan
Get-EvalLicense -Computers $ComputerName | Format-Table Server, Build, Status, DaysLeft, Rearms -AutoSize
