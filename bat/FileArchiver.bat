@echo off
rem ============================================================================
rem FileArchiver.bat
rem Production-ready pure Windows 11 Batch (.bat) two-stage file archival,
rem optional ZIP compression, and retention cleanup workflow.
rem
rem STRICT ZERO-POWERSHELL IMPLEMENTATION:
rem   Uses only native cmd.exe and Windows 11 System32 utilities:
rem   tar.exe (bsdtar/libarchive), robocopy.exe, findstr.exe, reg.exe.
rem
rem STAGE 1 (Archive / Optional Zip & Remove Source):
rem   - Scans SOURCE_FOLDERS via robocopy /L /MINAGE (low memory, thousands of
rem     files, skips junctions /XJ and protected folders /XD).
rem   - Matches NAME_PATTERN in Wildcard or Regex (findstr /R /I) mode.
rem   - Enforces MAX_FILES_TO_DELETE_PER_RUN safety cap (0 = unlimited).
rem   - Detects locked / in-use files cleanly (SKIPPED_LOCKED) without halting.
rem   - ENABLE_ZIP=true : Compresses via tar.exe --format zip into a .tmp file,
rem     runs Verification Gate (non-zero size + full tar.exe -xOf CRC32 stream
rem     check), promotes .tmp to .zip, and ONLY then deletes source file(s).
rem   - ENABLE_ZIP=false: Copies to ARCHIVE_FOLDER (never overwrites collisions),
rem     verifies destination existence & exact byte size, then deletes source.
rem
rem STAGE 2 (Purge Expired Archives, Empty Subfolders & Expired Logs):
rem   - Deletes expired archived files/.zip archives in ARCHIVE_FOLDER older
rem     than DAYS_BEFORE_DELETE (honoring remaining deletion cap).
rem   - Optionally removes empty subdirectories in ARCHIVE_FOLDER and
rem     SOURCE_FOLDERS (never deleting root folders).
rem   - Purges FileArchiver_*.log files in LOGS_FOLDER older than
rem     LOG_RETENTION_DAYS (never deleting the active run log).
rem
rem USAGE:
rem   FileArchiver.bat [/WHATIF] [/VERBOSE] [/CONFIG "C:\path\to\config.ini"]
rem
rem EXIT CODES:
rem   0 - Completed successfully (no errors)
rem   1 - Completed with one or more non-fatal file/directory errors
rem   2 - Skipped execution because another instance holds FileArchiver.lock
rem   3 - Fatal configuration or initialization error
rem ============================================================================

setlocal EnableExtensions DisableDelayedExpansion

rem ----------------------------------------------------------------------------
rem FALLBACK CONFIGURATION DEFAULTS
rem Overridden by values found in config.ini (same directory or /CONFIG path).
rem ----------------------------------------------------------------------------
set "CFG_SOURCE_FOLDERS=C:\Data\Incoming"
set "CFG_ARCHIVE_FOLDER=C:\Data\Archive"
set "CFG_LOGS_FOLDER=C:\Data\Logs\FileArchiver"
set "CFG_INCLUDE_SUBFOLDERS=true"
set "CFG_NAME_FILTER_MODE=Wildcard"
set "CFG_NAME_PATTERN=*_report*.csv"
set "CFG_DAYS_BEFORE_ARCHIVE=30"
set "CFG_ENABLE_ZIP=true"
set "CFG_ARCHIVE_MODE=IndividualZip"
set "CFG_PRESERVE_FOLDER_STRUCTURE=true"
set "CFG_DAYS_BEFORE_DELETE=90"
set "CFG_LOG_RETENTION_DAYS=180"
set "CFG_MAX_FILES_TO_DELETE_PER_RUN=1000"
set "CFG_CLEAN_EMPTY_ARCHIVE_SUBFOLDERS=true"
set "CFG_CLEAN_EMPTY_SOURCE_SUBFOLDERS=false"

rem ----------------------------------------------------------------------------
rem INITIALIZE RUNTIME FLAGS & PATHS
rem ----------------------------------------------------------------------------
set "SCRIPT_DIR=%~dp0"
if "%SCRIPT_DIR:~-1%"=="\" set "SCRIPT_DIR=%SCRIPT_DIR:~0,-1%"
set "CONFIG_PATH=%SCRIPT_DIR%\config.ini"
set "WHATIF=0"
set "VERBOSE=0"
set "EXIT_CODE=0"

rem Native Windows 11 tool paths
set "TAR_EXE=%SystemRoot%\System32\tar.exe"
set "ROBO_EXE=%SystemRoot%\System32\robocopy.exe"
set "FINDSTR_EXE=%SystemRoot%\System32\findstr.exe"
set "SORT_EXE=%SystemRoot%\System32\sort.exe"

rem Parse command-line arguments: /WHATIF, /VERBOSE, /CONFIG <path>
:ParseArgs
if "%~1"=="" goto :AfterParseArgs
if /i "%~1"=="/WHATIF" (
    set "WHATIF=1"
    shift
    goto :ParseArgs
)
if /i "%~1"=="-WhatIf" (
    set "WHATIF=1"
    shift
    goto :ParseArgs
)
if /i "%~1"=="/VERBOSE" (
    set "VERBOSE=1"
    shift
    goto :ParseArgs
)
if /i "%~1"=="-Verbose" (
    set "VERBOSE=1"
    shift
    goto :ParseArgs
)
if /i "%~1"=="/CONFIG" (
    if "%~2"=="" (
        echo [FATAL] /CONFIG requires a file path argument. 1>&2
        exit /b 3
    )
    set "CONFIG_PATH=%~2"
    shift
    shift
    goto :ParseArgs
)
if /i "%~1"=="/?" goto :ShowHelp
if /i "%~1"=="-h" goto :ShowHelp
if /i "%~1"=="--help" goto :ShowHelp
echo [FATAL] Unknown argument: "%~1". Use /? for usage. 1>&2
exit /b 3

:ShowHelp
echo Usage: %~nx0 [/WHATIF] [/VERBOSE] [/CONFIG "path\to\config.ini"]
echo   /WHATIF   Dry-run mode: preview all actions without moving, zipping, or deleting files.
echo   /VERBOSE  Print detailed per-file log lines to the console in addition to the log file.
echo   /CONFIG   Path to external INI config file (default: "%SCRIPT_DIR%\config.ini").
exit /b 0

:AfterParseArgs

rem ----------------------------------------------------------------------------
rem 1. LOAD & VALIDATE CONFIGURATION
rem ----------------------------------------------------------------------------
set "CONFIG_SOURCE=Embedded Defaults"
if exist "%CONFIG_PATH%" (
    set "CONFIG_SOURCE=%CONFIG_PATH%"
    call :LoadConfig "%CONFIG_PATH%"
    if errorlevel 1 exit /b 3
) else (
    echo [WARNING] Configuration file "%CONFIG_PATH%" not found. Using embedded defaults.
)

call :ValidateConfig
if errorlevel 1 exit /b 3

rem Normalize folder paths (strip trailing backslash unless drive root)
call :NormalizePath CFG_ARCHIVE_FOLDER "%CFG_ARCHIVE_FOLDER%"
call :NormalizePath CFG_LOGS_FOLDER "%CFG_LOGS_FOLDER%"

rem Verify required System32 tools
if not exist "%ROBO_EXE%" (
    echo [FATAL] Required Windows utility not found: "%ROBO_EXE%". 1>&2
    exit /b 3
)
if not exist "%SORT_EXE%" (
    echo [FATAL] Required Windows utility not found: "%SORT_EXE%". 1>&2
    exit /b 3
)
if /i "%CFG_ENABLE_ZIP%"=="true" (
    if not exist "%TAR_EXE%" (
        echo [FATAL] ENABLE_ZIP=true requires native tar.exe, but "%TAR_EXE%" was not found. 1>&2
        exit /b 3
    )
)

rem ----------------------------------------------------------------------------
rem 2. ENSURE LOGS_FOLDER EXISTS & ACQUIRE EXCLUSIVE OS-LEVEL LOCK FILE
rem ----------------------------------------------------------------------------
if not exist "%CFG_LOGS_FOLDER%\" (
    mkdir "%CFG_LOGS_FOLDER%" 2>nul
    if errorlevel 1 (
        echo [FATAL] Failed to create LOGS_FOLDER "%CFG_LOGS_FOLDER%". 1>&2
        exit /b 3
    )
)

set "LOCK_FILE=%CFG_LOGS_FOLDER%\FileArchiver.lock"
set "LOCK_ACQUIRED=0"
set "RUN_EXIT_CODE=0"

rem Stream redirection 9>"%LOCK_FILE%" acquires an OS-level exclusive write lock
rem held for the entire duration of :RunLocked. If another instance holds it,
rem cmd.exe refuses to enter the block and LOCK_ACQUIRED remains 0.
rem If a previous run crashed, Windows already released the handle so recovery is automatic.
(
    call :RunLocked
) 9>"%LOCK_FILE%" 2>nul

if "%LOCK_ACQUIRED%"=="0" (
    echo [WARNING] Another FileArchiver instance is currently running ^(lock held on "%LOCK_FILE%"^). Exiting to prevent collision.
    exit /b 2
)

rem Clean up lock file after stream 9 is closed
if exist "%LOCK_FILE%" del /f /q "%LOCK_FILE%" >nul 2>&1

exit /b %RUN_EXIT_CODE%


rem ============================================================================
rem MAIN LOCKED EXECUTION BODY
rem ============================================================================
:RunLocked
set "LOCK_ACQUIRED=1"

rem Write lock metadata onto stream 9 (already open exclusively)
call :GetIsoDateTime RUN_DATE RUN_TIME_DOT RUN_STAMP RUN_START_CS
>&9 echo Host=%COMPUTERNAME%
>&9 echo User=%USERNAME%
>&9 echo Started=%RUN_DATE% %RUN_TIME_DOT%

set "LOG_FILE=%CFG_LOGS_FOLDER%\FileArchiver_%RUN_STAMP%.log"

