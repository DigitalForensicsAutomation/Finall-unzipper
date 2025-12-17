#Requires -Version 5.1

# ================= CONFIG =================
$BasePath     = "C:\Archive"
$StableWait   = 5
$MaxRetries   = 3
$SevenZipPath = "C:\Program Files\7-Zip\7z.exe"
$PartCheckInterval = 10  # Seconds between checking for missing parts
$MaxPartWait  = 300      # Maximum seconds to wait for all parts (5 minutes)
# =========================================

$Incoming  = Join-Path $BasePath "Incoming"
$Temp      = Join-Path $BasePath "Temp"
$Completed = Join-Path $BasePath "Completed"
$Processed = Join-Path $BasePath "Processed"
$Failed    = Join-Path $BasePath "Failed"
$LogFile   = Join-Path $BasePath "archive.log"

# === FIND 7-ZIP ===
if (-not (Test-Path $SevenZipPath)) {
    $cmd = Get-Command "7z.exe" -ErrorAction SilentlyContinue
    if ($cmd) { 
        $SevenZipPath = $cmd.Source 
    } else {
        $SevenZipPath = "7z"
    }
}

# === ENSURE DIRECTORIES ===
foreach ($dir in @($Incoming,$Temp,$Completed,$Processed,$Failed)) {
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}

# === LOGGING ===
function Write-Log {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )

    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message

    switch ($Level) {
        "ERROR"   { Write-Host $line -ForegroundColor Red }
        "WARN"    { Write-Host $line -ForegroundColor Yellow }
        "SUCCESS" { Write-Host $line -ForegroundColor Green }
        default   { Write-Host $line }
    }

    try {
        Add-Content -Path $LogFile -Value $line -ErrorAction Stop
    }
    catch {
        Write-Host "Failed to write to log file: $_" -ForegroundColor Red
    }
}

# === AUDIO ALERTS ===
function Beep-NewFile { [console]::Beep(1200,150); Start-Sleep -Milliseconds 100; [console]::Beep(1200,150) }
function Beep-ExtractStart { [console]::Beep(600,200); Start-Sleep -Milliseconds 50; [console]::Beep(900,200) }
function Beep-ExtractSuccess { [console]::Beep(1400,400) }
function Beep-ExtractFail { [console]::Beep(400,500) }
function Beep-WaitingForParts { [console]::Beep(800,100) }

# === FILE STABILITY CHECK ===
function Wait-FileStable {
    param([string]$Path)

    if (-not (Test-Path $Path)) { return $false }

    Start-Sleep -Seconds 2
    
    $size1 = (Get-Item $Path).Length
    Start-Sleep -Seconds $StableWait

    if (-not (Test-Path $Path)) { return $false }

    $size2 = (Get-Item $Path).Length
    return ($size1 -eq $size2)
}

# === GET SPLIT PARTS ===
function Get-ArchiveParts {
    param([string]$FirstPart)
    $dir  = Split-Path $FirstPart
    $base = [System.IO.Path]::GetFileNameWithoutExtension($FirstPart)
    Get-ChildItem -Path $dir -File | Where-Object { $_.Name -match "^$([regex]::Escape($base))\.\d{3}$" } | Sort-Object Name
}

# === DETECT EXPECTED PART COUNT ===
function Get-ExpectedPartCount {
    param([string]$FirstPart)
    
    # Try to read 7z header to determine total parts
    # This is a best-effort approach using 7z list command
    try {
        $output = & $SevenZipPath l "$FirstPart" 2>&1
        if ($output -match "Volumes = (\d+)") {
            return [int]$matches[1]
        }
    }
    catch {
        Write-Log "Could not determine part count from archive header" "WARN"
    }
    
    # Fallback: scan for highest numbered part in directory
    $dir  = Split-Path $FirstPart
    $base = [System.IO.Path]::GetFileNameWithoutExtension($FirstPart)
    $allParts = Get-ChildItem -Path $dir -File | Where-Object { $_.Name -match "^$([regex]::Escape($base))\.(\d{3})$" }
    
    if ($allParts.Count -gt 0) {
        $highest = ($allParts | ForEach-Object { 
            if ($_.Name -match "\.(\d{3})$") { [int]$matches[1] }
        } | Measure-Object -Maximum).Maximum
        return $highest
    }
    
    return 0
}

# === VERIFY ALL PARTS PRESENT ===
function Test-AllPartsPresent {
    param([string]$FirstPart)
    
    $parts = Get-ArchiveParts $FirstPart
    if ($parts.Count -eq 0) { return $false }
    
    # Check sequential numbering from .001
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $expected = "{0:D3}" -f ($i + 1)
        if ($parts[$i].Name -notmatch "\.$expected$") { 
            Write-Log "Missing part: expected .$expected, found $($parts[$i].Name)" "WARN"
            return $false 
        }
    }
    
    # Check if all parts are stable (not being written)
    foreach ($part in $parts) {
        if (-not (Wait-FileStable $part.FullName)) {
            Write-Log "Part $($part.Name) is still being written" "WARN"
            return $false
        }
    }
    
    return $true
}

