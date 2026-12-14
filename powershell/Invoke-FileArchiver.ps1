#Requires -Version 5.1
<#
.SYNOPSIS
    Automates a two-stage file compression, archival, and deletion workflow for Windows 11.

.DESCRIPTION
    Production-ready PowerShell 7+ (compatible with Windows PowerShell 5.1) script designed to
    efficiently process thousands of files periodically via Windows Task Scheduler or manual runs.

    Stage 1 (Zip to Archive & Remove Source):
      - Scans configured SourceFolders using fast, low-memory .NET directory enumeration.
      - Filters files by NameFilterMode (Wildcard or Regex), NamePattern, DateCriteria
        (CreationTime or LastWriteTime), and DaysBeforeArchive.
      - Compresses matching files using [System.IO.Compression.ZipFile] in either IndividualZip
        or BatchZip mode.
      - Runs a strict Verification Gate (file existence, non-zero size, archive openability,
        entry count/size match, and full stream/CRC32 readability) before deleting any source file.

    Stage 2 (Purge Expired Archives & Cleanup):
      - Deletes .zip archives in ArchiveFolder older than DaysBeforeDelete.
      - Optionally removes empty subdirectories left behind in ArchiveFolder and SourceFolders.
      - Deletes log files in LogsFolder older than LogRetentionDays.

    Safety & Reliability:
      - Full -WhatIf and -Verbose support ([CmdletBinding(SupportsShouldProcess = $true)]).
      - OS-level exclusive lock file to prevent overlapping Task Scheduler runs (auto-recovers
        from crashed/stale processes).
      - Per-file try/catch blocks so locked or in-use files are logged as SKIPPED_LOCKED
        without halting the batch.
      - Detailed per-file audit log with a final Run Summary block.

.PARAMETER ConfigPath
    Path to the JSON configuration file. Defaults to 'config.json' in the script's directory.
    If the file does not exist, the script falls back to the $DefaultConfig values defined at
    the top of this script.

.EXAMPLE
    .\Invoke-FileArchiver.ps1 -WhatIf -Verbose
    Runs a safe dry-run using config.json without compressing or deleting any files.

.EXAMPLE
    .\Invoke-FileArchiver.ps1 -ConfigPath "C:\Automation\FileArchiver\config.json"
    Executes the two-stage workflow using an explicit configuration file path.

.NOTES
    Exit Codes:
      0 - Completed successfully (no errors)
      1 - Completed with one or more file/directory errors (check log)
      2 - Skipped execution because another instance holds the active lock file
      3 - Fatal configuration or initialization error
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$ConfigPath = (Join-Path -Path $PSScriptRoot -ChildPath 'config.json')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# FALLBACK CONFIGURATION DEFAULTS
# Used when config.json is absent or when individual keys are omitted from JSON.
# ==============================================================================
$DefaultConfig = [ordered]@{
    SourceFolders               = @(
        'C:\Data\Incoming'
    )
    ArchiveFolder               = 'C:\Data\Archive'
    LogsFolder                  = 'C:\Data\Logs\FileArchiver'
    IncludeSubfolders           = $true
    NameFilterMode              = 'Wildcard'       # "Wildcard" or "Regex"
    NamePattern                 = '*_report*.csv'  # e.g., "*_report*.csv" or "^log_\d{8}\.txt$"
    DateCriteria                = 'LastWriteTime'  # "CreationTime" or "LastWriteTime"
    DaysBeforeArchive           = 30               # Compress & remove source files older than N days
    ArchiveMode                 = 'IndividualZip'  # "IndividualZip" or "BatchZip"
    DaysBeforeDelete            = 90               # Permanently delete .zip archives older than N days
    LogRetentionDays            = 180              # Auto-delete logs in LogsFolder older than N days
    MaxFilesToDeletePerRun      = 1000             # Max total files deleted per run across Stage 1 & Stage 2 (0 = unlimited)
    PreserveFolderStructure     = $true            # Preserve relative subfolders in ArchiveFolder / BatchZip
    CleanEmptyArchiveSubfolders = $true            # Remove empty subdirectories in ArchiveFolder
    CleanEmptySourceSubfolders  = $false           # Remove empty subdirectories in SourceFolders
}

# Load required .NET compression assemblies explicitly for Windows PowerShell 5.1 & PowerShell 7+
Add-Type -AssemblyName 'System.IO.Compression'
Add-Type -AssemblyName 'System.IO.Compression.FileSystem'

# ==============================================================================
# HELPER FUNCTIONS
# ==============================================================================

function Format-ByteSize {
    <#
    .SYNOPSIS
        Formats a byte count into a human-readable string (B, KB, MB, GB, TB).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [long]$Bytes
    )

    $sign = ''
    $absBytes = [double]$Bytes
    if ($absBytes -lt 0) {
        $sign = '-'
        $absBytes = [math]::Abs($absBytes)
    }

    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($absBytes -ge 1TB) { return [string]::Format($inv, '{0}{1:N2} TB', $sign, ($absBytes / 1TB)) }
    if ($absBytes -ge 1GB) { return [string]::Format($inv, '{0}{1:N2} GB', $sign, ($absBytes / 1GB)) }
    if ($absBytes -ge 1MB) { return [string]::Format($inv, '{0}{1:N2} MB', $sign, ($absBytes / 1MB)) }
    if ($absBytes -ge 1KB) { return [string]::Format($inv, '{0}{1:N2} KB', $sign, ($absBytes / 1KB)) }
    return [string]::Format($inv, '{0}{1:N0} B', $sign, $absBytes)
}

function Normalize-FullPath {
    <#
    .SYNOPSIS
        Returns a normalized full filesystem path without a trailing separator (except drive roots).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $full = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $root.Length) {
        $full = $full.TrimEnd('\', '/')
    }
    return $full
}

function Test-IsSubPathOrEqual {
    <#
    .SYNOPSIS
        Checks whether CandidatePath is equal to or nested inside BasePath (case-insensitive).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BasePath,

        [Parameter(Mandatory = $true)]
        [string]$CandidatePath
    )

    $normBase = Normalize-FullPath -Path $BasePath
    $normCand = Normalize-FullPath -Path $CandidatePath

    if ($normCand.Equals($normBase, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }

    $baseWithSep = $normBase.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    return $normCand.StartsWith($baseWithSep, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-RelativePathCompat {
    <#
    .SYNOPSIS
        Computes a relative path from BasePath to FullPath (compatible with PS 5.1 / .NET 4.x and PS 7+).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BasePath,

        [Parameter(Mandatory = $true)]
        [string]$FullPath
    )

    $normBase = (Normalize-FullPath -Path $BasePath).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $normFull = Normalize-FullPath -Path $FullPath

    if ($normFull.StartsWith($normBase, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $normFull.Substring($normBase.Length)
    }

    return [System.IO.Path]::GetFileName($normFull)
}

function Get-SanitizedFolderLabel {
    <#
    .SYNOPSIS
        Produces a safe folder label from a source root path for multi-root disambiguation.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FolderPath,

        [Parameter(Mandatory = $true)]
        [int]$Index
    )

    $leaf = Split-Path -Path $FolderPath -Leaf
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        # Drive root such as C:\ -> Drive_C
        $leaf = ($FolderPath -replace '[:\\/\s]+', '_').Trim('_')
        if ([string]::IsNullOrWhiteSpace($leaf)) {
            $leaf = "Source_$Index"
        }
    }
    else {
        $invalidChars = [System.IO.Path]::GetInvalidFileNameChars()
        foreach ($ch in $invalidChars) {
            $leaf = $leaf.Replace($ch, '_')
        }
    }

    return $leaf
}

function Test-IsFileLockException {
    <#
    .SYNOPSIS
        Determines whether an exception represents an OS file-lock or sharing violation.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Exception]$Exception
    )

    $current = $Exception
    while ($null -ne $current) {
        if ($current -is [System.IO.IOException]) {
            # Win32 ERROR_SHARING_VIOLATION (32 / 0x80070020) or ERROR_LOCK_VIOLATION (33 / 0x80070021)
            $win32Code = $current.HResult -band 0xFFFF
            if ($win32Code -eq 32 -or $win32Code -eq 33) {
                return $true
            }
            if ($current.Message -match 'being used by another process|cannot access the file|locked|sharing violation') {
                return $true
            }
        }
        $current = $current.InnerException
    }

    return $false
}

