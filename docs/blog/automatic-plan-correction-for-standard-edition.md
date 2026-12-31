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
**PlanCorrector** is that part: a few stored procedures, one Agent job, and a window in SSMS 22.

This post breaks a query on purpose on six servers, and shows what PlanCorrector and the built-in feature each do about it.

**In short:** on all six, PlanCorrector found the regression, forced the better plan, and confirmed that CPU per run fell by 50 to 60%.
When I tricked it into forcing a wrong plan, it noticed and undid that.
The built-in feature was refused on every Standard server. On every Developer server it worked, and it was much faster: it fixed a slow query
in seconds, where the PlanCorrector job needed minutes.

## The setup

Six containers on one PC, each limited to 2.5 GB of memory. Developer edition has the engine features of Enterprise.

| | Standard | Developer |
|---|---|---|
| SQL Server 2019 (15.0.4520.7) | `localhost,14319` | `localhost,14329` |
| SQL Server 2022 (16.0.4335.5) | `localhost,14322` | `localhost,14332` |
| SQL Server 2025 (17.0.5075.4) | `localhost,14325` | `localhost,14335` |

Each server gets the same two databases, with the same table, data and workload:

- `PlanCorrectorTest`, watched by PlanCorrector
- `AutoTuneTest`, with `FORCE_LAST_GOOD_PLAN = ON` where the edition allows it, and no PlanCorrector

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

PlanCorrector takes the plan each query used last and the cheapest reliable alternative, both over the last three days, and asks:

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

The last column is PlanCorrector's own cost: about as much CPU as one or two runs of the broken query. The test databases are tiny, though. The cost on
a larger Query Store is measured below.

## Step 4: try to make it do something stupid

Finding an obvious regression is not hard. Leaving everything else alone matters more, so the test also checks this, on every server:

- **A force that fails its check is undone.** The test sets an impossible target (1% of the CPU). The force is removed, and the note says why:
  `CPU after the force is 139.20 ms per run, was 339.97 ms`.
- **It doesn't flip back and forth.** When the regression returns, the query is left alone during the cooldown, a week by default.
- **People win.** The test forces the *bad* plan by hand. PlanCorrector doesn't touch it.
- **It takes no for an answer.** When someone undoes a PlanCorrector force by hand, it is marked `released` and not repeated during the
  cooldown.
- **It leaves cleanly.** Uninstalling removes the schema, the job and the forced plan.

That is 22 checks per server, 132 in all, and all of them passed.

## Step 5: make it force the wrong plan

The biggest risk is not a missed regression but a wrong force. A plan can look cheap only because it ran with easy parameter values. So this
test sets a trap, now with PlanCorrector's default settings:

1. The seek runs 100 times for `k = 2`, with 50 rows. It costs about 0.2 ms.
2. The scan runs 150 times for `k = 1`, with 100,000 rows. It costs 100 to 140 ms, and is the right plan.

To Query Store this looks like a regression by a factor of hundreds. PlanCorrector falls for it, on every server, and forces the seek. For `k = 1`
that is the worst plan there is:

| Server | Good plan | Wrong plan looked like | Wrong plan really costs | Extra CPU until undone |
|---|---|---|---|---|
| 2019 Standard | 133.8 ms | 0.25 ms | 366.2 ms | 9.3 s |
| 2019 Developer | 131.6 ms | 0.25 ms | 360.6 ms | 9.2 s |
| 2022 Standard | 139.0 ms | 0.27 ms | 383.3 ms | 9.8 s |
| 2022 Developer | 137.3 ms | 0.22 ms | 379.5 ms | 9.7 s |
| 2025 Standard | 99.6 ms | 0.17 ms | 330.1 ms | 9.2 s |
| 2025 Developer | 99.2 ms | 0.18 ms | 326.2 ms | 9.1 s |

Then the verification does its work:

