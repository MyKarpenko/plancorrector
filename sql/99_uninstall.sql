/*
    PlanSentry - removes the job, procedures and tables of one tool database. Forced plans stay forced:
    use Uninstall-PlanSentry.ps1 -UnforcePlans to undo them first.
    SQLCMD variable: ToolDatabase.
    SPDX-License-Identifier: MIT
*/
USE msdb;
GO
SET NOCOUNT ON;
DECLARE @job_id uniqueidentifier;
WHILE 1 = 1
BEGIN
    SELECT TOP (1) @job_id = job_id FROM dbo.sysjobsteps
    WHERE database_name = N'$(ToolDatabase)' AND command = N'EXEC plansentry.run_all;';
    IF @@ROWCOUNT = 0 BREAK;
    EXEC dbo.sp_delete_job @job_id = @job_id;
END;
GO
USE [$(ToolDatabase)];
GO
DROP PROCEDURE IF EXISTS plansentry.run_all, plansentry.check_database, plansentry.find_regressions,
    plansentry.review_forces, plansentry.evict_plans, plansentry.set_setting, plansentry.set_target;
DROP VIEW IF EXISTS plansentry.effective_setting;
DROP TABLE IF EXISTS plansentry.setting_override, plansentry.setting, plansentry.finding, plansentry.run, plansentry.target;
DROP SCHEMA IF EXISTS plansentry;
PRINT N'PlanSentry removed from [$(ToolDatabase)].';
GO
