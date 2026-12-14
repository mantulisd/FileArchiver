# FileArchiver

Production-ready Windows 11 two-stage file archival, compression, verification, and retention cleanup solution—available in two standalone editions so you can choose the best fit for your environment.

---

## Repository Structure

```text
FileArchiver/
├── powershell/                     # PowerShell 7+ & Windows PowerShell 5.1 edition
│   ├── Invoke-FileArchiver.ps1     # Main two-stage archival & purge script
│   ├── config.json                 # JSON configuration template
│   ├── Register-FileArchiverTask.ps1
│   └── README.md                   # Detailed PowerShell specification & usage guide
├── bat/                            # Pure Windows Batch (.bat) edition (zero PowerShell)
│   ├── FileArchiver.bat            # Pure cmd.exe two-stage archival & purge script
│   ├── config.ini                  # INI (KEY=VALUE) configuration template
│   ├── Register-Task.bat           # Native schtasks.exe registration helper
│   └── README.md                   # Detailed Batch specification & usage guide
├── .gitignore
├── .gitattributes
└── README.md
```

---

## Edition Comparison

| Feature | PowerShell Edition (`powershell/`) | Pure Batch Edition (`bat/`) |
| :--- | :--- | :--- |
| **Runtime** | PowerShell 7+ or Windows PowerShell 5.1 | Pure `cmd.exe` + native System32 tools (`tar.exe`, `robocopy.exe`, `findstr.exe`, `schtasks.exe`) |
| **Works when PowerShell is blocked?** | No | **Yes (Zero PowerShell)** |
| **Configuration Format** | `powershell/config.json` (JSON) | `bat/config.ini` (`KEY=VALUE`) |
| **ZIP Compression** | `[System.IO.Compression.ZipFile]` (`IndividualZip` / `BatchZip`) | Optional (`ENABLE_ZIP=true\|false`); uses native Windows 11 `tar.exe --format zip` (`IndividualZip` / `BatchZip`) or raw move |
| **Date Criteria** | `CreationTime` or `LastWriteTime` (sorted oldest-first) | `LastWriteTime` (`robocopy /MINAGE`, sorted oldest-first) |
| **Name Filtering** | `Wildcard` or full .NET `Regex` | `Wildcard` (`robocopy`) or `Regex` (`findstr /R /I`) |
| **Verification Gate** | Entry count, size & full CRC32 stream verification | Full `tar.exe -xOf` CRC/decompression check (or exact byte size for raw moves) |
| **Per-Run Deletion Cap** | `MaxFilesToDeletePerRun` | `MAX_FILES_TO_DELETE_PER_RUN` |
| **Dry-Run Support** | `-WhatIf -Verbose` | `/WHATIF /VERBOSE` |
| **Overlap Protection** | Exclusive OS-level `FileArchiver.lock` (exit code `2`) | Exclusive OS-level `FileArchiver.lock` (exit code `2`) |
| **Task Scheduler Helper** | `powershell/Register-FileArchiverTask.ps1` | `bat/Register-Task.bat` (`schtasks.exe`) |

---

## Quick Start

- **PowerShell edition:** See [`powershell/README.md`](powershell/README.md)
  ```powershell
  cd powershell
  .\Invoke-FileArchiver.ps1 -WhatIf -Verbose
  ```
- **Pure Batch edition (no PowerShell required):** See [`bat/README.md`](bat/README.md)
  ```cmd
  cd bat
  FileArchiver.bat /WHATIF /VERBOSE
  ```
