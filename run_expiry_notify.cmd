@echo off
rem ALEN key 到期提醒 · 每日兜底（QQ 必发；额度条没开时追加手机微信/App + 短信）
rem 由 Windows 计划任务 ALEN-KeyExpiry-Notify 每天 09:05 调用；脚本自己写 expiry-notify.log
"C:\Users\Administrator\AppData\Local\Programs\Python\Python311\python.exe" "%~dp0expiry_notify.py" --send --sms
