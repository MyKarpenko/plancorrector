/*
    PlanCorrector - removes the job, procedures and tables of one tool database. Forced plans stay forced:
    use Uninstall-PlanCorrector.ps1 -UnforcePlans to undo them first.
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
    WHERE database_name = N'$(ToolDatabase)' AND command = N'EXEC plancorrector.run_all;';
    IF @@ROWCOUNT = 0 BREAK;
    EXEC dbo.sp_delete_job @job_id = @job_id;
END;
GO
USE [$(ToolDatabase)];
GO
DROP PROCEDURE IF EXISTS plancorrector.run_all, plancorrector.check_database, plancorrector.find_regressions,
    plancorrector.review_forces, plancorrector.evict_plans, plancorrector.set_setting, plancorrector.set_target;
DROP VIEW IF EXISTS plancorrector.effective_setting;
DROP TABLE IF EXISTS plancorrector.setting_override, plancorrector.setting, plancorrector.finding, plancorrector.run, plancorrector.target;
DROP SCHEMA IF EXISTS plancorrector;
PRINT N'PlanCorrector removed from [$(ToolDatabase)].';
GO
