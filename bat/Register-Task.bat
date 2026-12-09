@echo off
rem ============================================================================
rem Register-Task.bat
rem Registers bat\FileArchiver.bat in Windows Task Scheduler using native
rem schtasks.exe (ZERO PowerShell required).
rem
rem Run from an elevated (Administrator) Command Prompt.
rem
rem USAGE:
rem   Register-Task.bat [TaskName] [HH:MM] [SYSTEM|CURRENT]
rem
rem EXAMPLES:
rem   Register-Task.bat
rem   Register-Task.bat "FileArchiver-BatchWorkflow" 02:00 SYSTEM
rem   Register-Task.bat "FileArchiver-BatchWorkflow" 03:30 CURRENT
rem ============================================================================

setlocal EnableExtensions

set "SCRIPT_DIR=%~dp0"
if "%SCRIPT_DIR:~-1%"=="\" set "SCRIPT_DIR=%SCRIPT_DIR:~0,-1%"

set "TASK_NAME=%~1"
if "%TASK_NAME%"=="" set "TASK_NAME=FileArchiver-BatchWorkflow"

set "RUN_AT=%~2"
if "%RUN_AT%"=="" set "RUN_AT=02:00"

set "RUN_MODE=%~3"
if "%RUN_MODE%"=="" set "RUN_MODE=SYSTEM"

set "ARCHIVER_BAT=%SCRIPT_DIR%\FileArchiver.bat"
set "CONFIG_INI=%SCRIPT_DIR%\config.ini"

if not exist "%ARCHIVER_BAT%" (
    echo [ERROR] Could not find "%ARCHIVER_BAT%". 1>&2
    exit /b 1
)

set "TASK_CMD=cmd.exe /c \"\"%ARCHIVER_BAT%\" /CONFIG \"%CONFIG_INI%\"\""

echo Registering Windows Scheduled Task:
echo   Task Name : %TASK_NAME%
echo   Schedule  : Daily at %RUN_AT%
echo   Account   : %RUN_MODE%
echo   Script    : %ARCHIVER_BAT%
echo   Config    : %CONFIG_INI%
echo.

if /i "%RUN_MODE%"=="SYSTEM" (
    "%SystemRoot%\System32\schtasks.exe" /Create /F ^
        /TN "%TASK_NAME%" ^
        /SC DAILY ^
        /ST %RUN_AT% ^
        /RU "SYSTEM" ^
        /RL HIGHEST ^
        /TR "%TASK_CMD%"
) else (
    "%SystemRoot%\System32\schtasks.exe" /Create /F ^
        /TN "%TASK_NAME%" ^
        /SC DAILY ^
        /ST %RUN_AT% ^
        /RL HIGHEST ^
        /TR "%TASK_CMD%"
)

if errorlevel 1 (
    echo.
    echo [ERROR] Failed to register scheduled task. Make sure you are running as Administrator. 1>&2
    exit /b 1
)

echo.
echo [OK] Scheduled task "%TASK_NAME%" registered successfully.
echo To test immediately : schtasks /Run /TN "%TASK_NAME%"
echo To check status     : schtasks /Query /TN "%TASK_NAME%" /V /FO LIST
echo To remove task      : schtasks /Delete /TN "%TASK_NAME%" /F
exit /b 0
