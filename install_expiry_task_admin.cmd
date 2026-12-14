@echo off
rem 右键「以管理员身份运行」安装每日兜底计划任务（当前会话非提升，schtasks 被拒绝访问）
schtasks /create /tn "ALEN-KeyExpiry-Notify" /tr "\"D:\Backup\Documents\deepseek-harness\TokenMeter\run_expiry_notify.cmd\"" /sc daily /st 09:05 /f
echo.
schtasks /query /tn "ALEN-KeyExpiry-Notify" /fo LIST /v | findstr /C:"TaskName" /C:"Status" /C:"Next Run Time" /C:"Task To Run"
pause