rem Initialize counters (byte sums use arbitrary-precision string math to avoid 32-bit overflow)
set "STAT_FILES_MATCHED=0"
set "STAT_FILES_ARCHIVED=0"
set "STAT_SOURCE_REMOVED=0"
set "STAT_ARCHIVES_CREATED=0"
set "STAT_ARCHIVES_PURGED=0"
set "STAT_EMPTY_DIRS_REMOVED=0"
set "STAT_LOGS_PURGED=0"
set "STAT_SKIPPED_LOCKED=0"
set "STAT_ERRORS=0"
set "STAT_WHATIF_ARCHIVE=0"
set "STAT_WHATIF_PURGE=0"
set "STAT_LIMIT_REACHED=false"
set "STAT_ORIG_BYTES=0"
set "STAT_ARCH_BYTES=0"
set "STAT_PURGED_BYTES=0"

set "MAX_DEL_DISPLAY=%CFG_MAX_FILES_TO_DELETE_PER_RUN%"
if "%CFG_MAX_FILES_TO_DELETE_PER_RUN%"=="0" set "MAX_DEL_DISPLAY=Unlimited"
set "WHATIF_TEXT=false"
if "%WHATIF%"=="1" set "WHATIF_TEXT=true"

rem Write log header
(
    echo ================================================================================
    echo FileArchiver ^(Pure Batch^) Execution Log
    echo ================================================================================
    echo RunStart             : %RUN_DATE% %RUN_TIME_DOT%
    echo Host / User          : %COMPUTERNAME% / %USERNAME%
    echo Config Source        : %CONFIG_SOURCE%
    echo WhatIf ^(Dry-Run^)     : %WHATIF_TEXT%
    echo EnableZip            : %CFG_ENABLE_ZIP% ^(Mode: %CFG_ARCHIVE_MODE%^)
    echo NameFilter           : %CFG_NAME_FILTER_MODE% -^> "%CFG_NAME_PATTERN%"
    echo Retention ^(Days^)     : Archive ^> %CFG_DAYS_BEFORE_ARCHIVE%d ^| Delete Archive ^> %CFG_DAYS_BEFORE_DELETE%d ^| Delete Logs ^> %CFG_LOG_RETENTION_DAYS%d
    echo MaxFilesToDeleteRun  : %MAX_DEL_DISPLAY%
    echo ArchiveFolder        : %CFG_ARCHIVE_FOLDER%
    echo SourceFolders        : %CFG_SOURCE_FOLDERS%
    echo --------------------------------------------------------------------------------
    echo Timestamp ^| DateModified ^| Action ^| OriginalPath ^| DestinationPath ^| OriginalSizeBytes ^| ArchiveSizeBytes ^| Details
) > "%LOG_FILE%"

if "%VERBOSE%"=="1" echo [INFO] Logging initialized at "%LOG_FILE%".

rem Count valid SourceFolders so multi-root runs prefix archives with root folder labels
set "SOURCE_COUNT=0"
call :CountSourceFolders "%CFG_SOURCE_FOLDERS%"
set "USE_SOURCE_PREFIX=0"
if %SOURCE_COUNT% GTR 1 set "USE_SOURCE_PREFIX=1"

rem ============================================================================
rem STAGE 1: ARCHIVE / OPTIONAL ZIP & REMOVE SOURCE
rem ============================================================================
if "%VERBOSE%"=="1" echo [INFO] === Stage 1: Scanning SourceFolders ^(MinAge: %CFG_DAYS_BEFORE_ARCHIVE% days^) ===

if not exist "%CFG_ARCHIVE_FOLDER%\" (
    if "%WHATIF%"=="1" (
        echo What if: Create ArchiveFolder "%CFG_ARCHIVE_FOLDER%"
    ) else (
        mkdir "%CFG_ARCHIVE_FOLDER%" 2>nul
        if errorlevel 1 (
            set /a "STAT_ERRORS+=1"
            call :LogEntry "ERROR" "%CFG_ARCHIVE_FOLDER%" "-" "0" "0" "Failed to create ArchiveFolder"
            goto :Stage2Start
        )
    )
)

rem Prepare BatchZip staging state if ENABLE_ZIP=true and ARCHIVE_MODE=BatchZip
set "IS_BATCH_ZIP=0"
if /i "%CFG_ENABLE_ZIP%"=="true" if /i "%CFG_ARCHIVE_MODE%"=="BatchZip" set "IS_BATCH_ZIP=1"

set "BATCH_STAGE_DIR=%CFG_ARCHIVE_FOLDER%\._fa_batch_stage_%RUN_STAMP%"
set "BATCH_MANIFEST=%CFG_LOGS_FOLDER%\._fa_batch_manifest_%RUN_STAMP%.txt"
set "S1_CAND_FILE=%CFG_LOGS_FOLDER%\._fa_s1_cand_%RUN_STAMP%.txt"
set "S1_SORTED_FILE=%CFG_LOGS_FOLDER%\._fa_s1_sorted_%RUN_STAMP%.txt"
set "S2_SORTED_FILE=%CFG_LOGS_FOLDER%\._fa_s2_sorted_%RUN_STAMP%.txt"
set "BATCH_STAGED_COUNT=0"
set "BATCH_FINAL_ZIP="
if exist "%BATCH_MANIFEST%" del /f /q "%BATCH_MANIFEST%" >nul 2>&1
if exist "%S1_CAND_FILE%" del /f /q "%S1_CAND_FILE%" >nul 2>&1
if exist "%S1_SORTED_FILE%" del /f /q "%S1_SORTED_FILE%" >nul 2>&1
if exist "%S2_SORTED_FILE%" del /f /q "%S2_SORTED_FILE%" >nul 2>&1

set "STAGE1_LIMIT_REACHED=0"
set "SRC_INDEX=0"

call :ProcessAllSourceFolders "%CFG_SOURCE_FOLDERS%"

rem Clean up Stage 1 temporary sort/candidate files
if exist "%S1_CAND_FILE%" del /f /q "%S1_CAND_FILE%" >nul 2>&1
if exist "%S1_SORTED_FILE%" del /f /q "%S1_SORTED_FILE%" >nul 2>&1

rem Finalize BatchZip if files were staged
if "%IS_BATCH_ZIP%"=="1" if %BATCH_STAGED_COUNT% GTR 0 if "%WHATIF%"=="0" (
    call :FinalizeBatchZip
)

rem Ensure temporary BatchZip artifacts are removed
if exist "%BATCH_STAGE_DIR%\" rmdir /s /q "%BATCH_STAGE_DIR%" >nul 2>&1
if exist "%BATCH_MANIFEST%" del /f /q "%BATCH_MANIFEST%" >nul 2>&1

rem ============================================================================
rem STAGE 2: PURGE EXPIRED ARCHIVES, EMPTY DIRECTORIES & EXPIRED LOGS
rem ============================================================================
:Stage2Start
if "%VERBOSE%"=="1" echo [INFO] === Stage 2: Purging Expired Archives ^(MinAge: %CFG_DAYS_BEFORE_DELETE% days^) ===

set "STAGE2_LIMIT_REACHED=0"
if exist "%CFG_ARCHIVE_FOLDER%\" (
    call :PurgeExpiredArchives

    if /i "%CFG_CLEAN_EMPTY_ARCHIVE_SUBFOLDERS%"=="true" (
        call :CleanEmptySubfolders "%CFG_ARCHIVE_FOLDER%"
    )
)

if /i "%CFG_CLEAN_EMPTY_SOURCE_SUBFOLDERS%"=="true" (
    call :CleanEmptyAllSources "%CFG_SOURCE_FOLDERS%"
)

rem Purge expired log files in LOGS_FOLDER
if "%VERBOSE%"=="1" echo [INFO] === Cleaning Expired Logs ^(Retention: %CFG_LOG_RETENTION_DAYS% days^) ===
call :PurgeExpiredLogs

rem ============================================================================
rem FINALIZE RUN SUMMARY
rem ============================================================================
call :GetIsoDateTime END_DATE END_TIME_DOT END_STAMP END_CS
call :ComputeDuration "%RUN_START_CS%" "%END_CS%" DURATION_STR

set /a "TOTAL_DELETED_S12=STAT_SOURCE_REMOVED + STAT_ARCHIVES_PURGED"
call :SubBigInt "%STAT_ORIG_BYTES%" "%STAT_ARCH_BYTES%" COMP_SAVED_BYTES
call :AddSignedBigInt "%COMP_SAVED_BYTES%" "%STAT_PURGED_BYTES%" TOTAL_NET_FREED

if %STAT_ERRORS% GTR 0 (
    set "RUN_EXIT_CODE=1"
) else (
    set "RUN_EXIT_CODE=0"
)

(
    echo --------------------------------------------------------------------------------
    echo === RUN SUMMARY ===
    echo Run End Time                : %END_DATE% %END_TIME_DOT%
    echo Total Duration              : %DURATION_STR%
    echo WhatIf ^(Dry-Run^)            : %WHATIF_TEXT%
    echo Total Files Matched         : %STAT_FILES_MATCHED%
    echo Total Files Archived/Zipped : %STAT_FILES_ARCHIVED%
    echo Total Source Files Removed  : %STAT_SOURCE_REMOVED%
    echo Total Archives Created      : %STAT_ARCHIVES_CREATED%
    echo Total Archives Purged       : %STAT_ARCHIVES_PURGED%    
    echo Max Files Delete Limit      : %MAX_DEL_DISPLAY%
    echo Deletion Limit Reached      : %STAT_LIMIT_REACHED%
    echo Total Empty Dirs Removed    : %STAT_EMPTY_DIRS_REMOVED%
    echo Total Expired Logs Purged   : %STAT_LOGS_PURGED%
    echo Original Source Size ^(B^)    : %STAT_ORIG_BYTES%
    echo Archive Output Size ^(B^)     : %STAT_ARCH_BYTES%
    echo Space Saved Compression ^(B^) : %COMP_SAVED_BYTES%
    echo Space Freed Purge ^(B^)       : %STAT_PURGED_BYTES%
    echo Total Net Space Freed ^(B^)   : %TOTAL_NET_FREED%
    echo Skipped ^(Locked^) Count      : %STAT_SKIPPED_LOCKED%
    echo Errors Count                : %STAT_ERRORS%
    echo Exit Code                   : %RUN_EXIT_CODE%
    echo ================================================================================
) >> "%LOG_FILE%"

