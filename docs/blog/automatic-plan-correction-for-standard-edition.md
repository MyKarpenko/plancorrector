---
title: "Automatic plan correction for SQL Server Standard edition"
date: 2026-12-25
author: Michael Karpenko
tags: [sql-server, query-store, performance, dbatools, ssms]
---

# Automatic plan correction for SQL Server Standard edition

Nothing was deployed. The data barely changed. Yet one query uses more than twice the CPU it used yesterday, because the optimizer
compiled a new plan for an unlucky parameter value and every later call reuses it. Query Store still has yesterday's plan. Someone
only has to force it.

SQL Server can do that itself with `AUTOMATIC_TUNING (FORCE_LAST_GOOD_PLAN = ON)`. On Standard edition, 2019 through 2025, the
answer is:

```
Automatic Tuning is available only in the Enterprise and Developer editions of SQL Server.
```

Query Store and `sp_query_store_force_plan` do work on Standard. The missing part is the decision. **PlanSentry** is that part: a few
stored procedures, one Agent job, and a window in SSMS 22.

## When is a plan worse?

Query Store keeps, for every plan and time interval, the number of executions and the mean and standard deviation of CPU time. That
is enough for a proper comparison, because the pieces combine exactly:

```
mean     = sum(n * mean) / sum(n)
variance = sum(n * (stdev² + mean²)) / sum(n) - mean²
```

PlanSentry takes the plan each query used last and the cheapest reliable alternative, both over the last three days, and asks four
questions:

- **Is it much worse?** At least twice the CPU per run.
- **Is it certain?** Welch's t statistic must be at least 4. A query whose CPU swings wildly needs a bigger difference or more runs.
- **Is there enough data?** At least 30 runs of each plan.
- **Is it worth it?** The better plan would have saved at least 10 seconds of CPU in the last hour.

I chose CPU rather than duration on purpose. A query that waits on a lock is slow with any plan, and forcing one would not help.

## Forcing is the easy half

A forced plan that doesn't help is a new problem that nobody owns. So every check starts with the plans PlanSentry forced earlier. The
query must now use at most 80% of the CPU of the regressed plan, without more failures. If not, the force is undone and the query is
left alone for a week. A force that passed is still checked every time, because data keeps changing.

Some rules make it safe to leave running:

- A query with a forced plan is skipped, whoever forced it. People win.
- If someone undoes one of its forces, it does not force that plan again for a week.
- The row is written before the plan is forced, so there is never a force without a record.
- `observe` mode does everything except forcing.

## The test

One table has 100,000 rows with `k = 1` and 50 with `k = 2`. A procedure counts the rows for `@k`. Compiled for `k = 1` it
scans. Compiled for `k = 2` it seeks and does a lookup per row, which is terrible for the next caller with `k = 1`. A minute of the
good plan, then a minute of the bad one, 100 runs each. PlanSentry's minimum ratio was lowered to 1.5 for the test.

The same workload ran in two databases on six instances: one with PlanSentry, one with only the built-in feature.

| Instance | Regressed | Better plan | After the force | t | One check |
|---|---|---|---|---|---|
| 2019 Standard | 325.1 ms | 135.5 ms | 133.8 ms | 39.7 | 381 ms |
| 2019 Developer | 320.2 ms | 136.6 ms | 134.1 ms | 39.2 | 309 ms |
| 2022 Standard | 340.0 ms | 141.4 ms | 139.2 ms | 41.1 | 480 ms |
| 2022 Developer | 337.9 ms | 141.1 ms | 140.0 ms | 39.8 | 421 ms |
| 2025 Standard | 389.8 ms | 194.5 ms | 195.7 ms | 11.5 | 534 ms |
| 2025 Developer | 493.4 ms | 191.7 ms | 196.0 ms | 25.2 | 460 ms |

These are CPU times per run, from containers that shared one PC and ran at the same time. Compare them within a row, not
between versions. *One check* is the CPU PlanSentry itself used.

All six behaved the same: one recommendation in `observe`, one force in `enforce`, confirmed after 100 runs. The test also undoes a
bad force, checks the cooldown, and checks that plans forced by hand are left alone. That is 22 checks per instance, 132 in all, and
all passed.

### And the built-in feature?

| | Standard | Developer (Enterprise features) |
|---|---|---|
| 2019, 2022, 2025 | Refused. Nothing forced | Forced the good plan, state `Verifying` |

Where it is available, it is **faster**: it had already forced the plan when PlanSentry made its first check. It lives in the engine
and doesn't wait for a schedule.

So on Enterprise, start with the built-in feature. PlanSentry in `observe` mode can run next to it for a permanent record, since the
built-in recommendations are lost at restart. On Standard, there is no built-in option, and this fills the gap.

## See it in SSMS 22

![The PlanSentry window in SSMS 22](../images/ssms-window.png)

The extension adds **Tools > PlanSentry Forced Plans**. It shows what is forced, what each force did to CPU, and every plan of the
query over time. Both plans open in the normal plan viewer. It only reads. Microsoft doesn't officially support third-party extensions in
SSMS 22, so treat it as a convenience: everything it shows is also in `plansentry.finding`.

## Try it

```powershell
git clone https://github.com/MyKarpenko/plansentry.git
cd plansentry
./Install-PlanSentry.ps1 -SqlInstance sql01 -TargetDatabase Sales -Mode observe -CreateToolDatabase
```

Leave it in `observe` for a week and read `plansentry.finding`. If you agree with it, switch to `enforce`. It is MIT licensed.