- After 20 runs there is no verdict yet. After 40, the force is undone, and the next run is back on the good plan.
- A second query runs only with `k = 2` after the force, so the force is rightly confirmed. When `k = 1` comes back, that force is undone too.
- Neither is forced again. Even without the cooldown, Query Store now knows what the seek really costs.

That is 10 checks per server, and all 60 passed.

The last column is for 40 runs, because the test ran the check right after them. In real life the check waits for the job. At one run per second and a
15-minute schedule, the same mistake could cost about 900 runs, or 3.5 minutes of CPU, before it is undone. With a 5-minute schedule, a
third of that.

## How often should the job run?

This part uses the defaults for everything: PlanCorrector's settings, a job every 15 minutes, and Query Store's 60-minute intervals. Four queries
got a bad plan at the same moment on 2022 Standard, and kept running at different rates.

| Query runs | Regressed | Good plan | Plan forced after | Force confirmed after | CPU per run then |
|---|---|---|---|---|---|
| 10 times per second | 18.4 ms | 7.4 ms | 13.8 min | 43.9 min | 6.2 ms |
| Once per second | 380.9 ms | 149.4 ms | 13.8 min | 43.9 min | 121.8 ms |
| Once per minute | 362.2 ms | 143.6 ms | 58.8 min | not measured | |
| 10 times per hour | | | not in the 59 minutes of the test | | |

- **The two busy queries** had enough evidence within minutes, and then waited for the job. The regression happened 14 minutes before the next run,
  so this is close to the worst case. On average, that wait is about half the interval.
- **The query that runs once per minute** waited for evidence, not for the job. By default, the better plan must have saved 10 seconds of CPU in the recent
  window. After 44 runs that was just short, so the job forced the plan 15 minutes later.
- **The rare query** will not be fixed with the default settings. Its saving in the recent window stays below 10 seconds of CPU, so PlanCorrector considers it not worth a
  forced plan. Lower `min_saving_ms` and `min_runs` if you disagree.
- **Confirming took longer** because the good plan had already run in the same Query Store interval, before the force. Those runs can't be told apart from the new
  ones, so PlanCorrector waits for the next interval, here the next hour. The query is on the good plan the whole time. With 15-minute intervals, this wait is
  shorter.

**15 minutes suits most servers.** Use 5 minutes where a few minutes of a bad plan really hurt, and consider `max_new_forces = 1` there, so that less
changes at once. If many plans go bad at the same moment, they wait for each other: see the comparison below. Going lower gains little for most queries, because the evidence takes time too.

### What a check costs

To see the cost on a larger Query Store, I ran 10,000 different queries, each with two plans, on 2025 Standard in a separate container with 8 GB of memory:

| Queries | Plans | Runtime rows | Query Store size | CPU of the first check | Repeated checks |
|---|---|---|---|---|---|
| 10,089 | 20,089 | 20,123 | 61 MB | 1.5 s | 0.6 s |
| 10,091 | 20,093 | 49,348 | 92 MB | 1.3 s | 0.8 s |
| 10,091 | 20,094 | 99,381 | 146 MB | 1.7 s | 1.0 s |
| 10,091 | 20,096 | 199,446 | 253 MB | 1.9 s | 1.4 s |

At 1.9 seconds per check, a 15-minute schedule uses about 3 minutes of CPU per day, or 0.2% of one core. A 5-minute schedule uses about 9 minutes, or
0.6%. Ten times the history cost only about a third more.

## And the built-in feature?

The same workload ran in `AutoTuneTest`:

| | `FORCE_LAST_GOOD_PLAN` | Result |
|---|---|---|
| 2019, 2022, 2025 Standard | refused, stays `OFF` | no recommendation, nothing forced |
| 2019, 2022, 2025 Developer | `ON` | good plan forced, state `Verifying` |

Where it is available, it is **faster**. It had already forced the plan when PlanCorrector made its first check. It lives in the engine and
doesn't wait for a schedule. How much faster, and does it make the same decisions? That needed a second test.

