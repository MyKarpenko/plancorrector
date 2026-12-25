---
title: "Automatic plan correction for SQL Server Standard edition: a test on six servers"
date: 2026-12-25
author: Michael Karpenko
tags: [sql-server, query-store, performance, dbatools, ssms]
---

# Automatic plan correction for SQL Server Standard edition: a test on six servers

Nothing was deployed. The data barely changed. Yet one query uses more than twice the CPU it used yesterday, because the optimizer
compiled a new plan for an unlucky parameter value and every later call reuses it. Query Store still has yesterday's plan. Someone
only has to force it.

SQL Server can do that itself with `AUTOMATIC_TUNING (FORCE_LAST_GOOD_PLAN = ON)`. On Standard edition, from 2019 through 2025, the
answer is:

```
Automatic Tuning is available only in the Enterprise and Developer editions of SQL Server.
```

Query Store and `sp_query_store_force_plan` do work on Standard. The missing part is the decision: which plan, when, and did it help?
**PlanSentry** is that part: a few stored procedures, one Agent job, and a window in SSMS 22.

This post breaks a query on purpose on six servers, and shows what PlanSentry and the built-in feature each do about it.

**In short:** on all six, PlanSentry found the regression, forced the better plan, and confirmed that CPU per run fell by 50 to 60%.
The built-in feature was refused on every Standard server. On every Developer server it worked, and it was faster than PlanSentry.

## The setup

Six containers on one PC, each limited to 2.5 GB of memory. Developer edition has the engine features of Enterprise.

| | Standard | Developer |
|---|---|---|
| SQL Server 2019 (15.0.4520.7) | `localhost,14319` | `localhost,14329` |
| SQL Server 2022 (16.0.4335.5) | `localhost,14322` | `localhost,14332` |
| SQL Server 2025 (17.0.5075.4) | `localhost,14325` | `localhost,14335` |

Each server gets the same two databases, with the same table, data and workload:

- `PlanSentryTest`, watched by PlanSentry
- `AutoTuneTest`, with `FORCE_LAST_GOOD_PLAN = ON` where the edition allows it, and no PlanSentry

Query Store uses one-minute intervals, so that a test takes minutes rather than hours.

## Step 1: break a query

The table is skewed: 100,000 rows have `k = 1`, and 50 have `k = 2`.

```sql
CREATE TABLE dbo.t (id int IDENTITY PRIMARY KEY, k int NOT NULL, pad char(200) NOT NULL DEFAULT ('x'));
INSERT dbo.t (k) SELECT TOP (100000) 1 FROM sys.all_columns a CROSS JOIN sys.all_columns b;
INSERT dbo.t (k) SELECT TOP (50) 2 FROM sys.all_columns;
CREATE INDEX IX_t_k ON dbo.t (k);
GO
CREATE PROCEDURE dbo.probe @k int AS SELECT COUNT(*), MAX(pad) FROM dbo.t WHERE k = @k;
```

**The good minute.** The procedure is compiled for `k = 1` and runs 100 times. It scans the table, which is right for 100,000 rows:

![The better plan: a clustered index scan](../images/better-plan.jpg)

**The bad minute.** The procedure is recompiled, and this time `k = 2` happens to come first. For 50 rows, a seek with lookups is the
right plan. The next 100 calls with `k = 1` reuse it, and each does 100,000 lookups:

```sql
EXEC sp_recompile N'dbo.probe';
EXEC dbo.probe @k = 2;      -- the unlucky first caller
EXEC dbo.probe @k = 1;      -- x 100
```

![The regressed plan: an index seek and a key lookup per row](../images/regressed-plan.jpg)

This is ordinary parameter sniffing. SQL Server 2022 and later can avoid this exact case with Parameter Sensitive Plan optimization, so the
test turns that off to get the same regression on every version.

## Step 2: detect it

Query Store keeps, for every plan and interval, the number of executions and the mean and standard deviation of CPU time. That is enough
for a proper comparison, because the pieces combine exactly:

```
mean     = sum(n * mean) / sum(n)
variance = sum(n * (stdev² + mean²)) / sum(n) - mean²
```

PlanSentry takes the plan each query used last and the cheapest reliable alternative, both over the last three days, and asks:

| Question | Default | In this test |
|---|---|---|
| Is it much worse? | at least 2 times the CPU per run | 1.5 times |
| Is it certain? | Welch's t of at least 4 | the same |
| Is there enough data? | 30 runs of each plan | the same |
| Is it worth it? | 10 seconds of CPU saved in the last 60 minutes | 1 second in 10 minutes |

I chose CPU rather than duration on purpose. A query that waits on a lock is slow with any plan, and forcing one would not help.

In `observe` mode it only writes down what it would do. On every server, two checks in a row left exactly one recommendation, and nothing was
forced:

| Server | Regressed plan | Better plan | Ratio | t | CPU it would have saved |
|---|---|---|---|---|---|
| 2019 Standard | 325.1 ms | 135.5 ms | 2.4 | 39.7 | 19.2 s |
| 2019 Developer | 320.2 ms | 136.6 ms | 2.3 | 39.2 | 18.5 s |
| 2022 Standard | 340.0 ms | 141.4 ms | 2.4 | 41.1 | 20.1 s |
| 2022 Developer | 337.9 ms | 141.1 ms | 2.4 | 39.8 | 19.9 s |
| 2025 Standard | 389.8 ms | 194.5 ms | 2.0 | 11.5 | 19.7 s |
| 2025 Developer | 493.4 ms | 191.7 ms | 2.6 | 25.2 | 30.5 s |