if "%VERBOSE%"=="1" (
    echo [INFO] Run complete. ExitCode=%RUN_EXIT_CODE% ^| Log="%LOG_FILE%"
)

exit /b 0


rem ============================================================================
rem STAGE 1 HELPERS
rem ============================================================================

:CountSourceFolders
set "CSF_LIST=%~1"
:CountSourceLoop
if "%CSF_LIST%"=="" exit /b 0
for /f "tokens=1* delims=;" %%A in ("%CSF_LIST%") do (
    set "CSF_ITEM=%%~A"
    set "CSF_LIST=%%B"
)
call :TrimString CSF_ITEM "%CSF_ITEM%"
if not "%CSF_ITEM%"=="" set /a "SOURCE_COUNT+=1"
goto :CountSourceLoop

:ProcessAllSourceFolders
set "PAS_LIST=%~1"
set "SRC_INDEX=0"

rem First pass: register each configured source folder and validate existence
:RegisterSourceLoop
if "%PAS_LIST%"=="" goto :AfterRegisterSources
for /f "tokens=1* delims=;" %%A in ("%PAS_LIST%") do (
    set "PAS_ITEM=%%~A"
    set "PAS_LIST=%%B"
)
call :TrimString PAS_ITEM "%PAS_ITEM%"
if "%PAS_ITEM%"=="" goto :RegisterSourceLoop
call :NormalizePath PAS_ITEM "%PAS_ITEM%"
set /a "SRC_INDEX+=1"
call :RegisterSingleSource "%PAS_ITEM%" "%SRC_INDEX%"
goto :RegisterSourceLoop

:AfterRegisterSources
if %SRC_INDEX% EQU 0 exit /b 0
if %SRC_INDEX% EQU 1 (
    call :ProcessSingleSourceSorted
    exit /b 0
)
call :ProcessMultiSourceSorted
exit /b 0

:RegisterSingleSource
set "RSS_ROOT=%~1"
set "RSS_IDX=%~2"
set "SRC_EXISTS_%RSS_IDX%=0"
set "SRC_ROOT_%RSS_IDX%=%RSS_ROOT%"

set "RSS_LABEL="
for %%I in ("%RSS_ROOT%") do set "RSS_LABEL=%%~nxI"
if "%RSS_LABEL%"=="" set "RSS_LABEL=Source_%RSS_IDX%"
set "RSS_LABEL=%RSS_LABEL::=_%"
if "%USE_SOURCE_PREFIX%"=="1" set "RSS_LABEL=%RSS_LABEL%_%RSS_IDX%"
set "SRC_LABEL_%RSS_IDX%=%RSS_LABEL%"

if not exist "%RSS_ROOT%\" (
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%RSS_ROOT%" "-" "0" "0" "Configured SOURCE_FOLDER does not exist; skipping."
    exit /b 0
)
set "SRC_EXISTS_%RSS_IDX%=1"
exit /b 0

:ProcessSingleSourceSorted
if not "%SRC_EXISTS_1%"=="1" exit /b 0
call :SelectSourceMeta 1

set "ROBO_SUB="
if /i "%CFG_INCLUDE_SUBFOLDERS%"=="true" set "ROBO_SUB=/S"
set "ROBO_AGE="
if %CFG_DAYS_BEFORE_ARCHIVE% GTR 0 set "ROBO_AGE=/MINAGE:%CFG_DAYS_BEFORE_ARCHIVE%"
set "ROBO_PATTERN=*"
if /i "%CFG_NAME_FILTER_MODE%"=="Wildcard" set "ROBO_PATTERN=%CFG_NAME_PATTERN%"
set "ROBO_DUMMY_DST=%CUR_SRC_ROOT%\.__fa_nonexistent_dst__"

rem Stream matching files with UTC LastWriteTime (/TS) sorted ascending (oldest first)
%ROBO_EXE% "%CUR_SRC_ROOT%" "%ROBO_DUMMY_DST%" "%ROBO_PATTERN%" /L %ROBO_SUB% %ROBO_AGE% /XJ /XD "%CFG_ARCHIVE_FOLDER%" "%CFG_LOGS_FOLDER%" /TS /FP /NS /NC /NDL /NJH /NJS /NP /R:0 /W:0 | "%SORT_EXE%" > "%S1_SORTED_FILE%"

if not exist "%S1_SORTED_FILE%" exit /b 0
for /f "usebackq tokens=1,2* delims=	 " %%A in ("%S1_SORTED_FILE%") do (
    if exist "%%~fC" (
        call :HandleCandidateSourceFile "%%~fC" "%%~nxC" "%%~zC" "%%A %%B"
        if errorlevel 99 goto :AfterStage1Single
    )
)
:AfterStage1Single
exit /b 0

:ProcessMultiSourceSorted
(
    call :CollectAllMultiSources
) > "%S1_CAND_FILE%"

if not exist "%S1_CAND_FILE%" exit /b 0
set "S1_CAND_SIZE=0"
for %%Z in ("%S1_CAND_FILE%") do set "S1_CAND_SIZE=%%~zZ"
if "%S1_CAND_SIZE%"=="" set "S1_CAND_SIZE=0"
if "%S1_CAND_SIZE%"=="0" exit /b 0

"%SORT_EXE%" "%S1_CAND_FILE%" /O "%S1_SORTED_FILE%"
if not exist "%S1_SORTED_FILE%" exit /b 0

for /f "usebackq tokens=1,2* delims=|" %%A in ("%S1_SORTED_FILE%") do (
    call :SelectSourceMeta "%%~B"
    if exist "%%~fC" (
        call :HandleCandidateSourceFile "%%~fC" "%%~nxC" "%%~zC" "%%~A"
        if errorlevel 99 goto :AfterStage1Multi
    )
)
:AfterStage1Multi
exit /b 0

:CollectAllMultiSources
set "CAMS_I=1"
:CamsLoop
if %CAMS_I% GTR %SRC_INDEX% exit /b 0
call :CollectOneMultiSource %CAMS_I%
set /a "CAMS_I+=1"
goto :CamsLoop

:CollectOneMultiSource
set "COMS_IDX=%~1"
call set "COMS_EXISTS=%%SRC_EXISTS_%COMS_IDX%%%"
if not "%COMS_EXISTS%"=="1" exit /b 0
call :SelectSourceMeta %COMS_IDX%

set "ROBO_SUB="
if /i "%CFG_INCLUDE_SUBFOLDERS%"=="true" set "ROBO_SUB=/S"
set "ROBO_AGE="
if %CFG_DAYS_BEFORE_ARCHIVE% GTR 0 set "ROBO_AGE=/MINAGE:%CFG_DAYS_BEFORE_ARCHIVE%"
set "ROBO_PATTERN=*"
if /i "%CFG_NAME_FILTER_MODE%"=="Wildcard" set "ROBO_PATTERN=%CFG_NAME_PATTERN%"
set "ROBO_DUMMY_DST=%CUR_SRC_ROOT%\.__fa_nonexistent_dst__"

for /f "usebackq tokens=1,2* delims=	 " %%A in (`%ROBO_EXE% "%CUR_SRC_ROOT%" "%ROBO_DUMMY_DST%" "%ROBO_PATTERN%" /L %ROBO_SUB% %ROBO_AGE% /XJ /XD "%CFG_ARCHIVE_FOLDER%" "%CFG_LOGS_FOLDER%" /TS /FP /NS /NC /NDL /NJH /NJS /NP /R:0 /W:0`) do (
    if exist "%%~fC" (
        call :EmitS1Cand "%%A" "%%B" "%%C"
    )
)
exit /b 0

