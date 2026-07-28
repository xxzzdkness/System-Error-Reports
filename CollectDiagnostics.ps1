#requires -version 5.1
[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$script:CollectorVersion = '0.1.0'
$script:Results = New-Object System.Collections.Generic.List[object]
$script:ManifestNotes = New-Object System.Collections.Generic.List[string]
$script:ErrorFile = $null
$script:Workspace = $null
$script:PackageRoot = $null
$script:CopyBudgetBytes = 1536MB
$script:CopiedLargeBytes = 0L
$script:StartTime = Get-Date

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Add-CollectionError {
    param([string]$Module, [string]$Operation, [string]$Command, [Nullable[int]]$ExitCode, [Exception]$Exception)
    if (-not $script:ErrorFile) { return }
    $code = if ($null -eq $ExitCode) { '' } else { $ExitCode.Value }
    $type = if ($Exception) { $Exception.GetType().FullName } else { '' }
    $message = if ($Exception) { $Exception.Message -replace "`r?`n", ' ' } else { '' }
    Add-Content -LiteralPath $script:ErrorFile -Encoding UTF8 -Value ("{0:o}`tModule={1}`tOperation={2}`tCommand={3}`tExitCode={4}`tExceptionType={5}`tMessage={6}" -f (Get-Date),$Module,$Operation,$Command,$code,$type,$message)
}

function Add-ModuleResult {
    param([string]$Module, [string]$Status, [int]$FileCount = 0, [long]$Bytes = 0, [string]$Details = '')
    $script:Results.Add([pscustomobject]@{ Module=$Module; Status=$Status; FileCount=$FileCount; Bytes=$Bytes; Details=$Details })
}

function Get-FailureStatus {
    param([Exception]$Exception)
    if ($Exception -is [System.UnauthorizedAccessException] -or $Exception.Message -match 'denied|0x5') { return 'ACCESS DENIED' }
    return 'FAILED'
}

function Select-TimeRange {
    $choices = @(
        @{Label='Last 30 minutes'; Minutes=30}, @{Label='Last 1 hour'; Minutes=60},
        @{Label='Last 3 hours'; Minutes=180}, @{Label='Last 6 hours'; Minutes=360},
        @{Label='Last 24 hours'; Minutes=1440}, @{Label='Last 48 hours'; Minutes=2880}
    )
    while ($true) {
        Clear-Host
        Write-Host 'Windows Diagnostic Data Collector'
        Write-Host "`nThis package may contain system identifiers, installed software information,"
        Write-Host 'file paths, network configuration, and crash-memory data.'
        Write-Host "Share it only with a trusted technician.`n"
        Write-Host 'Select collection range:'
        for ($i=0; $i -lt $choices.Count; $i++) { Write-Host ('[{0}] {1}' -f ($i+1),$choices[$i].Label) }
        try { $answer = Read-Host "`nEnter 1-6" } catch { return $null }
        if ($answer -match '^[1-6]$') {
            $choice = $choices[[int]$answer-1]
            return [pscustomobject]@{ Label=$choice.Label; Minutes=$choice.Minutes; SinceUtc=[DateTime]::UtcNow.AddMinutes(-$choice.Minutes) }
        }
        Write-Host 'Please enter a number from 1 through 6.' -ForegroundColor Yellow
        Start-Sleep -Seconds 1
    }
}

function Select-DestinationFolder {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'Select where to save the diagnostic package'
    $dialog.ShowNewFolderButton = $true
    try {
        if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
        return $dialog.SelectedPath
    } finally { $dialog.Dispose() }
}

function Test-DestinationWritable {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    $probe = Join-Path $Path ('.wdc-write-test-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    try { [IO.File]::WriteAllText($probe, 'test'); Remove-Item -LiteralPath $probe -Force; return $true }
    catch { if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }; return $false }
}

function New-CollectionWorkspace {
    param([string]$RootName)
    $workspace = Join-Path ([IO.Path]::GetTempPath()) ('WindowsDiagnosticCollector-{0}' -f [guid]::NewGuid())
    $root = Join-Path $workspace $RootName
    $dirs = @('EventLogs','CrashDumps\Minidump','CrashDumps\LiveKernelReports','CrashDumps\MemoryDumpMetadata','WindowsErrorReporting','StartupRepair','WindowsServicing','SystemInformation','Hardware','Drivers','Devices','Updates','Networking','Configuration')
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    foreach ($dir in $dirs) { New-Item -ItemType Directory -Path (Join-Path $root $dir) -Force | Out-Null }
    return [pscustomobject]@{ Workspace=$workspace; Root=$root }
}

function Invoke-CommandWithTimeout {
    param([string]$Module,[string]$FilePath,[string[]]$Arguments,[string]$OutputPath,[int]$TimeoutSeconds=60)
    $stdout = "$OutputPath.stdout.tmp"; $stderr = "$OutputPath.stderr.tmp"
    try {
        $p = Start-Process -FilePath $FilePath -ArgumentList $Arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        if (-not $p.WaitForExit($TimeoutSeconds * 1000)) {
            $p.Kill(); $p.WaitForExit(); throw [TimeoutException]::new("Command exceeded $TimeoutSeconds seconds")
        }
        if (Test-Path $stdout) { Move-Item -LiteralPath $stdout -Destination $OutputPath -Force }
        if ($p.ExitCode -ne 0) { $e=[Exception]::new("Command exited with code $($p.ExitCode)"); Add-CollectionError $Module 'External command' "$FilePath $($Arguments -join ' ')" $p.ExitCode $e; return 'FAILED' }
        return 'SUCCESS'
    } catch [TimeoutException] { Add-CollectionError $Module 'External command timeout' "$FilePath $($Arguments -join ' ')" $null $_.Exception; return 'TIMEOUT' }
    catch { Add-CollectionError $Module 'External command' "$FilePath $($Arguments -join ' ')" $null $_.Exception; return (Get-FailureStatus $_.Exception) }
    finally {
        Remove-Item -LiteralPath $stdout -Force -ErrorAction SilentlyContinue
        if (Test-Path $stderr) { if ((Get-Item $stderr).Length -gt 0) { Add-Content -LiteralPath $script:ErrorFile -Value (Get-Content -LiteralPath $stderr -Raw) }; Remove-Item $stderr -Force -ErrorAction SilentlyContinue }
    }
}

function Copy-BudgetedFile {
    param([IO.FileInfo]$File,[string]$Destination,[string]$Module)
    if (($script:CopiedLargeBytes + $File.Length) -gt $script:CopyBudgetBytes) { $script:ManifestNotes.Add("${Module}: SKIPPED BY POLICY - package copy budget would be exceeded: $($File.FullName)"); return $false }
    New-Item -ItemType Directory -Path (Split-Path $Destination -Parent) -Force | Out-Null
    Copy-Item -LiteralPath $File.FullName -Destination $Destination -Force
    $script:CopiedLargeBytes += $File.Length
    return $true
}

function Export-EventLogs {
    param([datetime]$SinceUtc)
    Write-Host 'Exporting Windows event logs...'
    $module='EventLogs'; $count=0; $bytes=0L
    $logs=@('System','Application','Setup','Microsoft-Windows-WHEA-Logger','Microsoft-Windows-Kernel-Boot','Microsoft-Windows-Kernel-Power','Microsoft-Windows-Kernel-PnP','Microsoft-Windows-Kernel-Processor-Power','Microsoft-Windows-Diagnostics-Performance/Operational','Microsoft-Windows-DriverFrameworks-UserMode/Operational','Microsoft-Windows-WindowsUpdateClient/Operational','Microsoft-Windows-DeviceSetupManager/Admin','Microsoft-Windows-DeviceSetupManager/Operational','Microsoft-Windows-Storage-ClassPnP/Operational','Microsoft-Windows-Ntfs/Operational','Microsoft-Windows-Partition/Diagnostic','Microsoft-Windows-DiskDiagnosticDataCollector/Operational','Microsoft-Windows-Resource-Exhaustion-Detector/Operational','Microsoft-Windows-ReliabilityAnalysisComponent/Operational','Microsoft-Windows-WER-SystemErrorReporting/Operational')
    foreach($log in $logs) {
        try {
            $config = Get-WinEvent -ListLog $log -ErrorAction Stop
            if (-not $config.IsEnabled) { $script:ManifestNotes.Add("Event channel NOT AVAILABLE (disabled): $log"); continue }
            $safe = $log -replace '[\\/:*?"<>|]','_'; $out=Join-Path $script:PackageRoot "EventLogs\$safe.evtx"
            $query = "*[System[TimeCreated[@SystemTime&gt;='$($SinceUtc.ToString('o'))']]]"
            & wevtutil.exe epl $log $out "/q:$query" /ow:true
            if ($LASTEXITCODE -ne 0) { throw "wevtutil exited $LASTEXITCODE" }
            $f=Get-Item $out; $count++; $bytes += $f.Length
        } catch {
            if ($_.Exception.Message -match 'does not exist|not be found|No events were found') { $script:ManifestNotes.Add("Event channel NOT AVAILABLE: $log") }
            else { Add-CollectionError $module "Export $log" 'Get-WinEvent/wevtutil epl' $null $_.Exception }
        }
    }
    Add-ModuleResult $module $(if($count){'SUCCESS'}else{'NOT AVAILABLE'}) $count $bytes 'Native EVTX, UTC XPath time filter'
}

function Copy-RecentTree {
    param([string]$Module,[string]$Source,[string]$RelativeDestination,[datetime]$SinceUtc)
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { Add-ModuleResult $Module 'NOT FOUND' 0 0 $Source; return }
    $count=0; $bytes=0L
    try {
        foreach($file in Get-ChildItem -LiteralPath $Source -File -Recurse -ErrorAction Stop | Where-Object {$_.LastWriteTimeUtc -ge $SinceUtc}) {
            $relative=$file.FullName.Substring($Source.TrimEnd('\').Length).TrimStart('\')
            if (Copy-BudgetedFile $file (Join-Path (Join-Path $script:PackageRoot $RelativeDestination) $relative) $Module) { $count++; $bytes += $file.Length }
        }
        Add-ModuleResult $Module 'SUCCESS' $count $bytes $(if($count){''}else{'No files in selected range'})
    } catch { Add-CollectionError $Module "Copy tree $Source" 'Get-ChildItem/Copy-Item' $null $_.Exception; Add-ModuleResult $Module (Get-FailureStatus $_.Exception) $count $bytes $_.Exception.Message }
}

function Copy-CrashDumps {
    param([datetime]$SinceUtc)
    Write-Host 'Copying crash dumps...'; $source=Join-Path $env:windir 'Minidump'; $dest='CrashDumps\Minidump'; $module='Minidumps'
    if (-not (Test-Path $source)) { Add-ModuleResult $module 'NOT FOUND' 0 0 $source; return }
    try {
        $all=@(Get-ChildItem $source -File -Filter '*.dmp' -ErrorAction Stop | Sort-Object LastWriteTimeUtc -Descending); $files=@($all|Where-Object {$_.LastWriteTimeUtc -ge $SinceUtc})
        if (-not $files -and $all) { $files=@($all[0]); $script:ManifestNotes.Add('Minidumps: fallback included the single most recent dump outside the selected range.') }
        $count=0;$bytes=0L; foreach($f in $files){if(Copy-BudgetedFile $f (Join-Path (Join-Path $script:PackageRoot $dest) $f.Name) $module){$count++;$bytes+=$f.Length}}
        Add-ModuleResult $module 'SUCCESS' $count $bytes ''
    } catch { Add-CollectionError $module 'Copy minidumps' 'Get-ChildItem/Copy-Item' $null $_.Exception; Add-ModuleResult $module (Get-FailureStatus $_.Exception) }
}

function Collect-MemoryDumpMetadata {
    $module='MEMORY.DMP metadata';$path=Join-Path $env:windir 'MEMORY.DMP';$out=Join-Path $script:PackageRoot 'CrashDumps\MemoryDumpMetadata\MEMORY-DMP.txt'
    try { if(Test-Path $path){$f=Get-Item $path; @("Exists: True","FullPath: $($f.FullName)","SizeBytes: $($f.Length)","CreationTime: $($f.CreationTime.ToString('o'))","LastWriteTime: $($f.LastWriteTime.ToString('o'))",'ContentIncluded: False (skipped by policy)')|Set-Content $out -Encoding UTF8; Add-ModuleResult $module 'SKIPPED BY POLICY' 1 0 'Metadata collected; dump content excluded'}else{'Exists: False'|Set-Content $out -Encoding UTF8;Add-ModuleResult $module 'NOT FOUND' 1 (Get-Item $out).Length $path} }
    catch { Add-CollectionError $module 'Read file metadata' 'Get-Item' $null $_.Exception;Add-ModuleResult $module (Get-FailureStatus $_.Exception) }
}

function Copy-KnownFiles {
    param([string]$Module,[hashtable]$Files)
    $count=0;$bytes=0L;$missing=0
    foreach($source in $Files.Keys){try{if(Test-Path -LiteralPath $source -PathType Leaf){$f=Get-Item $source;$target=Join-Path $script:PackageRoot $Files[$source];if(Copy-BudgetedFile $f $target $Module){$count++;$bytes+=$f.Length}}else{$missing++;$script:ManifestNotes.Add("$Module NOT FOUND: $source")}}catch{Add-CollectionError $Module "Copy $source" 'Copy-Item' $null $_.Exception}}
    Add-ModuleResult $Module $(if($count){'SUCCESS'}elseif($missing){'NOT FOUND'}else{'FAILED'}) $count $bytes "$missing expected paths missing"
}

function Export-CimClasses {
    param([string]$Module,[string]$Folder,[string[]]$Classes)
    $count=0;$bytes=0L
    foreach($class in $Classes){try{$out=Join-Path $script:PackageRoot "$Folder\$class.xml";Get-CimInstance -ClassName $class -ErrorAction Stop|Export-Clixml -LiteralPath $out -Depth 4;$count++;$bytes+=(Get-Item $out).Length}catch{Add-CollectionError $Module "CIM class $class" 'Get-CimInstance/Export-Clixml' $null $_.Exception}}
    Add-ModuleResult $Module $(if($count){'SUCCESS'}else{'NOT AVAILABLE'}) $count $bytes "$count of $($Classes.Count) CIM classes exported as CLIXML"
}

function Collect-SystemInformation {
    Write-Host 'Collecting system information...';$folder=Join-Path $script:PackageRoot 'SystemInformation';$statuses=@()
    $statuses+=Invoke-CommandWithTimeout 'SystemInformation' 'systeminfo.exe' @('/FO','LIST') (Join-Path $folder 'systeminfo.txt') 60
    $statuses+=Invoke-CommandWithTimeout 'SystemInformation' 'msinfo32.exe' @('/nfo',('"{0}"' -f (Join-Path $folder 'msinfo32.nfo'))) (Join-Path $folder 'msinfo32-launch.txt') 180
    $statuses+=Invoke-CommandWithTimeout 'SystemInformation' 'dxdiag.exe' @('/whql:off','/t',('"{0}"' -f (Join-Path $folder 'dxdiag.txt'))) (Join-Path $folder 'dxdiag-launch.txt') 120
    $files=@(Get-ChildItem $folder -File);Add-ModuleResult 'SystemInformation' $(if($statuses -contains 'SUCCESS'){'SUCCESS'}else{$statuses[0]}) $files.Count (($files|Measure-Object Length -Sum).Sum) ($statuses -join ', ')
}

function Collect-DriverInformation {
    Write-Host 'Collecting driver information...';$folder=Join-Path $script:PackageRoot 'Drivers'
    $a=Invoke-CommandWithTimeout 'Drivers' 'driverquery.exe' @('/FO','CSV','/V') (Join-Path $folder 'driverquery.csv') 60
    $b=Invoke-CommandWithTimeout 'Drivers' 'pnputil.exe' @('/enum-drivers') (Join-Path $folder 'pnputil-enum-drivers.txt') 60
    Export-CimClasses 'Driver CIM information' 'Drivers' @('Win32_PnPSignedDriver','Win32_SystemDriver')
    $files=@(Get-ChildItem $folder -File);Add-ModuleResult 'Driver commands' $(if($a -eq 'SUCCESS' -or $b -eq 'SUCCESS'){'SUCCESS'}else{'FAILED'}) $files.Count (($files|Measure-Object Length -Sum).Sum) "driverquery=$a; pnputil=$b"
}

function Collect-DeviceInformation {
    Write-Host 'Collecting device information...';$module='Devices';$folder=Join-Path $script:PackageRoot 'Devices'
    try{$devices=Get-CimInstance Win32_PnPEntity -ErrorAction Stop;$devices|Export-Clixml (Join-Path $folder 'all-devices.xml') -Depth 4;$devices|Select-Object Name,PNPDeviceID,Manufacturer,PNPClass,Status,ConfigManagerErrorCode,Service|Export-Csv (Join-Path $folder 'all-devices.csv') -NoTypeInformation -Encoding UTF8;$devices|Where-Object {$_.ConfigManagerErrorCode -ne 0}|Export-Csv (Join-Path $folder 'devices-nonzero-config-manager-code.csv') -NoTypeInformation -Encoding UTF8;$files=@(Get-ChildItem $folder -File);Add-ModuleResult $module 'SUCCESS' $files.Count (($files|Measure-Object Length -Sum).Sum) "$($devices.Count) devices"}catch{Add-CollectionError $module 'CIM device snapshot' 'Get-CimInstance Win32_PnPEntity' $null $_.Exception;Add-ModuleResult $module (Get-FailureStatus $_.Exception)}
}

function Collect-UpdateInformation {
    $module='Updates';$folder=Join-Path $script:PackageRoot 'Updates';$count=0
    try{Get-HotFix|Export-Clixml (Join-Path $folder 'installed-hotfixes.xml');$count++}catch{Add-CollectionError $module 'Installed hotfixes' 'Get-HotFix' $null $_.Exception}
    try{$session=New-Object -ComObject Microsoft.Update.Session;$searcher=$session.CreateUpdateSearcher();$n=$searcher.GetTotalHistoryCount();$searcher.QueryHistory(0,$n)|Export-Clixml (Join-Path $folder 'windows-update-history.xml') -Depth 4;$count++}catch{Add-CollectionError $module 'Windows Update history' 'Microsoft.Update.Session COM' $null $_.Exception}
    $files=@(Get-ChildItem $folder -File);Add-ModuleResult $module $(if($count){'SUCCESS'}else{'NOT AVAILABLE'}) $files.Count (($files|Measure-Object Length -Sum).Sum) ''
}

function Collect-NetworkInformation {
    Write-Host 'Collecting network information...';$folder=Join-Path $script:PackageRoot 'Networking';$results=@()
    $results+=Invoke-CommandWithTimeout 'Networking' 'ipconfig.exe' @('/all') (Join-Path $folder 'ipconfig-all.txt') 30
    $results+=Invoke-CommandWithTimeout 'Networking' 'route.exe' @('print') (Join-Path $folder 'route-print.txt') 30
    $results+=Invoke-CommandWithTimeout 'Networking' 'netsh.exe' @('interface','show','interface') (Join-Path $folder 'netsh-interfaces.txt') 30
    $results+=Invoke-CommandWithTimeout 'Networking' 'netsh.exe' @('winhttp','show','proxy') (Join-Path $folder 'netsh-winhttp-proxy.txt') 30
    Export-CimClasses 'Network adapter CIM information' 'Networking' @('Win32_NetworkAdapter','Win32_NetworkAdapterConfiguration')
    $files=@(Get-ChildItem $folder -File);Add-ModuleResult 'Network commands' $(if($results -contains 'SUCCESS'){'SUCCESS'}else{'FAILED'}) $files.Count (($files|Measure-Object Length -Sum).Sum) ($results -join ', ')
}

function Collect-CrashConfiguration {
    $module='Crash configuration';$out=Join-Path $script:PackageRoot 'Configuration\CrashControl.xml'
    try{Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'|Export-Clixml $out -Depth 3;Add-ModuleResult $module 'SUCCESS' 1 (Get-Item $out).Length 'Narrow CrashControl key only'}catch{Add-CollectionError $module 'Export CrashControl values' 'Get-ItemProperty' $null $_.Exception;Add-ModuleResult $module (Get-FailureStatus $_.Exception)}
}

function Write-Manifest {
    param([string]$OutputName,[string]$Range,[string]$Compression='PENDING',[string]$Verification='PENDING')
    $os='Unavailable';try{$o=Get-CimInstance Win32_OperatingSystem;$os="$($o.Caption) $($o.Version) build $($o.BuildNumber)"}catch{}
    $lines=@('Windows Diagnostic Data Collector - Operational Manifest',"CollectorVersion: $script:CollectorVersion","ScriptVersion: $script:CollectorVersion","StartTime: $($script:StartTime.ToString('o'))","EndTime: $((Get-Date).ToString('o'))","LocalTimezone: $([TimeZoneInfo]::Local.Id)","ComputerName: $env:COMPUTERNAME","WindowsVersion: $os","SelectedTimeRange: $Range","OutputFilename: $OutputName","TemporaryWorkspace: $script:Workspace","LargeFileCopyLimitBytes: $script:CopyBudgetBytes","CompressionResult: $Compression","ZipVerificationResult: $Verification",'', 'MODULE RESULTS','Timestamp | Module | Status | Files | Bytes | Details')
    foreach($r in $script:Results){$lines += "$(Get-Date -Format o) | $($r.Module) | $($r.Status) | $($r.FileCount) | $($r.Bytes) | $($r.Details)"}
    $lines += ''; $lines += 'NOTES'; $lines += $script:ManifestNotes
    $lines|Set-Content -LiteralPath (Join-Path $script:PackageRoot 'manifest.txt') -Encoding UTF8
}

function New-DiagnosticArchive {
    param([string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if(Test-Path $ZipPath){throw "Destination archive already exists: $ZipPath"}
    [IO.Compression.ZipFile]::CreateFromDirectory($script:Workspace,$ZipPath,[IO.Compression.CompressionLevel]::Optimal,$false)
}

function Test-DiagnosticArchive {
    param([string]$ZipPath,[string]$RootName)
    if(-not(Test-Path $ZipPath -PathType Leaf)){return $false};if((Get-Item $ZipPath).Length -le 0){return $false}
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip=[IO.Compression.ZipFile]::OpenRead($ZipPath)
    try{$rootPrefix=$RootName+'/';$hasRoot=$false;$hasManifest=$false;foreach($entry in $zip.Entries){if($entry.FullName.StartsWith($rootPrefix,[StringComparison]::OrdinalIgnoreCase)){$hasRoot=$true};if($entry.FullName.Equals($rootPrefix+'manifest.txt',[StringComparison]::OrdinalIgnoreCase)){$hasManifest=$true}};return ($hasRoot -and $hasManifest)}finally{$zip.Dispose()}
}

function Open-ArchiveInExplorer { param([string]$ZipPath) Start-Process explorer.exe -ArgumentList ('/select,"{0}"' -f $ZipPath) }

if (-not (Test-IsAdministrator)) { Write-Host 'Administrator privileges are required. Launch CollectDiagnostics.bat and approve UAC.' -ForegroundColor Red; exit 5 }
$range=Select-TimeRange;if($null -eq $range){exit 2}
try{$destination=Select-DestinationFolder}catch{Write-Host 'The folder picker could not be opened.' -ForegroundColor Red;exit 10};if(-not $destination){exit 2}
if(-not(Test-DestinationWritable $destination)){Write-Host 'The selected destination does not exist or is not writable.' -ForegroundColor Red;exit 10}
$safeComputer=($env:COMPUTERNAME -replace '[\\/:*?"<>|]','_');if([string]::IsNullOrWhiteSpace($safeComputer)){$safeComputer='Computer'}
$base="PC-Diagnostic-$safeComputer-$(Get-Date -Format 'yyyyMMdd-HHmmss')";$zipPath=Join-Path $destination "$base.zip"
if(Test-Path $zipPath){$base="$base-$([guid]::NewGuid().ToString('N').Substring(0,8))";$zipPath=Join-Path $destination "$base.zip"}
try{
    Write-Host 'Creating temporary workspace...';$workspace=New-CollectionWorkspace $base;$script:Workspace=$workspace.Workspace;$script:PackageRoot=$workspace.Root;$script:ErrorFile=Join-Path $script:PackageRoot 'collection-errors.txt';New-Item -ItemType File -Path $script:ErrorFile -Force|Out-Null
    Export-EventLogs $range.SinceUtc
    Copy-CrashDumps $range.SinceUtc
    Copy-RecentTree 'LiveKernelReports' (Join-Path $env:windir 'LiveKernelReports') 'CrashDumps\LiveKernelReports' $range.SinceUtc
    Collect-MemoryDumpMetadata
    Copy-RecentTree 'WER ReportArchive' (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive') 'WindowsErrorReporting\ReportArchive' $range.SinceUtc
    Copy-RecentTree 'WER ReportQueue' (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue') 'WindowsErrorReporting\ReportQueue' $range.SinceUtc
    Copy-KnownFiles 'Startup and boot logs' @{(Join-Path $env:windir 'System32\LogFiles\Srt\SrtTrail.txt')='StartupRepair\SrtTrail.txt';(Join-Path $env:windir 'ntbtlog.txt')='StartupRepair\ntbtlog.txt';(Join-Path $env:windir 'bootstat.dat')='StartupRepair\bootstat.dat'}
    Write-Host 'Collecting Windows servicing logs...';Copy-KnownFiles 'Windows servicing logs' @{(Join-Path $env:windir 'Logs\CBS\CBS.log')='WindowsServicing\CBS.log';(Join-Path $env:windir 'Logs\DISM\dism.log')='WindowsServicing\dism.log';(Join-Path $env:windir 'Panther\setupact.log')='WindowsServicing\setupact.log';(Join-Path $env:windir 'Panther\setuperr.log')='WindowsServicing\setuperr.log'}
    Collect-SystemInformation
    Export-CimClasses 'Hardware' 'Hardware' @('Win32_ComputerSystem','Win32_BaseBoard','Win32_BIOS','Win32_Processor','Win32_PhysicalMemory','Win32_VideoController','Win32_DiskDrive','Win32_SCSIController','Win32_LogicalDisk','Win32_Battery','MSAcpi_ThermalZoneTemperature')
    Collect-DriverInformation;Collect-DeviceInformation;Collect-UpdateInformation;Collect-NetworkInformation;Collect-CrashConfiguration
    Write-Manifest $([IO.Path]::GetFileName($zipPath)) $range.Label
    Write-Host 'Creating ZIP archive...';New-DiagnosticArchive $zipPath
    Write-Host 'Verifying archive...';if(-not(Test-DiagnosticArchive $zipPath $base)){throw 'Initial ZIP verification failed'}
    Remove-Item -LiteralPath $zipPath -Force
    Write-Manifest $([IO.Path]::GetFileName($zipPath)) $range.Label 'SUCCESS' 'SUCCESS'
    New-DiagnosticArchive $zipPath
    if(-not(Test-DiagnosticArchive $zipPath $base)){throw 'Final ZIP verification failed'}
    Write-Host 'Cleaning temporary files...';Remove-Item -LiteralPath $script:Workspace -Recurse -Force
    Write-Host "`nDiagnostic package created successfully." -ForegroundColor Green
    Open-ArchiveInExplorer $zipPath
    exit 0
} catch {
    if($script:ErrorFile){Add-CollectionError 'Collector' 'Fatal packaging operation' 'main' $null $_.Exception}
    if(Test-Path $zipPath){Remove-Item $zipPath -Force -ErrorAction SilentlyContinue}
    Write-Host "`nThe diagnostic package could not be completed." -ForegroundColor Red
    Write-Host "Collected files were preserved at:`n$script:Workspace"
    exit 10
}