function Get-SafeZipEntryTimestamp {
    <#
    .SYNOPSIS
        Clamps a DateTime to the valid DOS/ZIP range (1980-01-01 through 2107-12-31).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [datetime]$Timestamp
    )

    $minZipDate = [datetime]::new(1980, 1, 1, 0, 0, 0)
    $maxZipDate = [datetime]::new(2107, 12, 31, 23, 59, 58)

    if ($Timestamp -lt $minZipDate) { return $minZipDate }
    if ($Timestamp -gt $maxZipDate) { return $maxZipDate }
    return $Timestamp
}

function Get-UniqueFilePath {
    <#
    .SYNOPSIS
        Ensures a destination file path does not overwrite an existing archive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DesiredPath
    )

    if (-not [System.IO.File]::Exists($DesiredPath)) {
        return $DesiredPath
    }

    $dir = [System.IO.Path]::GetDirectoryName($DesiredPath)
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($DesiredPath)
    $ext = [System.IO.Path]::GetExtension($DesiredPath)
    $stamp = (Get-Date).ToString('yyyyMMdd_HHmmss')

    $candidate = Join-Path -Path $dir -ChildPath ("{0}_{1}{2}" -f $baseName, $stamp, $ext)
    $counter = 1
    while ([System.IO.File]::Exists($candidate)) {
        $candidate = Join-Path -Path $dir -ChildPath ("{0}_{1}_{2}{3}" -f $baseName, $stamp, $counter, $ext)
        $counter++
    }

    return $candidate
}

function Get-UniqueZipEntryName {
    <#
    .SYNOPSIS
        Returns a case-insensitively unique ZIP entry name within a BatchZip archive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DesiredEntryName,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.HashSet[string]]$UsedNames
    )

    $normalized = ($DesiredEntryName -replace '\\', '/').TrimStart('/')
    if ($UsedNames.Add($normalized)) {
        return $normalized
    }

    $lastSlash = $normalized.LastIndexOf('/')
    if ($lastSlash -ge 0) {
        $prefix = $normalized.Substring(0, $lastSlash + 1)
        $fileName = $normalized.Substring($lastSlash + 1)
    }
    else {
        $prefix = ''
        $fileName = $normalized
    }

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($fileName)
    $ext = [System.IO.Path]::GetExtension($fileName)
    $counter = 2
    while ($true) {
        $candidate = '{0}{1}_{2}{3}' -f $prefix, $baseName, $counter, $ext
        if ($UsedNames.Add($candidate)) {
            return $candidate
        }
        $counter++
    }
}

function Load-ArchiverConfiguration {
    <#
    .SYNOPSIS
        Loads config.json (if present), merges with $DefaultConfig, and validates all settings.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [System.Collections.Specialized.OrderedDictionary]$Defaults
    )

    $effective = [ordered]@{}
    foreach ($key in $Defaults.Keys) {
        $effective[$key] = $Defaults[$key]
    }

    $configSource = 'Embedded Defaults'
    if ([System.IO.File]::Exists($Path)) {
        Write-Verbose "Loading configuration from '$Path'."
        $rawJson = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        $parsed = $rawJson | ConvertFrom-Json

        foreach ($prop in $parsed.PSObject.Properties) {
            if ($effective.Contains($prop.Name)) {
                $effective[$prop.Name] = $prop.Value
            }
            else {
                Write-Verbose "Ignoring unrecognized configuration key '$($prop.Name)' in '$Path'."
            }
        }
        $configSource = $Path
    }
    else {
        Write-Warning "Configuration file '$Path' not found. Falling back to script defaults."
    }

    # Normalize SourceFolders to a string array
    $rawSources = @($effective['SourceFolders'])
    $normalizedSources = New-Object 'System.Collections.Generic.List[string]'
    $seenSources = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($src in $rawSources) {
        if (-not [string]::IsNullOrWhiteSpace([string]$src)) {
            $normSrc = Normalize-FullPath -Path ([string]$src)
            if ($seenSources.Add($normSrc)) {
                $normalizedSources.Add($normSrc)
            }
        }
    }

    if ($normalizedSources.Count -eq 0) {
        throw 'Configuration error: SourceFolders must contain at least one valid directory path.'
    }
    $effective['SourceFolders'] = $normalizedSources.ToArray()

    if ([string]::IsNullOrWhiteSpace([string]$effective['ArchiveFolder'])) {
        throw 'Configuration error: ArchiveFolder cannot be empty.'
    }
    $effective['ArchiveFolder'] = Normalize-FullPath -Path ([string]$effective['ArchiveFolder'])

    if ([string]::IsNullOrWhiteSpace([string]$effective['LogsFolder'])) {
        throw 'Configuration error: LogsFolder cannot be empty.'
    }
    $effective['LogsFolder'] = Normalize-FullPath -Path ([string]$effective['LogsFolder'])

    # Validate boolean toggles
    $effective['IncludeSubfolders'] = [bool]$effective['IncludeSubfolders']
    $effective['PreserveFolderStructure'] = [bool]$effective['PreserveFolderStructure']
    $effective['CleanEmptyArchiveSubfolders'] = [bool]$effective['CleanEmptyArchiveSubfolders']
    $effective['CleanEmptySourceSubfolders'] = [bool]$effective['CleanEmptySourceSubfolders']

    # Validate enums
    if ($effective['NameFilterMode'] -notin @('Wildcard', 'Regex')) {
        throw "Configuration error: NameFilterMode must be 'Wildcard' or 'Regex' (got '$($effective['NameFilterMode'])')."
    }

    if ([string]::IsNullOrWhiteSpace([string]$effective['NamePattern'])) {
        throw 'Configuration error: NamePattern cannot be empty.'
    }

    if ($effective['NameFilterMode'] -eq 'Regex') {
        try {
            $null = New-Object System.Text.RegularExpressions.Regex(
                [string]$effective['NamePattern'],
                ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Compiled)
            )
        }
        catch {
            throw "Configuration error: Invalid Regex NamePattern '$($effective['NamePattern'])': $($_.Exception.Message)"
        }
    }

    if ($effective['DateCriteria'] -notin @('CreationTime', 'LastWriteTime')) {
        throw "Configuration error: DateCriteria must be 'CreationTime' or 'LastWriteTime' (got '$($effective['DateCriteria'])')."
    }

    if ($effective['ArchiveMode'] -notin @('IndividualZip', 'BatchZip')) {
        throw "Configuration error: ArchiveMode must be 'IndividualZip' or 'BatchZip' (got '$($effective['ArchiveMode'])')."
    }

    # Validate integer thresholds
    foreach ($intKey in @('DaysBeforeArchive', 'DaysBeforeDelete', 'LogRetentionDays', 'MaxFilesToDeletePerRun')) {
        $intVal = 0
        if (-not [int]::TryParse([string]$effective[$intKey], [ref]$intVal) -or $intVal -lt 0) {
            throw "Configuration error: $intKey must be a non-negative integer (got '$($effective[$intKey])')."
        }
        $effective[$intKey] = $intVal
    }

    $effective['_ConfigSource'] = $configSource
    return [PSCustomObject]$effective
}

