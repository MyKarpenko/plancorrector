# PlanCorrector

Finds plan regressions in SQL Server's Query Store and forces the better plan. Works on **every edition**, including
Standard, where the built-in `AUTOMATIC_TUNING (FORCE_LAST_GOOD_PLAN = ON)` is refused.

![The PlanCorrector window in SSMS 22](docs/images/ssms-window.jpg)

How a check works:

1. **Review.** Every plan PlanCorrector forced earlier is measured again. If the query does not use clearly less CPU than
   it did with the regressed plan, if it starts failing, if forcing itself fails, or if the old plan keeps running anyway, the force is undone and the query is
   left alone for a week.
2. **Find.** For each query that ran recently, the plan it used last is compared with its other plans of the last three
   days. A regression must pass all of these: a CPU ratio, a Welch t-test (so noise is not acted on), a minimum number
   of runs, and a minimum total saving.
3. **Force**, only in `enforce` mode: the largest savings first, a few per run, up to a limit.

Queries that already have a forced plan are skipped, whoever forced it. A force that someone undoes by hand is not repeated.

Tested on SQL Server 2019, 2022 and 2025, Standard and Developer editions. It needs SQL Server 2017 or later.

## Install

You need [dbatools](https://dbatools.io) (`Install-Module dbatools`), and Query Store in `READ_WRITE` on each database.

```powershell
git clone https://github.com/MyKarpenko/plancorrector.git
cd plancorrector

# Record recommendations only
./Install-PlanCorrector.ps1 -SqlInstance sql01 -TargetDatabase Sales -Mode observe -CreateToolDatabase

# Another tool database, two databases, force plans, stricter settings
./Install-PlanCorrector.ps1 -SqlInstance sql01 -ToolDatabase DBA -TargetDatabase Sales, Billing -Mode enforce `
    -Settings @{ cpu_ratio = 3; max_new_forces = 1 }

# From a file: see plancorrector.config.example.psd1
./Install-PlanCorrector.ps1 -ConfigPath ./plancorrector.config.psd1
```

Everything goes into the schema `plancorrector` of one tool database (default `dbatools`), plus one Agent job. Running the
installer again upgrades the procedures and keeps your data and settings.

Without PowerShell, use `sqlcmd` (or SSMS in SQLCMD mode):

```powershell
sqlcmd -S sql01 -v ToolDatabase=dbatools -i sql/01_schema.sql -i sql/02_procedures.sql
sqlcmd -S sql01 -d dbatools -Q "EXEC plancorrector.set_target @database_name = N'Sales', @mode = 'observe';"
sqlcmd -S sql01 -v ToolDatabase=dbatools JobName=PlanCorrector ScheduleMinutes=15 JobOwner="" -i sql/03_job.sql
```

## Use

Start with `observe`, read the recommendations for a week, then switch to `enforce`:

```sql
SELECT * FROM plancorrector.finding ORDER BY last_seen_at DESC;    -- what it found and what became of it
SELECT * FROM plancorrector.run ORDER BY run_id DESC;              -- every check, with its own CPU cost

EXEC plancorrector.set_target  @database_name = N'Sales', @mode = 'enforce';                          -- off | observe | enforce
EXEC plancorrector.set_setting @name = 'cpu_ratio', @value = 3;                                       -- every database
EXEC plancorrector.set_setting @name = 'cpu_ratio', @value = 4, @database_name = N'Sales';            -- one database
EXEC plancorrector.set_setting @name = 'cpu_ratio', @value = NULL, @database_name = N'Sales';         -- drop the override
```

A finding's `status`:

| Status | Meaning |
|---|---|
| `recommended` | Found, not forced |
| `verifying` | Forced, not enough runs yet to judge |
| `confirmed` | Forced, and measurably cheaper. Still checked on every run |
| `reverted` | The force did not help and was undone. `note` says why |
| `released` | Someone else unforced the plan, or it left Query Store |
| `failed` | SQL Server refused to force the plan |

| Setting | Default | Meaning |
|---|---|---|
| `recent_minutes` | 60 | A plan is current if it is the last one the query used in this many minutes |
| `lookback_hours` | 72 | How far back both plans are measured |
| `min_runs` | 30 | Executions each plan needs before the two are compared |
| `cpu_ratio` | 2 | The current plan must use this many times the CPU of the better plan |
| `min_t_score` | 4 | Welch t statistic the difference must reach |
| `min_saving_ms` | 10000 | CPU milliseconds the better plan would have saved in the recent window |
| `max_error_pct` | 1 | Executions of the better plan, or of a forced plan, that may fail, in percent |
| `max_new_forces` | 3 | Plans forced per run |
| `max_active_forces` | 25 | Plans kept forced at once in a database |
| `verify_runs` | 30 | Executions after a force before it is judged |
| `verify_max_cpu_pct` | 80 | A forced plan stays if its CPU is at most this percentage of the regressed plan's |
| `cooldown_hours` | 168 | A query is left alone this long after its force was undone |
| `retention_days` | 60 | Age at which history is deleted |

## How often to run it

Every 15 minutes, the default, suits most servers. Use `-ScheduleMinutes 5` where a few minutes of a bad plan really hurt. A regression lasts until there is enough
evidence, plus the wait for the next run. A check cost up to 1.9 seconds of CPU with 10,000 queries and 200,000 runtime rows in Query Store. The
measurements are in [the article](https://karpenkodba.com/blog/automatic-plan-correction-standard-edition/#how-often-should-the-job-run).

Keep `recent_minutes` at or above both the job interval and the Query Store interval.

## SSMS 22 window

`ssms/` is an extension for SQL Server Management Studio 22. It shows the forced plans with their CPU before and after,
a chart of each query's plans over time, recommendations, runs and targets. It only reads. If the server has no PlanCorrector
installation, it links here.

**The window needs the server part too**: the scripts from [Install](#install), on every server you want to look at.

1. Close SSMS.
2. Download `PlanCorrector.Ssms.vsix` from the [latest release](https://github.com/MyKarpenko/plancorrector/releases/latest), the
   [Visual Studio Marketplace](https://marketplace.visualstudio.com/items?itemName=MyKarpenko.PlanCorrector) or the
   [SSMS Gallery](https://ssmsgallery.azurewebsites.net/extension/PlanCorrector.Ssms.5B0E6D52-91C4-4E0F-8C39-2F6B7A1D4E83).
3. Double-click it. It isn't code-signed.

Or build it from source:

```powershell
./ssms/build.ps1 -Install     # needs Visual Studio 2022 or its Build Tools. Close SSMS first
```

Then select a server in Object Explorer and choose **Tools > PlanCorrector Forced Plans**. The login needs `SELECT` on the schema
`plancorrector`, and `VIEW DATABASE STATE` in the target databases for query texts and the chart.

The "Open plan" buttons save the plan in `%TEMP%\PlanCorrector`. Plan files can contain query text and parameter values. Files older
than a day are deleted the next time you open a plan. You can empty the folder yourself at any time.

Microsoft does not officially support third-party extensions in SSMS 22, so an SSMS update may break it.

## Limits

- It compares **CPU per execution**. A query that got slower only because of waits or blocking is not a finding.
- When a plan was good for days and only recently became expensive, for example because the data grew, its average over the
  look-back rises slowly. Such cases are found late or not at all. That is on purpose: they are often not the plan's fault.
- Don't combine `enforce` with `FORCE_LAST_GOOD_PLAN` on the same database. Use `observe` there.

## Uninstall

```powershell
./Uninstall-PlanCorrector.ps1 -SqlInstance sql01 -ToolDatabase dbatools -UnforcePlans
```

Without `-UnforcePlans`, the plans it forced stay forced.

## Test

`./tests/Invoke-PlanCorrectorTests.ps1` runs 22 checks on each of six Docker containers. See [docs/TESTING.md](https://github.com/MyKarpenko/plancorrector/blob/main/docs/TESTING.md),
also for running it on your own test servers. Background and results: [the article](https://karpenkodba.com/blog/automatic-plan-correction-standard-edition/).

## Support

PlanCorrector is free and open source. If you enjoy using it, please give it a ★ on [GitHub](https://github.com/MyKarpenko/plancorrector) and a ★★★★★ rating on the [Visual Studio Marketplace](https://marketplace.visualstudio.com/items?itemName=MyKarpenko.PlanCorrector). It helps other DBAs find it. If it saves you some CPU, you can also [buy me a coffee](https://buymeacoffee.com/michael.karpenko).

Need help with SQL Server or PostgreSQL? I'm Michael Karpenko, your on-demand DBA friend. See [karpenkodba.com](https://karpenkodba.com) or [message me on LinkedIn](https://www.linkedin.com/in/mykhailokarpenko/).

## License

[MIT](https://github.com/MyKarpenko/plancorrector/blob/main/LICENSE.txt)
