# SMB Reporting
Place the script in C:\Scripts and create a scheduled task like example

powershell.exe Get-DailyHomeFolderUsage.ps1 -InputDirectory 'D:\SMB' -OutputDirectory 'D:\SMB\Daily' -HomeFolderPath 'F:\Data02\HomeFolders'

This will generate CSV file create a seperate sheduled task later at night for example and set the other powershell script this will generate statistics based on the CSV files that are generated at that day.