function Write-AuditLogEntry {
    <#
    .SYNOPSIS
        Writes a single structured file-level action entry to the active StreamWriter.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [System.IO.StreamWriter]$Writer,

        [Parameter(Mandatory = $true)]
        [string]$Action,

        [Parameter(Mandatory = $false)]
        [string]$OriginalPath = '-',

        [Parameter(Mandatory = $false)]
        [string]$DestinationPath = '-',

        [Parameter(Mandatory = $false)]
        [long]$OriginalSize = 0,

        [Parameter(Mandatory = $false)]
        [long]$CompressedSize = 0,

        [Parameter(Mandatory = $false)]
        [string]$Details = '',

        [Parameter(Mandatory = $false)]
        [string]$DateModified = '-'
    )

    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    $safeDateMod = if ([string]::IsNullOrEmpty($DateModified)) { '-' } else { $DateModified -replace '[\r\n|]+', ' ' }
    $safeOrig = if ([string]::IsNullOrEmpty($OriginalPath)) { '-' } else { $OriginalPath -replace '[\r\n|]+', ' ' }
    $safeDest = if ([string]::IsNullOrEmpty($DestinationPath)) { '-' } else { $DestinationPath -replace '[\r\n|]+', ' ' }
    $safeDetails = if ([string]::IsNullOrEmpty($Details)) { '' } else { $Details -replace '[\r\n|]+', ' ' }

    $line = '{0} | {1} | {2} | {3} | {4} | {5} | {6} | {7}' -f `
        $timestamp, $safeDateMod, $Action, $safeOrig, $safeDest, $OriginalSize, $CompressedSize, $safeDetails

    if ($null -ne $Writer) {
        $Writer.WriteLine($line)
    }

    Write-Verbose $line
}

function Test-FileNameMatch {
    <#
    .SYNOPSIS
        Tests whether a file name matches the compiled Wildcard or Regex matcher.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName,

        [Parameter(Mandatory = $true)]
        [string]$FilterMode,

        [Parameter(Mandatory = $true)]
        [object]$CompiledMatcher
    )

    if ($FilterMode -eq 'Regex') {
        return $CompiledMatcher.IsMatch($FileName)
    }
    return $CompiledMatcher.IsMatch($FileName)
}

function Add-FileToZipArchive {
    <#
    .SYNOPSIS
        Streams a single source file into an open ZipArchive using an exclusive read lock
        so in-use/locked files are detected cleanly before any ZIP entry is created.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.Compression.ZipArchive]$Archive,

        [Parameter(Mandatory = $true)]
        [string]$SourceFilePath,

        [Parameter(Mandatory = $true)]
        [string]$EntryName,

        [Parameter(Mandatory = $true)]
        [System.IO.Compression.CompressionLevel]$CompressionLevel,

        [Parameter(Mandatory = $true)]
        [byte[]]$CopyBuffer
    )

    $sourceStream = $null
    $entryStream = $null
    try {
        # Open exclusively (FileShare.None) to ensure no other process is reading/writing the file
        # right before we archive and subsequently remove it.
        $sourceStream = [System.IO.File]::Open(
            $SourceFilePath,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::None
        )

        $fileLength = $sourceStream.Length
        $lastWrite = [System.IO.File]::GetLastWriteTime($SourceFilePath)

        $entry = $Archive.CreateEntry($EntryName, $CompressionLevel)
        $entry.LastWriteTime = [System.DateTimeOffset](Get-SafeZipEntryTimestamp -Timestamp $lastWrite)

        $entryStream = $entry.Open()
        while (($bytesRead = $sourceStream.Read($CopyBuffer, 0, $CopyBuffer.Length)) -gt 0) {
            $entryStream.Write($CopyBuffer, 0, $bytesRead)
        }

        return $fileLength
    }
    finally {
        if ($null -ne $entryStream) { $entryStream.Dispose() }
        if ($null -ne $sourceStream) { $sourceStream.Dispose() }
    }
}

function Test-ZipArchiveIntegrity {
    <#
    .SYNOPSIS
        Verification Gate: confirms the ZIP file exists, is non-empty, opens cleanly with
        [System.IO.Compression.ZipFile]::OpenRead, contains every expected entry with matching
        uncompressed size, and decompresses cleanly (verifying deflate/CRC32 integrity).
        Returns a hashtable mapping EntryName -> CompressedLength.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ZipPath,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$ExpectedEntries,

        [Parameter(Mandatory = $true)]
        [byte[]]$VerifyBuffer
    )

    if (-not [System.IO.File]::Exists($ZipPath)) {
        throw "Verification failed: Archive file '$ZipPath' does not exist."
    }

    $zipInfo = New-Object System.IO.FileInfo($ZipPath)
    if ($zipInfo.Length -le 0) {
        throw "Verification failed: Archive file '$ZipPath' is empty (0 bytes)."
    }

    $compressedSizes = New-Object 'System.Collections.Generic.Dictionary[string, long]' ([System.StringComparer]::Ordinal)
    $readArchive = $null

    try {
        $readArchive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)

        if ($readArchive.Entries.Count -ne $ExpectedEntries.Count) {
            throw ("Verification failed: Archive entry count mismatch in '{0}' (expected {1}, found {2})." -f `
                $ZipPath, $ExpectedEntries.Count, $readArchive.Entries.Count)
        }

        foreach ($expected in $ExpectedEntries) {
            $zipEntry = $readArchive.GetEntry($expected.EntryName)
            if ($null -eq $zipEntry) {
                throw "Verification failed: Expected entry '$($expected.EntryName)' not found in '$ZipPath'."
            }

            if ($zipEntry.Length -ne $expected.OriginalSize) {
                throw ("Verification failed: Size mismatch for entry '{0}' (expected {1} bytes, archive has {2} bytes)." -f `
                    $expected.EntryName, $expected.OriginalSize, $zipEntry.Length)
            }

            # Stream-read the entry to validate deflate stream and CRC32 checksum
            $entryStream = $null
            try {
                $entryStream = $zipEntry.Open()
                [long]$totalRead = 0
                while (($readCount = $entryStream.Read($VerifyBuffer, 0, $VerifyBuffer.Length)) -gt 0) {
                    $totalRead += $readCount
                }

                if ($totalRead -ne $expected.OriginalSize) {
                    throw ("Verification failed: Decompressed byte count mismatch for '{0}' (expected {1}, read {2})." -f `
                        $expected.EntryName, $expected.OriginalSize, $totalRead)
                }
            }
            finally {
                if ($null -ne $entryStream) { $entryStream.Dispose() }
            }

            $compressedSizes[$expected.EntryName] = $zipEntry.CompressedLength
        }

        return $compressedSizes
    }
    finally {
        if ($null -ne $readArchive) { $readArchive.Dispose() }
    }
}

