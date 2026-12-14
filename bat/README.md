# FileArchiver (Pure Windows Batch `.bat` Edition)

A **zero-PowerShell**, production-ready Windows 11 Batch (`.bat`) implementation of the two-stage file archival, optional ZIP compression, and retention cleanup workflow. Designed for restricted environments where `powershell.exe` / `pwsh.exe` is disabled or blocked by policy.

---

## Key Capabilities

- **Zero PowerShell / Zero Third-Party Tools:** Uses only native `cmd.exe` and built-in Windows 11 System32 utilities (`tar.exe`, `robocopy.exe`, `findstr.exe`, `sort.exe`, `reg.exe`, `schtasks.exe`).
- **Oldest-First Processing Order:** Both Stage 1 (archiving/compression) and Stage 2 (expired archive deletion) sort matching files chronologically by `LastWriteTime` (oldest first across all configured `SOURCE_FOLDERS`).
- **Optional Native ZIP Compression (`ENABLE_ZIP`):**
  - `ENABLE_ZIP=true`: Uses native Windows 11 `tar.exe --format zip` (`bsdtar` / `libarchive`) in either `IndividualZip` (one `.zip` per file) or `BatchZip` (one timestamped `Archive_YYYY-MM-DD_HHmmss.zip` per run).
  - `ENABLE_ZIP=false`: Moves raw files directly into `ARCHIVE_FOLDER` (copy -> exact byte-size verification -> remove source).
- **Strict Verification Gate:** Never deletes original source files unless the archive passes non-zero size + full `tar.exe -xOf` decompression/CRC check (or exact byte-size match when `ENABLE_ZIP=false`).
- **Per-Run Deletion Safety Cap (`MAX_FILES_TO_DELETE_PER_RUN`):** Caps total file deletions across Stage 1 and Stage 2 per run (`0` = unlimited) and defers remaining files to subsequent runs (`LIMIT_REACHED`).
- **OS-Level Lock File (`FileArchiver.lock`):** Uses CMD stream redirection (`9>"%LOCK_FILE%"`) so overlapping scheduled runs exit with code `2` and stale locks from crashed processes recover automatically.
- **Locked File Resilience:** Detects in-use/locked files before moving or zipping (without modifying file timestamps) and logs `SKIPPED_LOCKED` without interrupting the batch.
- **64-Bit Safe Byte Totals:** Uses arbitrary-precision string math so byte summaries never overflow `cmd.exe`'s 32-bit `set /a` 2 GB limit.
- **Locale-Independent ISO Timestamps:** Works on Windows 11 24H2+ without deprecated `wmic.exe` or PowerShell.

---

## Files in `bat\`

| File | Description |
| :--- | :--- |
| `FileArchiver.bat` | Main two-stage archival, optional ZIP, verification, purge, and logging script. |
| `config.ini` | External `KEY=VALUE` configuration file (falls back to embedded defaults if omitted). |
| `Register-Task.bat` | Native `schtasks.exe` helper script to schedule automated daily background runs. |
| `README.md` | Documentation and configuration specification. |

---

## Configuration Reference (`bat\config.ini`)

