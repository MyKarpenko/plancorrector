# Testing PlanCorrector

`tests/Invoke-PlanCorrectorTests.ps1` builds a real plan regression in Query Store and checks what PlanCorrector does about it. The
same regression also runs in a second database with the built-in `FORCE_LAST_GOOD_PLAN` and no PlanCorrector, for comparison.
It takes about seven minutes, mostly waiting for one-minute Query Store intervals.

## What you need

- **PowerShell 7** (`pwsh`) and dbatools: `Install-Module dbatools -Scope CurrentUser`
- Docker with about 16 GB of memory for all six containers, **or** test servers of your own

## With Docker

```powershell
./tests/Invoke-PlanCorrectorTests.ps1                    # start, test, remove
./tests/Invoke-PlanCorrectorTests.ps1 -KeepContainers    # leave them running
```

| | Standard | Developer |
|---|---|---|
| SQL Server 2019 | `localhost,14319` | `localhost,14329` |
| SQL Server 2022 | `localhost,14322` | `localhost,14332` |
| SQL Server 2025 | `localhost,14325` | `localhost,14335` |

Developer edition has the engine features of Enterprise. Standard edition needs a license: use these containers for tests only.
The `sa` password comes from `PLANCORRECTOR_SA_PASSWORD`, or the default in `docker/compose.yml`.

With less memory, start only some of them, then test those:

```powershell
docker compose -f docker/compose.yml up -d --wait sql2022-std sql2022-dev
./tests/Invoke-PlanCorrectorTests.ps1 -SkipDocker -SqlInstance 'localhost,14322', 'localhost,14332'
```

## On your own servers

```powershell
./tests/Invoke-PlanCorrectorTests.ps1 -SkipDocker -SqlInstance 'sqltest01', 'sqltest02' -SqlLogin plancorrector_test -SaPassword '...'
```

Each server needs SQL Server 2017 or later (tested on 2019 to 2025), a running SQL Agent, a SQL login with sysadmin, and little
other load. **Never use a production server**: the test burns CPU on purpose.

On each server it **drops and recreates** the databases `PlanCorrectorTest`, `AutoTuneTest` and `PlanCorrectorTestTool`, and creates and
removes the Agent job `PlanCorrectorTest`. The databases stay afterwards:

```sql
DROP DATABASE IF EXISTS PlanCorrectorTest, AutoTuneTest, PlanCorrectorTestTool;
```

It stops before changing anything if the tool database holds other objects or looks after other databases, or if the job name
belongs to another job. A real PlanCorrector installation in another tool database on the same server is not touched.

## Parameters

| Parameter | Default | |
|---|---|---|
| `-SqlInstance` | the six containers | One or more instances |
| `-SqlLogin`, `-SaPassword` | `sa`, `$env:PLANCORRECTOR_SA_PASSWORD` | SQL login, needs sysadmin |
| `-ToolDatabase` | `PlanCorrectorTestTool` | **Dropped first** |
| `-TestDatabase` | `PlanCorrectorTest` | Watched by PlanCorrector. **Dropped first** |
| `-AutoDatabase` | `AutoTuneTest` | Built-in tuning only. **Dropped first** |
| `-JobName` | `PlanCorrectorTest` | |
| `-Runs` | 100 | Executions per phase. Keep it above 30 |
| `-ReportPath` | `tests/last-run.csv` | Give parallel runs a file each |
| `-SkipDocker`, `-KeepContainers` | | |

## What it checks

1. Installing twice keeps data and settings; a missing database is skipped; an unknown setting is refused.
2. A target that is `off` leaves no trace.
3. After a good minute and a regressed minute, `observe` records one recommendation, not two after two checks, and forces nothing.
4. `enforce` forces the better plan, and Query Store agrees.
5. After 100 runs under the forced plan, the force is `confirmed`.
6. The Agent job runs.
7. A force that fails its check is undone, and the query is left alone during the cooldown.
8. A plan forced by hand is left alone, even a bad one. A force undone by hand is `released`, not repeated.
9. Uninstalling with `-UnforcePlans` leaves no schema, job or forced plan.

It ends with `All checks passed.` and exit code 0, or a list of failures and exit code 1.

## More tests

They use default settings and databases of their own, which they **drop and recreate**. Start the containers first, or point them at test servers with
`-SqlInstance`. `-SqlLogin` and `-SaPassword` work as above.

| Script | What it does | Takes | Databases |
|---|---|---|---|
| `tests/Test-WrongForce.ps1` | Tricks PlanCorrector into forcing the wrong plan, and checks that it undoes it. 10 checks per server | 3 minutes | `PlanCorrectorWrong`, `PlanCorrectorWrongTool` |
| `tests/Test-StuckForce.ps1` | Makes PlanCorrector believe that the old plan keeps running after a force, and checks that it gives up and undoes the force. 7 checks per server | 3 minutes | `PlanCorrectorStuck`, `PlanCorrectorStuckTool` |
| `tests/Measure-TimeToFix.ps1` | Measures how long regressions last with the real job and 60-minute intervals. One server | up to 80 minutes | `PlanCorrectorTiming`, `PlanCorrectorTimingTool`, and the job `PlanCorrectorTiming` |
| `tests/Measure-CheckCost.ps1` | Measures the cost of a check with 10,000 queries in Query Store. One server, best with 6 GB of memory or more | about 45 minutes | `PlanCorrectorLarge`, `PlanCorrectorLargeTool` |
| `tests/Compare-WithNative.ps1` | Compares the job on Standard with the built-in feature on Developer. Start the containers first: `docker compose -f docker/compose-compare.yml --profile versions up -d --wait` (or `--profile schedules`) | `-Suite Versions` 15 minutes, `-Suite Schedules` 40 to 100 minutes | `PlanCorrectorNative`, `PlanCorrectorNativeTool`, and the job `PlanCorrectorNative` |

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Unexpected token '??'` or `requires PowerShell 7` | Run it with `pwsh` |
| One regression expected, none found | The `workloads x 100 runs in Ns` lines must stay well under 60 s. Test fewer servers at once |
| `Automatic Tuning is available only in the Enterprise ...` | Expected on Standard edition |
| `job succeeded ... (got Failed)` | Check that SQL Agent runs, then the job history |
| `Query Store is READ_ONLY`, or not every run recorded | The server is short of memory. Test fewer servers at once, or restart the container |
| A container exits, and its log says `The file archive [...] is invalid` | The local copy of the image is damaged. Remove its containers and the image (`docker rmi`), then pull it again |

## The SSMS window

Build it with `./ssms/build.ps1`. To try it without touching your normal SSMS profile, use a separate one:

```powershell
& 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE\VSIXInstaller.exe' /rootSuffix:Exp ssms\src\bin\Release\PlanCorrector.Ssms.vsix
```

```powershell
& 'C:\Program Files\Microsoft SQL Server Management Studio 22\Release\Common7\IDE\Ssms.exe' /rootSuffix Exp
```
