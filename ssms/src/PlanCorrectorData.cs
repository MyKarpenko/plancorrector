using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq;

namespace PlanCorrector.Ssms
{
    public sealed class ServerSource
    {
        public ServerSource(string name, Func<IDbConnection> connect) { Name = name; Connect = connect; }
        public string Name { get; }
        public Func<IDbConnection> Connect { get; }
    }

    public sealed class Finding
    {
        public long Id { get; set; }
        public string Database { get; set; }
        public long QueryId { get; set; }
        public long RegressedPlan { get; set; }
        public long BetterPlan { get; set; }
        public string Status { get; set; }
        public long RegressedRuns { get; set; }
        public double RegressedCpu { get; set; }
        public double BetterCpu { get; set; }
        public double SavingMs { get; set; }
        public DateTime FirstSeen { get; set; }
        public DateTime LastSeen { get; set; }
        public DateTime? ForcedAt { get; set; }
        public long? AfterRuns { get; set; }
        public double? AfterCpu { get; set; }
        public string Note { get; set; }
        public string ObjectName { get; set; }
        public string QueryText { get; set; }

        public bool IsForced => Status == "verifying" || Status == "confirmed";
        public bool IsRecommended => Status == "recommended";
        /// <summary>CPU per run after the force, relative to the regressed plan: -0.6 is 60% less.</summary>
        public double? Change => AfterCpu.HasValue && RegressedCpu > 0 ? AfterCpu / RegressedCpu - 1 : null;
        public string Plans => $"{RegressedPlan} → {BetterPlan}";
        public string Query => (string.IsNullOrEmpty(ObjectName) ? "" : ObjectName + ": ")
            + string.Join(" ", (QueryText ?? "(no longer in Query Store)").Split((char[])null, StringSplitOptions.RemoveEmptyEntries));
    }

    public sealed class RunRow
    {
        public DateTime Started { get; set; }
        public string Database { get; set; }
        public string Mode { get; set; }
        public string Outcome { get; set; }
        public int Regressions { get; set; }
        public int Forced { get; set; }
        public int Reverted { get; set; }
        public int? CpuMs { get; set; }
        public string Message { get; set; }
    }

    public sealed class TargetRow
    {
        public string Database { get; set; }
        public string Mode { get; set; }
        public DateTime? LastRun { get; set; }
        public string LastOutcome { get; set; }
        public int ForcedNow { get; set; }
    }

    public sealed class CpuPoint
    {
        public DateTime Time { get; set; }
        public long PlanId { get; set; }
        public double CpuMs { get; set; }
        public long Runs { get; set; }
    }

    public sealed class Snapshot
    {
        public IReadOnlyList<string> ToolDatabases { get; set; }
        public string ToolDatabase { get; set; }
        public List<Finding> Findings { get; } = new List<Finding>();
        public List<RunRow> Runs { get; } = new List<RunRow>();
        public List<TargetRow> Targets { get; } = new List<TargetRow>();
        public bool Installed => ToolDatabase != null;
    }