| Key | Default | Values / Format | Description |
| :--- | :--- | :--- | :--- |
| `SOURCE_FOLDERS` | `C:\Data\Incoming` | Semicolon-separated paths | One or more source directories to monitor (`C:\A;C:\B`). |
| `ARCHIVE_FOLDER` | `C:\Data\Archive` | Directory path | Destination directory for archived files / `.zip` archives. |
| `LOGS_FOLDER` | `C:\Data\Logs\FileArchiver` | Directory path | Directory for per-run logs and `FileArchiver.lock`. |
| `INCLUDE_SUBFOLDERS` | `true` | `true` / `false` | Scan source subdirectories recursively (`/S`). |
| `NAME_FILTER_MODE` | `Wildcard` | `Wildcard` / `Regex` | `Wildcard` uses native `robocopy` matching; `Regex` uses `findstr /R /I`. |
| `NAME_PATTERN` | `*_report*.csv` | Pattern string | Filename pattern to match (e.g., `*_report*.csv` or `^log_[0-9][0-9]*\.txt$`). |
| `DAYS_BEFORE_ARCHIVE` | `30` | Non-negative integer | Archive files whose **Last Modified Date** is older than N days (`robocopy /MINAGE`). |
| `ENABLE_ZIP` | `true` | `true` / `false` | `true` = compress to `.zip` via `tar.exe`; `false` = move raw files directly to `ARCHIVE_FOLDER`. |
| `ARCHIVE_MODE` | `IndividualZip` | `IndividualZip` / `BatchZip` | Used when `ENABLE_ZIP=true`. `IndividualZip` = one `.zip` per file; `BatchZip` = one timestamped `.zip` per run. |
| `PRESERVE_FOLDER_STRUCTURE` | `true` | `true` / `false` | Mirror relative folder hierarchy inside `ARCHIVE_FOLDER` / `BatchZip`. |
| `DAYS_BEFORE_DELETE` | `90` | Non-negative integer | Permanently delete expired archived files / `.zip` archives older than N days. |
| `LOG_RETENTION_DAYS` | `180` | Non-negative integer | Auto-delete `FileArchiver_*.log` files older than N days. |
| `MAX_FILES_TO_DELETE_PER_RUN` | `1000` | Non-negative integer (`0` = unlimited) | Max total files deleted in a single run across Stage 1 and Stage 2. |
| `CLEAN_EMPTY_ARCHIVE_SUBFOLDERS` | `true` | `true` / `false` | Remove empty subdirectories left behind in `ARCHIVE_FOLDER`. |
| `CLEAN_EMPTY_SOURCE_SUBFOLDERS` | `false` | `true` / `false` | Remove empty subdirectories left behind in `SOURCE_FOLDERS`. |

---

## How to Use

### 1. Dry-Run Test (No Files Moved, Zipped, or Deleted)

```cmd
cd C:\Software\files-remover\bat
FileArchiver.bat /WHATIF /VERBOSE
```

### 2. Run Manually

```cmd
FileArchiver.bat /VERBOSE
```

Or specify a custom INI file:

```cmd
FileArchiver.bat /CONFIG "C:\Configs\archive-prod.ini"
```

### 3. Schedule in Windows Task Scheduler (Zero PowerShell)

Open an **Administrator Command Prompt** (`cmd.exe`) and run:

```cmd
cd C:\Software\files-remover\bat
Register-Task.bat "FileArchiver-BatchWorkflow" 02:00 SYSTEM
```

Or run `schtasks.exe` directly:

```cmd
schtasks /Create /F /TN "FileArchiver-BatchWorkflow" /SC DAILY /ST 02:00 /RU "SYSTEM" /RL HIGHEST /TR "cmd.exe /c \"\"C:\Software\files-remover\bat\FileArchiver.bat\" /CONFIG \"C:\Software\files-remover\bat\config.ini\"\""
```

Manage the task:

```cmd
schtasks /Run /TN "FileArchiver-BatchWorkflow"
schtasks /Query /TN "FileArchiver-BatchWorkflow" /V /FO LIST
schtasks /Delete /TN "FileArchiver-BatchWorkflow" /F
```

---

## Log Actions & Exit Codes

Logs are written to `<LOGS_FOLDER>\FileArchiver_YYYY-MM-DD_HHmmss.log` with pipe-delimited rows (`Timestamp | DateModified | Action | OriginalPath | DestinationPath | OriginalSizeBytes | ArchiveSizeBytes | Details`) for actions (`ZIPPED_AND_REMOVED`, `MOVED_TO_ARCHIVE`, `ARCHIVE_DELETED`, `SKIPPED_LOCKED`, `LIMIT_REACHED`, `EMPTY_DIR_REMOVED`, `LOG_DELETED`, `ERROR`, `WHATIF_*`) followed by a `=== RUN SUMMARY ===` block.

| Exit Code | Meaning |
| :---: | :--- |
| `0` | Completed successfully with zero errors. |
| `1` | Completed with one or more non-fatal file/directory errors (check `ERROR` entries in log). |
| `2` | Skipped execution because another instance currently holds `FileArchiver.lock`. |
| `3` | Fatal configuration or initialization error. |
