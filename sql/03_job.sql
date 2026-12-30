/*
    PlanCorrector - one SQL Agent job that checks every target.
    SQLCMD variables: ToolDatabase, JobName, ScheduleMinutes, JobOwner (empty: the current login).
    Safe to run again: the job is updated in place, and stays disabled if it was disabled.
    SPDX-License-Identifier: MIT
*/
USE msdb;
GO
SET NOCOUNT ON;
DECLARE @tool sysname = N'$(ToolDatabase)', @job sysname = N'$(JobName)', @every int = $(ScheduleMinutes),
        @owner sysname = COALESCE(NULLIF(N'$(JobOwner)', N''), SUSER_SNAME()),
        @command nvarchar(200) = N'EXEC plancorrector.run_all;', @job_id uniqueidentifier, @schedule_id int;

IF @every NOT BETWEEN 1 AND 1440 THROW 50010, N'ScheduleMinutes must be between 1 and 1440.', 1;

SELECT @job_id = job_id FROM dbo.sysjobs WHERE name = @job;
IF @job_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dbo.sysjobsteps
    WHERE job_id = @job_id AND database_name = @tool AND command = @command)
    THROW 50011, N'A different job already has this name. Pass another JobName.', 1;

BEGIN TRANSACTION;
IF @job_id IS NULL
BEGIN
    EXEC dbo.sp_add_job @job_name = @job, @owner_login_name = @owner, @job_id = @job_id OUTPUT,
         @description = N'PlanCorrector: finds plan regressions in Query Store and corrects them.';
    EXEC dbo.sp_add_jobstep @job_id = @job_id, @step_name = N'Check all targets', @subsystem = N'TSQL',
         @database_name = @tool, @command = @command;
    EXEC dbo.sp_add_jobserver @job_id = @job_id;
END
ELSE EXEC dbo.sp_update_job @job_id = @job_id, @owner_login_name = @owner;

SELECT @schedule_id = MIN(js.schedule_id)
FROM dbo.sysjobschedules AS js JOIN dbo.sysschedules AS s ON s.schedule_id = js.schedule_id
WHERE js.job_id = @job_id AND s.name = @job;

/* Minutes repeat within a day (subday type 4). Once a day is written as "at a given time" (type 1). */
DECLARE @subday int = CASE WHEN @every = 1440 THEN 1 ELSE 4 END, @interval int = CASE WHEN @every = 1440 THEN 0 ELSE @every END;
IF @schedule_id IS NULL
    EXEC dbo.sp_add_jobschedule @job_id = @job_id, @name = @job, @freq_type = 4, @freq_interval = 1,
         @freq_subday_type = @subday, @freq_subday_interval = @interval;
ELSE
    EXEC dbo.sp_update_schedule @schedule_id = @schedule_id, @freq_type = 4, @freq_interval = 1,
         @freq_subday_type = @subday, @freq_subday_interval = @interval;
COMMIT;
PRINT CONCAT(N'Job ', @job, N' runs every ', @every, N' minutes.');
GO