These are CPU times per run. The containers shared one PC and ran at the same time, so compare them within a row, not between versions. The
lower t values on 2025 mean noisier measurements, still far above the limit of 4.

With the default ratio of 2, 2025 Standard would have been a very close call at 2.004. That is what the ratio is for: it decides how
bad a plan must be before anyone touches it.

## Step 3: force it, then check that it helped

Forcing is the easy half. A forced plan that doesn't help is a new problem that nobody owns. So a force starts as `verifying`, and after
at least 30 more runs it is judged: the query must now use at most 80% of the CPU of the regressed plan, without more failures.

After 100 more runs on each server:

| Server | Before | After the force | Change | Verdict | CPU used by one check |
|---|---|---|---|---|---|
| 2019 Standard | 325.1 ms | 133.8 ms | -59% | confirmed | 381 ms |
| 2019 Developer | 320.2 ms | 134.1 ms | -58% | confirmed | 309 ms |
| 2022 Standard | 340.0 ms | 139.2 ms | -59% | confirmed | 480 ms |
| 2022 Developer | 337.9 ms | 140.0 ms | -59% | confirmed | 421 ms |
| 2025 Standard | 389.8 ms | 195.7 ms | -50% | confirmed | 534 ms |
| 2025 Developer | 493.4 ms | 196.0 ms | -60% | confirmed | 460 ms |

The last column is PlanSentry's own cost: about as much CPU as one or two runs of the broken query. The test databases are tiny, though. A
busy Query Store with thousands of queries will cost more, and `plansentry.run` records the figure for every check.

## Step 4: try to make it do something stupid

Finding an obvious regression is not hard. Leaving everything else alone matters more, so the test also checks this, on every server:

- **A force that fails its check is undone.** The test sets an impossible target (1% of the CPU). The force is removed, and the note says why:
  `CPU after the force is 139.20 ms per run, was 339.97 ms`.
- **It doesn't flip back and forth.** When the regression returns, the query is left alone during the cooldown, a week by default.
- **People win.** The test forces the *bad* plan by hand. PlanSentry doesn't touch it.
- **It takes no for an answer.** When someone undoes a PlanSentry force by hand, it is marked `released` and not repeated during the
  cooldown.
- **It leaves cleanly.** Uninstalling removes the schema, the job and the forced plan.

That is 22 checks per server, 132 in all, and all of them passed.

## And the built-in feature?

The same workload ran in `AutoTuneTest`:

| | `FORCE_LAST_GOOD_PLAN` | Result |
|---|---|---|
| 2019, 2022, 2025 Standard | refused, stays `OFF` | no recommendation, nothing forced |
| 2019, 2022, 2025 Developer | `ON` | good plan forced, state `Verifying` |

Where it is available, it is **faster**. It had already forced the plan when PlanSentry made its first check. It lives in the engine and
doesn't wait for a schedule, while PlanSentry runs every 15 minutes by default.

So on Enterprise, start with the built-in feature. PlanSentry in `observe` mode can run next to it for a permanent record, since the built-in
recommendations are lost at restart. On Standard there is no built-in option, and this fills the gap.

## What it looks like in SSMS 22

The extension adds **Tools > PlanSentry Forced Plans**. It reads the server selected in Object Explorer. These screenshots come from a separate
demo on the 2022 Standard container, with the same workload and 80 runs after the force, so its numbers differ slightly from the tables.

![Forced plans in SSMS 22, with the regressed plan's CPU shown on the chart](../images/ssms-window.jpg)

The row tells the whole story: plan 14 was replaced by plan 13, and CPU per run went from 336.3 to 123.5 ms, or -63%. The chart shows each plan
over time. Orange is the regressed plan, blue the better one, which is also the one that runs after the force. The two buttons open the plans
shown in step 1.

**All findings** adds what was found but not forced. `AutoTuneTest` is in `observe` mode here, so its regression is only `recommended`:

![All findings: one confirmed, one recommended](../images/all-findings.jpg)

**Runs** lists every check with its own CPU cost. The job checks both databases every 15 minutes. `AutoTuneTest` still has its regression,
because nobody forced the plan there:

![The list of runs](../images/runs.jpg)

On a server without PlanSentry, there is only a link to the instructions:

![The page for a server without PlanSentry](../images/not-installed.jpg)

The window only reads. Microsoft doesn't officially support third-party extensions in SSMS 22, so treat it as a convenience: everything it
shows is also in `plansentry.finding` and `plansentry.run`.

## What this test does not prove

- One query with one clear regression is an easy case. Real workloads are noisier, which is why the first week should be in `observe`.
- All of this ran in small containers for a few minutes. I have not measured the cost on a large, busy Query Store.
- A query that slows down gradually because its data grows is found late or not at all. That is on purpose: it is often not the plan's fault.

## Try it

Repeat the whole test. It needs Docker, PowerShell 7, dbatools and about 16 GB of memory:

```powershell
git clone https://github.com/MyKarpenko/plansentry.git
cd plansentry
./tests/Invoke-PlanSentryTests.ps1
```

Or install it on a server, recommendations only:

```powershell
./Install-PlanSentry.ps1 -SqlInstance sql01 -TargetDatabase Sales -Mode observe -CreateToolDatabase
```

Read `plansentry.finding` for a week. If you agree with it, switch to `enforce`. It is MIT licensed.