# === WAIT FOR ALL PARTS ===
function Wait-AllParts {
    param([string]$FirstPart)
    
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($FirstPart)
    $startTime = Get-Date
    $expectedCount = Get-ExpectedPartCount $FirstPart
    
    Write-Log "Waiting for all parts of $baseName..."
    if ($expectedCount -gt 0) {
        Write-Log "Expected part count: $expectedCount"
    }
    
    while (((Get-Date) - $startTime).TotalSeconds -lt $MaxPartWait) {
        $currentParts = Get-ArchiveParts $FirstPart
        $currentCount = $currentParts.Count
        
        Write-Log "Found $currentCount parts so far..." "INFO"
        
        # If we know expected count, check against it
        if ($expectedCount -gt 0) {
            if ($currentCount -ge $expectedCount) {
                if (Test-AllPartsPresent $FirstPart) {
                    Write-Log "All $currentCount parts present and stable" "SUCCESS"
                    return $true
                }
            } else {
                Write-Log "Waiting for remaining parts ($currentCount/$expectedCount)..." "INFO"
            }
        }
        # Otherwise, check if sequence is complete and stable
        else {
            if ($currentCount -gt 1 -and (Test-AllPartsPresent $FirstPart)) {
                Write-Log "All $currentCount parts present and stable" "SUCCESS"
                return $true
            }
        }
        
        Beep-WaitingForParts
        Start-Sleep -Seconds $PartCheckInterval
    }
    
    Write-Log "Timeout waiting for all parts after $MaxPartWait seconds" "ERROR"
    return $false
}

# === MOVE PARTS ===
function Move-Parts {
    param($Parts, [string]$Destination)
    foreach ($p in $Parts) {
        if (Test-Path $p.FullName) {
            Move-Item -LiteralPath $p.FullName -Destination (Join-Path $Destination $p.Name) -Force -ErrorAction SilentlyContinue
        }
    }
}

# === EXTRACT ARCHIVE ===
function Extract-Archive {
    param([string]$Archive, [string]$OutDir)
    $proc = Start-Process -FilePath $SevenZipPath -ArgumentList "x `"$Archive`" -o`"$OutDir`" -y" -Wait -NoNewWindow -PassThru
    return ($proc.ExitCode -le 1)
}

# === PROCESS SINGLE ARCHIVE ===
function Process-ArchiveFile {
    param($ArchiveFileItem)

    $a = $ArchiveFileItem
    Write-Log "Detected archive $($a.Name)"
    Beep-NewFile

    # Wait for first part to be stable
    if (-not (Wait-FileStable $a.FullName)) {
        Write-Log "File $($a.Name) is unstable or vanished. Skipping." "WARN"
        return
    }

    # NEW: Wait for all parts to be present before extraction
    if (-not (Wait-AllParts $a.FullName)) {
        Write-Log "Could not verify all parts for $($a.Name). Moving to Failed." "ERROR"
        $parts = Get-ArchiveParts $a.FullName
        Move-Parts $parts $Failed
        return
    }

    $parts = Get-ArchiveParts $a.FullName
    Write-Log "Starting extraction of $($parts.Count) parts for $($a.Name)" "INFO"

    $workDir = Join-Path $Temp $a.BaseName
    if (Test-Path $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null

    $success = $false

    for ($i = 1; $i -le $MaxRetries; $i++) {
        Write-Log "Extraction attempt $i for $($a.Name)"
        Beep-ExtractStart

        if (Extract-Archive $a.FullName $workDir) {
            if ((Get-ChildItem $workDir -Recurse -File -ErrorAction SilentlyContinue).Count -gt 0) {
                $success = $true
                break
            }
        }
        Start-Sleep -Seconds 3
    }

    if ($success) {
        Write-Log "Extraction successful for $($a.Name)" "SUCCESS"
        Beep-ExtractSuccess
        
        $archiveRoot = Join-Path $Completed $a.BaseName
        $files = Get-ChildItem -Path $workDir -Recurse -File -ErrorAction SilentlyContinue
        
        foreach ($file in $files) {
            if (-not (Test-Path $file.FullName)) { continue }
            $rel  = $file.FullName.Substring($workDir.Length).TrimStart('\')
            $dest = Join-Path $archiveRoot $rel
            $dir  = Split-Path $dest
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Move-Item -LiteralPath $file.FullName -Destination $dest -Force -ErrorAction SilentlyContinue
        }

        Start-Sleep -Seconds 2
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
        Move-Parts $parts $Processed
    }
    else {
        Write-Log "Extraction failed for $($a.Name)" "ERROR"
        Beep-ExtractFail
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
        Move-Parts $parts $Failed
    }
    Write-Log "-----------------------------------"
}

# === START MONITOR (FileSystemWatcher) ===
Write-Log "Archive Monitor Started (Event Driven)" "SUCCESS"
Write-Log "Watching $Incoming for *.001 files..."

$watcher = New-Object System.IO.FileSystemWatcher
$watcher.Path = $Incoming
$watcher.Filter = "*.001"
$watcher.IncludeSubdirectories = $false
$watcher.EnableRaisingEvents = $true

$action = { 
    $path = $Event.SourceEventArgs.FullPath
    $name = $Event.SourceEventArgs.Name
    $changeType = $Event.SourceEventArgs.ChangeType
    
    Start-Sleep -Milliseconds 500
    
    if (Test-Path $path) {
        $item = Get-Item $path
        Process-ArchiveFile -ArchiveFileItem $item
    }
}

Register-ObjectEvent $watcher "Created" -Action $action | Out-Null

try {
    while ($true) {
        Start-Sleep -Seconds 5
        $missed = Get-ChildItem -Path $Incoming -Filter "*.001" -File
        foreach ($m in $missed) {
             if ($m.LastWriteTime -lt (Get-Date).AddSeconds(-10)) {
                 Process-ArchiveFile -ArchiveFileItem $m
             }
        }
    }
}
finally {
    Unregister-Event -SourceIdentifier "FileSystemWatcher.Created" -ErrorAction SilentlyContinue
    $watcher.Dispose()
    Write-Log "Monitor Stopped"
}
