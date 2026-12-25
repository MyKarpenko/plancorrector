# Copy to plansentry.config.psd1, then:  ./Install-PlanSentry.ps1 -ConfigPath ./plansentry.config.psd1
# Command-line parameters win over this file.
@{
    SqlInstance        = @('localhost')
    ToolDatabase       = 'dbatools'      # holds the plansentry schema
    CreateToolDatabase = $true           # create it when missing
    Mode               = 'observe'       # default for targets: off | observe | enforce
    JobName            = 'PlanSentry'
    ScheduleMinutes    = 15
    JobOwner           = ''              # empty: the login that runs the installer

    # Overrides for every target below. Names and defaults: plansentry.setting
    Settings           = @{
        # cpu_ratio     = 2
        # min_saving_ms = 10000
    }

    # User databases to look after. Each can have its own Mode and Settings.
    Targets            = @(
        @{ Database = 'Sales' }
        @{ Database = 'Billing'; Mode = 'enforce'; Settings = @{ max_new_forces = 1 } }
    )
}