## Side by side: the built-in feature against the job

The same callers ran against both: the built-in feature on Developer, and the PlanCorrector job on Standard. Queries were called up to ten times per second, and I measured
the time that the caller waited. There were two rounds:

- **Fast:** 2019, 2022 and 2025, with the job every minute and 1-minute Query Store intervals.
- **Realistic:** 2022, with the job every 5 or every 15 minutes and the default 60-minute intervals. It ran for 68 minutes.

A 2022 Standard server without any correction ran next to them.

### How long a query stays slow

![Time until a slow query was fast again, per query](../images/compare-time-to-fix.jpg)

| Realistic round, 8 queries | Median | Slowest |
|---|---|---|
| Built-in | 1.6 s | 8.3 s |
| Job every 5 minutes | 4.0 min | 5.9 min |
| Job every 15 minutes | 28.3 min | 40.6 min |

The built-in feature wins clearly. The result for 15 minutes looks worse than the schedule alone explains, and there is a reason: PlanCorrector
forces at most three plans per run, and here eleven queries went bad within 13 minutes. The job had *found* each of these eight problems after
14.2 minutes at most. The rest was waiting for a turn. If many plans can go bad together on your server, for example after a statistics
update, raise `max_new_forces` or run the job more often.

### The other cases

These are the results of the realistic round:

| Case | Built-in | Job every 5 min | Job every 15 min |
|---|---|---|---|
| New plan runs into the caller's 1-second timeout | 4 calls lost | 72 calls lost | 370 calls lost |
| Somebody forced a bad plan by hand | left alone | left alone | left alone |
| Calls are slow because of blocking, not the plan | nothing forced | nothing forced | nothing forced |
| Index of the forced plan is dropped | unforced at once | unforced after 4.3 min | unforced after 4.3 min |
| Forced plan becomes the wrong one | undone after 28 min | undone after 39 min | undone after 49 min |

The dropped index was noticed at the next run of the job, which happened to come 4.3 minutes later on both servers. Without correction, the timeout case
lost 4,055 calls. The fast round gave the same decisions on all three versions, with one exception, which is the last row.

### When the forced plan becomes the wrong one

This is the case to worry about. The plan was forced correctly, and then the callers started to ask for other values, for which it is a bad plan:

![The forced plan becomes the wrong one](../images/compare-wrong-plan.jpg)

Until the force was undone, calls took about 0.6 seconds. On the server **without** correction, they took about 0.07 seconds. So for about half an hour or more,
both tools made this query about nine times slower than doing nothing.

In the fast round, PlanCorrector undid the force within 80 seconds, and the built-in feature had not done so after 7 minutes. With realistic settings it was the other
way round. PlanCorrector has to wait for the next Query Store interval, so with 60-minute intervals it can take an hour or more. If your parameter values change a lot,
use 15-minute intervals.

### The comparison found a bug

In the first fast round, PlanCorrector undid one of its 24 forces although it was correct. SQL Server had kept running the old plan from its cache after the
force. PlanCorrector measured that plan, and concluded that forcing had not helped.

Under load I could reproduce the cause in 3 of 378 forces. PlanCorrector now removes the query's old plans from the cache right after forcing, and no longer counts their
runs. With the old plans removed, it happened in 0 of 372 forces. I then repeated the fast round, and all numbers in this comparison are from the fixed version. Steps 1 to 5,
the timing and the check costs were measured before the fix. If you force plans by hand, check that the
forced plan is really the one that runs.

### Which one to use

On Enterprise, start with the built-in feature. PlanCorrector in `observe` mode can run next to it for a permanent record, since the built-in
recommendations are lost at restart. On Standard there is no built-in option, and this fills the gap.

## What it looks like in SSMS 22