    /// <summary>Everything the window reads. It only ever runs SELECT statements.</summary>
    public static class PlanCorrectorData
    {
        public static Snapshot Load(ServerSource server, string toolDatabase)
        {
            using (var c = server.Connect())
            {
                if (c.State != ConnectionState.Open) c.Open();
                var snapshot = new Snapshot
                {
                    ToolDatabases = Read(c, @"SELECT name FROM sys.databases
                        WHERE state = 0 AND HAS_DBACCESS(name) = 1 AND OBJECT_ID(QUOTENAME(name) + N'.plancorrector.finding', N'U') IS NOT NULL
                        ORDER BY name;", r => r.GetString(0))
                };
                if (snapshot.ToolDatabases.Count == 0) return snapshot;
                snapshot.ToolDatabase = snapshot.ToolDatabases.Contains(toolDatabase) ? toolDatabase : snapshot.ToolDatabases[0];
                var tool = Quote(snapshot.ToolDatabase);

                snapshot.Findings.AddRange(Read(c, $@"SELECT TOP (500) finding_id, database_name, query_id, regressed_plan, better_plan, status,
                        regressed_runs, regressed_cpu_ms, better_cpu_ms, saving_ms, first_seen_at, last_seen_at, forced_at, after_runs, after_cpu_ms, note
                    FROM {tool}.plancorrector.finding
                    ORDER BY CASE WHEN status IN ('verifying', 'confirmed') THEN 0 WHEN status = 'recommended' THEN 1 ELSE 2 END,
                             last_seen_at DESC, finding_id DESC;",
                    r => new Finding
                    {
                        Id = r.GetInt64(0), Database = r.GetString(1), QueryId = r.GetInt64(2), RegressedPlan = r.GetInt64(3), BetterPlan = r.GetInt64(4),
                        Status = r.GetString(5), RegressedRuns = r.GetInt64(6), RegressedCpu = r.GetDouble(7), BetterCpu = r.GetDouble(8),
                        SavingMs = r.GetDouble(9), FirstSeen = Local(r, 10).Value, LastSeen = Local(r, 11).Value, ForcedAt = Local(r, 12),
                        AfterRuns = r.IsDBNull(13) ? (long?)null : r.GetInt64(13), AfterCpu = r.IsDBNull(14) ? (double?)null : r.GetDouble(14),
                        Note = r.IsDBNull(15) ? null : r.GetString(15)
                    }));

                snapshot.Runs.AddRange(Read(c, $@"SELECT TOP (200) started_at, database_name, mode, outcome, regressions, forced, reverted, cpu_ms, message
                    FROM {tool}.plancorrector.run ORDER BY run_id DESC;",
                    r => new RunRow
                    {
                        Started = Local(r, 0).Value, Database = r.GetString(1), Mode = r.GetString(2), Outcome = r.GetString(3), Regressions = r.GetInt32(4),
                        Forced = r.GetInt32(5), Reverted = r.GetInt32(6), CpuMs = r.IsDBNull(7) ? (int?)null : r.GetInt32(7), Message = r.IsDBNull(8) ? null : r.GetString(8)
                    }));

                snapshot.Targets.AddRange(Read(c, $@"SELECT t.database_name, t.mode, l.started_at, l.outcome,
                        (SELECT COUNT(*) FROM {tool}.plancorrector.finding AS f WHERE f.database_name = t.database_name AND f.status IN ('verifying', 'confirmed'))
                    FROM {tool}.plancorrector.target AS t
                    OUTER APPLY (SELECT TOP (1) started_at, outcome FROM {tool}.plancorrector.run AS r WHERE r.database_name = t.database_name ORDER BY run_id DESC) AS l
                    ORDER BY t.database_name;",
                    r => new TargetRow
                    {
                        Database = r.GetString(0), Mode = r.GetString(1), LastRun = Local(r, 2), LastOutcome = r.IsDBNull(3) ? null : r.GetString(3), ForcedNow = r.GetInt32(4)
                    }));

                foreach (var group in snapshot.Findings.GroupBy(f => f.Database)) AddQueryText(c, group.Key, group.ToList());
                return snapshot;
            }
        }

        static void AddQueryText(IDbConnection c, string database, List<Finding> findings)
        {
            var ids = string.Join(",", findings.Select(f => f.QueryId.ToString(CultureInfo.InvariantCulture)).Distinct());
            try
            {
                var rows = Read(c, InDatabase(database, $@"SELECT q.query_id, LEFT(t.query_sql_text, 4000),
                        OBJECT_SCHEMA_NAME(q.object_id) + N'.' + OBJECT_NAME(q.object_id)
                    FROM sys.query_store_query AS q JOIN sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id
                    WHERE q.query_id IN ({ids});"),
                    r => new { Id = r.GetInt64(0), Text = r.GetString(1), Name = r.IsDBNull(2) ? null : r.GetString(2) }).ToDictionary(r => r.Id);
                foreach (var f in findings)
                    if (rows.TryGetValue(f.QueryId, out var row)) { f.QueryText = row.Text; f.ObjectName = row.Name; }
            }
            catch (System.Data.Common.DbException e)
            {
                // One unreadable database (dropped, offline, no permission) must not hide the rest.
                foreach (var f in findings) f.QueryText = "(cannot read Query Store: " + e.Message + ")";
            }
        }

        /// <summary>Average CPU per run of every plan of the query, for each Query Store interval of the last days.</summary>
        public static List<CpuPoint> LoadHistory(ServerSource server, Finding f)
        {
            using (var c = server.Connect())
            {
                if (c.State != ConnectionState.Open) c.Open();
                return Read(c, InDatabase(f.Database, $@"SELECT i.start_time, p.plan_id,
                        SUM(rs.avg_cpu_time * rs.count_executions) / SUM(rs.count_executions) / 1000, SUM(rs.count_executions)
                    FROM sys.query_store_plan AS p
                    JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id
                    JOIN sys.query_store_runtime_stats_interval AS i ON i.runtime_stats_interval_id = rs.runtime_stats_interval_id
                    WHERE p.query_id = {f.QueryId.ToString(CultureInfo.InvariantCulture)} AND i.start_time >= DATEADD(DAY, -7, SYSUTCDATETIME())
                    GROUP BY i.start_time, p.plan_id ORDER BY i.start_time, p.plan_id;"),
                    r => new CpuPoint
                    {
                        Time = ((DateTimeOffset)r.GetValue(0)).LocalDateTime, PlanId = r.GetInt64(1), CpuMs = Convert.ToDouble(r.GetValue(2)), Runs = r.GetInt64(3)
                    });
            }
        }

        public static string LoadPlanXml(ServerSource server, string database, long planId)
        {
            using (var c = server.Connect())
            {
                if (c.State != ConnectionState.Open) c.Open();
                return Read(c, InDatabase(database, $"SELECT query_plan FROM sys.query_store_plan WHERE plan_id = {planId.ToString(CultureInfo.InvariantCulture)};"),
                    r => r.IsDBNull(0) ? null : r.GetString(0)).FirstOrDefault();
            }
        }

        static string Quote(string name) => "[" + name.Replace("]", "]]") + "]";
        static string InDatabase(string database, string sql) => $"EXEC {Quote(database)}.sys.sp_executesql N'{sql.Replace("'", "''")}';";

        /// <summary>PlanCorrector stores UTC.</summary>
        static DateTime? Local(IDataRecord r, int i) => r.IsDBNull(i) ? (DateTime?)null : DateTime.SpecifyKind(r.GetDateTime(i), DateTimeKind.Utc).ToLocalTime();

        static List<T> Read<T>(IDbConnection connection, string sql, Func<IDataReader, T> map)
        {
            using (var command = connection.CreateCommand())
            {
                command.CommandText = "SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED; " + sql;
                command.CommandTimeout = 60;
                var rows = new List<T>();
                using (var reader = command.ExecuteReader())
                    while (reader.Read()) rows.Add(map(reader));
                return rows;
            }
        }
    }
}