function Remove-EmptySubdirectories {
    <#
    .SYNOPSIS
        Removes empty subdirectories beneath RootFolder (never deleting RootFolder itself),
        traversing bottom-up so nested empty folder trees are cleaned in a single pass.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootFolder,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$ProtectedPaths = @(),

        [Parameter(Mandatory = $true)]
        [System.Management.Automation.PSCmdlet]$CallingCmdlet,

        [Parameter(Mandatory = $false)]
        [System.IO.StreamWriter]$LogWriter,

        [Parameter(Mandatory = $true)]
        [hashtable]$Stats
    )

    if (-not [System.IO.Directory]::Exists($RootFolder)) {
        return
    }

    $normRoot = Normalize-FullPath -Path $RootFolder
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $discovered = New-Object 'System.Collections.Generic.List[string]'
    $stack.Push($normRoot)

    while ($stack.Count -gt 0) {
        $currentDir = $stack.Pop()
        try {
            foreach ($subDir in [System.IO.Directory]::EnumerateDirectories($currentDir)) {
                # Skip symbolic links / junctions (reparse points)
                $attrs = [System.IO.File]::GetAttributes($subDir)
                if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    continue
                }

                # Skip protected folders (e.g., ArchiveFolder or LogsFolder if nested)
                $isProtected = $false
                foreach ($prot in $ProtectedPaths) {
                    if ((Test-IsSubPathOrEqual -BasePath $prot -CandidatePath $subDir) -or
                        (Test-IsSubPathOrEqual -BasePath $subDir -CandidatePath $prot)) {
                        $isProtected = $true
                        break
                    }
                }
                if ($isProtected) {
                    continue
                }

                $discovered.Add($subDir)
                $stack.Push($subDir)
            }
        }
        catch {
            $Stats.Errors++
            Write-AuditLogEntry -Writer $LogWriter -Action 'ERROR' -OriginalPath $currentDir `
                -Details ("Failed to enumerate subdirectories for empty-folder cleanup: {0}" -f $_.Exception.Message)
        }
    }

    # Iterate in reverse (deepest subdirectories first)
    for ($i = $discovered.Count - 1; $i -ge 0; $i--) {
        $dirPath = $discovered[$i]
        try {
            $enumerator = [System.IO.Directory]::EnumerateFileSystemEntries($dirPath).GetEnumerator()
            try {
                $hasEntries = $enumerator.MoveNext()
            }
            finally {
                $enumerator.Dispose()
            }

            if (-not $hasEntries) {
                if ($CallingCmdlet.ShouldProcess($dirPath, 'Remove empty directory')) {
                    [System.IO.Directory]::Delete($dirPath, $false)
                    $Stats.EmptyDirsRemoved++
                    Write-AuditLogEntry -Writer $LogWriter -Action 'EMPTY_DIR_REMOVED' -OriginalPath $dirPath `
                        -Details 'Removed empty subdirectory'
                }
                else {
                    Write-AuditLogEntry -Writer $LogWriter -Action 'WHATIF_REMOVE_EMPTY_DIR' -OriginalPath $dirPath `
                        -Details 'Dry-run: would remove empty subdirectory'
                }
            }
        }
        catch {
            if (Test-IsFileLockException -Exception $_.Exception) {
                $Stats.SkippedLocked++
                Write-AuditLogEntry -Writer $LogWriter -Action 'SKIPPED_LOCKED' -OriginalPath $dirPath `
                    -Details ("Directory in use/locked: {0}" -f $_.Exception.Message)
            }
            else {
                $Stats.Errors++
                Write-AuditLogEntry -Writer $LogWriter -Action 'ERROR' -OriginalPath $dirPath `
                    -Details ("Failed to remove empty directory: {0}" -f $_.Exception.Message)
            }
        }
    }
}

# ==============================================================================
# MAIN EXECUTION
# ==============================================================================

$runStart = Get-Date
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$lockStream = $null
$lockFilePath = $null
$logWriter = $null
$logFilePath = $null
$exitCode = 0

$stats = @{
    FilesScanned          = [long]0
    FilesMatched          = [long]0
    FilesZipped           = [long]0
    SourceFilesRemoved    = [long]0
    ArchivesCreated       = [long]0
    ArchivesPurged        = [long]0
    EmptyDirsRemoved      = [long]0
    LogsPurged            = [long]0
    TotalOriginalBytes    = [long]0
    TotalCompressedBytes  = [long]0
    PurgedArchiveBytes    = [long]0
    SkippedLocked         = [long]0
    Errors                = [long]0
    WhatIfArchiveCount    = [long]0
    WhatIfPurgeCount      = [long]0
    DeletionLimitReached  = $false
}

try {
    # --------------------------------------------------------------------------
    # 1. Load & Validate Configuration
    # --------------------------------------------------------------------------
    $config = Load-ArchiverConfiguration -Path $ConfigPath -Defaults $DefaultConfig

    # --------------------------------------------------------------------------
    # 2. Ensure LogsFolder Exists & Acquire Exclusive Lock File
    # --------------------------------------------------------------------------
    if (-not [System.IO.Directory]::Exists($config.LogsFolder)) {
        $null = [System.IO.Directory]::CreateDirectory($config.LogsFolder)
    }

    $lockFilePath = Join-Path -Path $config.LogsFolder -ChildPath 'FileArchiver.lock'
    $lockAcquired = $false
    try {
        # Exclusive OS-level file handle: prevents overlapping Task Scheduler runs AND
        # automatically releases if a previous instance crashed or was forcibly terminated.
        $lockStream = [System.IO.File]::Open(
            $lockFilePath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
        $lockStream.SetLength(0)
        $lockPayload = [System.Text.Encoding]::UTF8.GetBytes((
            "PID=$PID`r`nHost=$env:COMPUTERNAME`r`nUser=$env:USERNAME`r`nStarted=$($runStart.ToString('o'))`r`n"
        ))
        $lockStream.Write($lockPayload, 0, $lockPayload.Length)
        $lockStream.Flush()
        $lockAcquired = $true
    }
    catch [System.IO.IOException] {
        Write-Warning "Another FileArchiver instance is currently running (lock held on '$lockFilePath'). Exiting to prevent collision."
        $exitCode = 2
    }

    if ($lockAcquired) {
    # --------------------------------------------------------------------------
    # 3. Initialize Timestamped Run Log
    # --------------------------------------------------------------------------
    $runStamp = $runStart.ToString('yyyy-MM-dd_HHmmss')
    $logFilePath = Join-Path -Path $config.LogsFolder -ChildPath ("FileArchiver_{0}.log" -f $runStamp)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $logWriter = New-Object System.IO.StreamWriter($logFilePath, $false, $utf8NoBom, 65536)
    $logWriter.AutoFlush = $true

    $isWhatIf = [bool]$WhatIfPreference
    $logWriter.WriteLine('================================================================================')
    $logWriter.WriteLine('FileArchiver Execution Log')
    $logWriter.WriteLine('================================================================================')
    $logWriter.WriteLine("RunStart             : $($runStart.ToString('yyyy-MM-dd HH:mm:ss.fff'))")
    $logWriter.WriteLine("Host / User          : $env:COMPUTERNAME / $env:USERNAME (PID: $PID)")
    $logWriter.WriteLine("PowerShell Version   : $($PSVersionTable.PSVersion)")
    $logWriter.WriteLine("Config Source        : $($config._ConfigSource)")
    $logWriter.WriteLine("WhatIf (Dry-Run)     : $isWhatIf")
    $logWriter.WriteLine("ArchiveMode          : $($config.ArchiveMode)")
    $logWriter.WriteLine("NameFilter           : $($config.NameFilterMode) -> '$($config.NamePattern)'")
    $maxDeleteDisplay = if ($config.MaxFilesToDeletePerRun -eq 0) { 'Unlimited' } else { [string]$config.MaxFilesToDeletePerRun }
    $logWriter.WriteLine("DateCriteria         : $($config.DateCriteria) (Archive > $($config.DaysBeforeArchive)d | Delete Archive > $($config.DaysBeforeDelete)d | Delete Logs > $($config.LogRetentionDays)d)")
    $logWriter.WriteLine("MaxFilesToDeleteRun  : $maxDeleteDisplay")
    $logWriter.WriteLine("ArchiveFolder        : $($config.ArchiveFolder)")
    $logWriter.WriteLine("SourceFolders        : $($config.SourceFolders -join '; ')")
    $logWriter.WriteLine('--------------------------------------------------------------------------------')
    $logWriter.WriteLine('Timestamp | DateModified | Action | OriginalPath | DestinationPath | OriginalSizeBytes | CompressedSizeBytes | Details')

    Write-Verbose "Logging initialized at '$logFilePath'."

    # Compile filename matcher once for high-throughput evaluation
    if ($config.NameFilterMode -eq 'Regex') {
        $compiledMatcher = New-Object System.Text.RegularExpressions.Regex(
            [string]$config.NamePattern,
            ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Compiled)
        )
    }
    else {
        $compiledMatcher = New-Object System.Management.Automation.WildcardPattern(
            [string]$config.NamePattern,
            [System.Management.Automation.WildcardOptions]::IgnoreCase
        )
    }

    $archiveCutoff = $runStart.AddDays(-$config.DaysBeforeArchive)
    $deleteCutoff = $runStart.AddDays(-$config.DaysBeforeDelete)
    $logCutoff = $runStart.AddDays(-$config.LogRetentionDays)
    $compressionLevel = [System.IO.Compression.CompressionLevel]::Optimal

    # Reusable 64 KB buffers to keep allocations flat across thousands of files
    $copyBuffer = New-Object byte[] 65536
    $verifyBuffer = New-Object byte[] 65536

    # Paths that must never be scanned/archived as source files
    $protectedPaths = @($config.ArchiveFolder, $config.LogsFolder)

    # Pre-compute unique source labels when multiple SourceFolders are configured
    $sourceRootLabels = @{}
    $usedLabels = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    for ($sIdx = 0; $sIdx -lt $config.SourceFolders.Count; $sIdx++) {
        $srcRoot = $config.SourceFolders[$sIdx]
        $baseLabel = Get-SanitizedFolderLabel -FolderPath $srcRoot -Index ($sIdx + 1)
        $label = $baseLabel
        $suffix = 2
        while (-not $usedLabels.Add($label)) {
            $label = '{0}_{1}' -f $baseLabel, $suffix
            $suffix++
        }
        $sourceRootLabels[$srcRoot] = $label
    }
    $useSourcePrefix = ($config.SourceFolders.Count -gt 1)

    # ==========================================================================
    # STAGE 1: ZIP TO ARCHIVE & REMOVE SOURCE
    # ==========================================================================
    Write-Verbose "=== Stage 1: Scanning SourceFolders (Archive cutoff: $($archiveCutoff.ToString('yyyy-MM-dd HH:mm:ss'))) ==="

    if (-not [System.IO.Directory]::Exists($config.ArchiveFolder)) {
        if ($PSCmdlet.ShouldProcess($config.ArchiveFolder, 'Create ArchiveFolder directory')) {
            $null = [System.IO.Directory]::CreateDirectory($config.ArchiveFolder)
        }
    }

    # BatchZip state (initialized lazily only if at least one matching file is found)
    $batchFinalZipPath = $null
    $batchTempZipPath = $null
    $batchArchive = $null
    $batchStagedFiles = New-Object 'System.Collections.Generic.List[object]'
    $batchUsedEntryNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $hasDeleteLimit = ($config.MaxFilesToDeletePerRun -gt 0)

    try {
        # Phase 1A: Scan all SourceFolders & collect matching candidates
        $stage1Candidates = New-Object 'System.Collections.Generic.List[object]'

        foreach ($sourceRoot in $config.SourceFolders) {
            if (-not [System.IO.Directory]::Exists($sourceRoot)) {
                $stats.Errors++
                Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $sourceRoot `
                    -Details 'Configured SourceFolder does not exist; skipping.'
                continue
            }

            $dirStack = New-Object 'System.Collections.Generic.Stack[string]'
            $dirStack.Push($sourceRoot)

            while ($dirStack.Count -gt 0) {
                $currentDir = $dirStack.Pop()

                # Skip protected folders if ArchiveFolder or LogsFolder is nested inside a SourceFolder
                $skipCurrentDir = $false
                foreach ($prot in $protectedPaths) {
                    if (Test-IsSubPathOrEqual -BasePath $prot -CandidatePath $currentDir) {
                        $skipCurrentDir = $true
                        break
                    }
                }
                if ($skipCurrentDir) {
                    Write-Verbose "Skipping protected directory '$currentDir'."
                    continue
                }

                # Queue child directories if IncludeSubfolders is enabled
                if ($config.IncludeSubfolders) {
                    try {
                        foreach ($subDir in [System.IO.Directory]::EnumerateDirectories($currentDir)) {
                            $dirAttrs = [System.IO.File]::GetAttributes($subDir)
                            if (($dirAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                                Write-Verbose "Skipping reparse point / symlink directory '$subDir'."
                                continue
                            }
                            $dirStack.Push($subDir)
                        }
                    }
                    catch {
                        $stats.Errors++
                        Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $currentDir `
                            -Details ("Failed to enumerate subdirectories: {0}" -f $_.Exception.Message)
                    }
                }

                # Stream files lazily via [System.IO.Directory]::EnumerateFiles
                $fileEnumerable = $null
                try {
                    $fileEnumerable = [System.IO.Directory]::EnumerateFiles($currentDir)
                }
                catch {
                    $stats.Errors++
                    Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $currentDir `
                        -Details ("Failed to enumerate files: {0}" -f $_.Exception.Message)
                    continue
                }

                foreach ($filePath in $fileEnumerable) {
                    $stats.FilesScanned++
                    $fileName = [System.IO.Path]::GetFileName($filePath)

                    # Skip lock files or temporary staging files
                    if ($fileName.Equals('FileArchiver.lock', [System.StringComparison]::OrdinalIgnoreCase)) {
                        continue
                    }

                    # Filter 1: Name pattern match
                    if (-not (Test-FileNameMatch -FileName $fileName -FilterMode $config.NameFilterMode -CompiledMatcher $compiledMatcher)) {
                        continue
                    }

                    # Filter 2: Age check against DateCriteria
                    try {
                        $fileInfo = New-Object System.IO.FileInfo($filePath)
                        if (-not $fileInfo.Exists) {
                            continue
                        }

                        $fileDate = if ($config.DateCriteria -eq 'CreationTime') {
                            $fileInfo.CreationTime
                        }
                        else {
                            $fileInfo.LastWriteTime
                        }

                        if ($fileDate -ge $archiveCutoff) {
                            continue
                        }
                    }
                    catch {
                        $stats.Errors++
                        Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $filePath `
                            -Details ("Failed to inspect file metadata: {0}" -f $_.Exception.Message)
                        continue
                    }

                    $stats.FilesMatched++
                    $stage1Candidates.Add([PSCustomObject]@{
                        SourceRoot = $sourceRoot
                        FilePath   = $filePath
                        FileName   = $fileName
                        FileInfo   = $fileInfo
                        SortDate   = $fileDate
                    })
                }
            }
        }

        # Phase 1B: Sort candidates oldest-first across all SourceFolders and process
        $sortedStage1 = if ($stage1Candidates.Count -gt 0) {
            @($stage1Candidates | Sort-Object -Property SortDate, FilePath)
        }
        else {
            @()
        }

        foreach ($cand in $sortedStage1) {
            $sourceRoot  = $cand.SourceRoot
            $filePath    = $cand.FilePath
            $fileName    = $cand.FileName
            $fileInfo    = $cand.FileInfo
            $fileDateMod = $fileInfo.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')

            # Enforce MaxFilesToDeletePerRun before archiving/staging further source files
            if ($hasDeleteLimit) {
                $stage1Committed = if ($isWhatIf) {
                    $stats.WhatIfArchiveCount
                }
                else {
                    $stats.SourceFilesRemoved + $batchStagedFiles.Count
                }

                if ($stage1Committed -ge $config.MaxFilesToDeletePerRun) {
                    $stats.DeletionLimitReached = $true
                    Write-AuditLogEntry -Writer $logWriter -Action 'LIMIT_REACHED' `
                        -DateModified $fileDateMod `
                        -OriginalPath $filePath -DestinationPath '-' `
                        -OriginalSize $fileInfo.Length -CompressedSize 0 `
                        -Details ("MaxFilesToDeletePerRun ({0}) reached during Stage 1; remaining source files deferred to next run." -f $config.MaxFilesToDeletePerRun)
                    break
                }
            }

            $relativePath = Get-RelativePathCompat -BasePath $sourceRoot -FullPath $filePath

                    # ----------------------------------------------------------
                    # Stage 1A: IndividualZip Mode
                    # ----------------------------------------------------------
                    if ($config.ArchiveMode -eq 'IndividualZip') {
                        if ($config.PreserveFolderStructure) {
                            $relDir = [System.IO.Path]::GetDirectoryName($relativePath)
                            if ($useSourcePrefix) {
                                $destDir = Join-Path -Path $config.ArchiveFolder -ChildPath $sourceRootLabels[$sourceRoot]
                                if (-not [string]::IsNullOrEmpty($relDir)) {
                                    $destDir = Join-Path -Path $destDir -ChildPath $relDir
                                }
                            }
                            elseif (-not [string]::IsNullOrEmpty($relDir)) {
                                $destDir = Join-Path -Path $config.ArchiveFolder -ChildPath $relDir
                            }
                            else {
                                $destDir = $config.ArchiveFolder
                            }
                        }
                        else {
                            $destDir = $config.ArchiveFolder
                        }

                        $desiredZipPath = Join-Path -Path $destDir -ChildPath ("{0}.zip" -f $fileName)
                        $finalZipPath = Get-UniqueFilePath -DesiredPath $desiredZipPath

                        if (-not $PSCmdlet.ShouldProcess($filePath, "Compress to '$finalZipPath' and remove source file")) {
                            $stats.WhatIfArchiveCount++
                            Write-AuditLogEntry -Writer $logWriter -Action 'WHATIF_ZIP_AND_REMOVE' `
                                -DateModified $fileDateMod `
                                -OriginalPath $filePath -DestinationPath $finalZipPath `
                                -OriginalSize $fileInfo.Length -CompressedSize 0 `
                                -Details 'Dry-run: would compress, verify, and delete source file'
                            continue
                        }

                        $tempZipPath = "{0}.{1}.tmp" -f $finalZipPath, ([guid]::NewGuid().ToString('N').Substring(0, 8))
                        $singleArchive = $null
                        $verified = $false
                        $originalSize = $fileInfo.Length
                        $compressedSize = [long]0

                        try {
                            if (-not [System.IO.Directory]::Exists($destDir)) {
                                $null = [System.IO.Directory]::CreateDirectory($destDir)
                            }

                            # Create temporary archive & stream file with exclusive lock check
                            $singleArchive = [System.IO.Compression.ZipFile]::Open(
                                $tempZipPath,
                                [System.IO.Compression.ZipArchiveMode]::Create
                            )
                            $originalSize = Add-FileToZipArchive `
                                -Archive $singleArchive `
                                -SourceFilePath $filePath `
                                -EntryName $fileName `
                                -CompressionLevel $compressionLevel `
                                -CopyBuffer $copyBuffer

                            $singleArchive.Dispose()
                            $singleArchive = $null

                            # Verification Gate: open, check entry size, and validate CRC32 stream
                            $expectedList = New-Object 'System.Collections.Generic.List[object]'
                            $expectedList.Add([PSCustomObject]@{
                                EntryName    = $fileName
                                OriginalSize = $originalSize
                            })
                            $verifiedMap = Test-ZipArchiveIntegrity `
                                -ZipPath $tempZipPath `
                                -ExpectedEntries $expectedList `
                                -VerifyBuffer $verifyBuffer

                            # Atomically promote verified .tmp archive to final .zip path
                            [System.IO.File]::Move($tempZipPath, $finalZipPath)
                            $finalZipInfo = New-Object System.IO.FileInfo($finalZipPath)
                            $compressedSize = $finalZipInfo.Length
                            $verified = $true
                        }
                        catch {
                            if ($null -ne $singleArchive) {
                                $singleArchive.Dispose()
                                $singleArchive = $null
                            }
                            if ([System.IO.File]::Exists($tempZipPath)) {
                                try { [System.IO.File]::Delete($tempZipPath) } catch { }
                            }

                            if (Test-IsFileLockException -Exception $_.Exception) {
                                $stats.SkippedLocked++
                                Write-AuditLogEntry -Writer $logWriter -Action 'SKIPPED_LOCKED' `
                                    -DateModified $fileDateMod `
                                    -OriginalPath $filePath -DestinationPath $finalZipPath `
                                    -OriginalSize $originalSize -CompressedSize 0 `
                                    -Details ("Source file is locked or in use: {0}" -f $_.Exception.Message)
                            }
                            else {
                                $stats.Errors++
                                Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' `
                                    -DateModified $fileDateMod `
                                    -OriginalPath $filePath -DestinationPath $finalZipPath `
                                    -OriginalSize $originalSize -CompressedSize 0 `
                                    -Details ("Compression or verification failed (source preserved): {0}" -f $_.Exception.Message)
                            }
                            continue
                        }

                        # Verification Gate passed -> delete original source file
                        if ($verified) {
                            try {
                                [System.IO.File]::Delete($filePath)
                                $stats.FilesZipped++
                                $stats.SourceFilesRemoved++
                                $stats.ArchivesCreated++
                                $stats.TotalOriginalBytes += $originalSize
                                $stats.TotalCompressedBytes += $compressedSize

                                Write-AuditLogEntry -Writer $logWriter -Action 'ZIPPED_AND_REMOVED' `
                                    -DateModified $fileDateMod `
                                    -OriginalPath $filePath -DestinationPath $finalZipPath `
                                    -OriginalSize $originalSize -CompressedSize $compressedSize `
                                    -Details 'Archive verified and source removed'
                            }
                            catch {
                                # Source deletion failed: remove newly created archive to avoid duplicate on next run
                                if ([System.IO.File]::Exists($finalZipPath)) {
                                    try { [System.IO.File]::Delete($finalZipPath) } catch { }
                                }

                                if (Test-IsFileLockException -Exception $_.Exception) {
                                    $stats.SkippedLocked++
                                    Write-AuditLogEntry -Writer $logWriter -Action 'SKIPPED_LOCKED' `
                                        -DateModified $fileDateMod `
                                        -OriginalPath $filePath -DestinationPath $finalZipPath `
                                        -OriginalSize $originalSize -CompressedSize 0 `
                                        -Details ("Source became locked before deletion (rolled back archive): {0}" -f $_.Exception.Message)
                                }
                                else {
                                    $stats.Errors++
                                    Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' `
                                        -DateModified $fileDateMod `
                                        -OriginalPath $filePath -DestinationPath $finalZipPath `
                                        -OriginalSize $originalSize -CompressedSize 0 `
                                        -Details ("Failed to delete source after verification (rolled back archive): {0}" -f $_.Exception.Message)
                                }
                            }
                        }
                    }
                    # ----------------------------------------------------------
                    # Stage 1B: BatchZip Mode
                    # ----------------------------------------------------------
                    else {
                        if ($null -eq $batchFinalZipPath) {
                            $desiredBatchZip = Join-Path -Path $config.ArchiveFolder -ChildPath ("Archive_{0}.zip" -f $runStamp)
                            $batchFinalZipPath = Get-UniqueFilePath -DesiredPath $desiredBatchZip
                        }

                        if ($config.PreserveFolderStructure) {
                            $rawEntry = if ($useSourcePrefix) {
                                '{0}/{1}' -f $sourceRootLabels[$sourceRoot], $relativePath
                            }
                            else {
                                $relativePath
                            }
                        }
                        else {
                            $rawEntry = $fileName
                        }
                        $entryName = Get-UniqueZipEntryName -DesiredEntryName $rawEntry -UsedNames $batchUsedEntryNames

                        if (-not $PSCmdlet.ShouldProcess($filePath, "Add to batch archive '$batchFinalZipPath' and remove source file")) {
                            $stats.WhatIfArchiveCount++
                            Write-AuditLogEntry -Writer $logWriter -Action 'WHATIF_ZIP_AND_REMOVE' `
                                -DateModified $fileDateMod `
                                -OriginalPath $filePath -DestinationPath $batchFinalZipPath `
                                -OriginalSize $fileInfo.Length -CompressedSize 0 `
                                -Details ("Dry-run: would bundle as '{0}', verify, and delete source file" -f $entryName)
                            continue
                        }

                        try {
                            if ($null -eq $batchArchive) {
                                $batchTempZipPath = "{0}.{1}.tmp" -f $batchFinalZipPath, ([guid]::NewGuid().ToString('N').Substring(0, 8))
                                $batchArchive = [System.IO.Compression.ZipFile]::Open(
                                    $batchTempZipPath,
                                    [System.IO.Compression.ZipArchiveMode]::Create
                                )
                            }

                            $stagedLength = Add-FileToZipArchive `
                                -Archive $batchArchive `
                                -SourceFilePath $filePath `
                                -EntryName $entryName `
                                -CompressionLevel $compressionLevel `
                                -CopyBuffer $copyBuffer

                            $batchStagedFiles.Add([PSCustomObject]@{
                                SourcePath   = $filePath
                                EntryName    = $entryName
                                OriginalSize = $stagedLength
                                DateModified = $fileDateMod
                            })
                        }
                        catch {
                            if (Test-IsFileLockException -Exception $_.Exception) {
                                $stats.SkippedLocked++
                                Write-AuditLogEntry -Writer $logWriter -Action 'SKIPPED_LOCKED' `
                                    -DateModified $fileDateMod `
                                    -OriginalPath $filePath -DestinationPath $batchFinalZipPath `
                                    -OriginalSize $fileInfo.Length -CompressedSize 0 `
                                    -Details ("Source file is locked or in use: {0}" -f $_.Exception.Message)
                            }
                            else {
                                $stats.Errors++
                                Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' `
                                    -DateModified $fileDateMod `
                                    -OriginalPath $filePath -DestinationPath $batchFinalZipPath `
                                    -OriginalSize $fileInfo.Length -CompressedSize 0 `
                                    -Details ("Failed to add file to batch archive: {0}" -f $_.Exception.Message)
                            }
                        }
                    }
        }

        # ----------------------------------------------------------------------
        # Finalize & Verify BatchZip Archive (only if files were staged)
        # ----------------------------------------------------------------------
        if ($config.ArchiveMode -eq 'BatchZip' -and $null -ne $batchArchive) {
            $batchArchive.Dispose()
            $batchArchive = $null

            if ($batchStagedFiles.Count -eq 0) {
                if ([System.IO.File]::Exists($batchTempZipPath)) {
                    try { [System.IO.File]::Delete($batchTempZipPath) } catch { }
                }
            }
            else {
                $batchVerified = $false
                $entryCompressedMap = $null

                try {
                    # Verification Gate for the entire batch archive before deleting ANY source files
                    $entryCompressedMap = Test-ZipArchiveIntegrity `
                        -ZipPath $batchTempZipPath `
                        -ExpectedEntries $batchStagedFiles `
                        -VerifyBuffer $verifyBuffer

                    [System.IO.File]::Move($batchTempZipPath, $batchFinalZipPath)
                    $batchZipInfo = New-Object System.IO.FileInfo($batchFinalZipPath)
                    $stats.ArchivesCreated++
                    $stats.TotalCompressedBytes += $batchZipInfo.Length
                    $batchVerified = $true
                }
                catch {
                    if ([System.IO.File]::Exists($batchTempZipPath)) {
                        try { [System.IO.File]::Delete($batchTempZipPath) } catch { }
                    }
                    $stats.Errors++
                    Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' `
                        -OriginalPath ("Batch ({0} files)" -f $batchStagedFiles.Count) `
                        -DestinationPath $batchFinalZipPath `
                        -OriginalSize 0 -CompressedSize 0 `
                        -Details ("Batch archive verification failed (all source files preserved): {0}" -f $_.Exception.Message)
                }

                if ($batchVerified) {
                    foreach ($staged in $batchStagedFiles) {
                        $entryCompSize = if ($entryCompressedMap.ContainsKey($staged.EntryName)) {
                            $entryCompressedMap[$staged.EntryName]
                        }
                        else {
                            [long]0
                        }

                        $stats.FilesZipped++
                        $stats.TotalOriginalBytes += $staged.OriginalSize

                        try {
                            [System.IO.File]::Delete($staged.SourcePath)
                            $stats.SourceFilesRemoved++
                            Write-AuditLogEntry -Writer $logWriter -Action 'ZIPPED_AND_REMOVED' `
                                -DateModified $staged.DateModified `
                                -OriginalPath $staged.SourcePath `
                                -DestinationPath $batchFinalZipPath `
                                -OriginalSize $staged.OriginalSize `
                                -CompressedSize $entryCompSize `
                                -Details ("Batch entry '{0}' verified and source removed" -f $staged.EntryName)
                        }
                        catch {
                            if (Test-IsFileLockException -Exception $_.Exception) {
                                $stats.SkippedLocked++
                                Write-AuditLogEntry -Writer $logWriter -Action 'SKIPPED_LOCKED' `
                                    -DateModified $staged.DateModified `
                                    -OriginalPath $staged.SourcePath `
                                    -DestinationPath $batchFinalZipPath `
                                    -OriginalSize $staged.OriginalSize `
                                    -CompressedSize $entryCompSize `
                                    -Details ("Archived in batch, but source was locked during deletion: {0}" -f $_.Exception.Message)
                            }
                            else {
                                $stats.Errors++
                                Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' `
                                    -DateModified $staged.DateModified `
                                    -OriginalPath $staged.SourcePath `
                                    -DestinationPath $batchFinalZipPath `
                                    -OriginalSize $staged.OriginalSize `
                                    -CompressedSize $entryCompSize `
                                    -Details ("Archived in batch, but source deletion failed: {0}" -f $_.Exception.Message)
                            }
                        }
                    }
                }
            }
        }
    }
    finally {
        if ($null -ne $batchArchive) {
            $batchArchive.Dispose()
            $batchArchive = $null
        }
        if (-not [string]::IsNullOrEmpty($batchTempZipPath) -and [System.IO.File]::Exists($batchTempZipPath)) {
            try { [System.IO.File]::Delete($batchTempZipPath) } catch { }
        }
    }

    # ==========================================================================
    # STAGE 2: PURGE EXPIRED ARCHIVES, EMPTY DIRECTORIES & EXPIRED LOGS
    # ==========================================================================
    Write-Verbose "=== Stage 2: Purging Expired Archives (Delete cutoff: $($deleteCutoff.ToString('yyyy-MM-dd HH:mm:ss'))) ==="

    if ([System.IO.Directory]::Exists($config.ArchiveFolder)) {
        # Phase 2A: Collect expired .zip archives in ArchiveFolder
        $stage2Candidates = New-Object 'System.Collections.Generic.List[object]'
        $archStack = New-Object 'System.Collections.Generic.Stack[string]'
        $archStack.Push($config.ArchiveFolder)

        while ($archStack.Count -gt 0) {
            $currentArchDir = $archStack.Pop()

            # Do not touch LogsFolder if nested inside ArchiveFolder
            if (Test-IsSubPathOrEqual -BasePath $config.LogsFolder -CandidatePath $currentArchDir) {
                continue
            }

            try {
                foreach ($subDir in [System.IO.Directory]::EnumerateDirectories($currentArchDir)) {
                    $dirAttrs = [System.IO.File]::GetAttributes($subDir)
                    if (($dirAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        continue
                    }
                    $archStack.Push($subDir)
                }
            }
            catch {
                $stats.Errors++
                Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $currentArchDir `
                    -Details ("Failed to enumerate ArchiveFolder subdirectories: {0}" -f $_.Exception.Message)
            }

            $zipEnumerable = $null
            try {
                $zipEnumerable = [System.IO.Directory]::EnumerateFiles($currentArchDir, '*.zip')
            }
            catch {
                $stats.Errors++
                Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $currentArchDir `
                    -Details ("Failed to enumerate archives: {0}" -f $_.Exception.Message)
                continue
            }

            foreach ($zipPath in $zipEnumerable) {
                try {
                    $zipInfo = New-Object System.IO.FileInfo($zipPath)
                    if (-not $zipInfo.Exists) {
                        continue
                    }

                    # Compare archive LastWriteTime against DaysBeforeDelete threshold
                    if ($zipInfo.LastWriteTime -ge $deleteCutoff) {
                        continue
                    }

                    $stage2Candidates.Add([PSCustomObject]@{
                        ZipPath       = $zipPath
                        Length        = $zipInfo.Length
                        LastWriteTime = $zipInfo.LastWriteTime
                    })
                }
                catch {
                    $stats.Errors++
                    Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' `
                        -OriginalPath $zipPath -DestinationPath '-' `
                        -OriginalSize 0 -CompressedSize 0 `
                        -Details ("Failed to inspect expired archive metadata: {0}" -f $_.Exception.Message)
                }
            }
        }

        # Phase 2B: Sort expired archives oldest-first and purge
        $sortedStage2 = if ($stage2Candidates.Count -gt 0) {
            @($stage2Candidates | Sort-Object -Property LastWriteTime, ZipPath)
        }
        else {
            @()
        }

        foreach ($zipCand in $sortedStage2) {
            $zipPath        = $zipCand.ZipPath
            $archiveSize    = $zipCand.Length
            $zipLastWrite   = $zipCand.LastWriteTime
            $zipDateMod     = $zipLastWrite.ToString('yyyy-MM-dd HH:mm:ss')

            # Enforce MaxFilesToDeletePerRun across Stage 1 + Stage 2
            if ($hasDeleteLimit) {
                $totalDeletesCommitted = if ($isWhatIf) {
                    $stats.WhatIfArchiveCount + $stats.WhatIfPurgeCount
                }
                else {
                    $stats.SourceFilesRemoved + $stats.ArchivesPurged
                }

                if ($totalDeletesCommitted -ge $config.MaxFilesToDeletePerRun) {
                    $stats.DeletionLimitReached = $true
                    Write-AuditLogEntry -Writer $logWriter -Action 'LIMIT_REACHED' `
                        -DateModified $zipDateMod `
                        -OriginalPath $zipPath -DestinationPath '-' `
                        -OriginalSize $archiveSize -CompressedSize $archiveSize `
                        -Details ("MaxFilesToDeletePerRun ({0}) reached during Stage 2; remaining expired archives deferred to next run." -f $config.MaxFilesToDeletePerRun)
                    break
                }
            }

            try {
                if ($PSCmdlet.ShouldProcess($zipPath, "Permanently delete expired archive (LastWriteTime: $($zipLastWrite.ToString('yyyy-MM-dd')))")) {
                    [System.IO.File]::Delete($zipPath)
                    $stats.ArchivesPurged++
                    $stats.PurgedArchiveBytes += $archiveSize

                    Write-AuditLogEntry -Writer $logWriter -Action 'ARCHIVE_DELETED' `
                        -DateModified $zipDateMod `
                        -OriginalPath $zipPath -DestinationPath '-' `
                        -OriginalSize $archiveSize -CompressedSize $archiveSize `
                        -Details ("Expired archive older than {0} days" -f $config.DaysBeforeDelete)
                }
                else {
                    $stats.WhatIfPurgeCount++
                    Write-AuditLogEntry -Writer $logWriter -Action 'WHATIF_ARCHIVE_DELETED' `
                        -DateModified $zipDateMod `
                        -OriginalPath $zipPath -DestinationPath '-' `
                        -OriginalSize $archiveSize -CompressedSize $archiveSize `
                        -Details ("Dry-run: would delete expired archive older than {0} days" -f $config.DaysBeforeDelete)
                }
            }
            catch {
                if (Test-IsFileLockException -Exception $_.Exception) {
                    $stats.SkippedLocked++
                    Write-AuditLogEntry -Writer $logWriter -Action 'SKIPPED_LOCKED' `
                        -DateModified $zipDateMod `
                        -OriginalPath $zipPath -DestinationPath '-' `
                        -OriginalSize 0 -CompressedSize 0 `
                        -Details ("Expired archive is locked or in use: {0}" -f $_.Exception.Message)
                }
                else {
                    $stats.Errors++
                    Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' `
                        -DateModified $zipDateMod `
                        -OriginalPath $zipPath -DestinationPath '-' `
                        -OriginalSize 0 -CompressedSize 0 `
                        -Details ("Failed to delete expired archive: {0}" -f $_.Exception.Message)
                }
            }
        }

        # Clean up empty subdirectories in ArchiveFolder (if configured)
        if ($config.CleanEmptyArchiveSubfolders) {
            Remove-EmptySubdirectories `
                -RootFolder $config.ArchiveFolder `
                -ProtectedPaths @($config.LogsFolder) `
                -CallingCmdlet $PSCmdlet `
                -LogWriter $logWriter `
                -Stats $stats
        }
    }

    # Clean up empty subdirectories in SourceFolders (if configured)
    if ($config.CleanEmptySourceSubfolders) {
        foreach ($sourceRoot in $config.SourceFolders) {
            Remove-EmptySubdirectories `
                -RootFolder $sourceRoot `
                -ProtectedPaths $protectedPaths `
                -CallingCmdlet $PSCmdlet `
                -LogWriter $logWriter `
                -Stats $stats
        }
    }

    # --------------------------------------------------------------------------
    # Purge Expired Log Files in LogsFolder
    # --------------------------------------------------------------------------
    Write-Verbose "=== Cleaning Expired Logs (Retention cutoff: $($logCutoff.ToString('yyyy-MM-dd HH:mm:ss'))) ==="
    try {
        foreach ($oldLogPath in [System.IO.Directory]::EnumerateFiles($config.LogsFolder, 'FileArchiver_*.*')) {
            # Never delete the active run's log file
            if ($oldLogPath.Equals($logFilePath, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }

            $ext = [System.IO.Path]::GetExtension($oldLogPath)
            if ($ext -notin @('.log', '.csv')) {
                continue
            }

            try {
                $oldLogInfo = New-Object System.IO.FileInfo($oldLogPath)
                if ($oldLogInfo.Exists -and $oldLogInfo.LastWriteTime -lt $logCutoff) {
                    $logSize = $oldLogInfo.Length
                    $oldLogDateMod = $oldLogInfo.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
                    if ($PSCmdlet.ShouldProcess($oldLogPath, "Delete expired log file (older than $($config.LogRetentionDays) days)")) {
                        [System.IO.File]::Delete($oldLogPath)
                        $stats.LogsPurged++
                        Write-AuditLogEntry -Writer $logWriter -Action 'LOG_DELETED' `
                            -DateModified $oldLogDateMod `
                            -OriginalPath $oldLogPath -DestinationPath '-' `
                            -OriginalSize $logSize -CompressedSize 0 `
                            -Details ("Expired log older than {0} days" -f $config.LogRetentionDays)
                    }
                    else {
                        Write-AuditLogEntry -Writer $logWriter -Action 'WHATIF_LOG_DELETED' `
                            -DateModified $oldLogDateMod `
                            -OriginalPath $oldLogPath -DestinationPath '-' `
                            -OriginalSize $logSize -CompressedSize 0 `
                            -Details ("Dry-run: would delete expired log older than {0} days" -f $config.LogRetentionDays)
                    }
                }
            }
            catch {
                if (Test-IsFileLockException -Exception $_.Exception) {
                    $stats.SkippedLocked++
                    Write-AuditLogEntry -Writer $logWriter -Action 'SKIPPED_LOCKED' -OriginalPath $oldLogPath `
                        -Details ("Expired log file is locked: {0}" -f $_.Exception.Message)
                }
                else {
                    $stats.Errors++
                    Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $oldLogPath `
                        -Details ("Failed to delete expired log file: {0}" -f $_.Exception.Message)
                }
            }
        }
    }
    catch {
        $stats.Errors++
        Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath $config.LogsFolder `
            -Details ("Failed to enumerate LogsFolder for log retention cleanup: {0}" -f $_.Exception.Message)
    }

    if ($stats.Errors -gt 0) {
        $exitCode = 1
    }
    } # end if ($lockAcquired)
}
catch {
    $exitCode = 3
    $fatalMsg = "FATAL ERROR: $($_.Exception.Message)"
    Write-Error -Message $fatalMsg -ErrorAction Continue
    if ($null -ne $logWriter) {
        Write-AuditLogEntry -Writer $logWriter -Action 'ERROR' -OriginalPath '-' -Details $fatalMsg
    }
}
finally {
    $stopwatch.Stop()
    $runEnd = Get-Date
    $elapsed = $stopwatch.Elapsed

    # Append Final Run Summary Block
    if ($null -ne $logWriter) {
        $compressionSavedBytes = $stats.TotalOriginalBytes - $stats.TotalCompressedBytes
        $compressionRatioPct = if ($stats.TotalOriginalBytes -gt 0) {
            [math]::Round((($compressionSavedBytes / [double]$stats.TotalOriginalBytes) * 100), 2)
        }
        else {
            0.0
        }
        $totalNetSpaceFreed = $compressionSavedBytes + $stats.PurgedArchiveBytes

        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $summaryLines = @(
            '--------------------------------------------------------------------------------'
            '=== RUN SUMMARY ==='
            "Run End Time                : $($runEnd.ToString('yyyy-MM-dd HH:mm:ss.fff'))"
            ([string]::Format($inv, 'Total Duration              : {0:hh\:mm\:ss\.fff} ({1:N2} seconds)', $elapsed, $elapsed.TotalSeconds))
            "WhatIf (Dry-Run)            : $([bool]$WhatIfPreference)"
            "Total Files Scanned         : $($stats.FilesScanned)"
            "Total Files Matched         : $($stats.FilesMatched)"
            "Total Files Zipped          : $($stats.FilesZipped)"            
            "Total Archives Created      : $($stats.ArchivesCreated)"
            "Total Archives Purged       : $($stats.ArchivesPurged)"
            "Total Files Deleted (S1+S2) : $($stats.SourceFilesRemoved + $stats.ArchivesPurged)"
            "Max Files Delete Limit      : $(if ($config.MaxFilesToDeletePerRun -eq 0) { 'Unlimited' } else { $config.MaxFilesToDeletePerRun })"
            "Deletion Limit Reached      : $($stats.DeletionLimitReached)"
            "Total Empty Dirs Removed    : $($stats.EmptyDirsRemoved)"
            "Total Expired Logs Purged   : $($stats.LogsPurged)"
            ([string]::Format($inv, 'Original Source Size        : {0} ({1:N0} bytes)', (Format-ByteSize -Bytes $stats.TotalOriginalBytes), $stats.TotalOriginalBytes))
            ([string]::Format($inv, 'Compressed Archive Size     : {0} ({1:N0} bytes)', (Format-ByteSize -Bytes $stats.TotalCompressedBytes), $stats.TotalCompressedBytes))
            ([string]::Format($inv, 'Space Saved (Compression)   : {0} ({1:N0} bytes | {2:N2}%)', (Format-ByteSize -Bytes $compressionSavedBytes), $compressionSavedBytes, $compressionRatioPct))
            ([string]::Format($inv, 'Space Freed (Archive Purge) : {0} ({1:N0} bytes)', (Format-ByteSize -Bytes $stats.PurgedArchiveBytes), $stats.PurgedArchiveBytes))
            ([string]::Format($inv, 'Total Net Space Freed       : {0} ({1:N0} bytes)', (Format-ByteSize -Bytes $totalNetSpaceFreed), $totalNetSpaceFreed))
            "Skipped (Locked) Count      : $($stats.SkippedLocked)"
            "Errors Count                : $($stats.Errors)"
            "Exit Code                   : $exitCode"
            '================================================================================'
        )

        foreach ($sLine in $summaryLines) {
            $logWriter.WriteLine($sLine)
        }

        $logWriter.Flush()
        $logWriter.Dispose()
        $logWriter = $null
    }

    # Release and remove the lock file
    if ($null -ne $lockStream) {
        try { $lockStream.Dispose() } catch { }
        $lockStream = $null
        if (-not [string]::IsNullOrEmpty($lockFilePath) -and [System.IO.File]::Exists($lockFilePath)) {
            try { [System.IO.File]::Delete($lockFilePath) } catch { }
        }
    }
}

exit $exitCode
