# Home lab: Windows Server eval rearm (next due June 2027)

My home test lab runs on Windows Server 2019 evaluation media. The eval license lasts
180 days. All five VMs were rearmed on December 17, 2026, so they expire around
**June 15, 2027**. Do this in late May.

| VM | Role |
|---|---|
| DC | Domain controller (Arctic.com). Run everything from here. |
| OWTONSQL01 | OWTAG primary (DAG global primary side) |
| OWTONSQL02 | OWTAG secondary |
| TORONSQL01 | TORAG primary (DAG forwarder) |
| TORONSQL02 | TORAG secondary |

Rearms left after December 2026: 5 on each VM, 4 on TORONSQL02.

## What happened in December 2026

* The evals expired. `wlms.exe` shut every VM down about once an hour
  (System log, Event ID 1074: "The license period for this installation of Windows has expired").
* `slmgr /rearm` failed with `0x80041008 Invalid parameter` on build 17763.9487.
* After patching to the December 2026 CU (17763.9625), the rearm worked on every VM.

**Lesson: patch first, then rearm.**

## Steps for June

All commands run on the **DC**, in PowerShell **as Administrator**, from the repo's
`powershell` folder.

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
cd <path-to-this-repo>\powershell
```

### 1. Check (changes nothing)

```powershell
.\Invoke-EvalRearm.ps1 -ComputerName DC,OWTONSQL01,OWTONSQL02,TORONSQL01,TORONSQL02
```

### 2. Patch all five VMs to the current CU

* SQL VMs: use `Invoke-AGPatching.ps1` (secondary first, failover, then the old primary),
  or `sconfig` > option 6 on each VM, secondaries first.
* DC: `sconfig` > option 6, reboot.
* If Windows Update doesn't offer the latest CU, get the Server 2019 x64 `.msu` from the
  [Microsoft Update Catalog](https://www.catalog.update.microsoft.com) and run
  `wusa <file>.msu /quiet /norestart` then reboot.

### 3. Confirm every VM is on the same build

Run step 1 again. Every row should show the same Build.
If the new CU is above 9625, add `-MinUBR <new number>` in step 4.

### 4. Rearm (secondaries, then primaries, then the DC)

```powershell
.\Invoke-EvalRearm.ps1 -ComputerName OWTONSQL02,TORONSQL02,OWTONSQL01,TORONSQL01,DC -Execute
```

The script rearms and reboots one VM at a time and waits for each to come back.
The DC restarts last, so the session drops at the end.

### 5. Confirm

Log back in to the DC and run step 1 again. Every row: **Licensed**, **180 days**.
If one shows a short grace period, run `slmgr /ato` on it.

### 6. Check OWTAG, TORAG and OWTONDAG

```powershell
$ags = @{ Name = 'OWTAG'; Nodes = 'OWTONSQL01','OWTONSQL02' }, @{ Name = 'TORAG'; Nodes = 'TORONSQL01','TORONSQL02' }
.\Get-AGStatusReport.ps1 -AvailabilityGroups $ags -DagName 'OWTONDAG'
```

(Add `-SqlPort <port>` if the instances don't listen on the script's default port.)

Or in SSMS on OWTONSQL01 and TORONSQL01:

```sql
SELECT ag.name AS ag_name, ar.replica_server_name, ars.role_desc,
       ars.connected_state_desc, ars.synchronization_health_desc
FROM sys.dm_hadr_availability_replica_states ars
JOIN sys.availability_replicas ar ON ars.replica_id = ar.replica_id
JOIN sys.availability_groups ag ON ar.group_id = ag.group_id
ORDER BY ag.name, ars.role_desc;
```

Everything CONNECTED and HEALTHY. OWTONDAG may be NOT_HEALTHY for a few minutes while
the async link catches up. Fail OWTAG back to OWTONSQL01 and TORAG back to TORONSQL01 if they moved.

## Error codes

| Code | Meaning | Fix |
|---|---|---|
| `0x80041008` Invalid parameter | VM not on the latest CU | Patch it, then rearm |
| `0xC004D302` | Rearm already done, reboot pending | Reboot the VM |
| `0xC004D307` | No rearms left | License the VM or rebuild it |
| Status = Notification, `0xC004FC07` | Eval has expired | Patch and rearm as above |