:EmitS1Cand
set "_D=%~1"
set "_T=%~2"
set "_P=%~3"
setlocal EnableDelayedExpansion
echo(!_D! !_T!^|!CUR_SRC_IDX!^|!_P!
endlocal
exit /b 0

:SelectSourceMeta
setlocal EnableDelayedExpansion
set "_R=!SRC_ROOT_%~1!"
set "_L=!SRC_LABEL_%~1!"
for /f "delims=" %%A in ("!_R!") do (
    for /f "delims=" %%B in ("!_L!") do (
        endlocal
        set "CUR_SRC_IDX=%~1"
        set "CUR_SRC_ROOT=%%A"
        set "CUR_SRC_LABEL=%%B"
    )
)
exit /b 0

:HandleCandidateSourceFile
set "CAND_PATH=%~1"
set "CAND_NAME=%~2"
set "CAND_SIZE=%~3"
set "CAND_MOD=%~4"
if "%CAND_SIZE%"=="" set "CAND_SIZE=0"
if "%CAND_MOD%"=="" (
    set "CAND_MOD=-"
) else (
    set "CAND_MOD=%CAND_MOD:/=-%"
)

if "%STAGE1_LIMIT_REACHED%"=="1" exit /b 99

rem Skip lock and internal temporary staging files
if /i "%CAND_NAME%"=="FileArchiver.lock" exit /b 0
if /i "%CAND_NAME:~-7%"==".fa.tmp" exit /b 0

rem Apply Regex filename filter when NAME_FILTER_MODE=Regex
if /i "%CFG_NAME_FILTER_MODE%"=="Regex" (
    call :MatchRegex
    if errorlevel 1 exit /b 0
)

set /a "STAT_FILES_MATCHED+=1"

rem Check MAX_FILES_TO_DELETE_PER_RUN safety cap BEFORE compressing/copying
if %CFG_MAX_FILES_TO_DELETE_PER_RUN% GTR 0 (
    if "%WHATIF%"=="1" (
        set "S1_COMMITTED=%STAT_WHATIF_ARCHIVE%"
    ) else (
        set /a "S1_COMMITTED=STAT_SOURCE_REMOVED + BATCH_STAGED_COUNT"
    )
    call :CheckStage1Limit "%CAND_PATH%" "%CAND_SIZE%" "%CAND_MOD%"
)
if "%STAGE1_LIMIT_REACHED%"=="1" exit /b 99

rem Compute relative path beneath CUR_SRC_ROOT
call :GetRelativePath "%CUR_SRC_ROOT%" "%CAND_PATH%" REL_PATH
call :GetParentRelDir "%REL_PATH%" REL_DIR

rem Dispatch to Stage 1 mode
if /i "%CFG_ENABLE_ZIP%"=="false" (
    call :Stage1MoveRaw "%CAND_PATH%" "%CAND_NAME%" "%CAND_SIZE%" "%REL_DIR%" "%CAND_MOD%"
    exit /b 0
)

if "%IS_BATCH_ZIP%"=="1" (
    call :Stage1BatchStage "%CAND_PATH%" "%CAND_NAME%" "%CAND_SIZE%" "%REL_PATH%" "%CAND_MOD%"
    exit /b 0
)

call :Stage1IndividualZip "%CAND_PATH%" "%CAND_NAME%" "%CAND_SIZE%" "%REL_DIR%" "%CAND_MOD%"
exit /b 0

:CheckStage1Limit
if %S1_COMMITTED% GEQ %CFG_MAX_FILES_TO_DELETE_PER_RUN% (
    set "STAGE1_LIMIT_REACHED=1"
    set "STAT_LIMIT_REACHED=true"
    call :LogEntry "LIMIT_REACHED" "%~1" "-" "%~2" "0" "MAX_FILES_TO_DELETE_PER_RUN (%CFG_MAX_FILES_TO_DELETE_PER_RUN%) reached during Stage 1; remaining source files deferred to next run." "%~3"
)
exit /b 0

:MatchRegex
echo(%CAND_NAME%| "%FINDSTR_EXE%" /R /I "%CFG_NAME_PATTERN%" >nul 2>&1
exit /b %ERRORLEVEL%

rem ----------------------------------------------------------------------------
rem Stage 1 Mode A: Move Raw File to ArchiveFolder (ENABLE_ZIP=false)
rem ----------------------------------------------------------------------------
:Stage1MoveRaw
set "M_SRC=%~1"
set "M_NAME=%~2"
set "M_SIZE=%~3"
set "M_RELDIR=%~4"
set "M_MOD=%~5"
if "%M_MOD%"=="" set "M_MOD=-"

call :BuildDestDir "%M_RELDIR%" M_DESTDIR
call :GetUniqueFilePath "%M_DESTDIR%\%M_NAME%" M_DEST

if "%WHATIF%"=="1" (
    set /a "STAT_WHATIF_ARCHIVE+=1"
    echo What if: Move "%M_SRC%" to "%M_DEST%"
    call :LogEntry "WHATIF_MOVE_TO_ARCHIVE" "%M_SRC%" "%M_DEST%" "%M_SIZE%" "%M_SIZE%" "Dry-run: would copy, verify size, and delete source file" "%M_MOD%"
    exit /b 0
)

rem Test exclusive lock BEFORE copying (renaming to self preserves timestamps)
ren "%M_SRC%" "%M_NAME%" >nul 2>&1
if errorlevel 1 (
    set /a "STAT_SKIPPED_LOCKED+=1"
    call :LogEntry "SKIPPED_LOCKED" "%M_SRC%" "%M_DEST%" "%M_SIZE%" "0" "Source file is locked or in use by another process" "%M_MOD%"
    exit /b 0
)

if not exist "%M_DESTDIR%\" mkdir "%M_DESTDIR%" 2>nul

set "M_TMP=%M_DEST%.fa.tmp"
copy /b /y "%M_SRC%" "%M_TMP%" >nul 2>&1
if errorlevel 1 (
    if exist "%M_TMP%" del /f /q "%M_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%M_SRC%" "%M_DEST%" "%M_SIZE%" "0" "Copy to archive failed (source preserved)" "%M_MOD%"
    exit /b 0
)

rem Verification Gate: verify copied file exists and byte size matches exactly
set "M_COPY_SIZE="
for %%Z in ("%M_TMP%") do set "M_COPY_SIZE=%%~zZ"
if not "%M_COPY_SIZE%"=="%M_SIZE%" (
    del /f /q "%M_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%M_SRC%" "%M_DEST%" "%M_SIZE%" "0" "Verification failed: size mismatch after copy (source preserved)" "%M_MOD%"
    exit /b 0
)

rem Atomically promote .tmp to final archive path
for %%N in ("%M_DEST%") do set "M_DEST_NAME=%%~nxN"
ren "%M_TMP%" "%M_DEST_NAME%" >nul 2>&1
if errorlevel 1 (
    del /f /q "%M_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%M_SRC%" "%M_DEST%" "%M_SIZE%" "0" "Failed to finalize archive filename (source preserved)" "%M_MOD%"
    exit /b 0
)

rem Delete original source file only AFTER verification succeeded
del /f /q "%M_SRC%" >nul 2>&1
if exist "%M_SRC%" (
    rem Roll back newly archived copy so next run does not duplicate
    del /f /q "%M_DEST%" >nul 2>&1
    set /a "STAT_SKIPPED_LOCKED+=1"
    call :LogEntry "SKIPPED_LOCKED" "%M_SRC%" "%M_DEST%" "%M_SIZE%" "0" "Source could not be deleted after copy (rolled back archive copy)" "%M_MOD%"
    exit /b 0
)

set /a "STAT_FILES_ARCHIVED+=1"
set /a "STAT_SOURCE_REMOVED+=1"
set /a "STAT_ARCHIVES_CREATED+=1"
call :AddBigInt "%STAT_ORIG_BYTES%" "%M_SIZE%" STAT_ORIG_BYTES
call :AddBigInt "%STAT_ARCH_BYTES%" "%M_COPY_SIZE%" STAT_ARCH_BYTES
call :LogEntry "MOVED_TO_ARCHIVE" "%M_SRC%" "%M_DEST%" "%M_SIZE%" "%M_COPY_SIZE%" "Copied, size-verified, and source removed" "%M_MOD%"
exit /b 0

rem ----------------------------------------------------------------------------
rem Stage 1 Mode B: IndividualZip via native tar.exe (ENABLE_ZIP=true)
rem ----------------------------------------------------------------------------
:Stage1IndividualZip
set "Z_SRC=%~1"
set "Z_NAME=%~2"
set "Z_SIZE=%~3"
set "Z_RELDIR=%~4"
set "Z_MOD=%~5"
if "%Z_MOD%"=="" set "Z_MOD=-"

call :BuildDestDir "%Z_RELDIR%" Z_DESTDIR
call :GetUniqueFilePath "%Z_DESTDIR%\%Z_NAME%.zip" Z_DEST

if "%WHATIF%"=="1" (
    set /a "STAT_WHATIF_ARCHIVE+=1"
    echo What if: Compress "%Z_SRC%" to "%Z_DEST%" and remove source
    call :LogEntry "WHATIF_ZIP_AND_REMOVE" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "0" "Dry-run: would compress via tar.exe, verify CRC, and delete source file" "%Z_MOD%"
    exit /b 0
)

rem Test exclusive lock BEFORE compressing (preserves timestamps)
ren "%Z_SRC%" "%Z_NAME%" >nul 2>&1
if errorlevel 1 (
    set /a "STAT_SKIPPED_LOCKED+=1"
    call :LogEntry "SKIPPED_LOCKED" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "0" "Source file is locked or in use by another process" "%Z_MOD%"
    exit /b 0
)

if not exist "%Z_DESTDIR%\" mkdir "%Z_DESTDIR%" 2>nul

for %%P in ("%Z_SRC%") do set "Z_SRC_DIR=%%~dpP"
if "%Z_SRC_DIR:~-1%"=="\" if not "%Z_SRC_DIR:~-2%"==":\" set "Z_SRC_DIR=%Z_SRC_DIR:~0,-1%"

set "Z_TMP=%Z_DEST%.fa.tmp"
"%TAR_EXE%" --format zip -cf "%Z_TMP%" -C "%Z_SRC_DIR%" "%Z_NAME%" >nul 2>&1
if errorlevel 1 (
    if exist "%Z_TMP%" del /f /q "%Z_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "0" "tar.exe compression failed (source preserved)" "%Z_MOD%"
    exit /b 0
)

rem Verification Gate: non-zero archive size + full stream decompression/CRC check
set "Z_COMP_SIZE="
for %%Z in ("%Z_TMP%") do set "Z_COMP_SIZE=%%~zZ"
if "%Z_COMP_SIZE%"=="" set "Z_COMP_SIZE=0"
if "%Z_COMP_SIZE%"=="0" (
    del /f /q "%Z_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "0" "Verification failed: archive is 0 bytes (source preserved)" "%Z_MOD%"
    exit /b 0
)

"%TAR_EXE%" -xOf "%Z_TMP%" >nul 2>&1
if errorlevel 1 (
    del /f /q "%Z_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "0" "Verification failed: archive failed tar.exe CRC/decompression check (source preserved)" "%Z_MOD%"
    exit /b 0
)

rem Promote verified .tmp archive to final .zip path
for %%N in ("%Z_DEST%") do set "Z_DEST_NAME=%%~nxN"
ren "%Z_TMP%" "%Z_DEST_NAME%" >nul 2>&1
if errorlevel 1 (
    del /f /q "%Z_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "0" "Failed to rename verified archive (source preserved)" "%Z_MOD%"
    exit /b 0
)

rem Delete source file ONLY after Verification Gate passed
del /f /q "%Z_SRC%" >nul 2>&1
if exist "%Z_SRC%" (
    del /f /q "%Z_DEST%" >nul 2>&1
    set /a "STAT_SKIPPED_LOCKED+=1"
    call :LogEntry "SKIPPED_LOCKED" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "0" "Source became locked before deletion (rolled back archive)" "%Z_MOD%"
    exit /b 0
)

set /a "STAT_FILES_ARCHIVED+=1"
set /a "STAT_SOURCE_REMOVED+=1"
set /a "STAT_ARCHIVES_CREATED+=1"
call :AddBigInt "%STAT_ORIG_BYTES%" "%Z_SIZE%" STAT_ORIG_BYTES
call :AddBigInt "%STAT_ARCH_BYTES%" "%Z_COMP_SIZE%" STAT_ARCH_BYTES
call :LogEntry "ZIPPED_AND_REMOVED" "%Z_SRC%" "%Z_DEST%" "%Z_SIZE%" "%Z_COMP_SIZE%" "Archive verified via tar.exe and source removed" "%Z_MOD%"
exit /b 0

rem ----------------------------------------------------------------------------
rem Stage 1 Mode C: BatchZip Staging & Finalization (ENABLE_ZIP=true)
rem ----------------------------------------------------------------------------
:Stage1BatchStage
set "B_SRC=%~1"
set "B_NAME=%~2"
set "B_SIZE=%~3"
set "B_RELPATH=%~4"
set "B_MOD=%~5"
if "%B_MOD%"=="" set "B_MOD=-"

if "%BATCH_FINAL_ZIP%"=="" (
    call :GetUniqueFilePath "%CFG_ARCHIVE_FOLDER%\Archive_%RUN_STAMP%.zip" BATCH_FINAL_ZIP
)

if "%WHATIF%"=="1" (
    set /a "STAT_WHATIF_ARCHIVE+=1"
    echo What if: Add "%B_SRC%" to batch archive "%BATCH_FINAL_ZIP%" and remove source
    call :LogEntry "WHATIF_ZIP_AND_REMOVE" "%B_SRC%" "%BATCH_FINAL_ZIP%" "%B_SIZE%" "0" "Dry-run: would bundle in batch zip, verify CRC, and delete source file" "%B_MOD%"
    exit /b 0
)

rem Test exclusive lock BEFORE staging (preserves timestamps)
ren "%B_SRC%" "%B_NAME%" >nul 2>&1
if errorlevel 1 (
    set /a "STAT_SKIPPED_LOCKED+=1"
    call :LogEntry "SKIPPED_LOCKED" "%B_SRC%" "%BATCH_FINAL_ZIP%" "%B_SIZE%" "0" "Source file is locked or in use by another process" "%B_MOD%"
    exit /b 0
)

rem Compute staged destination path inside BATCH_STAGE_DIR
if /i "%CFG_PRESERVE_FOLDER_STRUCTURE%"=="true" (
    call :GetParentRelDir "%B_RELPATH%" B_RELDIR
    if "%USE_SOURCE_PREFIX%"=="1" (
        if "%B_RELDIR%"=="" (
            set "B_STAGE_SUB=%BATCH_STAGE_DIR%\%CUR_SRC_LABEL%"
        ) else (
            set "B_STAGE_SUB=%BATCH_STAGE_DIR%\%CUR_SRC_LABEL%\%B_RELDIR%"
        )
    ) else (
        if "%B_RELDIR%"=="" (
            set "B_STAGE_SUB=%BATCH_STAGE_DIR%"
        ) else (
            set "B_STAGE_SUB=%BATCH_STAGE_DIR%\%B_RELDIR%"
        )
    )
) else (
    set "B_STAGE_SUB=%BATCH_STAGE_DIR%"
)

if not exist "%B_STAGE_SUB%\" mkdir "%B_STAGE_SUB%" 2>nul
call :GetUniqueFilePath "%B_STAGE_SUB%\%B_NAME%" B_STAGE_FILE

copy /b /y "%B_SRC%" "%B_STAGE_FILE%" >nul 2>&1
if errorlevel 1 (
    if exist "%B_STAGE_FILE%" del /f /q "%B_STAGE_FILE%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%B_SRC%" "%BATCH_FINAL_ZIP%" "%B_SIZE%" "0" "Failed to stage file for batch archive (source preserved)" "%B_MOD%"
    exit /b 0
)

rem Record staged file in manifest: Size|DateModified|SourcePath
setlocal EnableDelayedExpansion
>> "!BATCH_MANIFEST!" echo(!B_SIZE!^|!B_MOD!^|!B_SRC!
endlocal
set /a "BATCH_STAGED_COUNT+=1"
exit /b 0

:FinalizeBatchZip
set "B_TMP=%BATCH_FINAL_ZIP%.fa.tmp"
if "%VERBOSE%"=="1" echo [INFO] Compressing %BATCH_STAGED_COUNT% staged file^(s^) into "%BATCH_FINAL_ZIP%"...

"%TAR_EXE%" --format zip -cf "%B_TMP%" -C "%BATCH_STAGE_DIR%" . >nul 2>&1
if errorlevel 1 (
    if exist "%B_TMP%" del /f /q "%B_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "Batch (%BATCH_STAGED_COUNT% files)" "%BATCH_FINAL_ZIP%" "0" "0" "Batch tar.exe compression failed (all source files preserved)"
    exit /b 0
)

rem Verification Gate: non-zero size + full tar.exe -xOf CRC/decompression check
set "B_COMP_SIZE="
for %%Z in ("%B_TMP%") do set "B_COMP_SIZE=%%~zZ"
if "%B_COMP_SIZE%"=="" set "B_COMP_SIZE=0"
if "%B_COMP_SIZE%"=="0" (
    del /f /q "%B_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "Batch (%BATCH_STAGED_COUNT% files)" "%BATCH_FINAL_ZIP%" "0" "0" "Batch verification failed: 0-byte archive (all source files preserved)"
    exit /b 0
)

"%TAR_EXE%" -xOf "%B_TMP%" >nul 2>&1
if errorlevel 1 (
    del /f /q "%B_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "Batch (%BATCH_STAGED_COUNT% files)" "%BATCH_FINAL_ZIP%" "0" "0" "Batch verification failed: tar.exe CRC/decompression check failed (all source files preserved)"
    exit /b 0
)

rem Promote verified batch archive
for %%N in ("%BATCH_FINAL_ZIP%") do set "B_FINAL_NAME=%%~nxN"
ren "%B_TMP%" "%B_FINAL_NAME%" >nul 2>&1
if errorlevel 1 (
    del /f /q "%B_TMP%" >nul 2>&1
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "Batch (%BATCH_STAGED_COUNT% files)" "%BATCH_FINAL_ZIP%" "0" "0" "Failed to rename verified batch archive (all source files preserved)"
    exit /b 0
)

set /a "STAT_ARCHIVES_CREATED+=1"
call :AddBigInt "%STAT_ARCH_BYTES%" "%B_COMP_SIZE%" STAT_ARCH_BYTES

rem Delete each verified source file recorded in manifest
for /f "usebackq tokens=1,2* delims=|" %%A in ("%BATCH_MANIFEST%") do (
    call :DeleteVerifiedBatchSource "%%~C" "%%~A" "%%~B"
)
exit /b 0

:DeleteVerifiedBatchSource
set "BS_PATH=%~1"
set "BS_SIZE=%~2"
set "BS_MOD=%~3"
if "%BS_MOD%"=="" set "BS_MOD=-"
set /a "STAT_FILES_ARCHIVED+=1"
call :AddBigInt "%STAT_ORIG_BYTES%" "%BS_SIZE%" STAT_ORIG_BYTES

del /f /q "%BS_PATH%" >nul 2>&1
if exist "%BS_PATH%" (
    set /a "STAT_SKIPPED_LOCKED+=1"
    call :LogEntry "SKIPPED_LOCKED" "%BS_PATH%" "%BATCH_FINAL_ZIP%" "%BS_SIZE%" "0" "Archived in batch, but source was locked during deletion" "%BS_MOD%"
    exit /b 0
)

set /a "STAT_SOURCE_REMOVED+=1"
call :LogEntry "ZIPPED_AND_REMOVED" "%BS_PATH%" "%BATCH_FINAL_ZIP%" "%BS_SIZE%" "0" "Batch archive verified via tar.exe and source removed" "%BS_MOD%"
exit /b 0


rem ============================================================================
rem STAGE 2 HELPERS: PURGE EXPIRED ARCHIVES, EMPTY SUBFOLDERS & OLD LOGS
rem ============================================================================

:PurgeExpiredArchives
set "ARCH_PATTERN=*"
if /i "%CFG_ENABLE_ZIP%"=="true" set "ARCH_PATTERN=*.zip"
set "ARCH_AGE="
if %CFG_DAYS_BEFORE_DELETE% GTR 0 set "ARCH_AGE=/MINAGE:%CFG_DAYS_BEFORE_DELETE%"
set "ARCH_DUMMY_DST=%CFG_ARCHIVE_FOLDER%\.__fa_nonexistent_dst__"

rem Stream expired archives with UTC LastWriteTime (/TS) sorted ascending (oldest first)
%ROBO_EXE% "%CFG_ARCHIVE_FOLDER%" "%ARCH_DUMMY_DST%" "%ARCH_PATTERN%" /L /S %ARCH_AGE% /XJ /XD "%CFG_LOGS_FOLDER%" /TS /FP /NS /NC /NDL /NJH /NJS /NP /R:0 /W:0 | "%SORT_EXE%" > "%S2_SORTED_FILE%"

if not exist "%S2_SORTED_FILE%" exit /b 0
for /f "usebackq tokens=1,2* delims=	 " %%A in ("%S2_SORTED_FILE%") do (
    if exist "%%~fC" (
        call :HandleExpiredArchive "%%~fC" "%%~nxC" "%%~zC" "%%A %%B"
        if errorlevel 99 goto :AfterPurgeExpiredArchives
    )
)
:AfterPurgeExpiredArchives
if exist "%S2_SORTED_FILE%" del /f /q "%S2_SORTED_FILE%" >nul 2>&1
exit /b 0

:HandleExpiredArchive
set "EA_PATH=%~1"
set "EA_NAME=%~2"
set "EA_SIZE=%~3"
set "EA_MOD=%~4"
if "%EA_SIZE%"=="" set "EA_SIZE=0"
if "%EA_MOD%"=="" (
    set "EA_MOD=-"
) else (
    set "EA_MOD=%EA_MOD:/=-%"
)

if "%STAGE2_LIMIT_REACHED%"=="1" exit /b 99
if /i "%EA_NAME%"=="FileArchiver.lock" exit /b 0
if /i "%EA_NAME:~-7%"==".fa.tmp" exit /b 0

rem Enforce shared MAX_FILES_TO_DELETE_PER_RUN across Stage 1 + Stage 2
if %CFG_MAX_FILES_TO_DELETE_PER_RUN% GTR 0 (
    if "%WHATIF%"=="1" (
        set /a "S2_COMMITTED=STAT_WHATIF_ARCHIVE + STAT_WHATIF_PURGE"
    ) else (
        set /a "S2_COMMITTED=STAT_SOURCE_REMOVED + STAT_ARCHIVES_PURGED"
    )
    call :CheckStage2Limit "%EA_PATH%" "%EA_SIZE%" "%EA_MOD%"
)
if "%STAGE2_LIMIT_REACHED%"=="1" exit /b 99

if "%WHATIF%"=="1" (
    set /a "STAT_WHATIF_PURGE+=1"
    echo What if: Permanently delete expired archive "%EA_PATH%"
    call :LogEntry "WHATIF_ARCHIVE_DELETED" "%EA_PATH%" "-" "%EA_SIZE%" "%EA_SIZE%" "Dry-run: would delete expired archive older than %CFG_DAYS_BEFORE_DELETE% days" "%EA_MOD%"
    exit /b 0
)

rem Test lock before deleting
ren "%EA_PATH%" "%EA_NAME%" >nul 2>&1
if errorlevel 1 (
    set /a "STAT_SKIPPED_LOCKED+=1"
    call :LogEntry "SKIPPED_LOCKED" "%EA_PATH%" "-" "%EA_SIZE%" "0" "Expired archive is locked or in use" "%EA_MOD%"
    exit /b 0
)

del /f /q "%EA_PATH%" >nul 2>&1
if exist "%EA_PATH%" (
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%EA_PATH%" "-" "%EA_SIZE%" "0" "Failed to delete expired archive" "%EA_MOD%"
    exit /b 0
)

set /a "STAT_ARCHIVES_PURGED+=1"
call :AddBigInt "%STAT_PURGED_BYTES%" "%EA_SIZE%" STAT_PURGED_BYTES
call :LogEntry "ARCHIVE_DELETED" "%EA_PATH%" "-" "%EA_SIZE%" "%EA_SIZE%" "Expired archive older than %CFG_DAYS_BEFORE_DELETE% days" "%EA_MOD%"
exit /b 0

:CheckStage2Limit
if %S2_COMMITTED% GEQ %CFG_MAX_FILES_TO_DELETE_PER_RUN% (
    set "STAGE2_LIMIT_REACHED=1"
    set "STAT_LIMIT_REACHED=true"
    call :LogEntry "LIMIT_REACHED" "%~1" "-" "%~2" "%~2" "MAX_FILES_TO_DELETE_PER_RUN (%CFG_MAX_FILES_TO_DELETE_PER_RUN%) reached during Stage 2; remaining expired archives deferred to next run." "%~3"
)
exit /b 0

:CleanEmptyAllSources
set "CE_LIST=%~1"
:CleanEmptyLoop
if "%CE_LIST%"=="" exit /b 0
for /f "tokens=1* delims=;" %%A in ("%CE_LIST%") do (
    set "CE_ITEM=%%~A"
    set "CE_LIST=%%B"
)
call :TrimString CE_ITEM "%CE_ITEM%"
if not "%CE_ITEM%"=="" (
    call :NormalizePath CE_ITEM "%CE_ITEM%"
    if exist "%CE_ITEM%\" call :CleanEmptySubfolders "%CE_ITEM%"
)
goto :CleanEmptyLoop

:CleanEmptySubfolders
set "CE_ROOT=%~1"
rem Walk subdirectories bottom-up using dir /ad /b /s sorted in reverse lexicographical
rem order (children always sort after parents, so reverse order removes deepest dirs first).
rem Never removes CE_ROOT itself, ARCHIVE_FOLDER, or LOGS_FOLDER.
for /f "delims=" %%D in ('dir /ad /b /s "%CE_ROOT%" 2^>nul ^| sort /r') do (
    call :TryRemoveEmptyDir "%%~fD"
)
exit /b 0

:TryRemoveEmptyDir
set "ED_PATH=%~1"
if /i "%ED_PATH%"=="%CFG_ARCHIVE_FOLDER%" exit /b 0
if /i "%ED_PATH%"=="%CFG_LOGS_FOLDER%" exit /b 0

rem Check if directory has any entries at all
set "ED_HAS_ITEMS=0"
for /f "delims=" %%E in ('dir /a /b "%ED_PATH%" 2^>nul') do set "ED_HAS_ITEMS=1"
if "%ED_HAS_ITEMS%"=="1" exit /b 0

if "%WHATIF%"=="1" (
    echo What if: Remove empty directory "%ED_PATH%"
    call :LogEntry "WHATIF_REMOVE_EMPTY_DIR" "%ED_PATH%" "-" "0" "0" "Dry-run: would remove empty subdirectory"
    exit /b 0
)

rmdir "%ED_PATH%" >nul 2>&1
if not exist "%ED_PATH%\" (
    set /a "STAT_EMPTY_DIRS_REMOVED+=1"
    call :LogEntry "EMPTY_DIR_REMOVED" "%ED_PATH%" "-" "0" "0" "Removed empty subdirectory"
)
exit /b 0

:PurgeExpiredLogs
set "LOG_AGE="
if %CFG_LOG_RETENTION_DAYS% GTR 0 set "LOG_AGE=/MINAGE:%CFG_LOG_RETENTION_DAYS%"
set "LOG_DUMMY_DST=%CFG_LOGS_FOLDER%\.__fa_nonexistent_dst__"

for /f "usebackq tokens=1,2* delims=	 " %%A in (`%ROBO_EXE% "%CFG_LOGS_FOLDER%" "%LOG_DUMMY_DST%" "FileArchiver_*.log" /L %LOG_AGE% /XJ /TS /FP /NS /NC /NDL /NJH /NJS /NP /R:0 /W:0`) do (
    if exist "%%~fC" (
        call :HandleExpiredLog "%%~fC" "%%~zC" "%%A %%B"
    )
)
exit /b 0

:HandleExpiredLog
set "EL_PATH=%~1"
set "EL_SIZE=%~2"
set "EL_MOD=%~3"
if "%EL_SIZE%"=="" set "EL_SIZE=0"
if "%EL_MOD%"=="" (
    set "EL_MOD=-"
) else (
    set "EL_MOD=%EL_MOD:/=-%"
)

rem Never delete the active run's log file
if /i "%EL_PATH%"=="%LOG_FILE%" exit /b 0

if "%WHATIF%"=="1" (
    echo What if: Delete expired log file "%EL_PATH%"
    call :LogEntry "WHATIF_LOG_DELETED" "%EL_PATH%" "-" "%EL_SIZE%" "0" "Dry-run: would delete expired log older than %CFG_LOG_RETENTION_DAYS% days" "%EL_MOD%"
    exit /b 0
)

del /f /q "%EL_PATH%" >nul 2>&1
if exist "%EL_PATH%" (
    set /a "STAT_ERRORS+=1"
    call :LogEntry "ERROR" "%EL_PATH%" "-" "%EL_SIZE%" "0" "Failed to delete expired log file" "%EL_MOD%"
    exit /b 0
)

set /a "STAT_LOGS_PURGED+=1"
call :LogEntry "LOG_DELETED" "%EL_PATH%" "-" "%EL_SIZE%" "0" "Expired log older than %CFG_LOG_RETENTION_DAYS% days" "%EL_MOD%"
exit /b 0


rem ============================================================================
rem CONFIGURATION PARSING & VALIDATION
rem ============================================================================

:LoadConfig
set "LC_FILE=%~1"
for /f "usebackq tokens=1* delims==" %%A in ("%LC_FILE%") do (
    set "ACL_KEY=%%A"
    set "ACL_VAL=%%B"
    call :ApplyConfigLine
)
exit /b 0

:ApplyConfigLine
call :TrimVar ACL_KEY
if "%ACL_KEY%"=="" exit /b 0
if "%ACL_KEY:~0,1%"=="#" exit /b 0
if "%ACL_KEY:~0,1%"==";" exit /b 0
if "%ACL_KEY:~0,1%"=="[" exit /b 0
call :TrimVar ACL_VAL

if /i "%ACL_KEY%"=="SOURCE_FOLDERS"                 set "CFG_SOURCE_FOLDERS=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="ARCHIVE_FOLDER"                 set "CFG_ARCHIVE_FOLDER=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="LOGS_FOLDER"                    set "CFG_LOGS_FOLDER=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="INCLUDE_SUBFOLDERS"             set "CFG_INCLUDE_SUBFOLDERS=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="NAME_FILTER_MODE"               set "CFG_NAME_FILTER_MODE=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="NAME_PATTERN"                   set "CFG_NAME_PATTERN=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="DAYS_BEFORE_ARCHIVE"            set "CFG_DAYS_BEFORE_ARCHIVE=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="ENABLE_ZIP"                     set "CFG_ENABLE_ZIP=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="ARCHIVE_MODE"                   set "CFG_ARCHIVE_MODE=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="PRESERVE_FOLDER_STRUCTURE"      set "CFG_PRESERVE_FOLDER_STRUCTURE=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="DAYS_BEFORE_DELETE"             set "CFG_DAYS_BEFORE_DELETE=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="LOG_RETENTION_DAYS"             set "CFG_LOG_RETENTION_DAYS=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="MAX_FILES_TO_DELETE_PER_RUN"    set "CFG_MAX_FILES_TO_DELETE_PER_RUN=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="CLEAN_EMPTY_ARCHIVE_SUBFOLDERS" set "CFG_CLEAN_EMPTY_ARCHIVE_SUBFOLDERS=%ACL_VAL%" & exit /b 0
if /i "%ACL_KEY%"=="CLEAN_EMPTY_SOURCE_SUBFOLDERS"  set "CFG_CLEAN_EMPTY_SOURCE_SUBFOLDERS=%ACL_VAL%" & exit /b 0
exit /b 0

:ValidateConfig
if "%CFG_SOURCE_FOLDERS%"=="" echo [FATAL] SOURCE_FOLDERS cannot be empty. 1>&2 & exit /b 1
if "%CFG_ARCHIVE_FOLDER%"=="" echo [FATAL] ARCHIVE_FOLDER cannot be empty. 1>&2 & exit /b 1
if "%CFG_LOGS_FOLDER%"=="" echo [FATAL] LOGS_FOLDER cannot be empty. 1>&2 & exit /b 1
if "%CFG_NAME_PATTERN%"=="" echo [FATAL] NAME_PATTERN cannot be empty. 1>&2 & exit /b 1

call :ValidateBool INCLUDE_SUBFOLDERS "%CFG_INCLUDE_SUBFOLDERS%" || exit /b 1
call :ValidateBool ENABLE_ZIP "%CFG_ENABLE_ZIP%" || exit /b 1
call :ValidateBool PRESERVE_FOLDER_STRUCTURE "%CFG_PRESERVE_FOLDER_STRUCTURE%" || exit /b 1
call :ValidateBool CLEAN_EMPTY_ARCHIVE_SUBFOLDERS "%CFG_CLEAN_EMPTY_ARCHIVE_SUBFOLDERS%" || exit /b 1
call :ValidateBool CLEAN_EMPTY_SOURCE_SUBFOLDERS "%CFG_CLEAN_EMPTY_SOURCE_SUBFOLDERS%" || exit /b 1

if /i not "%CFG_NAME_FILTER_MODE%"=="Wildcard" if /i not "%CFG_NAME_FILTER_MODE%"=="Regex" (
    echo [FATAL] NAME_FILTER_MODE must be Wildcard or Regex ^(got "%CFG_NAME_FILTER_MODE%"^). 1>&2
    exit /b 1
)
if /i not "%CFG_ARCHIVE_MODE%"=="IndividualZip" if /i not "%CFG_ARCHIVE_MODE%"=="BatchZip" (
    echo [FATAL] ARCHIVE_MODE must be IndividualZip or BatchZip ^(got "%CFG_ARCHIVE_MODE%"^). 1>&2
    exit /b 1
)

call :ValidateNonNegInt DAYS_BEFORE_ARCHIVE "%CFG_DAYS_BEFORE_ARCHIVE%" || exit /b 1
call :ValidateNonNegInt DAYS_BEFORE_DELETE "%CFG_DAYS_BEFORE_DELETE%" || exit /b 1
call :ValidateNonNegInt LOG_RETENTION_DAYS "%CFG_LOG_RETENTION_DAYS%" || exit /b 1
call :ValidateNonNegInt MAX_FILES_TO_DELETE_PER_RUN "%CFG_MAX_FILES_TO_DELETE_PER_RUN%" || exit /b 1
exit /b 0

:ValidateBool
if /i "%~2"=="true" exit /b 0
if /i "%~2"=="false" exit /b 0
echo [FATAL] %~1 must be true or false ^(got "%~2"^). 1>&2
exit /b 1

:ValidateNonNegInt
set "VNI_NAME=%~1"
set "VNI_VAL=%~2"
if "%VNI_VAL%"=="" (
    echo [FATAL] %VNI_NAME% must be a non-negative integer. 1>&2
    exit /b 1
)
echo %VNI_VAL%| "%FINDSTR_EXE%" /R "^[0-9][0-9]*$" >nul 2>&1
if errorlevel 1 (
    echo [FATAL] %VNI_NAME% must be a non-negative integer ^(got "%VNI_VAL%"^). 1>&2
    exit /b 1
)
exit /b 0


rem ============================================================================
rem PATH, LOGGING, TIMESTAMP & BIG-INTEGER UTILITIES
rem ============================================================================

:BuildDestDir
set "BDD_RELDIR=%~1"
if /i "%CFG_PRESERVE_FOLDER_STRUCTURE%"=="true" (
    if "%USE_SOURCE_PREFIX%"=="1" (
        if "%BDD_RELDIR%"=="" (
            set "%~2=%CFG_ARCHIVE_FOLDER%\%CUR_SRC_LABEL%"
        ) else (
            set "%~2=%CFG_ARCHIVE_FOLDER%\%CUR_SRC_LABEL%\%BDD_RELDIR%"
        )
    ) else (
        if "%BDD_RELDIR%"=="" (
            set "%~2=%CFG_ARCHIVE_FOLDER%"
        ) else (
            set "%~2=%CFG_ARCHIVE_FOLDER%\%BDD_RELDIR%"
        )
    )
) else (
    set "%~2=%CFG_ARCHIVE_FOLDER%"
)
exit /b 0

:GetUniqueFilePath
set "GUP_DESIRED=%~1"
if not exist "%GUP_DESIRED%" (
    set "%~2=%GUP_DESIRED%"
    exit /b 0
)
for %%P in ("%GUP_DESIRED%") do (
    set "GUP_DIR=%%~dpP"
    set "GUP_BASE=%%~nP"
    set "GUP_EXT=%%~xP"
)
if "%GUP_DIR:~-1%"=="\" set "GUP_DIR=%GUP_DIR:~0,-1%"
set "GUP_CAND=%GUP_DIR%\%GUP_BASE%_%RUN_STAMP%%GUP_EXT%"
if not exist "%GUP_CAND%" (
    set "%~2=%GUP_CAND%"
    exit /b 0
)
set "GUP_IDX=1"
:GetUniqueLoop
set "GUP_CAND=%GUP_DIR%\%GUP_BASE%_%RUN_STAMP%_%GUP_IDX%%GUP_EXT%"
if not exist "%GUP_CAND%" (
    set "%~2=%GUP_CAND%"
    exit /b 0
)
set /a "GUP_IDX+=1"
goto :GetUniqueLoop

:GetRelativePath
setlocal EnableDelayedExpansion
set "GRP_BASE=%~1"
set "GRP_FULL=%~2"
if not "!GRP_BASE:~-1!"=="\" set "GRP_BASE=!GRP_BASE!\"
call :StrLen "!GRP_BASE!" GRP_LEN
set "GRP_REL=!GRP_FULL:~%GRP_LEN%!"
for /f "delims=" %%R in ("!GRP_REL!") do (
    endlocal
    set "%~3=%%R"
)
exit /b 0

:GetParentRelDir
setlocal EnableDelayedExpansion
set "GPR_IN=%~1"
set "GPR_OUT="
set "GPR_WORK=!GPR_IN!"
:GprLoop
for /f "tokens=1* delims=\" %%A in ("!GPR_WORK!") do (
    if "%%B"=="" (
        goto :GprDone
    ) else (
        if "!GPR_OUT!"=="" (
            set "GPR_OUT=%%A"
        ) else (
            set "GPR_OUT=!GPR_OUT!\%%A"
        )
        set "GPR_WORK=%%B"
        goto :GprLoop
    )
)
:GprDone
endlocal & set "%~2=%GPR_OUT%"
exit /b 0

:StrLen
setlocal EnableDelayedExpansion
set "SL_S=#%~1"
set "SL_LEN=0"
for %%P in (4096 2048 1024 512 256 128 64 32 16 8 4 2 1) do (
    if "!SL_S:~%%P,1!" NEQ "" (
        set /a "SL_LEN+=%%P"
        set "SL_S=!SL_S:~%%P!"
    )
)
endlocal & set "%~2=%SL_LEN%"
exit /b 0

:NormalizePath
set "NP_VAL=%~2"
for %%I in ("%NP_VAL%") do set "NP_VAL=%%~fI"
if "%NP_VAL:~-1%"=="\" if not "%NP_VAL:~-2%"==":\" set "NP_VAL=%NP_VAL:~0,-1%"
set "%~1=%NP_VAL%"
exit /b 0

:TrimVar
setlocal EnableDelayedExpansion
set "TV_S=!%~1!"
:TrimVarLeft
if "!TV_S!"=="" goto :TrimVarDone
if "!TV_S:~0,1!"==" " set "TV_S=!TV_S:~1!" & goto :TrimVarLeft
if "!TV_S:~0,1!"=="	" set "TV_S=!TV_S:~1!" & goto :TrimVarLeft
:TrimVarRight
if "!TV_S!"=="" goto :TrimVarDone
if "!TV_S:~-1!"==" " set "TV_S=!TV_S:~0,-1!" & goto :TrimVarRight
if "!TV_S:~-1!"=="	" set "TV_S=!TV_S:~0,-1!" & goto :TrimVarRight
:TrimVarDone
if "!TV_S!"=="" (
    endlocal & set "%~1="
) else (
    for /f "delims=" %%R in ("!TV_S!") do (
        endlocal & set "%~1=%%R"
    )
)
exit /b 0

:TrimString
setlocal EnableDelayedExpansion
set "TS_S=%~2"
:TrimLeft
if "!TS_S!"=="" goto :TrimDone
if "!TS_S:~0,1!"==" " set "TS_S=!TS_S:~1!" & goto :TrimLeft
if "!TS_S:~0,1!"=="	" set "TS_S=!TS_S:~1!" & goto :TrimLeft
:TrimRight
if "!TS_S!"=="" goto :TrimDone
if "!TS_S:~-1!"==" " set "TS_S=!TS_S:~0,-1!" & goto :TrimRight
if "!TS_S:~-1!"=="	" set "TS_S=!TS_S:~0,-1!" & goto :TrimRight
:TrimDone
endlocal & set "%~1=%TS_S%"
exit /b 0

:LogEntry
set "LE_ACT=%~1"
set "LE_ORIG=%~2"
set "LE_DEST=%~3"
set "LE_OSZ=%~4"
set "LE_ASZ=%~5"
set "LE_MSG=%~6"
set "LE_DM=%~7"
if "%LE_DM%"=="" set "LE_DM=-"
rem Fast timestamp (zero child process spawns unless calendar date rolled over)
if not "%DATE%"=="%_CACHED_RAW_DATE%" (
    call :ResolveIsoDate _CACHED_ISO_DATE
    set "_CACHED_RAW_DATE=%DATE%"
)
set "LE_TIME=%TIME: =0%"
set "LE_TIME=%LE_TIME:,=.%"
setlocal EnableDelayedExpansion
set "LE_LINE=!_CACHED_ISO_DATE! !LE_TIME! | !LE_DM! | !LE_ACT! | !LE_ORIG! | !LE_DEST! | !LE_OSZ! | !LE_ASZ! | !LE_MSG!"
>> "!LOG_FILE!" echo(!LE_LINE!
if "!VERBOSE!"=="1" echo(!LE_LINE!
endlocal
exit /b 0

:GetIsoDateTime
call :ResolveIsoDate _GID_DATE
set "_CACHED_ISO_DATE=%_GID_DATE%"
set "_CACHED_RAW_DATE=%DATE%"
set "_GID_T=%TIME: =0%"
set "_GID_T=%_GID_T:,=.%"
set "_GID_HH=%_GID_T:~0,2%"
set "_GID_MM=%_GID_T:~3,2%"
set "_GID_SS=%_GID_T:~6,2%"
set "_GID_CC=%_GID_T:~9,2%"
set /a "_GID_CS=(((1%_GID_HH%-100)*3600 + (1%_GID_MM%-100)*60 + (1%_GID_SS%-100))*100) + (1%_GID_CC%-100)"
set "%~1=%_GID_DATE%"
set "%~2=%_GID_T%"
set "%~3=%_GID_DATE%_%_GID_HH%%_GID_MM%%_GID_SS%"
set "%~4=%_GID_CS%"
exit /b 0

:ResolveIsoDate
rem Parses local %DATE% using HKCU\Control Panel\International\sShortDate (works
rem across yyyy-MM-dd, M/d/yyyy, dd.MM.yyyy, dd/MM/yyyy, etc. without wmic/PowerShell).
rem Falls back to robocopy /TS UTC date if registry lookup is unavailable.
setlocal EnableDelayedExpansion
set "RID_FMT="
for /f "tokens=2*" %%A in ('reg query "HKCU\Control Panel\International" /v sShortDate 2^>nul ^| "%FINDSTR_EXE%" /i "sShortDate"') do set "RID_FMT=%%B"

set "RID_RAW=%DATE%"
rem Strip leading day-of-week token if present (e.g., "Wed 12/09/2026" -> "12/09/2026")
for /f "tokens=1,2" %%A in ("!RID_RAW!") do (
    if not "%%B"=="" (
        echo %%A| "%FINDSTR_EXE%" /R "^[0-9]" >nul 2>&1
        if errorlevel 1 set "RID_RAW=%%B"
    )
)

set "RID_Y="
set "RID_M="
set "RID_D="

if not "!RID_FMT!"=="" (
    for /f "tokens=1,2,3 delims=/-., " %%A in ("!RID_FMT!") do (
        set "F1=%%A"
        set "F2=%%B"
        set "F3=%%C"
    )
    for /f "tokens=1,2,3 delims=/-., " %%A in ("!RID_RAW!") do (
        set "V1=%%A"
        set "V2=%%B"
        set "V3=%%C"
    )
    if /i "!F1:~0,1!"=="y" set "RID_Y=!V1!"
    if /i "!F1:~0,1!"=="M" set "RID_M=!V1!"
    if /i "!F1:~0,1!"=="d" set "RID_D=!V1!"
    if /i "!F2:~0,1!"=="y" set "RID_Y=!V2!"
    if /i "!F2:~0,1!"=="M" set "RID_M=!V2!"
    if /i "!F2:~0,1!"=="d" set "RID_D=!V2!"
    if /i "!F3:~0,1!"=="y" set "RID_Y=!V3!"
    if /i "!F3:~0,1!"=="M" set "RID_M=!V3!"
    if /i "!F3:~0,1!"=="d" set "RID_D=!V3!"
)

rem Fallback: extract guaranteed YYYY/MM/DD from robocopy /TS on FileArchiver.lock
if "!RID_Y!"=="" (
    for /f "tokens=1" %%A in ('%ROBO_EXE% "%CFG_LOGS_FOLDER%" "%CFG_LOGS_FOLDER%\.__fa_nonexistent_dst__" "FileArchiver.lock" /L /TS /NS /NC /NDL /NJH /NJS /NP /R:0 /W:0 2^>nul') do (
        for /f "tokens=1,2,3 delims=/" %%X in ("%%A") do (
            set "RID_Y=%%X"
            set "RID_M=%%Y"
            set "RID_D=%%Z"
        )
    )
)

if "!RID_M:~1,1!"=="" set "RID_M=0!RID_M!"
if "!RID_D:~1,1!"=="" set "RID_D=0!RID_D!"
set "RID_OUT=!RID_Y!-!RID_M!-!RID_D!"
endlocal & set "%~1=%RID_OUT%"
exit /b 0

:ComputeDuration
setlocal EnableDelayedExpansion
set /a "CD_DIFF=%~2 - %~1"
if !CD_DIFF! LSS 0 set /a "CD_DIFF+=8640000"
set /a "CD_SEC=CD_DIFF / 100"
set /a "CD_CS=CD_DIFF %% 100"
set /a "CD_HH=CD_SEC / 3600"
set /a "CD_MM=(CD_SEC %% 3600) / 60"
set /a "CD_SS=CD_SEC %% 60"
if !CD_HH! LSS 10 set "CD_HH=0!CD_HH!"
if !CD_MM! LSS 10 set "CD_MM=0!CD_MM!"
if !CD_SS! LSS 10 set "CD_SS=0!CD_SS!"
if !CD_CS! LSS 10 set "CD_CS=0!CD_CS!"
endlocal & set "%~3=%CD_HH%:%CD_MM%:%CD_SS%.%CD_CS%"
exit /b 0

rem Arbitrary-precision unsigned decimal addition (avoids 32-bit set /a 2GB overflow)
:AddBigInt
setlocal EnableDelayedExpansion
set "ABI_A=%~1"
set "ABI_B=%~2"
if "!ABI_A!"=="" set "ABI_A=0"
if "!ABI_B!"=="" set "ABI_B=0"
set "ABI_RES="
set "ABI_CARRY=0"
:AbiLoop
if "!ABI_A!"=="" if "!ABI_B!"=="" if "!ABI_CARRY!"=="0" goto :AbiDone
set "CA=0"
set "CB=0"
if not "!ABI_A!"=="" (
    set "CA=!ABI_A:~-8!"
    set "ABI_A=!ABI_A:~0,-8!"
)
if not "!ABI_B!"=="" (
    set "CB=!ABI_B:~-8!"
    set "ABI_B=!ABI_B:~0,-8!"
)
rem Handle safe 8-digit chunk addition without leading-zero octal interpretation
call :StripLeadingZeros CA "!CA!"
call :StripLeadingZeros CB "!CB!"
set /a "CSUM=CA + CB + ABI_CARRY"
if !CSUM! GEQ 100000000 (
    set "ABI_CARRY=1"
    set /a "CSUM-=100000000"
) else (
    set "ABI_CARRY=0"
)
set "CPAD=00000000!CSUM!"
set "CPAD=!CPAD:~-8!"
set "ABI_RES=!CPAD!!ABI_RES!"
goto :AbiLoop
:AbiDone
call :StripLeadingZeros ABI_RES "!ABI_RES!"
endlocal & set "%~3=%ABI_RES%"
exit /b 0

:SubBigInt
rem Computes A - B for non-negative decimal integers, returning "-N" if B > A.
setlocal EnableDelayedExpansion
set "SBI_A=%~1"
set "SBI_B=%~2"
call :StripLeadingZeros SBI_A "!SBI_A!"
call :StripLeadingZeros SBI_B "!SBI_B!"
call :CmpBigInt "!SBI_A!" "!SBI_B!" SBI_CMP
if "!SBI_CMP!"=="0" (
    endlocal & set "%~3=0"
    exit /b 0
)
set "SBI_SIGN="
if "!SBI_CMP!"=="-1" (
    set "SBI_SIGN=-"
    set "SBI_T=!SBI_A!"
    set "SBI_A=!SBI_B!"
    set "SBI_B=!SBI_T!"
)
set "SBI_RES="
set "SBI_BORROW=0"
:SbiLoop
if "!SBI_A!"=="" if "!SBI_B!"=="" goto :SbiDone
set "CA=0"
set "CB=0"
if not "!SBI_A!"=="" (
    set "CA=!SBI_A:~-8!"
    set "SBI_A=!SBI_A:~0,-8!"
)
if not "!SBI_B!"=="" (
    set "CB=!SBI_B:~-8!"
    set "SBI_B=!SBI_B:~0,-8!"
)
call :StripLeadingZeros CA "!CA!"
call :StripLeadingZeros CB "!CB!"
set /a "CDIFF=CA - CB - SBI_BORROW"
if !CDIFF! LSS 0 (
    set /a "CDIFF+=100000000"
    set "SBI_BORROW=1"
) else (
    set "SBI_BORROW=0"
)
set "CPAD=00000000!CDIFF!"
set "CPAD=!CPAD:~-8!"
set "SBI_RES=!CPAD!!SBI_RES!"
goto :SbiLoop
:SbiDone
call :StripLeadingZeros SBI_RES "!SBI_RES!"
endlocal & set "%~3=%SBI_SIGN%%SBI_RES%"
exit /b 0

:AddSignedBigInt
setlocal EnableDelayedExpansion
set "ASB_A=%~1"
set "ASB_B=%~2"
if "!ASB_A:~0,1!"=="-" (
    set "ASB_ABS=!ASB_A:~1!"
    call :SubBigInt "!ASB_B!" "!ASB_ABS!" ASB_OUT
) else (
    call :AddBigInt "!ASB_A!" "!ASB_B!" ASB_OUT
)
endlocal & set "%~3=%ASB_OUT%"
exit /b 0

:CmpBigInt
setlocal EnableDelayedExpansion
set "CBI_A=%~1"
set "CBI_B=%~2"
call :StrLen "!CBI_A!" LA
call :StrLen "!CBI_B!" LB
if !LA! GTR !LB! ( endlocal & set "%~3=1" & exit /b 0 )
if !LA! LSS !LB! ( endlocal & set "%~3=-1" & exit /b 0 )
if "!CBI_A!"=="!CBI_B!" ( endlocal & set "%~3=0" & exit /b 0 )
if "!CBI_A!" GTR "!CBI_B!" ( endlocal & set "%~3=1" & exit /b 0 )
endlocal & set "%~3=-1"
exit /b 0

:StripLeadingZeros
setlocal EnableDelayedExpansion
set "SLZ_S=%~2"
if "!SLZ_S!"=="" set "SLZ_S=0"
:SlzLoop
if "!SLZ_S:~1,1!"=="" goto :SlzDone
if "!SLZ_S:~0,1!"=="0" set "SLZ_S=!SLZ_S:~1!" & goto :SlzLoop
:SlzDone
endlocal & set "%~1=%SLZ_S%"
exit /b 0
