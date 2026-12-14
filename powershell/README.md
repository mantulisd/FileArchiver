# FileArchiver — Two-Stage File Compression, Archival & Deletion Workflow

A production-ready PowerShell script for **Windows 11** (**PowerShell 7+** and **Windows PowerShell 5.1** compatible) that automates periodic file compression, integrity-verified archival, and retention-based cleanup across thousands of files.

---

## Table of Contents

- [What It Does](#what-it-does)
- [Project Files](#project-files)
- [Requirements](#requirements)
- [Detailed Workflow Specification](#detailed-workflow-specification)
  - [Stage 1: Compress, Verify & Remove Source Files](#stage-1-compress-verify--remove-source-files)
  - [Stage 2: Purge Expired Archives, Empty Folders & Old Logs](#stage-2-purge-expired-archives-empty-folders--old-logs)
- [Configuration Specification (`config.json`)](#configuration-specification-configjson)
  - [Configuration Examples](#configuration-examples)
- [How to Use](#how-to-use)
  - [1. Configure `config.json`](#1-configure-configjson)
  - [2. Safe Dry-Run (`-WhatIf`)](#2-safe-dry-run--whatif)
  - [3. Run Manually](#3-run-manually)
  - [4. Automate with Windows Task Scheduler](#4-automate-with-windows-task-scheduler)
- [Logging & Audit Specification](#logging--audit-specification)
  - [Action Types](#action-types)
  - [Example Log Output](#example-log-output)
- [Safety, Performance & Reliability](#safety-performance--reliability)
- [Exit Codes](#exit-codes)
- [Troubleshooting](#troubleshooting)

---

## What It Does

FileArchiver runs a safe, automated **two-stage retention lifecycle** designed for high-volume folders (logs, exports, CSV reports, telemetry, etc.):

```text
┌────────────────────────────────────────────────────────────────────────────┐
│  STAGE 1: Archive Aging Source Files                                       │
│  SourceFolders ──► Filter (Name + Age) ──► Zip (.tmp) ──► Verification Gate│
│                                                               │            │
│                                              [PASS] ──────────┴──► [FAIL]  │
│                                                │                     │     │
│                                       Promote to .zip        Delete .tmp   │
│                                       Delete source file     Keep source   │
└────────────────────────────────────────────────────────────────────────────┘
                                       │
                                       ▼
┌────────────────────────────────────────────────────────────────────────────┐
│  STAGE 2: Retention Purge & Housekeeping                                   │
│  1. Delete .zip archives in ArchiveFolder older than DaysBeforeDelete      │
│  2. Remove empty subdirectories in ArchiveFolder / SourceFolders (optional)│
│  3. Delete old FileArchiver logs in LogsFolder older than LogRetentionDays │
│  4. Write final Run Summary block and release lock file                    │
└────────────────────────────────────────────────────────────────────────────┘
```

---

## Project Files

| File | Description |
| :--- | :--- |
| `Invoke-FileArchiver.ps1` | Main two-stage archival, verification, purge, and logging script. |
| `config.json` | External JSON configuration loaded automatically from the script directory (or via `-ConfigPath`). |
| `Register-FileArchiverTask.ps1` | Helper script to register `Invoke-FileArchiver.ps1` as an automated Windows Scheduled Task. |
| `README.md` | Full specification and usage documentation. |

---

## Requirements

- **Operating System:** Windows 11 (also compatible with Windows 10 / Windows Server 2016+).
- **PowerShell:** PowerShell 7+ (`pwsh.exe`) **or** Windows PowerShell 5.1 (`powershell.exe`).
- **Permissions:**
  - Read/Write/Delete permissions on configured `SourceFolders`, `ArchiveFolder`, and `LogsFolder`.
  - Elevated Administrator PowerShell session when registering a Scheduled Task via `Register-FileArchiverTask.ps1`.

---

## Detailed Workflow Specification

### Stage 1: Compress, Verify & Remove Source Files

1. **Fast, Low-Memory Scanning**
   - Enumerates files lazily using `[System.IO.Directory]::EnumerateFiles` and an iterative directory stack (avoiding `Get-ChildItem` memory bloat on thousands of files).
   - Skips symbolic links / directory junctions (reparse points) to prevent infinite recursion or deleting files outside the intended tree.
   - Automatically skips `ArchiveFolder` and `LogsFolder` if either happens to be nested inside a configured `SourceFolder`.
2. **Filtering**
   - **Filename Filter:** Matches against each file's basename (case-insensitive) using either:
     - `Wildcard` (e.g., `*_report*.csv`), or
     - `Regex` (e.g., `^log_\d{8}\.txt$`).
   - **Age Filter & Oldest-First Ordering:** Compares either `CreationTime` or `LastWriteTime` against `RunStart - DaysBeforeArchive`, then sorts all matching candidates chronologically (oldest first across all `SourceFolders`, and oldest first in Stage 2 `ArchiveFolder` cleanup) before applying `MaxFilesToDeletePerRun`.
3. **High-Speed Compression (`[System.IO.Compression.ZipFile]`)**
   - Opens each source file with `FileShare.None` (exclusive read lock) so files actively held open or being written to by another process are cleanly skipped (`SKIPPED_LOCKED`) without corrupting the archive or halting the batch.
   - Streams bytes using a reusable 64 KB buffer into an atomic `.tmp` archive at `CompressionLevel::Optimal`.
   - Clamps file timestamps to the valid ZIP/DOS range (`1980-01-01` to `2107-12-31`).
   - Supports two archive modes:
     - **`IndividualZip`**: One `.zip` per source file (e.g., `report1.csv.zip`). When `PreserveFolderStructure` is `true`, relative folder trees (and source-root labels when multiple `SourceFolders` are configured) are mirrored inside `ArchiveFolder`. If a `.zip` with the same name already exists, a timestamp suffix (`_YYYYMMDD_HHmmss`) is appended so existing archives are never overwritten.
     - **`BatchZip`**: Bundles all matching unlocked files from the run into a single timestamped archive (`Archive_YYYY-MM-DD_HHmmss.zip`) in `ArchiveFolder`. Duplicate filenames (when `PreserveFolderStructure` is `false`) are automatically disambiguated (`name_2.ext`, `name_3.ext`, etc.).
4. **Strict Verification Gate (Zero Data Loss Guarantee)**
   - Before **any** original source file is deleted, the `.tmp` archive must pass every check in `Test-ZipArchiveIntegrity`:
     1. Archive file exists on disk and size is `> 0` bytes.
     2. Archive opens cleanly via `[System.IO.Compression.ZipFile]::OpenRead`.
     3. Entry count matches the exact number of staged files.
     4. Every expected entry exists and its uncompressed `Length` matches the original source file size.
     5. Every entry stream is fully read end-to-end to validate Deflate decompression and CRC32 integrity.
   - Only after all checks succeed is the `.tmp` file atomically promoted (`[System.IO.File]::Move`) to its final `.zip` path, and only then are the source file(s) deleted.
   - If compression or verification fails, the `.tmp` archive is deleted, an `ERROR` is logged, and **the original source file(s) are never deleted**.
   - In `IndividualZip` mode, if deleting the source file fails (for example, it became locked right after verification), the newly created `.zip` is rolled back so the next run processes it cleanly without duplicates.

### Stage 2: Purge Expired Archives, Empty Folders & Old Logs

1. **Purge Expired `.zip` Archives**
   - Scans `ArchiveFolder` (including nested subdirectories) for `*.zip` files whose `LastWriteTime` is older than `DaysBeforeDelete` days and permanently deletes them (`ARCHIVE_DELETED`).
   - Locked `.zip` files are logged as `SKIPPED_LOCKED` without interrupting the remaining cleanup.
2. **Empty Subdirectory Cleanup (Optional)**
   - If `CleanEmptyArchiveSubfolders` is `true`, traverses `ArchiveFolder` bottom-up (deepest folders first) and removes empty subdirectories (`EMPTY_DIR_REMOVED`).
   - If `CleanEmptySourceSubfolders` is `true`, traverses each folder in `SourceFolders` bottom-up and removes empty subdirectories.
   - **Never** deletes any root `SourceFolder`, the root `ArchiveFolder`, or `LogsFolder`.
3. **Log Retention Cleanup**
   - Scans `LogsFolder` for `FileArchiver_*.log` and `FileArchiver_*.csv` files whose `LastWriteTime` is older than `LogRetentionDays` (excluding the active run's log) and deletes them (`LOG_DELETED`).

---

## Configuration Specification (`config.json`)

The script looks for `config.json` in its own directory by default (override with `-ConfigPath`). If `config.json` is missing—or if individual keys are omitted—the script falls back to the `$DefaultConfig` block at the top of `Invoke-FileArchiver.ps1`.

| Key | Type | Default | Allowed Values / Format | Description |
| :--- | :--- | :--- | :--- | :--- |
| `SourceFolders` | `string[]` | `["C:\\Data\\Incoming"]` | One or more folder paths | Source directories to scan for aging files. |
| `ArchiveFolder` | `string` | `"C:\\Data\\Archive"` | Directory path | Destination folder where `.zip` archives are stored (auto-created if missing). |
| `LogsFolder` | `string` | `"C:\\Data\\Logs\\FileArchiver"` | Directory path | Folder where per-run audit logs and `FileArchiver.lock` are saved (auto-created if missing). |
| `IncludeSubfolders` | `bool` | `true` | `true` / `false` | When `true`, recursively scans subdirectories of `SourceFolders`. |
| `NameFilterMode` | `string` | `"Wildcard"` | `"Wildcard"` or `"Regex"` | Matching engine used for `NamePattern`. |
| `NamePattern` | `string` | `"*_report*.csv"` | Wildcard or .NET Regex | Case-insensitive pattern matched against file names (not full paths). |
| `DateCriteria` | `string` | `"LastWriteTime"` | `"CreationTime"` or `"LastWriteTime"` | File timestamp property evaluated against `DaysBeforeArchive`. |
| `DaysBeforeArchive` | `int` | `30` | Non-negative integer (`>= 0`) | Files older than this many days are compressed, verified, and removed from source. |
| `ArchiveMode` | `string` | `"IndividualZip"` | `"IndividualZip"` or `"BatchZip"` | `IndividualZip` creates one `.zip` per file; `BatchZip` creates one timestamped `.zip` per run. |
| `DaysBeforeDelete` | `int` | `90` | Non-negative integer (`>= 0`) | `.zip` archives in `ArchiveFolder` older than this many days are permanently deleted. |
| `LogRetentionDays` | `int` | `180` | Non-negative integer (`>= 0`) | `FileArchiver_*` log files in `LogsFolder` older than this many days are deleted. |
| `MaxFilesToDeletePerRun` | `int` | `1000` | Non-negative integer (`0` = unlimited) | Safety cap on the maximum total number of files deleted in a single run across Stage 1 (source removals) and Stage 2 (expired archive purges). Once reached, remaining files are deferred to the next run. |
| `PreserveFolderStructure` | `bool` | `true` | `true` / `false` | Mirrors relative subfolder paths inside `ArchiveFolder` (`IndividualZip`) or ZIP entry paths (`BatchZip`). |
| `CleanEmptyArchiveSubfolders` | `bool` | `true` | `true` / `false` | Removes empty subdirectories left behind in `ArchiveFolder` after purging expired zips. |
| `CleanEmptySourceSubfolders` | `bool` | `false` | `true` / `false` | Removes empty subdirectories left behind in `SourceFolders` after archiving files. |

> **Note on JSON Backslashes:** In JSON files, Windows backslashes must be escaped as `\\` (for example, `"C:\\Data\\Incoming"`).

### Configuration Examples

**Example 1: Individual ZIP per CSV report (Wildcard + Modified Date)**
```json
{
  "SourceFolders": [
    "C:\\Data\\Incoming",
    "C:\\Data\\Exports"
  ],
  "ArchiveFolder": "C:\\Data\\Archive",
  "LogsFolder": "C:\\Data\\Logs\\FileArchiver",
  "IncludeSubfolders": true,
  "NameFilterMode": "Wildcard",
  "NamePattern": "*_report*.csv",
  "DateCriteria": "LastWriteTime",
  "DaysBeforeArchive": 30,
  "ArchiveMode": "IndividualZip",
  "DaysBeforeDelete": 90,
  "LogRetentionDays": 180,
  "MaxFilesToDeletePerRun": 1000,
  "PreserveFolderStructure": true,
  "CleanEmptyArchiveSubfolders": true,
  "CleanEmptySourceSubfolders": false
}
```

**Example 2: Single Daily Batch ZIP of Application Logs (Regex + Creation Date)**
```json
{
  "SourceFolders": [
    "D:\\AppLogs"
  ],
  "ArchiveFolder": "D:\\AppLogs_Archive",
  "LogsFolder": "D:\\AutomationLogs\\FileArchiver",
  "IncludeSubfolders": true,
  "NameFilterMode": "Regex",
  "NamePattern": "^log_\\d{8}\\.txt$",
  "DateCriteria": "CreationTime",
  "DaysBeforeArchive": 14,
  "ArchiveMode": "BatchZip",
  "DaysBeforeDelete": 365,
  "LogRetentionDays": 180,
  "MaxFilesToDeletePerRun": 5000,
  "PreserveFolderStructure": true,
  "CleanEmptyArchiveSubfolders": true,
  "CleanEmptySourceSubfolders": true
}
```

---

## How to Use

### 1. Configure `config.json`

Edit `config.json` in the script folder with your target paths, pattern, and retention thresholds.

### 2. Safe Dry-Run (`-WhatIf`)

Always test a new configuration with `-WhatIf -Verbose` first. This evaluates all filters and logs what **would** happen without creating any `.zip` archives or deleting any files, folders, or old logs:

```powershell
cd C:\Software\files-remover\powershell
.\Invoke-FileArchiver.ps1 -WhatIf -Verbose
```

### 3. Run Manually

Run using the default `config.json` in the script's directory:

```powershell
.\Invoke-FileArchiver.ps1 -Verbose
```

Or specify an explicit configuration file (useful for managing multiple independent retention policies with one script):

```powershell
.\Invoke-FileArchiver.ps1 -ConfigPath "C:\Configs\finance-reports.json"
```

### 4. Automate with Windows Task Scheduler

#### Option A: Use the Included Registration Script (Recommended)

Open an **Administrator PowerShell** prompt and run:

```powershell
cd C:\Software\files-remover\powershell
.\Register-FileArchiverTask.ps1 -RunAt '02:00' -RunAsSystem
```

Parameters supported by `Register-FileArchiverTask.ps1`:

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `-TaskName` | `FileArchiver-TwoStageWorkflow` | Name of the Scheduled Task in Windows Task Scheduler. |
| `-ScriptPath` | `.\Invoke-FileArchiver.ps1` | Full path to the archiver script. |
| `-ConfigPath` | `.\config.json` | Full path to the configuration JSON file. |
| `-RunAt` | `02:00` | Daily execution time (24-hour `HH:mm`). |
| `-RunAsSystem` | *(off)* | Runs as `NT AUTHORITY\SYSTEM` (highest privileges, runs when no user is logged in). Omit to run as the current user with `S4U` logon. |

The helper automatically uses **PowerShell 7+ (`pwsh.exe`)** if installed, and otherwise falls back to **Windows PowerShell 5.1 (`powershell.exe`)**.

#### Option B: Direct PowerShell Registration Command

```powershell
$scriptPath = 'C:\Software\files-remover\powershell\Invoke-FileArchiver.ps1'
$configPath = 'C:\Software\files-remover\powershell\config.json'
$exe        = if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { (Get-Command pwsh.exe).Source } else { "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }

$action    = New-ScheduledTaskAction -Execute $exe -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`" -ConfigPath `"$configPath`"" -WorkingDirectory (Split-Path $scriptPath -Parent)
$trigger   = New-ScheduledTaskTrigger -Daily -At '02:00'
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 4)
$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest

Register-ScheduledTask -TaskName 'FileArchiver-TwoStageWorkflow' -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Two-stage file compression, archival, and expiration cleanup workflow.' -Force
```

#### Useful Task Management Commands

```powershell
# Trigger an immediate test run in the background
Start-ScheduledTask -TaskName 'FileArchiver-TwoStageWorkflow'

# Check last run time and exit code (LastTaskResult)
Get-ScheduledTaskInfo -TaskName 'FileArchiver-TwoStageWorkflow'

# Remove the scheduled task
Unregister-ScheduledTask -TaskName 'FileArchiver-TwoStageWorkflow' -Confirm:$false
```

---

## Logging & Audit Specification

Each execution creates a UTF-8 (no BOM) timestamped log file in `LogsFolder`:

```text
<LogsFolder>\FileArchiver_YYYY-MM-DD_HHmmss.log
```

Every file action is streamed to disk immediately as a pipe-delimited record:

```text
Timestamp | DateModified | Action | OriginalPath | DestinationPath | OriginalSizeBytes | CompressedSizeBytes | Details
```

### Action Types

| Action | Meaning |
| :--- | :--- |
| `ZIPPED_AND_REMOVED` | Source file was compressed, passed the Verification Gate, and was deleted. |
| `ARCHIVE_DELETED` | Expired `.zip` archive in `ArchiveFolder` exceeded `DaysBeforeDelete` and was permanently deleted. |
| `SKIPPED_LOCKED` | File or directory was locked / in use by another process (`ERROR_SHARING_VIOLATION` / `ERROR_LOCK_VIOLATION`); skipped safely without stopping the batch. |
| `ERROR` | Non-lock error (e.g., access denied, missing source folder, verification failure). Original source file is preserved on compression/verification errors. |
| `EMPTY_DIR_REMOVED` | Empty subdirectory removed during Stage 2 cleanup. |
| `LOG_DELETED` | Expired `FileArchiver_*` log file removed after exceeding `LogRetentionDays`. |
| `LIMIT_REACHED` | `MaxFilesToDeletePerRun` safety cap was reached; remaining matching files or expired archives are deferred to the next run. |
| `WHATIF_*` | Dry-run preview entry recorded when executed with `-WhatIf` (`WHATIF_ZIP_AND_REMOVE`, `WHATIF_ARCHIVE_DELETED`, `WHATIF_REMOVE_EMPTY_DIR`, `WHATIF_LOG_DELETED`). |

### Example Log Output

```text
================================================================================
FileArchiver Execution Log
================================================================================
RunStart             : 2026-12-08 02:00:01.114
Host / User          : WIN11-PROD01 / SYSTEM (PID: 8420)
PowerShell Version   : 7.4.6
Config Source        : C:\Software\files-remover\powershell\config.json
WhatIf (Dry-Run)     : False
ArchiveMode          : IndividualZip
NameFilter           : Wildcard -> '*_report*.csv'
DateCriteria         : LastWriteTime (Archive > 30d | Delete Archive > 90d | Delete Logs > 180d)
MaxFilesToDeleteRun  : 1000
ArchiveFolder        : C:\Data\Archive
SourceFolders        : C:\Data\Incoming; C:\Data\Exports
--------------------------------------------------------------------------------
Timestamp | DateModified | Action | OriginalPath | DestinationPath | OriginalSizeBytes | CompressedSizeBytes | Details
2026-12-08 02:00:01.210 | 2026-11-01 14:22:10 | ZIPPED_AND_REMOVED | C:\Data\Incoming\q1_report.csv | C:\Data\Archive\Incoming\q1_report.csv.zip | 4015 | 318 | Archive verified and source removed
2026-12-08 02:00:01.215 | 2026-10-15 09:05:33 | SKIPPED_LOCKED | C:\Data\Exports\active_report.csv | C:\Data\Archive\Exports\active_report.csv.zip | 12800 | 0 | Source file is locked or in use: The process cannot access the file...
2026-12-08 02:00:01.229 | 2026-09-01 02:00:05 | ARCHIVE_DELETED | C:\Data\Archive\Old\jan_report.csv.zip | - | 98420 | 98420 | Expired archive older than 90 days
2026-12-08 02:00:01.233 | - | EMPTY_DIR_REMOVED | C:\Data\Archive\Old | - | 0 | 0 | Removed empty subdirectory
--------------------------------------------------------------------------------
=== RUN SUMMARY ===
Run End Time                : 2026-12-08 02:00:01.245
Total Duration              : 00:00:00.131 (0.13 seconds)
WhatIf (Dry-Run)            : False
Total Files Scanned         : 5
Total Files Matched         : 2
Total Files Zipped          : 1
Total Source Files Removed  : 1
Total Archives Created      : 1
Total Archives Purged       : 1
Total Files Deleted (S1+S2) : 2
Max Files Delete Limit      : 1000
Deletion Limit Reached      : False
Total Empty Dirs Removed    : 1
Total Expired Logs Purged   : 0
Original Source Size        : 3.92 KB (4,015 bytes)
Compressed Archive Size     : 318 B (318 bytes)
Space Saved (Compression)   : 3.61 KB (3,697 bytes | 92.08%)
Space Freed (Archive Purge) : 96.11 KB (98,420 bytes)
Total Net Space Freed       : 99.72 KB (102,117 bytes)
Skipped (Locked) Count      : 1
Errors Count                : 0
Exit Code                   : 0
================================================================================
```

---

## Safety, Performance & Reliability

- **Per-Run Deletion Cap (`MaxFilesToDeletePerRun`):** Limits the blast radius of any single execution (e.g., after a backlog or misconfigured pattern) by capping total file deletions across Stage 1 and Stage 2. Locked or errored files do not consume the budget, and deferred files are automatically processed on subsequent scheduled runs. Set to `0` for unlimited.
- **Overlap Prevention & Stale-Lock Auto-Recovery:** Holds an OS-level exclusive `FileStream` (`FileShare.None`) on `<LogsFolder>\FileArchiver.lock` for the full duration of the run. Overlapping runs immediately exit with code `2`. If a previous process crashes or the system reboots unexpectedly, Windows automatically releases the handle so the next scheduled run recovers without manual intervention.
- **High-Throughput Streaming:** Uses `[System.IO.Directory]::EnumerateFiles`, generic `List<T>` / `Stack<T>` / `HashSet<T>` collections, reusable 64 KB I/O buffers, and a single buffered `StreamWriter` for logging—eliminating `O(n²)` PowerShell array copies and repeated file open/close overhead.
- **Locale-Independent Formatting:** Numeric totals in the run summary use `InvariantCulture` formatting so logs remain clean and parseable regardless of Windows regional settings.

---

## Exit Codes

| Exit Code | Meaning |
| :---: | :--- |
| `0` | Completed successfully with zero errors (locked files logged as `SKIPPED_LOCKED` do not fail the run). |
| `1` | Completed with one or more non-fatal file or directory errors (inspect `ERROR` lines in the run log). |
| `2` | Skipped execution because another instance currently holds `FileArchiver.lock`. |
| `3` | Fatal configuration or initialization error (e.g., invalid JSON, invalid regex, missing `SourceFolders`). |

---

## Troubleshooting

- **Task Scheduler returns exit code `2`:** Another instance of `Invoke-FileArchiver.ps1` was still running when the trigger fired. This is expected collision protection; consider spacing the schedule further apart if batches routinely run longer than the interval.
- **Files are logged as `SKIPPED_LOCKED`:** Another application holds an open handle to those files. They are left untouched and will be archived automatically on the next run once released.
- **Accessing UNC / Network Shares from Task Scheduler:** The local `NT AUTHORITY\SYSTEM` account typically does not have access to remote SMB shares. When archiving UNC paths (`\\server\share\...`), register the task under a dedicated domain/service account with read/write/delete permissions on the share (or omit `-RunAsSystem` in `Register-FileArchiverTask.ps1`).
- **Execution Policy blocked during manual runs:** Run with `-ExecutionPolicy Bypass`, e.g.:
  ```powershell
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Software\files-remover\powershell\Invoke-FileArchiver.ps1" -WhatIf -Verbose
  ```