To install the extension, close SSMS, download `PlanCorrector.Ssms.vsix` from the
[Visual Studio Marketplace](https://marketplace.visualstudio.com/items?itemName=MyKarpenko.PlanCorrector), the
[latest release](https://github.com/MyKarpenko/plancorrector/releases/latest) or the
[SSMS Gallery](https://ssmsgallery.azurewebsites.net/extension/PlanCorrector.Ssms.5B0E6D52-91C4-4E0F-8C39-2F6B7A1D4E83), and double-click it.
The [server part](https://github.com/MyKarpenko/plancorrector#install) is needed too: without it, the window has nothing to show. To build the
extension from source instead, run `./ssms/build.ps1 -Install`, which needs Visual Studio 2022 or its Build Tools.

It adds **Tools > PlanCorrector Forced Plans**. It reads the server selected in Object Explorer. These screenshots come from a separate
demo on the 2022 Standard container, with the same workload and 80 runs after the force, so its numbers differ slightly from the tables.

![Forced plans, with the CPU of both plans on the chart](../images/ssms-window.jpg)

The row tells the whole story: plan 14 was replaced by plan 13, and CPU per run went from 348.0 to 121.0 ms, or -65%. The chart shows each plan
over time. Orange is the regressed plan, blue the better one, which is also the one that runs after the force. The two buttons open the plans
shown in step 1.

**All findings** adds what was found but not forced. `AutoTuneTest` is in `observe` mode here, so its regression is only `recommended`:

![All findings: one confirmed, one recommended](../images/all-findings.jpg)

**Runs** lists every check with its own CPU cost. The job checks both databases every 15 minutes. `AutoTuneTest` still has its regression,
because nobody forced the plan there:

![The list of runs](../images/runs.jpg)

On a server without PlanCorrector, there is only a link to the instructions:

![The page for a server without PlanCorrector](../images/not-installed.jpg)

The window only reads. Microsoft doesn't officially support third-party extensions in SSMS 22, so treat it as a convenience: everything it
shows is also in `plancorrector.finding` and `plancorrector.run`.

## What this test does not prove

- The comparison used small queries with clear regressions, on one PC, and each result comes from a single run. Trust the pattern more than the exact seconds.
- PlanCorrector only compares CPU. A plan that is worse because it reads more or asks for too much memory is not found unless it also uses more CPU.
- One query with one clear regression is an easy case. Real workloads are noisier, which is why the first week should be in `observe`.
- The cost was measured with up to 200,000 runtime rows, and with no regressions to handle. A very busy server can hold more. Look at `cpu_ms` in
  `plancorrector.run` during the first week.
- PlanCorrector can only go back to a plan that Query Store has seen: at least 30 good runs in the last three days.
- A query that slows down gradually because its data grows is found late or not at all. That is on purpose: it is often not the plan's fault.
- It is only as good as Query Store. When a server runs short of memory, Query Store can switch to `READ_ONLY` and miss runs. It happened to my small
  containers while I was loading them hard. PlanCorrector then skips its checks and logs `Query Store is READ_ONLY` in `plancorrector.run`, but plans that
  are already forced stay forced. Put an alert on that.

## Try it

Repeat the whole test. It needs Docker, PowerShell 7, dbatools and about 16 GB of memory:

```powershell
git clone https://github.com/MyKarpenko/plancorrector.git
cd plancorrector
./tests/Invoke-PlanCorrectorTests.ps1 -KeepContainers    # steps 1 to 4
./tests/Test-WrongForce.ps1                              # step 5
```

The side-by-side comparison has its own containers. The fast round needs about 18 GB of memory for Docker:

```powershell
docker compose -f docker/compose-compare.yml --profile versions up -d --wait
./tests/Compare-WithNative.ps1 -Suite Versions
```

Or install it on a server, recommendations only:

```powershell
./Install-PlanCorrector.ps1 -SqlInstance sql01 -TargetDatabase Sales -Mode observe -CreateToolDatabase
```

Read `plancorrector.finding` for a week. If you agree with it, switch to `enforce`. It is MIT licensed.
