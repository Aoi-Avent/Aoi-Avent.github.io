<#
.SYNOPSIS
  Aoi PC Monitor Agent (read-only, localhost only)
.DESCRIPTION
  Serves PC metrics as JSON at http://127.0.0.1:17321/api/metrics
  for the start page at https://aoi-avent.github.io/
  Binds to 127.0.0.1 only. Never writes to any drive.
  Windows PowerShell 5.1 compatible.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\pc-monitor-agent.ps1
  powershell -ExecutionPolicy Bypass -File .\pc-monitor-agent.ps1 -Port 18080
  powershell -ExecutionPolicy Bypass -File .\pc-monitor-agent.ps1 -IntervalMs 250
#>
param(
    [int]$Port = 17321,
    # Target period of the background collection loop in milliseconds.
    # Smaller = fresher snapshots, but the agent itself uses more CPU.
    # Clamped to 100..10000 below.
    [int]$IntervalMs = 500,
    # Internal: set when this script is re-invoked inside the background
    # collector runspace. Not meant to be used directly.
    [switch]$CollectorWorker,
    # Internal: set when this script is re-invoked inside a background
    # refresh runspace (stale-while-revalidate cache producer).
    [switch]$RefreshWorker,
    # Internal: set when this script is re-invoked inside the
    # dedicated fast-path reader runspace (v1.7.2). That runspace
    # owns all PerformanceCounter resolution/creation/NextValue
    # work so a blocking counter can never stall the collector.
    [switch]$FastReaderWorker,
    # Internal: fast reader generation; only the current
    # generation may publish rows/breadcrumbs, so an abandoned
    # reader that wakes up late cannot fight its replacement.
    [int]$FastReaderGeneration = 0,
    # Internal: collector generation. Only the collector whose
    # generation matches SharedState.ActiveGeneration may publish;
    # a superseded (watchdog-abandoned) collector exits instead of
    # overwriting newer snapshots if it ever wakes up.
    [int]$CollectorGeneration = 0
)

$ErrorActionPreference = "Continue"
$AgentVersion = "1.7.2"
if ($IntervalMs -lt 100) { $IntervalMs = 100 }
if ($IntervalMs -gt 10000) { $IntervalMs = 10000 }
$script:IntervalMs = $IntervalMs
$script:StartedAtDate = Get-Date
$script:StartedAt = $script:StartedAtDate.ToString("o")
$script:Warnings = New-Object System.Collections.ArrayList
$script:Cache = @{}
# Snapshot shared between the background collector runspace and the HTTP
# handler. The collector writes a finished JSON string here; the handler
# only reads it, so /api/metrics never waits for collection.
if (Get-Variable -Name "CollectorSharedState" -ErrorAction SilentlyContinue) {
    $script:SharedState = $CollectorSharedState
} else {
    $script:SharedState = [hashtable]::Synchronized(@{
        Json              = $null
        SnapshotUtc       = $null
        Ready             = $false
        Error             = $null
        ConsecutiveErrors = 0
        Stop              = $false
        ActiveGeneration  = 0
        ForceSerial       = $false
        CollectorHeartbeatUtc = $null
        LastCollectionUtc = $null
        CollectionMode    = $null
        FastPath          = $null
        PoolState         = $null
        FastPathDetail    = $null
        WatchdogRestarts  = 0
        ConsecutiveWatchdogRestarts = 0
        LastWatchdogRestartUtc = $null
        FastRows          = [hashtable]::Synchronized(@{})
        FastDisabled      = [hashtable]::Synchronized(@{})
        FastBreadcrumb    = $null
        FastDetailObject  = $null
        FastReaderAvailable = $null
        FastReaderHeartbeatUtc = $null
        FastReaderRestarts = 0
        LastFastHang      = $null
        FastReaderGeneration = 0
    })
}
# Stale-while-revalidate refresh state, shared between the HTTP process,
# the collector runspace and the refresh runspaces. Heavy cached values
# (smartctl, Storage cmdlets, event log, static configuration, ...) are
# produced ONLY in refresh runspaces; the collection cycle reads the
# last completed value and merely enqueues a refresh when it expires,
# so a slow/hung producer can never stall snapshot production.
$script:InRefresher = [bool]$RefreshWorker
if (Get-Variable -Name "RefreshSharedState" -ErrorAction SilentlyContinue) {
    $script:RefreshState = $RefreshSharedState
} elseif ($script:SharedState.ContainsKey("Refresh") -and $script:SharedState.Refresh) {
    $script:RefreshState = $script:SharedState.Refresh
} else {
    $script:RefreshState = [hashtable]::Synchronized(@{
        Cache          = [hashtable]::Synchronized(@{})
        Pending        = [hashtable]::Synchronized(@{})
        Queue          = [System.Collections.Queue]::Synchronized(
                             (New-Object System.Collections.Queue))
        Available      = $false
        Stop           = $false
        LastDurationMs = $null
        LastKey        = $null
        Completed      = 0
        Errors         = 0
        LastCompletedUtc = $null
        WorkerRestarts = 0
        LastWorkerRestartUtc = $null
        SmartDiagnostics = $null
    })
}
try { $script:SharedState.Refresh = $script:RefreshState } catch { }
foreach ($pair in @(
    @("ActiveGeneration", 0), @("ForceSerial", $false),
    @("CollectorHeartbeatUtc", $null), @("LastCollectionUtc", $null),
    @("CollectionMode", $null), @("FastPath", $null), @("PoolState", $null),
    @("FastPathDetail", $null),
    @("WatchdogRestarts", 0), @("ConsecutiveWatchdogRestarts", 0),
    @("LastWatchdogRestartUtc", $null),
    @("FastRows", [hashtable]::Synchronized(@{})),
    @("FastDisabled", [hashtable]::Synchronized(@{})),
    @("FastBreadcrumb", $null), @("FastDetailObject", $null),
    @("FastReaderAvailable", $null),
    @("FastReaderHeartbeatUtc", $null),
    @("FastReaderRestarts", 0), @("LastFastHang", $null),
    @("FastReaderGeneration", 0))) {
    if (-not $script:SharedState.ContainsKey($pair[0])) {
        $script:SharedState[$pair[0]] = $pair[1]
    }
}
foreach ($pair in @(
    @("LastCompletedUtc", $null), @("WorkerRestarts", 0),
    @("LastWorkerRestartUtc", $null), @("SmartDiagnostics", $null))) {
    if (-not $script:RefreshState.ContainsKey($pair[0])) {
        $script:RefreshState[$pair[0]] = $pair[1]
    }
}
# smartctl per-disk backoff state is shared across refresh workers so
# last-good attributes do not flicker between workers.
if (-not $script:RefreshState.ContainsKey("SmartDiskState") -or
    -not $script:RefreshState.SmartDiskState) {
    $script:RefreshState.SmartDiskState =
        [hashtable]::Synchronized(@{})
}
$script:SmartDiskState = $script:RefreshState.SmartDiskState
$script:PrevDiskRaw = @{}
$script:LogicalProcessors = 1
if ($env:NUMBER_OF_PROCESSORS) {
    $parsedCpuCount = 0
    if ([int]::TryParse($env:NUMBER_OF_PROCESSORS, [ref]$parsedCpuCount) -and $parsedCpuCount -gt 0) {
        $script:LogicalProcessors = $parsedCpuCount
    }
}
$script:GatewayAddress = $null

# ---------------------------------------------------------------- helpers

function Add-AgentWarning {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return }
    if (-not $script:Warnings.Contains($Message)) {
        [void]$script:Warnings.Add($Message)
    }
}

function Test-AlternateMode {
    # Named predicates for alternate cache lifetimes, so refresh jobs
    # (which cross runspaces) do not need to carry scriptblocks.
    param([string]$Mode, $Data)
    switch ($Mode) {
        "EmptyDisks" { return (-not $Data -or @($Data.Disks).Count -eq 0) }
        "NoSensors"  { return (-not $Data -or -not $Data.Sensors) }
        default      { return $false }
    }
}

function Invoke-Producer {
    param(
        [scriptblock]$Producer,
        [string]$ProducerName,
        [hashtable]$ProducerArgs
    )
    if ($Producer) {
        $data = & $Producer
        return $data
    }
    if ($ProducerName -notmatch "^Produce-[A-Za-z]+$") {
        throw "不正なプロデューサー名です: $ProducerName"
    }
    $argsHash = @{}
    if ($ProducerArgs) {
        foreach ($name in $ProducerArgs.Keys) {
            $argsHash[$name] = $ProducerArgs[$name]
        }
    }
    $data = & $ProducerName @argsHash
    return $data
}

function Request-AsyncRefresh {
    # Enqueue a refresh job unless one is already pending for the key.
    # A pending entry older than 90s is assumed lost (hung/dead worker)
    # and may be re-enqueued.
    param(
        [string]$Key,
        [string]$ProducerName,
        [hashtable]$ProducerArgs,
        [double]$Seconds,
        [string]$AlternateMode,
        [double]$AlternateSeconds
    )
    $state = $script:RefreshState
    $argsCopy = @{}
    if ($ProducerArgs) {
        foreach ($name in $ProducerArgs.Keys) {
            $argsCopy[$name] = $ProducerArgs[$name]
        }
    }
    [System.Threading.Monitor]::Enter($state.Pending.SyncRoot)
    try {
        if ($state.Pending.ContainsKey($Key)) {
            $ageSec = ([DateTime]::UtcNow -
                [DateTime]$state.Pending[$Key]).TotalSeconds
            if ($ageSec -lt 90) { return }
        }
        $state.Pending[$Key] = [DateTime]::UtcNow
        $state.Queue.Enqueue(@{
            Key              = $Key
            ProducerName     = $ProducerName
            Args             = $argsCopy
            Seconds          = $Seconds
            AlternateMode    = $AlternateMode
            AlternateSeconds = $AlternateSeconds
        })
    } finally {
        [System.Threading.Monitor]::Exit($state.Pending.SyncRoot)
    }
}

function Get-CachedValue {
    # Producer must return a hashtable (or $null) so PowerShell does not
    # unroll single-element arrays on return.
    #
    # With -Async (and a named producer), this is stale-while-revalidate:
    # the collection cycle never runs the producer itself. It returns
    # the last completed value (even when expired) and enqueues a
    # refresh in a background runspace; before the first value exists it
    # returns $DefaultData. Producers therefore cannot stall snapshot
    # production, however slow or hung they are. Inside a refresh
    # runspace (nested calls) or when no refresher is available
    # (synchronous fallback), the producer runs inline with a plain
    # local cache, as before.
    param(
        [string]$Key,
        [double]$Seconds,
        [scriptblock]$Producer,
        [string]$ProducerName,
        [hashtable]$ProducerArgs,
        [switch]$Async,
        $DefaultData = $null,
        # When the produced data matches this predicate, cache it for
        # $AlternateSeconds instead of $Seconds. Used to retry empty
        # results quickly (disk-static) or to back off optional
        # integrations that are not running (LibreHardwareMonitor).
        [scriptblock]$AlternateWhen = $null,
        [string]$AlternateMode,
        [double]$AlternateSeconds = 0
    )
    if ($Async -and $ProducerName -and -not $script:InRefresher -and
        $script:RefreshState -and $script:RefreshState.Available) {
        $entry = $null
        if ($script:RefreshState.Cache.ContainsKey($Key)) {
            $entry = $script:RefreshState.Cache[$Key]
        }
        if ($entry) {
            foreach ($w in @($entry.Warnings)) { Add-AgentWarning $w }
            if ([DateTime]$entry.ExpiresUtc -le [DateTime]::UtcNow) {
                Request-AsyncRefresh -Key $Key -ProducerName $ProducerName `
                    -ProducerArgs $ProducerArgs -Seconds $Seconds `
                    -AlternateMode $AlternateMode `
                    -AlternateSeconds $AlternateSeconds
            }
            return $entry.Data
        }
        Request-AsyncRefresh -Key $Key -ProducerName $ProducerName `
            -ProducerArgs $ProducerArgs -Seconds $Seconds `
            -AlternateMode $AlternateMode -AlternateSeconds $AlternateSeconds
        return $DefaultData
    }
    $now = Get-Date
    if ($script:Cache.ContainsKey($Key)) {
        $entry = $script:Cache[$Key]
        if ($entry.Expires -gt $now) {
            foreach ($w in @($entry.Warnings)) { Add-AgentWarning $w }
            return $entry.Data
        }
    }
    $warningCountBefore = $script:Warnings.Count
    $data = $null
    try {
        $data = Invoke-Producer -Producer $Producer `
            -ProducerName $ProducerName -ProducerArgs $ProducerArgs
    } catch {
        Add-AgentWarning ("{0}: {1}" -f $Key, $_.Exception.Message)
        if ($script:Cache.ContainsKey($Key)) {
            $data = $script:Cache[$Key].Data
        }
    }
    $newWarnings = New-Object System.Collections.ArrayList
    for ($i = $warningCountBefore; $i -lt $script:Warnings.Count; $i++) {
        [void]$newWarnings.Add($script:Warnings[$i])
    }
    $effectiveSeconds = $Seconds
    if ($AlternateSeconds -gt 0) {
        try {
            $alternate = $false
            if ($AlternateWhen) { $alternate = [bool](& $AlternateWhen $data) }
            elseif ($AlternateMode) {
                $alternate = Test-AlternateMode -Mode $AlternateMode -Data $data
            }
            if ($alternate) { $effectiveSeconds = $AlternateSeconds }
        } catch { }
    }
    $script:Cache[$Key] = @{
        Data     = $data
        Expires  = $now.AddSeconds($effectiveSeconds)
        Warnings = @($newWarnings.ToArray())
    }
    return $data
}

function ConvertTo-DoubleOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    try { return [double]$Value } catch { return $null }
}

function ConvertTo-LongOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    try { return [long]$Value } catch { return $null }
}

function ConvertTo-IntOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    try { return [int]$Value } catch { return $null }
}

function Get-RoundedOrNull {
    param($Value, [int]$Digits = 1)
    $number = ConvertTo-DoubleOrNull $Value
    if ($null -eq $number) { return $null }
    return [Math]::Round($number, $Digits)
}

function Limit-Percent {
    param($Value)
    $number = ConvertTo-DoubleOrNull $Value
    if ($null -eq $number) { return $null }
    if ($number -lt 0) { $number = 0 }
    if ($number -gt 100) { $number = 100 }
    return [Math]::Round($number, 1)
}

function ConvertTo-TextOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    $text = ([string]$Value).Trim()
    if ($text -eq "") { return $null }
    return $text
}

function Get-MaskedSerial {
    param($Value)
    $text = ConvertTo-TextOrNull $Value
    if ($null -eq $text) { return $null }
    $text = $text.TrimEnd(".", " ")
    if ($text.Length -le 4) { return "****" }
    return "****" + $text.Substring($text.Length - 4)
}

function ConvertTo-BoolOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [bool]) { return $Value }
    $text = ([string]$Value).Trim().ToLowerInvariant()
    if ($text -eq "true" -or $text -eq "1" -or $text -eq "enabled") { return $true }
    if ($text -eq "false" -or $text -eq "0" -or $text -eq "disabled") { return $false }
    return $null
}

function Get-MaskedMac {
    param($Value)
    $text = ConvertTo-TextOrNull $Value
    if ($null -eq $text) { return $null }
    $parts = @($text -split "[-:]")
    if ($parts.Count -lt 2) { return $null }
    return "**:**:**:**:" + $parts[$parts.Count - 2].ToUpperInvariant() +
        ":" + $parts[$parts.Count - 1].ToUpperInvariant()
}

function Format-IsoDateOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
    try { return ([DateTime]$Value).ToString("o") } catch { return $null }
}

function Invoke-ProcessCapture {
    # Runs an external tool with a hard timeout and captures stdout.
    # Returns @{ ExitCode; StdOut } or $null when it cannot start / times out.
    param(
        [string]$FilePath,
        [string]$Arguments,
        [int]$TimeoutMs = 8000
    )
    $process = $null
    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $FilePath
        $startInfo.Arguments = $Arguments
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true
        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMs)) {
            try { $process.Kill() } catch { }
            return $null
        }
        $stdout = ""
        $stderr = ""
        try { $stdout = $stdoutTask.Result } catch { }
        try { $stderr = $stderrTask.Result } catch { }
        return @{ ExitCode = $process.ExitCode; StdOut = $stdout
                  StdErr = $stderr }
    } catch {
        return $null
    } finally {
        if ($process) { try { $process.Dispose() } catch { } }
    }
}

$script:CimSession = $null
$script:CimSessionBroken = $false

function Get-CimInstances {
    # All CIM queries go through here so that:
    #  - one CimSession is reused instead of reconnecting per query
    #    (session setup is a large part of Get-CimInstance cost), and
    #  - callers can limit marshalled properties with -Property.
    # If the session itself fails, fall back to session-less queries
    # permanently; genuine class/query errors still propagate.
    param(
        [Parameter(Mandatory = $true)][string]$ClassName,
        [string]$Namespace,
        [string[]]$Property,
        [string]$Filter
    )
    $queryParams = @{ ClassName = $ClassName; ErrorAction = "Stop" }
    if ($Namespace) { $queryParams.Namespace = $Namespace }
    if ($Property -and $Property.Count -gt 0) { $queryParams.Property = $Property }
    if ($Filter) { $queryParams.Filter = $Filter }
    if (-not $script:CimSessionBroken) {
        try {
            if (-not $script:CimSession) {
                $script:CimSession = New-CimSession -ErrorAction Stop
            }
            return @(Get-CimInstance @queryParams -CimSession $script:CimSession)
        } catch {
            # Retry once without a session. If that succeeds, the
            # session was the problem; if it also fails, surface the
            # real query error to the caller.
            $result = @(Get-CimInstance @queryParams)
            $script:CimSessionBroken = $true
            if ($script:CimSession) {
                try { Remove-CimSession $script:CimSession -ErrorAction SilentlyContinue } catch { }
                $script:CimSession = $null
            }
            return $result
        }
    }
    return @(Get-CimInstance @queryParams)
}


# ------------------------------------------------- volatile fast path
# v1.7.0: the per-cycle volatile counters (CPU / memory / network /
# disk) are read directly through .NET
# System.Diagnostics.PerformanceCounter instead of WMI/CIM. On the
# reference PC one CIM performance query costs ~280ms and parallel
# CIM timed out into serial cooldown (~1.1s per collection, agent
# CPU 5-6%); resident PerformanceCounter objects cost microseconds
# per NextValue(), so a whole collection should fit in <100ms.
# Counter objects are created once, warmed up (the first NextValue
# of a rate counter is 0), kept resident, and only re-enumerated
# every 30s to follow instance changes (USB plug/unplug); vanished
# instances are disposed.
#
# Localization: category/counter names are localized on Japanese
# Windows, so resolution tries the English names first and then
# known Japanese candidates, matching against the names the
# category actually exposes. A section that cannot be resolved (or
# throws while reading) falls back to the previous serial CIM
# query for that section only; display never stops and no item is
# dropped. agent.fastPath / agent.collectionMode say which path
# produced each section. System.Diagnostics is part of the .NET
# Framework shipped with Windows PowerShell 5.1, so no Add-Type or
# extra assembly load is needed.
$script:FastSections = @{}
$script:FastSystemValues = $null
$script:FastSystemUtc = [DateTime]::MinValue
$script:FastPathMap = [ordered]@{
    cpu = "cim"; memory = "cim"; network = "cim"; disk = "cim"
}
$script:LastCollectionMode = "serial"
# Last good instances per volatile section, so a failed cycle shows
# the previous values instead of blanks.
$script:LastVolatile = @{}

function Get-VolatileJobDefinitions {
    # CIM fallback queries: exactly the classes/properties the
    # serial path has always requested, so fallback display items
    # and precision are unchanged.
    return @(
        @{ Key = "cpu"; ClassName = "Win32_PerfFormattedData_PerfOS_Processor"
           Property = @("Name","PercentProcessorTime","PercentUserTime","PercentPrivilegedTime","PercentInterruptTime","PercentDPCTime") },
        @{ Key = "memory"; ClassName = "Win32_PerfFormattedData_PerfOS_Memory"
           Property = @("AvailableBytes","CommittedBytes","CommitLimit","CacheBytes","PageFaultsPersec","PagesPersec","PoolPagedBytes","PoolNonpagedBytes","StandbyCacheNormalPriorityBytes","StandbyCacheReserveBytes","StandbyCacheCoreBytes","ModifiedPageListBytes","FreeAndZeroPageListBytes") },
        @{ Key = "network"; ClassName = "Win32_PerfFormattedData_Tcpip_NetworkInterface"
           Property = @("Name","BytesReceivedPersec","BytesSentPersec","PacketsReceivedPersec","PacketsSentPersec","PacketsReceivedErrors","PacketsOutboundErrors","PacketsReceivedDiscarded","PacketsOutboundDiscarded","CurrentBandwidth") },
        @{ Key = "diskFormatted"; ClassName = "Win32_PerfFormattedData_PerfDisk_PhysicalDisk"
           Property = @("Name","PercentDiskTime","DiskReadBytesPersec","DiskWriteBytesPersec","DiskReadsPersec","DiskWritesPersec","CurrentDiskQueueLength","AvgDiskBytesPerTransfer","AvgDiskReadQueueLength","AvgDiskWriteQueueLength","SplitIOPerSec","PercentIdleTime") },
        @{ Key = "diskRaw"; ClassName = "Win32_PerfRawData_PerfDisk_PhysicalDisk"
           Property = @("Name","Frequency_PerfTime","AvgDisksecPerRead","AvgDisksecPerRead_Base","AvgDisksecPerWrite","AvgDisksecPerWrite_Base") }
    )
}

function Get-FastCounterSpecs {
    # Property name (same as the CIM row property) -> candidate
    # counter names, English first, then Japanese variants.
    # v1.7.1: the v1.7.0 Japanese guesses used forms like
    # 受信バイト数/秒 while real Japanese Windows exposes
    # 受信バイト/秒 (no 数), 使用可能なバイト数 (not 使用可能),
    # etc., so exact matching failed. Candidates are now matched
    # after normalization (see ConvertTo-CounterNameKey) and the
    # variant list is wider; shape-based category discovery in
    # Resolve-FastSection is the final safety net.
    return @{
        cpu = @{
            Categories = @("Processor", "プロセッサ",
                "Processor Information", "プロセッサ情報")
            Multi = $true
            Required = @("PercentProcessorTime")
            Counters = [ordered]@{
                PercentProcessorTime = @("% Processor Time", "% プロセッサ時間")
                PercentUserTime = @("% User Time", "% ユーザー時間")
                PercentPrivilegedTime = @("% Privileged Time", "% 特権時間")
                PercentInterruptTime = @("% Interrupt Time", "% 割り込み時間")
                PercentDPCTime = @("% DPC Time", "% DPC 時間", "% DPC時間")
            }
        }
        memory = @{
            Categories = @("Memory", "メモリ")
            Multi = $false
            Required = @("AvailableBytes")
            Counters = [ordered]@{
                AvailableBytes = @("Available Bytes", "使用可能なバイト数", "使用可能バイト数", "利用可能なバイト数")
                CommittedBytes = @("Committed Bytes", "コミット済みバイト数", "コミットされたバイト数")
                CommitLimit = @("Commit Limit", "コミット制限", "コミット リミット")
                CacheBytes = @("Cache Bytes", "キャッシュ バイト数")
                PageFaultsPersec = @("Page Faults/sec", "ページ フォルト/秒")
                PagesPersec = @("Pages/sec", "ページ/秒")
                PoolPagedBytes = @("Pool Paged Bytes", "プール ページ バイト数", "プール ページド バイト数")
                PoolNonpagedBytes = @("Pool Nonpaged Bytes", "プール非ページ バイト数", "プール 非ページド バイト数")
                StandbyCacheNormalPriorityBytes = @("Standby Cache Normal Priority Bytes", "スタンバイ キャッシュ通常優先度バイト数", "スタンバイ キャッシュ通常優先順位バイト数")
                StandbyCacheReserveBytes = @("Standby Cache Reserve Bytes", "スタンバイ キャッシュ予備バイト数")
                StandbyCacheCoreBytes = @("Standby Cache Core Bytes", "スタンバイ キャッシュ コア バイト数")
                ModifiedPageListBytes = @("Modified Page List Bytes", "変更ページ リスト バイト数", "変更されたページ リスト バイト数")
                FreeAndZeroPageListBytes = @("Free & Zero Page List Bytes", "空きおよびゼロ ページ リスト バイト数")
            }
        }
        network = @{
            Categories = @("Network Interface", "ネットワーク インターフェイス", "ネットワークインターフェイス")
            Multi = $true
            # Either direction alone still makes the section useful;
            # requiring both dropped the whole section in v1.7.0
            # when one name variant missed.
            Required = @()
            RequiredAny = @("BytesReceivedPersec|BytesSentPersec")
            Counters = [ordered]@{
                BytesReceivedPersec = @("Bytes Received/sec", "受信バイト/秒", "受信バイト数/秒")
                BytesSentPersec = @("Bytes Sent/sec", "送信バイト/秒", "送信バイト数/秒")
                PacketsReceivedPersec = @("Packets Received/sec", "受信パケット/秒", "受信パケット数/秒")
                PacketsSentPersec = @("Packets Sent/sec", "送信パケット/秒", "送信パケット数/秒")
                PacketsReceivedErrors = @("Packets Received Errors", "受信パケット エラー", "受信パケット エラー数")
                PacketsOutboundErrors = @("Packets Outbound Errors", "送信パケット エラー", "送信パケット エラー数")
                PacketsReceivedDiscarded = @("Packets Received Discarded", "破棄された受信パケット", "破棄された受信パケット数")
                PacketsOutboundDiscarded = @("Packets Outbound Discarded", "破棄された送信パケット", "破棄された送信パケット数")
                CurrentBandwidth = @("Current Bandwidth", "現在の帯域幅")
            }
        }
        disk = @{
            Categories = @("PhysicalDisk", "物理ディスク")
            Multi = $true
            Required = @("PercentDiskTime")
            Counters = [ordered]@{
                PercentDiskTime = @("% Disk Time", "% ディスク時間")
                PercentIdleTime = @("% Idle Time", "% アイドル時間")
                DiskReadBytesPersec = @("Disk Read Bytes/sec", "ディスク読み取りバイト/秒", "ディスク読み取りバイト数/秒")
                DiskWriteBytesPersec = @("Disk Write Bytes/sec", "ディスク書き込みバイト/秒", "ディスク書き込みバイト数/秒")
                DiskReadsPersec = @("Disk Reads/sec", "ディスク読み取り/秒", "ディスク読み取り数/秒")
                DiskWritesPersec = @("Disk Writes/sec", "ディスク書き込み/秒", "ディスク書き込み数/秒")
                CurrentDiskQueueLength = @("Current Disk Queue Length", "現在のディスク キューの長さ")
                AvgDiskBytesPerTransfer = @("Avg. Disk Bytes/Transfer", "平均ディスク バイト/転送", "平均ディスク バイト数/転送")
                AvgDiskReadQueueLength = @("Avg. Disk Read Queue Length", "平均ディスク読み取りキューの長さ")
                AvgDiskWriteQueueLength = @("Avg. Disk Write Queue Length", "平均ディスク書き込みキューの長さ")
                SplitIOPerSec = @("Split IO/sec", "分割 I/O/秒")
                AvgDisksecPerRead = @("Avg. Disk sec/Read", "平均ディスク秒/読み取り", "平均ディスク秒数/読み取り")
                AvgDisksecPerWrite = @("Avg. Disk sec/Write", "平均ディスク秒/書き込み", "平均ディスク秒数/書き込み")
            }
        }
        system = @{
            Categories = @("System", "システム")
            Multi = $false
            Required = @()
            Counters = [ordered]@{
                ProcessorQueueLength = @("Processor Queue Length", "プロセッサ キューの長さ")
                Processes = @("Processes", "プロセス数", "プロセス")
                Threads = @("Threads", "スレッド数", "スレッド")
                ContextSwitchesPersec = @("Context Switches/sec", "コンテキスト スイッチ/秒")
                SystemCallsPersec = @("System Calls/sec", "システム コール/秒")
            }
        }
    }
}

$script:FastPathDetail = [ordered]@{}
$script:FastDetailLogged = @{}
$script:FastCategoryCatalog = $null
$script:FastCategoryCatalogUtc = [DateTime]::MinValue

function ConvertTo-CounterNameKey {
    # Normalize a counter/category name for matching: case, spaces
    # and punctuation are dropped and known Japanese wording
    # variants are folded (バイト数->バイト, 読み取り->読取, ...),
    # so 受信バイト数/秒 and 受信バイト/秒 compare equal.
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return "" }
    $key = $Name.ToLowerInvariant()
    $key = $key -replace '[\s　\.,&"\(\)\[\]\-_]', ""
    $key = $key.Replace("バイト数", "バイト")
    $key = $key.Replace("パケット数", "パケット")
    $key = $key.Replace("秒数", "秒")
    $key = $key.Replace("キューの長さ", "キュー長")
    $key = $key.Replace("キュー長さ", "キュー長")
    $key = $key.Replace("優先順位", "優先度")
    $key = $key.Replace("非ページド", "非ページ")
    $key = $key.Replace("ページド", "ページ")
    $key = $key.Replace("変更された", "変更")
    $key = $key.Replace("利用可能", "使用可能")
    $key = $key.Replace("コミットされた", "コミット済み")
    $key = $key.Replace("読み取り", "読取")
    $key = $key.Replace("書き込み", "書込")
    return $key
}

function Get-CounterMapForNames {
    # Match spec properties against the counter names a category
    # actually exposes. Exact normalized match first, then a
    # guarded containment match. Returns map + missing required.
    param($Spec, [string[]]$AvailableNames)
    $byKey = @{}
    foreach ($name in @($AvailableNames)) {
        $k = ConvertTo-CounterNameKey $name
        if ($k -and -not $byKey.ContainsKey($k)) { $byKey[$k] = $name }
    }
    $counterMap = @{}
    foreach ($property in $Spec.Counters.Keys) {
        $found = $null
        foreach ($candidate in @($Spec.Counters[$property])) {
            $ck = ConvertTo-CounterNameKey $candidate
            if ($byKey.ContainsKey($ck)) { $found = $byKey[$ck]; break }
        }
        if (-not $found) {
            # Containment fallback, guarded so read/write and
            # received/sent can never cross-match and short names
            # (キャッシュバイト) do not swallow longer ones
            # (スタンバイキャッシュ...バイト).
            $best = $null
            foreach ($candidate in @($Spec.Counters[$property])) {
                $ck = ConvertTo-CounterNameKey $candidate
                if ($ck.Length -lt 4) { continue }
                foreach ($ak in @($byKey.Keys)) {
                    if ($ak -eq $ck) { continue }
                    $contains = ($ak.Contains($ck) -or $ck.Contains($ak))
                    if (-not $contains) { continue }
                    $shorter = [Math]::Min($ak.Length, $ck.Length)
                    $longer = [Math]::Max($ak.Length, $ck.Length)
                    if ($shorter -lt ($longer * 0.6)) { continue }
                    $cross = $false
                    foreach ($pair in @(@("読取","書込"), @("受信","送信"),
                            @("read","write"), @("received","sent"))) {
                        if (($ck.Contains($pair[0]) -and
                                $ak.Contains($pair[1])) -or
                            ($ck.Contains($pair[1]) -and
                                $ak.Contains($pair[0]))) {
                            $cross = $true
                        }
                    }
                    if ($cross) { continue }
                    if (-not $best -or $ak.Length -lt $best.Length) {
                        $best = $ak
                    }
                }
                if ($best) { break }
            }
            if ($best) { $found = $byKey[$best] }
        }
        if ($found) { $counterMap[$property] = $found }
    }
    $missing = New-Object System.Collections.ArrayList
    foreach ($required in @($Spec.Required)) {
        if (-not $counterMap.ContainsKey($required)) {
            [void]$missing.Add($required)
        }
    }
    if ($Spec.ContainsKey("RequiredAny")) {
        foreach ($group in @($Spec.RequiredAny)) {
            $anyFound = $false
            foreach ($option in ($group -split "\|")) {
                if ($counterMap.ContainsKey($option)) { $anyFound = $true }
            }
            if (-not $anyFound) { [void]$missing.Add($group) }
        }
    }
    return @{
        CounterMap = $counterMap
        Missing    = @($missing.ToArray())
        Matched    = $counterMap.Count
    }
}

function Get-FastCategoryCatalog {
    # Enumerate every performance category once (cached 5 min):
    # name, instance names, exposed counter names. Only built when
    # the named-category resolution fails, so the normal path
    # never pays for it. Shape matching over this catalog is what
    # rescues sections whose localized names were guessed wrong.
    if ($script:FastCategoryCatalog -and
        ([DateTime]::UtcNow -
            $script:FastCategoryCatalogUtc).TotalMinutes -lt 5) {
        return $script:FastCategoryCatalog
    }
    $entries = New-Object System.Collections.ArrayList
    foreach ($category in
            @([System.Diagnostics.PerformanceCounterCategory]::GetCategories())) {
        try {
            $instances = @()
            $counterNames = @()
            $isMulti = $false
            try {
                $isMulti = ($category.CategoryType -eq
                    [System.Diagnostics.PerformanceCounterCategoryType]::MultiInstance)
            } catch { }
            if ($isMulti) {
                try { $instances = @($category.GetInstanceNames()) }
                catch { $instances = @() }
                if ($instances.Count -eq 0) { continue }
                $sample = @($category.GetCounters($instances[0]))
            } else {
                $sample = @($category.GetCounters())
            }
            foreach ($counter in $sample) {
                $counterNames += [string]$counter.CounterName
                try { $counter.Dispose() } catch { }
            }
            [void]$entries.Add(@{
                Name         = [string]$category.CategoryName
                Multi        = $isMulti
                Instances    = @($instances)
                CounterNames = @($counterNames)
            })
        } catch {
            continue
        }
    }
    $script:FastCategoryCatalog = @($entries.ToArray())
    $script:FastCategoryCatalogUtc = [DateTime]::UtcNow
    return $script:FastCategoryCatalog
}

function Test-FastCategoryShape {
    # Instance-shape fingerprint per section, used to pick the
    # right category out of the full catalog without trusting
    # localized names.
    param([string]$Key, $Entry)
    $instances = @($Entry.Instances)
    switch ($Key) {
        "cpu" {
            if (-not $Entry.Multi) { return $false }
            if ($instances -notcontains "_Total") { return $false }
            foreach ($i in $instances) {
                if ($i -match "^\d+(,\d+)?$") { return $true }
            }
            return $false
        }
        "memory" {
            if ($Entry.Multi) { return $false }
            $byteCounters = @($Entry.CounterNames | Where-Object {
                $_ -match "バイト|Bytes" })
            return ($byteCounters.Count -ge 5)
        }
        "network" {
            if (-not $Entry.Multi) { return $false }
            foreach ($i in $instances) {
                if ($i -ne "_Total" -and $i -notmatch "^\d+\s") {
                    $rateCounters = @($Entry.CounterNames | Where-Object {
                        $_ -match "バイト|Bytes" })
                    if ($rateCounters.Count -ge 2) { return $true }
                }
            }
            return $false
        }
        "disk" {
            if (-not $Entry.Multi) { return $false }
            foreach ($i in $instances) {
                if ($i -match "^\d+\s+\S") { return $true }
            }
            return $false
        }
        "system" {
            if ($Entry.Multi) { return $false }
            foreach ($n in @($Entry.CounterNames)) {
                if ($n -match "キュー|Queue|コンテキスト|Context") {
                    return $true
                }
            }
            return $false
        }
    }
    return $false
}

function Resolve-FastSection {
    # Resolve a section to a concrete category + counter map.
    # Order: named categories (English/Japanese candidates), then
    # shape matching over the full category catalog. Always
    # returns a diagnostic record; Resolved is $null on failure
    # and Reason says why (v1.7.0 failed silently into CIM).
    param([string]$Key, $Spec)
    $best = $null
    $tried = New-Object System.Collections.ArrayList
    foreach ($categoryName in @($Spec.Categories)) {
        try {
            if (-not [System.Diagnostics.PerformanceCounterCategory]::Exists($categoryName)) {
                [void]$tried.Add("$categoryName(なし)")
                continue
            }
            $category = New-Object `
                System.Diagnostics.PerformanceCounterCategory($categoryName)
            $instanceNames = @("")
            if ($Spec.Multi) {
                $instanceNames = @($category.GetInstanceNames())
                if ($instanceNames.Count -eq 0) {
                    [void]$tried.Add("$categoryName(インスタンスなし)")
                    continue
                }
            }
            if ($Spec.Multi) {
                $sample = @($category.GetCounters($instanceNames[0]))
            } else {
                $sample = @($category.GetCounters())
            }
            $available = @()
            foreach ($counter in $sample) {
                $available += [string]$counter.CounterName
                try { $counter.Dispose() } catch { }
            }
            $match = Get-CounterMapForNames -Spec $Spec `
                -AvailableNames $available
            [void]$tried.Add(("{0}(一致{1}/不足:{2})" -f
                $categoryName, $match.Matched,
                (@($match.Missing) -join ",")))
            if ($match.Missing.Count -eq 0 -and $match.Matched -gt 0) {
                return @{
                    Resolved = @{
                        CategoryName = $categoryName
                        CounterMap   = $match.CounterMap
                        Method       = "name"
                        Missing      = @($match.Missing)
                        Matched      = $match.Matched
                    }
                    Reason = $null
                }
            }
            if (-not $best -or $match.Matched -gt $best.Matched) {
                $best = @{
                    CategoryName = $categoryName
                    Matched      = $match.Matched
                    Missing      = @($match.Missing)
                }
            }
        } catch {
            [void]$tried.Add("$categoryName(例外: $($_.Exception.Message))")
            continue
        }
    }
    # Shape discovery over the whole catalog.
    try {
        $shapeBest = $null
        foreach ($entry in @(Get-FastCategoryCatalog)) {
            if (-not (Test-FastCategoryShape -Key $Key -Entry $entry)) {
                continue
            }
            $match = Get-CounterMapForNames -Spec $Spec `
                -AvailableNames @($entry.CounterNames)
            if ($match.Missing.Count -gt 0) {
                if (-not $best -or $match.Matched -gt $best.Matched) {
                    $best = @{
                        CategoryName = $entry.Name
                        Matched      = $match.Matched
                        Missing      = @($match.Missing)
                    }
                }
                continue
            }
            # Prefer the canonical category when several match
            # equally (Network Interface over Network Adapter,
            # Processor over Processor Information).
            $score = $match.Matched * 10
            if ($Key -eq "network" -and
                $entry.Name -match "Interface|インターフェイス") {
                $score += 5
            }
            if ($Key -eq "cpu" -and
                $entry.Name -notmatch "Information|情報") {
                $score += 5
            }
            if (-not $shapeBest -or $score -gt $shapeBest.Score) {
                $shapeBest = @{
                    CategoryName = $entry.Name
                    CounterMap   = $match.CounterMap
                    Method       = "shape"
                    Missing      = @($match.Missing)
                    Matched      = $match.Matched
                    Score        = $score
                }
            }
        }
        if ($shapeBest) {
            return @{ Resolved = $shapeBest; Reason = $null }
        }
    } catch {
        [void]$tried.Add("カテゴリ列挙(例外: $($_.Exception.Message))")
    }
    $reason = "カテゴリを解決できません"
    if ($best) {
        $reason += ("（最有力 {0}: 一致{1}件、不足 {2}）" -f
            $best.CategoryName, $best.Matched,
            (@($best.Missing) -join ","))
    }
    $reason += " 試行: " + (@($tried.ToArray()) -join " / ")
    return @{ Resolved = $null; Reason = $reason }
}

function Set-FastBreadcrumb {
    # Breadcrumb (v1.7.2): the fast reader records what it is about
    # to do (section / phase / counter) in shared state BEFORE each
    # potentially blocking call. If the reader hangs, the watchdog
    # reads this to identify the culprit section and counter, logs
    # it, disables only that section, and restarts the reader.
    param(
        [string]$Section,
        [string]$Phase,
        [string]$Counter
    )
    try {
        if ($FastReaderWorker -and
            [int]$script:SharedState.FastReaderGeneration -ne
                $FastReaderGeneration) {
            return
        }
        if ([string]::IsNullOrEmpty($Section)) {
            $script:SharedState.FastBreadcrumb = $null
        } else {
            $script:SharedState.FastBreadcrumb = @{
                Section  = $Section
                Phase    = $Phase
                Counter  = $Counter
                SinceUtc = [DateTime]::UtcNow
            }
        }
    } catch { }
}

function Get-FastDisabledEntry {
    # Returns the disable record for a section when it is currently
    # disabled (hang detected earlier), else $null.
    param([string]$Section)
    try {
        if ($script:SharedState.FastDisabled -and
            $script:SharedState.FastDisabled.ContainsKey($Section)) {
            $entry = $script:SharedState.FastDisabled[$Section]
            if ($entry -and $entry.UntilUtc -and
                [DateTime]$entry.UntilUtc -gt [DateTime]::UtcNow) {
                return $entry
            }
        }
    } catch { }
    return $null
}

function Set-FastDetail {
    # Per-section fast-path diagnostics, surfaced in
    # agent.fastPathDetail, /api/health and (on transitions) the
    # console, so a silent permanent CIM fallback cannot recur.
    param(
        [string]$Key,
        [string]$Status,
        [string]$Category,
        [string]$Method,
        [string]$Reason,
        $Matched,
        $Missing
    )
    $script:FastPathDetail[$Key] = [ordered]@{
        status   = $Status
        category = $Category
        method   = $Method
        matched  = $Matched
        missing  = @($Missing)
        reason   = $Reason
    }
    $summaryParts = New-Object System.Collections.ArrayList
    foreach ($section in @("cpu", "memory", "network", "disk", "system")) {
        if (-not $script:FastPathDetail.Contains($section)) { continue }
        $d = $script:FastPathDetail[$section]
        $text = "{0}={1}" -f $section, $d.status
        if ($d.category) { $text += "($($d.category))" }
        if ($d.reason) { $text += ": $($d.reason)" }
        [void]$summaryParts.Add($text)
    }
    try {
        $script:SharedState.FastPathDetail =
            (@($summaryParts.ToArray()) -join "; ")
        # Shallow copy for the collector's JSON: entries are
        # replaced wholesale, never mutated, so this is safe to
        # serialize from another runspace.
        $detailCopy = [ordered]@{}
        foreach ($k in $script:FastPathDetail.Keys) {
            $detailCopy[$k] = $script:FastPathDetail[$k]
        }
        $script:SharedState.FastDetailObject = $detailCopy
    } catch { }
    $logKey = "$Status|$Category|" + ($Reason -replace "\d+", "N")
    if ($script:FastDetailLogged[$Key] -ne $logKey) {
        $script:FastDetailLogged[$Key] = $logKey
        try {
            if ($Status -eq "performance-counter" -or
                $Status -eq "staging") {
                Write-Host ("[fastpath] {0}: {1}（{2}）で取得中" -f
                    $Key, $Category, $Method) -ForegroundColor DarkGray
            } else {
                Write-Host ("[fastpath] {0}: 高速取得を使えません: {1}" -f
                    $Key, $Reason) -ForegroundColor Yellow
            }
        } catch { }
    }
}

function New-FastInstanceCounters {
    param($Resolved, [string]$InstanceName, [string[]]$Properties,
        [string]$Key)
    $counters = @{}
    $wantedProperties = @($Resolved.CounterMap.Keys)
    if ($Properties -and $Properties.Count -gt 0) {
        $wantedProperties = @($Properties | Where-Object {
            $Resolved.CounterMap.ContainsKey($_) })
    }
    foreach ($property in $wantedProperties) {
        # One bad counter must not drop the whole section; the
        # property simply stays null for this instance.
        try {
            Set-FastBreadcrumb -Section $Key -Phase "warmup" `
                -Counter ("{0}/{1}" -f $InstanceName, $property)
            if ([string]::IsNullOrEmpty($InstanceName)) {
                $counter = New-Object System.Diagnostics.PerformanceCounter(
                    $Resolved.CategoryName, $Resolved.CounterMap[$property], $true)
            } else {
                $counter = New-Object System.Diagnostics.PerformanceCounter(
                    $Resolved.CategoryName, $Resolved.CounterMap[$property],
                    $InstanceName, $true)
            }
            # Warmup: rate counters return 0 on the first NextValue.
            try { [void]$counter.NextValue() } catch { }
            $counters[$property] = $counter
        } catch {
            continue
        }
    }
    return $counters
}

function Clear-FastSectionCounters {
    param($State)
    if (-not $State) { return }
    foreach ($instanceName in @($State.InstanceCounters.Keys)) {
        foreach ($property in @($State.InstanceCounters[$instanceName].Keys)) {
            try { $State.InstanceCounters[$instanceName][$property].Dispose() }
            catch { }
        }
    }
    $State.InstanceCounters = @{}
    $State.LastEnumerateUtc = [DateTime]::MinValue
}

function Sync-FastSectionInstances {
    # Create counters for new instances, dispose vanished ones.
    param([string]$Key, $State)
    $spec = $State.Spec
    $wanted = @("")
    if ($spec.Multi) {
        Set-FastBreadcrumb -Section $Key -Phase "enumerate" `
            -Counter $State.Resolved.CategoryName
        $category = New-Object `
            System.Diagnostics.PerformanceCounterCategory(
                $State.Resolved.CategoryName)
        $wanted = @($category.GetInstanceNames())
        if ($Key -eq "disk") {
            $wanted = @($wanted | Where-Object { $_ -ne "_Total" })
        }
        if ($wanted.Count -eq 0) {
            throw "カウンターインスタンスがありません: $Key"
        }
    }
    foreach ($instanceName in @($State.InstanceCounters.Keys)) {
        if ($wanted -notcontains $instanceName) {
            foreach ($property in @($State.InstanceCounters[$instanceName].Keys)) {
                try {
                    $State.InstanceCounters[$instanceName][$property].Dispose()
                } catch { }
            }
            $State.InstanceCounters.Remove($instanceName)
        }
    }
    foreach ($instanceName in $wanted) {
        if (-not $State.InstanceCounters.ContainsKey($instanceName)) {
            # Per-core CPU rows only display % Processor Time and
            # the disk _Total row is never displayed, so do not
            # create (and read) counters nobody looks at.
            $properties = $null
            if ($Key -eq "cpu" -and $instanceName -ne "_Total") {
                $properties = @("PercentProcessorTime")
            }
            $State.InstanceCounters[$instanceName] =
                New-FastInstanceCounters -Resolved $State.Resolved `
                    -InstanceName $instanceName -Properties $properties `
                    -Key $Key
        }
    }
    $State.LastEnumerateUtc = [DateTime]::UtcNow
}

function Read-FastSection {
    # Rows with the same property names as the CIM formatted rows,
    # so the merge code downstream does not care which path ran.
    # Throws on any failure; the caller falls back to CIM.
    param([string]$Key)
    if (-not $script:FastSections.ContainsKey($Key)) {
        $specs = Get-FastCounterSpecs
        $script:FastSections[$Key] = @{
            Spec             = $specs[$Key]
            Resolved         = $null
            InstanceCounters = @{}
            LastEnumerateUtc = [DateTime]::MinValue
            NextResolveUtc   = [DateTime]::MinValue
            FailStreak       = 0
            ResolveReason    = $null
        }
    }
    $state = $script:FastSections[$Key]
    if (-not $state.Resolved) {
        if ([DateTime]::UtcNow -lt $state.NextResolveUtc) {
            throw ("高速経路のカテゴリが未解決です: {0}（{1}）" -f
                $Key, $state.ResolveReason)
        }
        Set-FastBreadcrumb -Section $Key -Phase "resolve" -Counter $null
        $resolution = Resolve-FastSection -Key $Key -Spec $state.Spec
        $state.Resolved = $resolution.Resolved
        if (-not $state.Resolved) {
            $state.ResolveReason = $resolution.Reason
            # Retry resolution every 15s (catalog is cached 5min,
            # so this is cheap); CIM covers the section meanwhile.
            $state.NextResolveUtc = [DateTime]::UtcNow.AddSeconds(15)
            Set-FastDetail -Key $Key -Status "unresolved" `
                -Category $null -Method $null `
                -Reason $resolution.Reason -Matched 0 -Missing @()
            throw ("高速経路のカテゴリが見つかりません: {0}（{1}）" -f
                $Key, $resolution.Reason)
        }
        $state.ResolveReason = $null
        $state.LastEnumerateUtc = [DateTime]::MinValue
    }
    if (([DateTime]::UtcNow - $state.LastEnumerateUtc).TotalSeconds -ge 30) {
        Set-FastBreadcrumb -Section $Key -Phase "sync-instances" `
            -Counter $state.Resolved.CategoryName
        Sync-FastSectionInstances -Key $Key -State $state
    }
    $rows = New-Object System.Collections.ArrayList
    foreach ($instanceName in @($state.InstanceCounters.Keys)) {
        $counters = $state.InstanceCounters[$instanceName]
        $row = @{ Name = $instanceName }
        foreach ($property in $state.Spec.Counters.Keys) {
            if ($counters.ContainsKey($property)) {
                Set-FastBreadcrumb -Section $Key -Phase "read" `
                    -Counter ("{0}/{1}" -f $instanceName, $property)
                $row[$property] = [double]$counters[$property].NextValue()
            } else {
                $row[$property] = $null
            }
        }
        if ($Key -eq "network") {
            Set-FastBreadcrumb -Section $Key -Phase "read-raw" `
                -Counter $instanceName
            # RawValue of a per-second counter is the cumulative
            # total, replacing the cached raw CIM query.
            if ($counters.ContainsKey("BytesReceivedPersec")) {
                $row.RecvTotalBytes =
                    [long]$counters["BytesReceivedPersec"].RawValue
            }
            if ($counters.ContainsKey("BytesSentPersec")) {
                $row.SentTotalBytes =
                    [long]$counters["BytesSentPersec"].RawValue
            }
        }
        if ($Key -eq "disk") {
            # Avg. Disk sec/Read NextValue is already the average
            # seconds per operation; null when no I/O flowed, to
            # match the previous raw-delta behaviour.
            $row.ReadLatencyMs = $null
            $row.WriteLatencyMs = $null
            if ($null -ne $row.AvgDisksecPerRead -and
                $null -ne $row.DiskReadsPersec -and
                $row.DiskReadsPersec -gt 0) {
                $row.ReadLatencyMs =
                    [Math]::Round($row.AvgDisksecPerRead * 1000.0, 2)
            }
            if ($null -ne $row.AvgDisksecPerWrite -and
                $null -ne $row.DiskWritesPersec -and
                $row.DiskWritesPersec -gt 0) {
                $row.WriteLatencyMs =
                    [Math]::Round($row.AvgDisksecPerWrite * 1000.0, 2)
            }
        }
        [void]$rows.Add($row)
    }
    if ($rows.Count -eq 0) {
        throw "高速経路の行が0件です: $Key"
    }
    Set-FastDetail -Key $Key -Status "performance-counter" `
        -Category $state.Resolved.CategoryName `
        -Method $state.Resolved.Method -Reason $null `
        -Matched $state.Resolved.Matched `
        -Missing @($state.Resolved.Missing)
    return @($rows.ToArray())
}

function Invoke-VolatileFetchInline {
    # Legacy inline fast-path fetch, used ONLY when the dedicated
    # fast reader runspace could not start (synchronous fallback).
    # Normal operation reads rows published by the reader instead
    # (Invoke-VolatileFetch below), so a blocking NextValue can
    # never stall the collector. Returns Key -> @{ Instances;
    # DurationMs; Error; Timeout }; a failed section carries
    # Error and Get-VolatileInstances retries it via serial CIM.
    $results = @{}
    $fastCount = 0
    foreach ($section in @("cpu", "memory", "network", "disk")) {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $rows = @(Read-FastSection -Key $section)
            $watch.Stop()
            $durationMs = [long]$watch.ElapsedMilliseconds
            if ($section -eq "disk") {
                $results["diskFormatted"] = @{
                    Instances = $rows; DurationMs = $durationMs
                    Error = $null; Timeout = $false
                }
                # Latency rides on the formatted rows now; the raw
                # CIM query is only needed on the fallback path.
                $results["diskRaw"] = @{
                    Instances = @(); DurationMs = 0
                    Error = $null; Timeout = $false
                }
            } else {
                $results[$section] = @{
                    Instances = $rows; DurationMs = $durationMs
                    Error = $null; Timeout = $false
                }
            }
            $script:FastPathMap[$section] = "performance-counter"
            $fastCount++
            if ($script:FastSections.ContainsKey($section)) {
                $script:FastSections[$section].FailStreak = 0
            }
        } catch {
            $watch.Stop()
            $durationMs = [long]$watch.ElapsedMilliseconds
            $message = $_.Exception.Message
            if ($script:FastSections.ContainsKey($section)) {
                $state = $script:FastSections[$section]
                $state.FailStreak = [int]$state.FailStreak + 1
                # Drop resident counters so the next cycle
                # re-enumerates instances from scratch. If the
                # section never resolved, keep the unresolved
                # detail (with the resolution reason) instead of
                # overwriting it with the generic throw text.
                Clear-FastSectionCounters -State $state
                if ($state.Resolved) {
                    Set-FastDetail -Key $section -Status "error" `
                        -Category $state.Resolved.CategoryName `
                        -Method $state.Resolved.Method `
                        -Reason $message `
                        -Matched $state.Resolved.Matched `
                        -Missing @($state.Resolved.Missing)
                }
            }
            if ($section -eq "disk") {
                $results["diskFormatted"] = @{
                    Instances = @(); DurationMs = $durationMs
                    Error = $message; Timeout = $false
                }
                $results["diskRaw"] = @{
                    Instances = @(); DurationMs = 0
                    Error = $message; Timeout = $false
                }
            } else {
                $results[$section] = @{
                    Instances = @(); DurationMs = $durationMs
                    Error = $message; Timeout = $false
                }
            }
            $script:FastPathMap[$section] = "cim"
        }
    }
    # System counters (queue length, context switches, ...) ride
    # along with the CPU section; failure is silent because the
    # cached CIM producer still supplies them.
    try {
        $systemRows = @(Read-FastSection -Key "system")
        if ($systemRows.Count -gt 0) {
            $systemRow = $systemRows[0]
            $script:FastSystemValues = @{
                QueueLength = ConvertTo-IntOrNull $systemRow.ProcessorQueueLength
                Processes = ConvertTo-IntOrNull $systemRow.Processes
                Threads = ConvertTo-IntOrNull $systemRow.Threads
                ContextSwitches = Get-RoundedOrNull (ConvertTo-DoubleOrNull $systemRow.ContextSwitchesPersec) 0
                SystemCalls = Get-RoundedOrNull (ConvertTo-DoubleOrNull $systemRow.SystemCallsPersec) 0
            }
            $script:FastSystemUtc = [DateTime]::UtcNow
        }
    } catch {
        if ($script:FastSections.ContainsKey("system")) {
            Clear-FastSectionCounters -State $script:FastSections["system"]
        }
    }
    # One combined warning naming every section stuck on CIM and
    # why (from the second consecutive failure, to avoid flicker
    # on a single transient error). v1.7.0 warned once at streak
    # 10 in a single snapshot, which was effectively invisible.
    $stuckParts = New-Object System.Collections.ArrayList
    foreach ($section in @("cpu", "memory", "network", "disk")) {
        if ($script:FastPathMap[$section] -eq "cim" -and
            $script:FastSections.ContainsKey($section) -and
            [int]$script:FastSections[$section].FailStreak -ge 2) {
            $reason = $null
            if ($script:FastPathDetail.Contains($section)) {
                $reason = $script:FastPathDetail[$section].reason
            }
            if (-not $reason) { $reason = "理由不明" }
            # Full tried-list stays in fastPathDetail; the
            # warning keeps only the headline reason.
            $shortReason = ($reason -split " 試行:")[0]
            [void]$stuckParts.Add(("{0}: {1}" -f $section, $shortReason))
        }
    }
    if ($stuckParts.Count -gt 0) {
        Add-AgentWarning (("高速取得を使えません（{0}）。" +
            "直列CIM取得で代替中です。") -f
            (@($stuckParts.ToArray()) -join "、"))
    }
    if ($fastCount -eq 4) {
        $script:LastCollectionMode = "fast"
    } elseif ($fastCount -gt 0) {
        $script:LastCollectionMode = "mixed"
    } else {
        $script:LastCollectionMode = "serial"
    }
    $script:SharedState.CollectionMode = $script:LastCollectionMode
    $script:SharedState.FastPath = (@(
        "cpu=" + $script:FastPathMap.cpu,
        "memory=" + $script:FastPathMap.memory,
        "network=" + $script:FastPathMap.network,
        "disk=" + $script:FastPathMap.disk) -join ",")
    $script:SharedState.PoolState = "fastpath-inline"
    Set-FastBreadcrumb -Section $null -Phase $null -Counter $null
    return $results
}


function Invoke-VolatileFetch {
    # Collector side (v1.7.2): pick up rows the dedicated fast
    # reader runspace published into shared state. Resolution,
    # counter creation and every NextValue run in that runspace,
    # never here, so a blocking counter cannot stall snapshot
    # production: a stale/missing/error section simply carries
    # Error and Get-VolatileInstances retries just that section
    # via serial CIM in the same cycle (mixed mode). Only when
    # the reader could not start at all do we read inline.
    if ($script:SharedState.FastReaderAvailable -eq $false) {
        return Invoke-VolatileFetchInline
    }
    $results = @{}
    $fastCount = 0
    $freshLimitMs = [Math]::Max(2000, $script:IntervalMs * 4)
    $disabledParts = New-Object System.Collections.ArrayList
    $stuckParts = New-Object System.Collections.ArrayList
    $detailObject = $script:SharedState.FastDetailObject
    foreach ($section in @("cpu", "memory", "network", "disk")) {
        $entry = $null
        try {
            if ($script:SharedState.FastRows -and
                $script:SharedState.FastRows.ContainsKey($section)) {
                $entry = $script:SharedState.FastRows[$section]
            }
        } catch { }
        $disabled = Get-FastDisabledEntry -Section $section
        $ageMs = $null
        if ($entry -and $entry.ReadUtc) {
            $ageMs = ([DateTime]::UtcNow -
                [DateTime]$entry.ReadUtc).TotalMilliseconds
        }
        $usable = ($entry -and -not $entry.Error -and
            $null -ne $ageMs -and $ageMs -le $freshLimitMs -and
            -not $disabled)
        if ($usable) {
            $rows = @($entry.Rows)
            $durationMs = [long]$entry.DurationMs
            if ($section -eq "disk") {
                $results["diskFormatted"] = @{
                    Instances = $rows; DurationMs = $durationMs
                    Error = $null; Timeout = $false
                }
                $results["diskRaw"] = @{
                    Instances = @(); DurationMs = 0
                    Error = $null; Timeout = $false
                }
            } else {
                $results[$section] = @{
                    Instances = $rows; DurationMs = $durationMs
                    Error = $null; Timeout = $false
                }
            }
            $script:FastPathMap[$section] = "performance-counter"
            $fastCount++
            continue
        }
        $message = "高速経路の準備中です"
        if ($disabled) {
            $remainMin = [Math]::Max(1, [Math]::Ceiling(
                ([DateTime]$disabled.UntilUtc -
                    [DateTime]::UtcNow).TotalMinutes))
            $message = ("高速経路は停止検知のため一時無効化中です" +
                "（約{0}分後に再試行）" -f $remainMin)
            [void]$disabledParts.Add(
                ("{0}（約{1}分後に再試行）" -f $section, $remainMin))
        } elseif ($entry -and $entry.Error) {
            $message = [string]$entry.Error
            if ([int]$entry.ErrorStreak -ge 2) {
                $reason = $null
                if ($detailObject -and $detailObject.Contains($section)) {
                    $reason = $detailObject[$section].reason
                }
                if (-not $reason) { $reason = $message }
                $shortReason = ($reason -split " 試行:")[0]
                [void]$stuckParts.Add(
                    ("{0}: {1}" -f $section, $shortReason))
            }
        }
        if ($section -eq "disk") {
            $results["diskFormatted"] = @{
                Instances = @(); DurationMs = 0
                Error = $message; Timeout = $false
            }
            $results["diskRaw"] = @{
                Instances = @(); DurationMs = 0
                Error = $message; Timeout = $false
            }
        } else {
            $results[$section] = @{
                Instances = @(); DurationMs = 0
                Error = $message; Timeout = $false
            }
        }
        $script:FastPathMap[$section] = "cim"
    }
    # System counters published by the reader ride along.
    try {
        $systemEntry = $null
        if ($script:SharedState.FastRows -and
            $script:SharedState.FastRows.ContainsKey("system")) {
            $systemEntry = $script:SharedState.FastRows["system"]
        }
        if ($systemEntry -and -not $systemEntry.Error -and
            $systemEntry.ReadUtc -and
            ([DateTime]::UtcNow -
                [DateTime]$systemEntry.ReadUtc).TotalMilliseconds -le
                $freshLimitMs) {
            $systemRows = @($systemEntry.Rows)
            if ($systemRows.Count -gt 0) {
                $systemRow = $systemRows[0]
                $script:FastSystemValues = @{
                    QueueLength = ConvertTo-IntOrNull $systemRow.ProcessorQueueLength
                    Processes = ConvertTo-IntOrNull $systemRow.Processes
                    Threads = ConvertTo-IntOrNull $systemRow.Threads
                    ContextSwitches = Get-RoundedOrNull (ConvertTo-DoubleOrNull $systemRow.ContextSwitchesPersec) 0
                    SystemCalls = Get-RoundedOrNull (ConvertTo-DoubleOrNull $systemRow.SystemCallsPersec) 0
                }
                $script:FastSystemUtc = [DateTime]::UtcNow
            }
        }
    } catch { }
    if ($disabledParts.Count -gt 0) {
        Add-AgentWarning (("高速取得の一部を一時停止中です（{0}）。" +
            "その項目は直列CIM取得で代替中です。") -f
            (@($disabledParts.ToArray()) -join "、"))
    }
    if ($stuckParts.Count -gt 0) {
        Add-AgentWarning (("高速取得を使えません（{0}）。" +
            "直列CIM取得で代替中です。") -f
            (@($stuckParts.ToArray()) -join "、"))
    }
    if ($fastCount -eq 4) {
        $script:LastCollectionMode = "fast"
    } elseif ($fastCount -gt 0) {
        $script:LastCollectionMode = "mixed"
    } else {
        $script:LastCollectionMode = "serial"
    }
    $script:SharedState.CollectionMode = $script:LastCollectionMode
    $script:SharedState.FastPath = (@(
        "cpu=" + $script:FastPathMap.cpu,
        "memory=" + $script:FastPathMap.memory,
        "network=" + $script:FastPathMap.network,
        "disk=" + $script:FastPathMap.disk) -join ",")
    $script:SharedState.PoolState = "fast-reader"
    return $results
}

function Invoke-FastReaderLoop {
    # Dedicated fast-path reader (own runspace, v1.7.2). Owns ALL
    # PerformanceCounter work: category resolution (incl. the
    # full-catalog shape matching), counter creation/warmup,
    # instance re-enumeration and every NextValue. Publishes rows
    # per section into shared state; the collector only checks
    # freshness. If a counter blocks, only this runspace hangs:
    # the breadcrumb identifies the section, the watchdog disables
    # just that section and restarts this reader, and meanwhile
    # the collector covers the section via CIM (mixed mode).
    #
    # Sections are enabled one per cycle (staged) in a fixed
    # order -- memory, cpu, system, disk, network -- so a hang
    # during enablement is attributable to the section that was
    # just switched on, and a normal startup reaches fast mode
    # within a few cycles instead of a 60s serial penalty.
    try {
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::BelowNormal
    } catch { }
    $order = @("memory", "cpu", "system", "disk", "network")
    $enabled = @{}
    $successCycles = @{}
    foreach ($section in $order) {
        $enabled[$section] = $false
        $successCycles[$section] = 0
    }
    while (-not $script:SharedState.Stop -and
           [int]$script:SharedState.FastReaderGeneration -eq
               $FastReaderGeneration) {
        $loopStart = [DateTime]::UtcNow
        $script:SharedState.FastReaderHeartbeatUtc = [DateTime]::UtcNow
        # Stage in one pending section per cycle.
        foreach ($section in $order) {
            if ($enabled[$section]) { continue }
            if (Get-FastDisabledEntry -Section $section) {
                Set-FastDetail -Key $section -Status "disabled" `
                    -Category $null -Method $null `
                    -Reason "停止検知のため一時無効化中（自動再試行します）" `
                    -Matched 0 -Missing @()
                continue
            }
            $enabled[$section] = $true
            Set-FastDetail -Key $section -Status "staging" `
                -Category $null -Method $null `
                -Reason "段階的に有効化中" -Matched 0 -Missing @()
            break
        }
        foreach ($section in $order) {
            if (-not $enabled[$section]) { continue }
            if (Get-FastDisabledEntry -Section $section) {
                $enabled[$section] = $false
                Set-FastDetail -Key $section -Status "disabled" `
                    -Category $null -Method $null `
                    -Reason "停止検知のため一時無効化中（自動再試行します）" `
                    -Matched 0 -Missing @()
                continue
            }
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                Set-FastBreadcrumb -Section $section `
                    -Phase "read-section" -Counter $null
                $rows = @(Read-FastSection -Key $section)
                $watch.Stop()
                if ([int]$script:SharedState.FastReaderGeneration -ne
                        $FastReaderGeneration) { return }
                $script:SharedState.FastRows[$section] = @{
                    Rows       = $rows
                    ReadUtc    = [DateTime]::UtcNow
                    DurationMs = [long]$watch.ElapsedMilliseconds
                    Error      = $null
                    ErrorStreak = 0
                }
                $successCycles[$section] =
                    [int]$successCycles[$section] + 1
                # A section that runs cleanly for ~60s after a
                # disable/retry earns its strikes back.
                if ($successCycles[$section] -ge 120) {
                    try {
                        if ($script:SharedState.FastDisabled.ContainsKey($section)) {
                            $script:SharedState.FastDisabled.Remove($section)
                        }
                    } catch { }
                    $successCycles[$section] = 0
                }
                if ($script:FastSections.ContainsKey($section)) {
                    $script:FastSections[$section].FailStreak = 0
                }
            } catch {
                $watch.Stop()
                $message = $_.Exception.Message
                $streak = 1
                if ($script:FastSections.ContainsKey($section)) {
                    $state = $script:FastSections[$section]
                    $state.FailStreak = [int]$state.FailStreak + 1
                    $streak = [int]$state.FailStreak
                    Clear-FastSectionCounters -State $state
                    if ($state.Resolved) {
                        Set-FastDetail -Key $section -Status "error" `
                            -Category $state.Resolved.CategoryName `
                            -Method $state.Resolved.Method `
                            -Reason $message `
                            -Matched $state.Resolved.Matched `
                            -Missing @($state.Resolved.Missing)
                    }
                }
                if ([int]$script:SharedState.FastReaderGeneration -ne
                        $FastReaderGeneration) { return }
                $script:SharedState.FastRows[$section] = @{
                    Rows       = @()
                    ReadUtc    = [DateTime]::UtcNow
                    DurationMs = [long]$watch.ElapsedMilliseconds
                    Error      = $message
                    ErrorStreak = $streak
                }
                $successCycles[$section] = 0
            }
        }
        Set-FastBreadcrumb -Section $null -Phase $null -Counter $null
        $script:SharedState.FastReaderHeartbeatUtc = [DateTime]::UtcNow
        $elapsedMs = ([DateTime]::UtcNow - $loopStart).TotalMilliseconds
        $sleepMs = $script:IntervalMs - $elapsedMs
        if ($sleepMs -lt 0) { $sleepMs = 0 }
        $slept = 0
        while ($slept -lt $sleepMs -and
               -not $script:SharedState.Stop) {
            $slice = [Math]::Min(50, $sleepMs - $slept)
            Start-Sleep -Milliseconds $slice
            $slept += $slice
        }
    }
}

function Get-VolatileInstances {
    # Instances for one volatile section: the prefetched
    # fast-path result when available. A fast-path error
    # retries just this section serially via CIM in the same
    # cycle. Throws only when there is no previous value to
    # fall back on.
    param(
        [string]$Key,
        $Prefetched
    )
    if ($Prefetched -and $Prefetched.ContainsKey($Key)) {
        $entry = $Prefetched[$Key]
        if (-not $entry.Error) {
            $instances = @($entry.Instances)
            $script:LastVolatile[$Key] = $instances
            return $instances
        }
        if ($entry.Timeout) {
            if ($script:LastVolatile.ContainsKey($Key)) {
                return @($script:LastVolatile[$Key])
            }
            throw $entry.Error
        }
    }
    $definition = Get-VolatileJobDefinitions |
        Where-Object { $_.Key -eq $Key } | Select-Object -First 1
    if (-not $definition) { throw "不明な揮発性クエリです: $Key" }
    try {
        $instances = @(Get-CimInstances -ClassName $definition.ClassName `
            -Property $definition.Property)
        $script:LastVolatile[$Key] = $instances
        return $instances
    } catch {
        if ($script:LastVolatile.ContainsKey($Key)) {
            Add-AgentWarning ("{0}カウンター取得失敗（前回値を表示）: {1}" -f
                $Key, $_.Exception.Message)
            return @($script:LastVolatile[$Key])
        }
        throw
    }
}

function Get-NormalizedName {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return "" }
    $normalized = $Name -replace "[^A-Za-z0-9]", "_"
    $normalized = $normalized -replace "_+", "_"
    return $normalized.Trim("_").ToLowerInvariant()
}

# ------------------------------------------------- cache producers
# Named producers for Get-CachedValue -Async. They run in refresh
# runspaces (or inline in synchronous fallback), never in the
# collection cycle. Each returns a hashtable (or $null).

function Produce-SystemInfo {
        $os = Get-CimInstances -ClassName Win32_OperatingSystem -Property @("Caption","Version","BuildNumber","OSArchitecture","LastBootUpTime","TotalVisibleMemorySize","FreePhysicalMemory","InstallDate","Locale","OSLanguage") |
            Select-Object -First 1
        $processors = @(Get-CimInstances -ClassName Win32_Processor -Property @("NumberOfCores","NumberOfLogicalProcessors","Name","MaxClockSpeed","CurrentClockSpeed","L2CacheSize","L3CacheSize","SocketDesignation","Manufacturer","VirtualizationFirmwareEnabled","Description","Family","Stepping","Architecture","DataWidth","AddressWidth"))
        $computer = $null
        try {
            $computer = Get-CimInstances -ClassName Win32_ComputerSystem -Property @("NumberOfLogicalProcessors","HypervisorPresent","Manufacturer","Model") |
                Select-Object -First 1
        } catch {
            Add-AgentWarning ("Win32_ComputerSystem: {0}" -f $_.Exception.Message)
        }

        $cores = 0
        $threads = 0
        foreach ($cpu in $processors) {
            $cores += [int]$cpu.NumberOfCores
            $threads += [int]$cpu.NumberOfLogicalProcessors
        }
        if ($computer -and $computer.NumberOfLogicalProcessors) {
            $threads = [int]$computer.NumberOfLogicalProcessors
        }
        if ($threads -gt 0) { $script:LogicalProcessors = $threads }

        $firstCpu = $null
        if ($processors.Count -gt 0) { $firstCpu = $processors[0] }

        $bootTime = $null
        if ($os.LastBootUpTime) { $bootTime = [DateTime]$os.LastBootUpTime }

        # Static "maniac" detail (motherboard / BIOS / displays / locale).
        $baseBoard = $null
        try {
            $baseBoard = Get-CimInstances -ClassName Win32_BaseBoard -Property @("Product","Manufacturer","SerialNumber") |
                Select-Object -First 1
        } catch { }
        $bios = $null
        try {
            $bios = Get-CimInstances -ClassName Win32_BIOS -Property @("Manufacturer","SMBIOSBIOSVersion","ReleaseDate") |
                Select-Object -First 1
        } catch { }
        $timeZone = $null
        try {
            $tz = Get-CimInstances -ClassName Win32_TimeZone -Property @("Caption") |
                Select-Object -First 1
            if ($tz) { $timeZone = ConvertTo-TextOrNull $tz.Caption }
        } catch { }
        $displays = New-Object System.Collections.ArrayList
        try {
            foreach ($controller in @(Get-CimInstances -ClassName Win32_VideoController -Property @("Name","CurrentHorizontalResolution","CurrentVerticalResolution","CurrentRefreshRate"))) {
                if ($null -eq $controller.CurrentHorizontalResolution) { continue }
                [void]$displays.Add([ordered]@{
                    name      = ConvertTo-TextOrNull $controller.Name
                    width     = ConvertTo-IntOrNull $controller.CurrentHorizontalResolution
                    height    = ConvertTo-IntOrNull $controller.CurrentVerticalResolution
                    refreshHz = ConvertTo-IntOrNull $controller.CurrentRefreshRate
                })
            }
        } catch { }

        $cpuFamily = $null; $cpuModel = $null; $cpuStepping = $null
        $cpuArchitecture = $null
        if ($firstCpu) {
            if ([string]$firstCpu.Description -match "Family\s+(\d+)\s+Model\s+(\d+)\s+Stepping\s+(\d+)") {
                $cpuFamily = [int]$Matches[1]
                $cpuModel = [int]$Matches[2]
                $cpuStepping = [int]$Matches[3]
            } else {
                $cpuFamily = ConvertTo-IntOrNull $firstCpu.Family
                $cpuStepping = ConvertTo-IntOrNull $firstCpu.Stepping
            }
            switch ([int]$firstCpu.Architecture) {
                0 { $cpuArchitecture = "x86" }
                1 { $cpuArchitecture = "MIPS" }
                2 { $cpuArchitecture = "Alpha" }
                3 { $cpuArchitecture = "PowerPC" }
                5 { $cpuArchitecture = "ARM" }
                6 { $cpuArchitecture = "Itanium" }
                9 { $cpuArchitecture = "x64" }
                12 { $cpuArchitecture = "ARM64" }
                default { $cpuArchitecture = [string]$firstCpu.Architecture }
            }
        }

        return @{
            OsCaption    = ConvertTo-TextOrNull $os.Caption
            OsVersion    = ConvertTo-TextOrNull $os.Version
            OsBuild      = ConvertTo-TextOrNull $os.BuildNumber
            Architecture = ConvertTo-TextOrNull $os.OSArchitecture
            BootTime     = $bootTime
            TotalMemoryBytes = [long]$os.TotalVisibleMemorySize * 1024
            FreeMemoryBytes  = [long]$os.FreePhysicalMemory * 1024
            CpuName      = $(if ($firstCpu) { ConvertTo-TextOrNull $firstCpu.Name } else { $null })
            CpuCores     = $(if ($cores -gt 0) { $cores } else { $null })
            CpuThreads   = $(if ($threads -gt 0) { $threads } else { $null })
            MaxClockMHz  = $(if ($firstCpu) { ConvertTo-IntOrNull $firstCpu.MaxClockSpeed } else { $null })
            CurrentClockMHz = $(if ($firstCpu) { ConvertTo-IntOrNull $firstCpu.CurrentClockSpeed } else { $null })
            CpuCacheL2KB = $(if ($firstCpu) { ConvertTo-LongOrNull $firstCpu.L2CacheSize } else { $null })
            CpuCacheL3KB = $(if ($firstCpu) { ConvertTo-LongOrNull $firstCpu.L3CacheSize } else { $null })
            CpuSocket    = $(if ($firstCpu) { ConvertTo-TextOrNull $firstCpu.SocketDesignation } else { $null })
            CpuManufacturer = $(if ($firstCpu) { ConvertTo-TextOrNull $firstCpu.Manufacturer } else { $null })
            CpuVirtualizationFirmwareEnabled = $(if ($firstCpu) { ConvertTo-BoolOrNull $firstCpu.VirtualizationFirmwareEnabled } else { $null })
            CpuFamily    = $cpuFamily
            CpuModel     = $cpuModel
            CpuStepping  = $cpuStepping
            CpuArchitecture = $cpuArchitecture
            CpuDataWidth = $(if ($firstCpu) { ConvertTo-IntOrNull $firstCpu.DataWidth } else { $null })
            CpuAddressWidth = $(if ($firstCpu) { ConvertTo-IntOrNull $firstCpu.AddressWidth } else { $null })
            HypervisorPresent = $(if ($computer) { ConvertTo-BoolOrNull $computer.HypervisorPresent } else { $null })
            SystemManufacturer = $(if ($computer) { ConvertTo-TextOrNull $computer.Manufacturer } else { $null })
            SystemModel  = $(if ($computer) { ConvertTo-TextOrNull $computer.Model } else { $null })
            Motherboard  = $(if ($baseBoard) { ConvertTo-TextOrNull $baseBoard.Product } else { $null })
            MotherboardManufacturer = $(if ($baseBoard) { ConvertTo-TextOrNull $baseBoard.Manufacturer } else { $null })
            MotherboardSerialMasked = $(if ($baseBoard) { Get-MaskedSerial $baseBoard.SerialNumber } else { $null })
            BiosManufacturer = $(if ($bios) { ConvertTo-TextOrNull $bios.Manufacturer } else { $null })
            BiosVersion  = $(if ($bios) { ConvertTo-TextOrNull $bios.SMBIOSBIOSVersion } else { $null })
            BiosDate     = $(if ($bios) { Format-IsoDateOrNull $bios.ReleaseDate } else { $null })
            InstallDate  = Format-IsoDateOrNull $os.InstallDate
            LastBoot     = Format-IsoDateOrNull $os.LastBootUpTime
            Displays     = @($displays.ToArray())
            TimeZone     = $timeZone
            Locale       = $(if ($os.Locale) { [string]$os.Locale } elseif ($os.OSLanguage) { [string]$os.OSLanguage } else { $null })
        }
    
}

function Produce-ServicesRunning {
        $count = $null
        try {
            $count = @(Get-Service -ErrorAction Stop |
                Where-Object { $_.Status -eq "Running" }).Count
        } catch {
            Add-AgentWarning ("サービス数: {0}" -f $_.Exception.Message)
        }
        return @{ Count = $count }
    
}

function Produce-UsbDevices {
        $count = $null
        try {
            try {
                $count = @(Get-CimInstances -ClassName Win32_PnPEntity -Property @("PNPClass") -Filter "PNPClass = 'USB'").Count
            } catch {
                $count = @(Get-CimInstances -ClassName Win32_PnPEntity -Property @("PNPClass") |
                    Where-Object { $_.PNPClass -eq "USB" }).Count
            }
        } catch {
            Add-AgentWarning ("USBデバイス数: {0}" -f $_.Exception.Message)
        }
        return @{ Count = $count }
    
}

function Produce-EventErrors {
        $count = $null
        try {
            $events = @(Get-WinEvent -FilterHashtable @{
                LogName   = @("System", "Application")
                Level     = 2
                StartTime = (Get-Date).AddHours(-1)
            } -MaxEvents 1000 -ErrorAction Stop)
            $count = $events.Count
        } catch {
            if ($_.Exception.Message -match "No events|イベントが見つかりません") {
                $count = 0
            } else {
                Add-AgentWarning ("イベントログ: {0}" -f $_.Exception.Message)
            }
        }
        return @{ Count = $count }
    
}

function Produce-SystemDetailsStatic {
        $powerPlan = $null
        try {
            $powercfg = Join-Path $env:SystemRoot "System32\powercfg.exe"
            $capture = Invoke-ProcessCapture -FilePath $powercfg `
                -Arguments "/getactivescheme" -TimeoutMs 5000
            if ($capture -and $capture.StdOut -match "\(([^)]+)\)\s*$") {
                $powerPlan = $Matches[1].Trim()
            }
        } catch { }
        $secureBoot = $null
        try { $secureBoot = [bool](Confirm-SecureBootUEFI -ErrorAction Stop) }
        catch { $secureBoot = $null }
        $tpmPresent = $null
        try {
            $tpm = Get-Tpm -ErrorAction Stop
            if ($tpm) { $tpmPresent = ConvertTo-BoolOrNull $tpm.TpmPresent }
        } catch { $tpmPresent = $null }
        $bootMode = $null
        if ($env:firmware_type) {
            $bootMode = ([string]$env:firmware_type).ToUpperInvariant()
        } elseif ($null -ne $secureBoot) {
            $bootMode = "UEFI"
        }
        return @{
            PowerPlan   = $powerPlan
            SecureBoot  = $secureBoot
            TpmPresent  = $tpmPresent
            BootMode    = $bootMode
        }
    
}

function Produce-PerfOsSystem {
        $values = @{
            QueueLength = $null; Processes = $null; Threads = $null
            ContextSwitches = $null; SystemCalls = $null
        }
        try {
            $system = Get-CimInstances -ClassName Win32_PerfFormattedData_PerfOS_System -Property @("ProcessorQueueLength","Processes","Threads","ContextSwitchesPersec","SystemCallsPersec") |
                Select-Object -First 1
            if ($system) {
                $values.QueueLength = ConvertTo-IntOrNull $system.ProcessorQueueLength
                $values.Processes = ConvertTo-IntOrNull $system.Processes
                $values.Threads = ConvertTo-IntOrNull $system.Threads
                $values.ContextSwitches = Get-RoundedOrNull (ConvertTo-DoubleOrNull $system.ContextSwitchesPersec) 0
                $values.SystemCalls = Get-RoundedOrNull (ConvertTo-DoubleOrNull $system.SystemCallsPersec) 0
            }
        } catch {
            Add-AgentWarning ("システムカウンター: {0}" -f $_.Exception.Message)
        }
        return $values
    
}

function Produce-CpuClock {
    param([int]$MaxClockMHz = 0)
        $value = $null
        if ($MaxClockMHz -gt 0) {
        try {
            $infoInstances = @(Get-CimInstances -ClassName Win32_PerfFormattedData_Counters_ProcessorInformation -Property @("Name","PercentProcessorPerformance"))
            $totalInfo = $infoInstances | Where-Object { $_.Name -eq "_Total" } |
                Select-Object -First 1
            if (-not $totalInfo) {
                $totalInfo = $infoInstances | Where-Object { $_.Name -like "*_Total" } |
                    Select-Object -First 1
            }
            if ($totalInfo -and $null -ne $totalInfo.PercentProcessorPerformance) {
                $effective = [double]$MaxClockMHz *
                    [double]$totalInfo.PercentProcessorPerformance / 100.0
                $cap = [double]$MaxClockMHz * 1.5
                if ($effective -gt $cap) { $effective = $cap }
                if ($effective -gt 0) { $value = [int][Math]::Round($effective) }
            }
        } catch {
            # Optional counter; fall back silently to CurrentClockSpeed.
            $value = $null
        }
        }
        return @{ ClockMHz = $value }
    
}

function Produce-PageFiles {
        $list = New-Object System.Collections.ArrayList
        try {
            foreach ($pageFile in @(Get-CimInstances -ClassName Win32_PageFileUsage -Property @("Name","AllocatedBaseSize","CurrentUsage","PeakUsage"))) {
                [void]$list.Add([ordered]@{
                    name        = ConvertTo-TextOrNull $pageFile.Name
                    allocatedMB = ConvertTo-LongOrNull $pageFile.AllocatedBaseSize
                    usedMB      = ConvertTo-LongOrNull $pageFile.CurrentUsage
                    peakMB      = ConvertTo-LongOrNull $pageFile.PeakUsage
                })
            }
        } catch {
            Add-AgentWarning ("ページファイル: {0}" -f $_.Exception.Message)
        }
        return @{ PageFiles = @($list.ToArray()) }
    
}

function Produce-MemoryDimms {
        $list = New-Object System.Collections.ArrayList
        try {
            foreach ($dimm in @(Get-CimInstances -ClassName Win32_PhysicalMemory -Property @("ConfiguredClockSpeed","Speed","FormFactor","Capacity","Manufacturer","PartNumber","DeviceLocator","SerialNumber"))) {
                $speed = ConvertTo-IntOrNull $dimm.ConfiguredClockSpeed
                if ($null -eq $speed -or $speed -le 0) {
                    $speed = ConvertTo-IntOrNull $dimm.Speed
                }
                $formFactor = $null
                switch ([int]$dimm.FormFactor) {
                    8  { $formFactor = "DIMM" }
                    9  { $formFactor = "TSOP" }
                    10 { $formFactor = "PGA" }
                    11 { $formFactor = "RIMM" }
                    12 { $formFactor = "SODIMM" }
                    13 { $formFactor = "SRIMM" }
                    14 { $formFactor = "SMD" }
                    15 { $formFactor = "SSMP" }
                    16 { $formFactor = "QFP" }
                    17 { $formFactor = "TQFP" }
                    18 { $formFactor = "SOIC" }
                    19 { $formFactor = "LCC" }
                    20 { $formFactor = "PLCC" }
                    21 { $formFactor = "BGA" }
                    22 { $formFactor = "FPBGA" }
                    23 { $formFactor = "LGA" }
                    default {
                        if ($null -ne $dimm.FormFactor) {
                            $formFactor = [string]$dimm.FormFactor
                        }
                    }
                }
                [void]$list.Add([ordered]@{
                    capacityBytes = ConvertTo-LongOrNull $dimm.Capacity
                    speedMHz      = $speed
                    manufacturer  = ConvertTo-TextOrNull $dimm.Manufacturer
                    partNumber    = ConvertTo-TextOrNull $dimm.PartNumber
                    slot          = ConvertTo-TextOrNull $dimm.DeviceLocator
                    serialMasked  = Get-MaskedSerial $dimm.SerialNumber
                    formFactor    = $formFactor
                })
            }
        } catch {
            Add-AgentWarning ("メモリモジュール: {0}" -f $_.Exception.Message)
        }
        return @{ Dimms = @($list.ToArray()) }
    
}

function Produce-VideoControllers {
        $names = New-Object System.Collections.ArrayList
        try {
            foreach ($controller in @(Get-CimInstances -ClassName Win32_VideoController -Property @("Name","CurrentHorizontalResolution","CurrentVerticalResolution","CurrentRefreshRate"))) {
                $name = ConvertTo-TextOrNull $controller.Name
                if ($name -and $name -notmatch "Microsoft Basic|Remote Display") {
                    [void]$names.Add($name)
                }
            }
        } catch {
            Add-AgentWarning ("ビデオコントローラー: {0}" -f $_.Exception.Message)
        }
        return @{ Names = @($names.ToArray()) }
    
}

function Produce-Gpu {
        $gpus = New-Object System.Collections.ArrayList
        $controllers = Get-VideoControllers
        $controllerNames = @()
        if ($controllers -and $controllers.Names) {
            $controllerNames = @($controllers.Names)
        }

        # 1) nvidia-smi (detailed: usage / VRAM / temperature / power / clock)
        $nvidiaSmi = $null
        $command = Get-Command "nvidia-smi.exe" -ErrorAction SilentlyContinue
        if ($command) { $nvidiaSmi = $command.Source }
        if (-not $nvidiaSmi) {
            $candidates = @(
                (Join-Path $env:SystemRoot "System32\nvidia-smi.exe"),
                (Join-Path $env:ProgramFiles "NVIDIA Corporation\NVSMI\nvidia-smi.exe")
            )
            foreach ($candidate in $candidates) {
                if (Test-Path -LiteralPath $candidate) {
                    $nvidiaSmi = $candidate
                    break
                }
            }
        }
        if ($nvidiaSmi) {
            # compute_cap is queried separately (and cached long): older
            # drivers reject the field, and that must not break the main query.
            $computeCaps = @()
            $capResult = Get-CachedValue -Key "gpu-compute-cap" -Seconds 300 -Async -ProducerName "Produce-GpuComputeCap" -ProducerArgs @{ NvidiaSmi = $nvidiaSmi }
            if ($capResult -and $capResult.Caps) { $computeCaps = @($capResult.Caps) }
            try {
                $query = "--query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,clocks.sm,fan.speed,power.limit,clocks.current.graphics,clocks.current.memory,utilization.encoder,utilization.decoder,pcie.link.gen.current,pcie.link.width.current,driver_version,clocks_throttle_reasons.active,vbios_version,serial"
                $capture = Invoke-ProcessCapture -FilePath $nvidiaSmi `
                    -Arguments ($query + " --format=csv,noheader,nounits") `
                    -TimeoutMs 3000
                if ($capture -and $capture.ExitCode -eq 0) {
                    $lines = @($capture.StdOut -split "`r?`n")
                    $gpuIndex = 0
                    foreach ($line in $lines) {
                        if ([string]::IsNullOrWhiteSpace($line)) { continue }
                        $parts = @($line -split "," | ForEach-Object { $_.Trim() })
                        if ($parts.Count -lt 7) { continue }
                        while ($parts.Count -lt 19) { $parts += "[N/A]" }
                        $memoryUsedMiB = ConvertTo-DoubleOrNull $parts[2]
                        $memoryTotalMiB = ConvertTo-DoubleOrNull $parts[3]
                        $serialRaw = ConvertTo-NvidiaTextOrNull $parts[18]
                        [void]$gpus.Add([ordered]@{
                            name             = ConvertTo-TextOrNull $parts[0]
                            usagePercent     = Limit-Percent (ConvertTo-DoubleOrNull $parts[1])
                            memoryUsedBytes  = $(if ($null -ne $memoryUsedMiB) { [long]($memoryUsedMiB * 1048576) } else { $null })
                            memoryTotalBytes = $(if ($null -ne $memoryTotalMiB) { [long]($memoryTotalMiB * 1048576) } else { $null })
                            temperatureC     = Get-RoundedOrNull (ConvertTo-DoubleOrNull $parts[4]) 0
                            powerW           = Get-RoundedOrNull (ConvertTo-DoubleOrNull $parts[5]) 1
                            clockMHz         = ConvertTo-IntOrNull (ConvertTo-DoubleOrNull $parts[6])
                            source           = "nvidia-smi"
                            fanPercent       = Limit-Percent (ConvertTo-DoubleOrNull $parts[7])
                            powerLimitW      = Get-RoundedOrNull (ConvertTo-DoubleOrNull $parts[8]) 1
                            clockGraphicsMHz = ConvertTo-IntOrNull (ConvertTo-DoubleOrNull $parts[9])
                            clockMemoryMHz   = ConvertTo-IntOrNull (ConvertTo-DoubleOrNull $parts[10])
                            encoderPercent   = Limit-Percent (ConvertTo-DoubleOrNull $parts[11])
                            decoderPercent   = Limit-Percent (ConvertTo-DoubleOrNull $parts[12])
                            pcieGen          = ConvertTo-IntOrNull (ConvertTo-DoubleOrNull $parts[13])
                            pcieWidth        = ConvertTo-IntOrNull (ConvertTo-DoubleOrNull $parts[14])
                            driverVersion    = ConvertTo-NvidiaTextOrNull $parts[15]
                            throttleReasons  = ConvertTo-ThrottleReasons $parts[16]
                            vbiosVersion     = ConvertTo-NvidiaTextOrNull $parts[17]
                            serialMasked     = $(if ($serialRaw) { Get-MaskedSerial $serialRaw } else { $null })
                            computeCapability = $(if ($gpuIndex -lt $computeCaps.Count) { $computeCaps[$gpuIndex] } else { $null })
                        })
                        $gpuIndex++
                    }
                }
            } catch {
                Add-AgentWarning ("nvidia-smi: {0}" -f $_.Exception.Message)
            }
        }

        if ($gpus.Count -gt 0) {
            # Add non-NVIDIA adapters (e.g. Intel iGPU) as name-only entries.
            # Their usage cannot be attributed reliably from GPU Engine
            # counters when an NVIDIA adapter is also present, so it stays null.
            foreach ($name in $controllerNames) {
                if ($name -match "NVIDIA|GeForce|Quadro") { continue }
                [void]$gpus.Add([ordered]@{
                    name             = $name
                    usagePercent     = $null
                    memoryUsedBytes  = $null
                    memoryTotalBytes = $null
                    temperatureC     = $null
                    powerW           = $null
                    clockMHz         = $null
                    source           = "Win32_VideoController"
                    fanPercent       = $null
                    powerLimitW      = $null
                    clockGraphicsMHz = $null
                    clockMemoryMHz   = $null
                    encoderPercent   = $null
                    decoderPercent   = $null
                    pcieGen          = $null
                    pcieWidth        = $null
                    driverVersion    = $null
                    throttleReasons  = $null
                    vbiosVersion     = $null
                    serialMasked     = $null
                    computeCapability = $null
                })
            }
            return @{ Gpus = @($gpus.ToArray()) }
        }

        # 2) Windows GPU Engine counters (usage only)
        try {
            $engines = @(Get-CimInstances -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -Property @("Name","UtilizationPercentage"))
            # phys index -> engtype -> summed utilization
            $byPhys = @{}
            foreach ($engine in $engines) {
                $phys = 0
                $engineType = "unknown"
                if ($engine.Name -match "phys_(\d+)") { $phys = [int]$Matches[1] }
                if ($engine.Name -match "engtype_(.+)$") { $engineType = $Matches[1] }
                if (-not $byPhys.ContainsKey($phys)) { $byPhys[$phys] = @{} }
                if (-not $byPhys[$phys].ContainsKey($engineType)) {
                    $byPhys[$phys][$engineType] = 0.0
                }
                $value = ConvertTo-DoubleOrNull $engine.UtilizationPercentage
                if ($null -ne $value) {
                    $byPhys[$phys][$engineType] += $value
                }
            }
            foreach ($phys in @($byPhys.Keys | Sort-Object)) {
                $maxUsage = 0.0
                foreach ($engineType in $byPhys[$phys].Keys) {
                    if ($byPhys[$phys][$engineType] -gt $maxUsage) {
                        $maxUsage = $byPhys[$phys][$engineType]
                    }
                }
                $name = $null
                if ($phys -lt $controllerNames.Count) {
                    $name = $controllerNames[$phys]
                } else {
                    $name = "GPU $phys"
                }
                [void]$gpus.Add([ordered]@{
                    name             = $name
                    usagePercent     = Limit-Percent $maxUsage
                    memoryUsedBytes  = $null
                    memoryTotalBytes = $null
                    temperatureC     = $null
                    powerW           = $null
                    clockMHz         = $null
                    source           = "GPU Engine counter"
                    fanPercent       = $null
                    powerLimitW      = $null
                    clockGraphicsMHz = $null
                    clockMemoryMHz   = $null
                    encoderPercent   = $null
                    decoderPercent   = $null
                    pcieGen          = $null
                    pcieWidth        = $null
                    driverVersion    = $null
                    throttleReasons  = $null
                    vbiosVersion     = $null
                    serialMasked     = $null
                    computeCapability = $null
                })
            }
        } catch {
            Add-AgentWarning ("GPU Engineカウンター: {0}" -f $_.Exception.Message)
        }

        # 3) Name-only fallback
        if ($gpus.Count -eq 0) {
            foreach ($name in $controllerNames) {
                [void]$gpus.Add([ordered]@{
                    name             = $name
                    usagePercent     = $null
                    memoryUsedBytes  = $null
                    memoryTotalBytes = $null
                    temperatureC     = $null
                    powerW           = $null
                    clockMHz         = $null
                    source           = "Win32_VideoController"
                    fanPercent       = $null
                    powerLimitW      = $null
                    clockGraphicsMHz = $null
                    clockMemoryMHz   = $null
                    encoderPercent   = $null
                    decoderPercent   = $null
                    pcieGen          = $null
                    pcieWidth        = $null
                    driverVersion    = $null
                    throttleReasons  = $null
                    vbiosVersion     = $null
                    serialMasked     = $null
                    computeCapability = $null
                })
            }
        }
        return @{ Gpus = @($gpus.ToArray()) }
}

function Produce-GpuComputeCap {
    param([string]$NvidiaSmi)
                $caps = New-Object System.Collections.ArrayList
                try {
                    $capCapture = Invoke-ProcessCapture -FilePath $NvidiaSmi `
                        -Arguments "--query-gpu=compute_cap --format=csv,noheader,nounits" `
                        -TimeoutMs 3000
                    if ($capCapture -and $capCapture.ExitCode -eq 0) {
                        $capLines = @($capCapture.StdOut -split "`r?`n")
                        foreach ($capLine in $capLines) {
                            if ([string]::IsNullOrWhiteSpace($capLine)) { continue }
                            [void]$caps.Add((ConvertTo-NvidiaTextOrNull $capLine))
                        }
                    }
                } catch { }
                return @{ Caps = @($caps.ToArray()) }
            
}

function Produce-NetworkStatic {
        $adapters = New-Object System.Collections.ArrayList
        try {
            $netAdapters = @(Get-NetAdapter -ErrorAction Stop | Where-Object {
                $_.InterfaceDescription -notmatch "isatap|Teredo|Loopback|WAN Miniport|Kernel Debug"
            })
            $upAdapters = @($netAdapters | Where-Object { $_.Status -eq "Up" })
            $selected = $upAdapters
            if ($selected.Count -eq 0) { $selected = $netAdapters }
            $ipv4ByIndex = @{}
            $ipv4ByAlias = @{}
            try {
                foreach ($address in @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop)) {
                    $ip = [string]$address.IPAddress
                    if ($ip -match "^169\.254\." -or $ip -eq "127.0.0.1") { continue }
                    if ($null -ne $address.InterfaceIndex -and
                        -not $ipv4ByIndex.ContainsKey([int]$address.InterfaceIndex)) {
                        $ipv4ByIndex[[int]$address.InterfaceIndex] = $ip
                    }
                    if ($address.InterfaceAlias -and
                        -not $ipv4ByAlias.ContainsKey([string]$address.InterfaceAlias)) {
                        $ipv4ByAlias[[string]$address.InterfaceAlias] = $ip
                    }
                }
            } catch { }
            $dhcpByIndex = @{}
            try {
                foreach ($ipInterface in @(Get-NetIPInterface -AddressFamily IPv4 -ErrorAction Stop)) {
                    if ($null -ne $ipInterface.InterfaceIndex) {
                        $dhcpByIndex[[int]$ipInterface.InterfaceIndex] =
                            ConvertTo-BoolOrNull ([string]$ipInterface.Dhcp)
                    }
                }
            } catch { }
            foreach ($adapter in $selected) {
                $linkSpeed = ConvertTo-LongOrNull $adapter.ReceiveLinkSpeed
                if ($null -ne $linkSpeed -and $linkSpeed -le 0) { $linkSpeed = $null }
                $ipv4 = $null
                if ($null -ne $adapter.InterfaceIndex -and
                    $ipv4ByIndex.ContainsKey([int]$adapter.InterfaceIndex)) {
                    $ipv4 = $ipv4ByIndex[[int]$adapter.InterfaceIndex]
                } elseif ($adapter.Name -and $ipv4ByAlias.ContainsKey([string]$adapter.Name)) {
                    $ipv4 = $ipv4ByAlias[[string]$adapter.Name]
                }
                $dhcpEnabled = $null
                if ($null -ne $adapter.InterfaceIndex -and
                    $dhcpByIndex.ContainsKey([int]$adapter.InterfaceIndex)) {
                    $dhcpEnabled = $dhcpByIndex[[int]$adapter.InterfaceIndex]
                }
                [void]$adapters.Add(@{
                    Name        = ConvertTo-TextOrNull $adapter.Name
                    Description = ConvertTo-TextOrNull $adapter.InterfaceDescription
                    Status      = ConvertTo-TextOrNull $adapter.Status
                    LinkSpeedBps = $linkSpeed
                    Ipv4        = $ipv4
                    MacMasked   = Get-MaskedMac $adapter.MacAddress
                    DhcpEnabled = $dhcpEnabled
                    Keys        = @(
                        (Get-NormalizedName ([string]$adapter.InterfaceDescription)),
                        (Get-NormalizedName ([string]$adapter.Name))
                    )
                })
            }
        } catch {
            Add-AgentWarning ("ネットワークアダプタ: {0}" -f $_.Exception.Message)
        }

        $gateway = $null
        try {
            $routes = @(Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
                Where-Object { $_.NextHop -and $_.NextHop -ne "0.0.0.0" } |
                Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric })
            if ($routes.Count -gt 0) { $gateway = [string]$routes[0].NextHop }
        } catch {
            Add-AgentWarning ("デフォルトゲートウェイ: {0}" -f $_.Exception.Message)
        }
        $script:GatewayAddress = $gateway

        return @{
            Adapters = @($adapters.ToArray())
            Gateway  = $gateway
        }
    
}

function Produce-GatewayPing {
    param([string]$Gateway)
        $latency = $null
        $ping = New-Object System.Net.NetworkInformation.Ping
        try {
            $reply = $ping.Send($Gateway, 800)
            if ($reply -and $reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                $latency = [double]$reply.RoundtripTime
            }
        } catch {
            $latency = $null
        } finally {
            $ping.Dispose()
        }
        return @{ LatencyMs = $latency }
    
}

function Produce-NetworkRawTotals {
        $map = @{}
        try {
            foreach ($instance in @(Get-CimInstances -ClassName Win32_PerfRawData_Tcpip_NetworkInterface -Property @("Name","BytesReceivedPersec","BytesSentPersec"))) {
                $map[(Get-NormalizedName ([string]$instance.Name))] = @{
                    RecvTotal = ConvertTo-LongOrNull $instance.BytesReceivedPersec
                    SentTotal = ConvertTo-LongOrNull $instance.BytesSentPersec
                }
            }
        } catch {
            Add-AgentWarning ("ネットワーク累計カウンター: {0}" -f $_.Exception.Message)
        }
        return @{ Map = $map }
    
}

function Produce-TcpConnections {
        $established = $null
        $listening = $null
        try {
            $allConnections = @(Get-NetTCPConnection -ErrorAction Stop)
            $established = @($allConnections | Where-Object { $_.State -eq "Established" }).Count
            $listening = @($allConnections | Where-Object { $_.State -eq "Listen" }).Count
        } catch {
            Add-AgentWarning ("TCP接続数: {0}" -f $_.Exception.Message)
        }
        return @{ Established = $established; Listening = $listening }
    
}

function Produce-DiskStatic {
        $disks = @()
        $partitions = @()
        $volumes = @()
        $physicalDisks = @()
        $diskDrives = @()
        $logicalDisks = @()
        try { $disks = @(Get-Disk -ErrorAction Stop) }
        catch { Add-AgentWarning ("Get-Disk: {0}" -f $_.Exception.Message) }
        if ($disks.Count -eq 0) {
            Add-AgentWarning "Get-Disk: ディスクが0件でした（Win32_DiskDriveで代替します）"
        }
        try { $partitions = @(Get-Partition -ErrorAction Stop) }
        catch { Add-AgentWarning ("Get-Partition: {0}" -f $_.Exception.Message) }
        try { $volumes = @(Get-Volume -ErrorAction Stop) }
        catch { Add-AgentWarning ("Get-Volume: {0}" -f $_.Exception.Message) }
        try { $physicalDisks = @(Get-PhysicalDisk -ErrorAction Stop) }
        catch { Add-AgentWarning ("Get-PhysicalDisk: {0}" -f $_.Exception.Message) }
        try {
            $diskDrives = @(Get-CimInstances -ClassName Win32_DiskDrive -Property @("Index","InterfaceType","Model","Status","Size","FirmwareRevision","SerialNumber","MediaType"))
        } catch {
            Add-AgentWarning ("Win32_DiskDrive: {0}" -f $_.Exception.Message)
        }
        try {
            $logicalDisks = @(Get-CimInstances -ClassName Win32_LogicalDisk -Property @("DeviceID","DriveType","Size","FreeSpace","FileSystem","VolumeName"))
        } catch {
            Add-AgentWarning ("Win32_LogicalDisk: {0}" -f $_.Exception.Message)
        }

        $volumeByLetter = @{}
        foreach ($volume in $volumes) {
            $letter = [string]$volume.DriveLetter
            if ($letter -match "^[A-Za-z]$") {
                $volumeByLetter[$letter.ToUpperInvariant()] = $volume
            }
        }
        $logicalByLetter = @{}
        foreach ($logical in $logicalDisks) {
            if ([string]$logical.DeviceID -match "^([A-Za-z]):$") {
                $logicalByLetter[$Matches[1].ToUpperInvariant()] = $logical
            }
        }
        $physicalById = @{}
        $physicalByName = @{}
        foreach ($physical in $physicalDisks) {
            if ($null -ne $physical.DeviceId) {
                $physicalById[[string]$physical.DeviceId] = $physical
            }
            if ($physical.FriendlyName) {
                $physicalByName[[string]$physical.FriendlyName] = $physical
            }
        }
        $driveByIndex = @{}
        foreach ($drive in $diskDrives) {
            $driveIndex = ConvertTo-IntOrNull $drive.Index
            if ($null -ne $driveIndex) {
                $driveByIndex[$driveIndex] = $drive
            }
        }

        # If the Storage stack returned nothing, synthesize disk entries
        # from Win32_DiskDrive so identity/capacity still display.
        if ($disks.Count -eq 0 -and $diskDrives.Count -gt 0) {
            $synthesized = New-Object System.Collections.ArrayList
            foreach ($drive in $diskDrives) {
                if ($null -eq $drive.Index) { continue }
                $status = ConvertTo-TextOrNull $drive.Status
                [void]$synthesized.Add(@{
                    Number            = ConvertTo-IntOrNull $drive.Index
                    FriendlyName      = ConvertTo-TextOrNull $drive.Model
                    BusType           = ConvertTo-TextOrNull $drive.InterfaceType
                    HealthStatus      = $(if ($status -eq "OK") { "Healthy" } else { $status })
                    OperationalStatus = $status
                    Size              = ConvertTo-LongOrNull $drive.Size
                    FirmwareVersion   = ConvertTo-TextOrNull $drive.FirmwareRevision
                    SerialNumber      = $drive.SerialNumber
                    PartitionStyle    = $null
                    LogicalSectorSize = $null
                    PhysicalSectorSize = $null
                    AllocatedSize     = $null
                })
            }
            $disks = @($synthesized.ToArray())
        }

        $result = New-Object System.Collections.ArrayList
        foreach ($disk in @($disks | Sort-Object { $n = ConvertTo-IntOrNull $_.Number; if ($null -eq $n) { 9999 } else { $n } })) {
            $number = $null
            try {
                $number = ConvertTo-IntOrNull $disk.Number
                if ($null -eq $number) { continue }
                $letters = New-Object System.Collections.ArrayList
                foreach ($partition in @($partitions | Where-Object { (ConvertTo-IntOrNull $_.DiskNumber) -eq $number })) {
                    $letter = [string]$partition.DriveLetter
                    if ($letter -match "^[A-Za-z]$") {
                        $upper = $letter.ToUpperInvariant()
                        if (-not $letters.Contains($upper)) { [void]$letters.Add($upper) }
                    }
                    # DriveLetter is sometimes empty even though the
                    # volume is mounted; AccessPaths still carries
                    # the "E:\" form. (E: blank-card regression.)
                    foreach ($accessPath in @($partition.AccessPaths)) {
                        if ([string]$accessPath -match "^([A-Za-z]):\\$") {
                            $upper = $Matches[1].ToUpperInvariant()
                            if (-not $letters.Contains($upper)) {
                                [void]$letters.Add($upper)
                            }
                        }
                    }
                }

                $labels = New-Object System.Collections.ArrayList
                $filesystems = New-Object System.Collections.ArrayList
                $sizeBytes = $null
                $freeBytes = $null
                foreach ($letter in $letters) {
                    if ($volumeByLetter.ContainsKey($letter)) {
                        $volume = $volumeByLetter[$letter]
                        $label = ConvertTo-TextOrNull $volume.FileSystemLabel
                        if ($label -and -not $labels.Contains($label)) { [void]$labels.Add($label) }
                        $filesystem = ConvertTo-TextOrNull $volume.FileSystem
                        if ($filesystem -and -not $filesystems.Contains($filesystem)) {
                            [void]$filesystems.Add($filesystem)
                        }
                        $volumeSize = ConvertTo-LongOrNull $volume.Size
                        if ($null -ne $volumeSize) {
                            if ($null -eq $sizeBytes) { $sizeBytes = [long]0 }
                            $sizeBytes += $volumeSize
                        }
                        $volumeFree = ConvertTo-LongOrNull $volume.SizeRemaining
                        if ($null -ne $volumeFree) {
                            if ($null -eq $freeBytes) { $freeBytes = [long]0 }
                            $freeBytes += $volumeFree
                        }
                    } elseif ($logicalByLetter.ContainsKey($letter)) {
                        # Get-Volume unavailable: Win32_LogicalDisk fallback.
                        $logical = $logicalByLetter[$letter]
                        $label = ConvertTo-TextOrNull $logical.VolumeName
                        if ($label -and -not $labels.Contains($label)) { [void]$labels.Add($label) }
                        $filesystem = ConvertTo-TextOrNull $logical.FileSystem
                        if ($filesystem -and -not $filesystems.Contains($filesystem)) {
                            [void]$filesystems.Add($filesystem)
                        }
                        $logicalSize = ConvertTo-LongOrNull $logical.Size
                        if ($null -ne $logicalSize) {
                            if ($null -eq $sizeBytes) { $sizeBytes = [long]0 }
                            $sizeBytes += $logicalSize
                        }
                        $logicalFree = ConvertTo-LongOrNull $logical.FreeSpace
                        if ($null -ne $logicalFree) {
                            if ($null -eq $freeBytes) { $freeBytes = [long]0 }
                            $freeBytes += $logicalFree
                        }
                    }
                }
                if ($null -eq $sizeBytes) {
                    $sizeBytes = ConvertTo-LongOrNull $disk.Size
                }

                $physical = $null
                if ($physicalById.ContainsKey([string]$number)) {
                    $physical = $physicalById[[string]$number]
                } elseif ($disk.FriendlyName -and $physicalByName.ContainsKey([string]$disk.FriendlyName)) {
                    $physical = $physicalByName[[string]$disk.FriendlyName]
                }
                $drive = $null
                if ($driveByIndex.ContainsKey($number)) {
                    $drive = $driveByIndex[$number]
                }

                $model = ConvertTo-TextOrNull $disk.FriendlyName
                $mediaType = $null
                $busType = ConvertTo-TextOrNull $disk.BusType
                $health = ConvertTo-TextOrNull $disk.HealthStatus
                $operational = $null
                if ($null -ne $disk.OperationalStatus) {
                    $operational = (@($disk.OperationalStatus) -join ", ")
                }
                $firmware = ConvertTo-TextOrNull $disk.FirmwareVersion
                $serial = $disk.SerialNumber
                if ($physical) {
                    $physicalName = ConvertTo-TextOrNull $physical.FriendlyName
                    if ($physicalName) { $model = $physicalName }
                    $mediaType = ConvertTo-TextOrNull $physical.MediaType
                    $physicalBus = ConvertTo-TextOrNull $physical.BusType
                    if ($physicalBus) { $busType = $physicalBus }
                    $physicalHealth = ConvertTo-TextOrNull $physical.HealthStatus
                    if ($physicalHealth) { $health = $physicalHealth }
                    if ($null -ne $physical.OperationalStatus) {
                        $operational = (@($physical.OperationalStatus) -join ", ")
                    }
                    $physicalFirmware = ConvertTo-TextOrNull $physical.FirmwareVersion
                    if ($physicalFirmware) { $firmware = $physicalFirmware }
                    if ($physical.SerialNumber) { $serial = $physical.SerialNumber }
                }
                if ($drive) {
                    # Fill only the gaps from Win32_DiskDrive.
                    if (-not $model) { $model = ConvertTo-TextOrNull $drive.Model }
                    if (-not $busType) { $busType = ConvertTo-TextOrNull $drive.InterfaceType }
                    if (-not $health) {
                        $status = ConvertTo-TextOrNull $drive.Status
                        $health = $(if ($status -eq "OK") { "Healthy" } else { $status })
                    }
                    if (-not $firmware) { $firmware = ConvertTo-TextOrNull $drive.FirmwareRevision }
                    if (-not $serial -and $drive.SerialNumber) { $serial = $drive.SerialNumber }
                    if ($null -eq $sizeBytes) { $sizeBytes = ConvertTo-LongOrNull $drive.Size }
                }
                if ([string]::IsNullOrWhiteSpace([string]$operational)) {
                    $operational = $null
                }

                [void]$result.Add(@{
                    Number            = $number
                    Letters           = @($letters.ToArray())
                    Label             = $(if ($labels.Count -gt 0) { @($labels.ToArray()) -join " / " } else { $null })
                    Filesystem        = $(if ($filesystems.Count -gt 0) { @($filesystems.ToArray()) -join " / " } else { $null })
                    SizeBytes         = $sizeBytes
                    FreeBytes         = $freeBytes
                    Model             = $model
                    MediaType         = $mediaType
                    BusType           = $busType
                    Health            = $health
                    OperationalStatus = $operational
                    Firmware          = $firmware
                    SerialMasked      = Get-MaskedSerial $serial
                    PartitionStyle    = ConvertTo-TextOrNull $disk.PartitionStyle
                    SpindleRpm        = $(if ($physical) {
                        # SpindleSpeed is the string "Unknown" for
                        # some USB enclosures; a direct [int] cast
                        # threw and blanked the whole disk entry
                        # behind a conversion warning (E:, v1.5.0).
                        $rpm = ConvertTo-IntOrNull $physical.SpindleSpeed
                        if ($null -ne $rpm -and $rpm -gt 0) { $rpm } else { $null }
                    } else { $null })
                    LogicalSectorSize = ConvertTo-LongOrNull $disk.LogicalSectorSize
                    PhysicalSectorSize = ConvertTo-LongOrNull $disk.PhysicalSectorSize
                    AllocatedSizeBytes = ConvertTo-LongOrNull $disk.AllocatedSize
                    InterfaceType     = $(if ($drive) { ConvertTo-TextOrNull $drive.InterfaceType } else { $null })
                })
            } catch {
                # One bad disk must not blank the others.
                Add-AgentWarning ("ディスク静的情報({0}): {1}" -f $number, $_.Exception.Message)
                if ($null -ne $number) {
                    [void]$result.Add(@{
                        Number = $number; Letters = @(); Label = $null
                        Filesystem = $null; SizeBytes = $null; FreeBytes = $null
                        Model = $null; MediaType = $null; BusType = $null
                        Health = $null; OperationalStatus = $null
                        Firmware = $null; SerialMasked = $null
                        PartitionStyle = $null; SpindleRpm = $null
                        LogicalSectorSize = $null; PhysicalSectorSize = $null
                        AllocatedSizeBytes = $null; InterfaceType = $null
                    })
                }
            }
        }
        # Fallback maps keyed by letter / disk index. The collector
        # merges these into any card whose partition/volume mapping
        # came up empty, using the performance-counter instance name
        # ("3 E:") for the letter, so a single mapping failure cannot
        # blank a disk (model/capacity/free/health still display).
        $logicalFallback = @{}
        foreach ($letter in $logicalByLetter.Keys) {
            $logical = $logicalByLetter[$letter]
            $logicalFallback[$letter] = @{
                SizeBytes  = ConvertTo-LongOrNull $logical.Size
                FreeBytes  = ConvertTo-LongOrNull $logical.FreeSpace
                Label      = ConvertTo-TextOrNull $logical.VolumeName
                Filesystem = ConvertTo-TextOrNull $logical.FileSystem
            }
        }
        $driveFallback = @{}
        foreach ($index in $driveByIndex.Keys) {
            $drive = $driveByIndex[$index]
            $status = ConvertTo-TextOrNull $drive.Status
            $mediaType = $null
            if ([string]$drive.MediaType -match "hard disk") {
                $mediaType = "HDD"
            } elseif ([string]$drive.MediaType -match "SSD|solid") {
                $mediaType = "SSD"
            }
            $driveFallback[[int]$index] = @{
                Model             = ConvertTo-TextOrNull $drive.Model
                BusType           = ConvertTo-TextOrNull $drive.InterfaceType
                InterfaceType     = ConvertTo-TextOrNull $drive.InterfaceType
                MediaType         = $mediaType
                Health            = $(if ($status -eq "OK") { "Healthy" } else { $status })
                OperationalStatus = $status
                Firmware          = ConvertTo-TextOrNull $drive.FirmwareRevision
                SerialMasked      = Get-MaskedSerial $drive.SerialNumber
                SizeBytes         = ConvertTo-LongOrNull $drive.Size
            }
        }
        return @{
            Disks           = @($result.ToArray())
            LogicalByLetter = $logicalFallback
            DriveByIndex    = $driveFallback
        }
    
}

function Produce-DiskReliability {
        $map = @{}
        $physicalDisks = @()
        try {
            $physicalDisks = @(Get-PhysicalDisk -ErrorAction Stop)
        } catch {
            Add-AgentWarning ("Get-PhysicalDisk(信頼性): {0}" -f $_.Exception.Message)
            return @{ Map = $map }
        }
        $failureCount = 0
        $failedDeviceIds = New-Object System.Collections.ArrayList
        $index = 0
        foreach ($physical in $physicalDisks) {
            try {
                $counter = Get-StorageReliabilityCounter -PhysicalDisk $physical -ErrorAction Stop |
                    Select-Object -First 1
                if ($counter) {
                    $key = $null
                    if ($null -ne $counter.DeviceId -and [string]$counter.DeviceId -ne "") {
                        $key = [string]$counter.DeviceId
                    } elseif ($null -ne $physical.DeviceId) {
                        $key = [string]$physical.DeviceId
                    } else {
                        $key = [string]$index
                    }
                    $temperature = ConvertTo-DoubleOrNull $counter.Temperature
                    if ($null -ne $temperature -and $temperature -le 0) {
                        $temperature = $null
                    }
                    $map[$key] = @{
                        TemperatureC = Get-RoundedOrNull $temperature 0
                        WearPercent  = Get-RoundedOrNull (ConvertTo-DoubleOrNull $counter.Wear) 0
                        PowerOnHours = ConvertTo-LongOrNull $counter.PowerOnHours
                        ReadErrors   = ConvertTo-LongOrNull $counter.ReadErrorsTotal
                        WriteErrors  = ConvertTo-LongOrNull $counter.WriteErrorsTotal
                    }
                }
            } catch {
                $failureCount++
                if ($null -ne $physical.DeviceId) {
                    [void]$failedDeviceIds.Add([string]$physical.DeviceId)
                }
            }
            $index++
        }
        # No warning here: whether this matters depends on smartctl
        # coverage, which only the collector knows. It warns only
        # about disks that have neither reliability data nor SMART
        # attributes (v1.6.0; previously this warned even when the
        # SMART欄 already showed temperature/wear).
        return @{
            Map             = $map
            FailureCount    = $failureCount
            FailedDeviceIds = @($failedDeviceIds.ToArray())
        }
    
}

function Produce-SmartctlPath {
        $found = $null
        $command = Get-Command "smartctl.exe" -ErrorAction SilentlyContinue
        if ($command) { $found = $command.Source }
        if (-not $found) {
            $candidates = @(
                (Join-Path $env:ProgramFiles "smartmontools\bin\smartctl.exe"),
                (Join-Path ${env:ProgramFiles(x86)} "smartmontools\bin\smartctl.exe"),
                (Join-Path $env:ProgramFiles "CrystalDiskInfo\smartctl.exe"),
                (Join-Path ${env:ProgramFiles(x86)} "CrystalDiskInfo\smartctl.exe"),
                (Join-Path $env:ProgramFiles "smartmontools\smartctl.exe")
            )
            foreach ($candidate in $candidates) {
                if ($candidate -and (Test-Path -LiteralPath $candidate)) {
                    $found = $candidate
                    break
                }
            }
        }
        return @{ Path = $found }
    
}

function Produce-DiskSmart {
    param([int[]]$DiskNumbers)
        $map = @{}
        $smartctl = Find-Smartctl
        if (-not $smartctl) {
            try {
                $script:RefreshState.SmartDiagnostics =
                    "smartctlが見つかりません"
            } catch { }
            return @{ Map = $map }
        }
        foreach ($number in $DiskNumbers) {
            # Per-disk failure backoff: a USB enclosure that cannot
            # answer SMART (or hangs until the timeout) is retried at
            # most every 10 minutes, and the last good attributes keep
            # being served meanwhile. This producer runs in a refresh
            # runspace, so even the timeouts never stall collection.
            $state = $null
            if ($script:SmartDiskState.ContainsKey([int]$number)) {
                $state = $script:SmartDiskState[[int]$number]
            }
            if ($state -and $state.NextTryUtc -gt [DateTime]::UtcNow) {
                if ($state.LastGood) { $map[[string]$number] = $state.LastGood }
                continue
            }
            # Device probing (v1.7.0 types, v1.7.1 path forms):
            # USB HDD enclosures often need an explicit bridge type
            # (sat etc.) before SMART answers, even though
            # CrystalDiskInfo reads them fine. v1.7.0 only tried
            # /dev/pdN; on Windows the /dev/sdX form (pd0=sda,
            # pd1=sdb, ...) reaches some bridges that pdN does not,
            # so both forms are probed. Remembered type+path first.
            # Each attempt keeps a hard timeout and a per-disk
            # budget caps the whole probe; failures back off 10min
            # and the last error per attempt is kept in
            # SmartDiagnostics / console instead of vanishing.
            $pdPath = "/dev/pd{0}" -f $number
            $sdPath = $null
            if ($number -ge 0 -and $number -lt 26) {
                $sdPath = "/dev/sd" + [char](97 + $number)
            }
            $attempts = New-Object System.Collections.ArrayList
            if ($state -and $state.DeviceType -ne $null -and
                $state.DevicePath) {
                [void]$attempts.Add(@{
                    Type = [string]$state.DeviceType
                    Path = [string]$state.DevicePath })
            }
            foreach ($combo in @(
                    @("", $pdPath), @("sat", $pdPath),
                    @("sat", $sdPath), @("usbjmicron", $pdPath),
                    @("usbjmicron", $sdPath), @("usbsunplus", $pdPath),
                    @("usbcypress", $pdPath), @("", $sdPath))) {
                if (-not $combo[1]) { continue }
                $seen = $false
                foreach ($existing in @($attempts.ToArray())) {
                    if ($existing.Type -eq $combo[0] -and
                        $existing.Path -eq $combo[1]) { $seen = $true }
                }
                if (-not $seen) {
                    [void]$attempts.Add(@{
                        Type = $combo[0]; Path = $combo[1] })
                }
            }
            $gotAttributes = $false
            $usedDeviceType = $null
            $usedDevicePath = $null
            if ($state) {
                $usedDeviceType = $state.DeviceType
                $usedDevicePath = $state.DevicePath
            }
            $attemptErrors = New-Object System.Collections.ArrayList
            $probeWatch = [System.Diagnostics.Stopwatch]::StartNew()
            foreach ($attempt in $attempts) {
                if ($gotAttributes) { break }
                # Do not start another attempt once 9s of probing
                # has elapsed; worst case per disk is ~11.5s
                # (9s elapsed + one 2.5s attempt), in a refresh
                # worker only.
                if ($probeWatch.ElapsedMilliseconds -gt 9000) {
                    [void]$attemptErrors.Add("試行予算(9秒)超過で打ち切り")
                    break
                }
                $label = "{0} {1}" -f $(if ($attempt.Type) {
                    "-d " + $attempt.Type } else { "(既定)" }),
                    $attempt.Path
                try {
                    $arguments = "-A -j "
                    if ($attempt.Type) {
                        $arguments += "-d $($attempt.Type) "
                    }
                    $arguments += $attempt.Path
                    $capture = Invoke-ProcessCapture -FilePath $smartctl `
                        -Arguments $arguments -TimeoutMs 2500
                    if (-not $capture) {
                        [void]$attemptErrors.Add("$label`: タイムアウト/起動失敗")
                        continue
                    }
                    if ([string]::IsNullOrWhiteSpace($capture.StdOut)) {
                        $errText = ""
                        if ($capture.StdErr) {
                            $errText = (@($capture.StdErr -split "`r?`n") |
                                Where-Object { $_ -and $_.Trim() } |
                                Select-Object -First 1)
                        }
                        [void]$attemptErrors.Add(
                            "$label`: 出力なし(exit $($capture.ExitCode)) $errText")
                        continue
                    }
                    # smartctl exit code is a bitmask; nonzero can
                    # still mean usable JSON, so parse regardless.
                    $parsed = $capture.StdOut |
                        ConvertFrom-Json -ErrorAction Stop
                    $attributes = New-Object System.Collections.ArrayList
                    if ($parsed.ata_smart_attributes -and
                        $parsed.ata_smart_attributes.table) {
                        foreach ($attribute in @($parsed.ata_smart_attributes.table)) {
                            $rawValue = $null
                            if ($attribute.raw) {
                                $rawValue = $attribute.raw.value
                            }
                            [void]$attributes.Add([ordered]@{
                                id    = ConvertTo-IntOrNull $attribute.id
                                name  = ConvertTo-TextOrNull $attribute.name
                                value = ConvertTo-IntOrNull $attribute.value
                                worst = ConvertTo-IntOrNull $attribute.worst
                                raw   = $rawValue
                            })
                        }
                    } elseif ($parsed.nvme_smart_health_information_log) {
                        $log = $parsed.nvme_smart_health_information_log
                        foreach ($property in $log.PSObject.Properties) {
                            if ($property.Value -is [System.Management.Automation.PSCustomObject]) {
                                continue
                            }
                            if ($property.Value -is [System.Array]) {
                                continue
                            }
                            [void]$attributes.Add([ordered]@{
                                id    = [string]$property.Name
                                name  = [string]$property.Name
                                value = $null
                                worst = $null
                                raw   = $property.Value
                            })
                        }
                    }
                    $smartTemp = $null
                    if ($parsed.temperature -and
                        $null -ne $parsed.temperature.current) {
                        $smartTemp = ConvertTo-DoubleOrNull `
                            $parsed.temperature.current
                    }
                    $smartHours = $null
                    if ($parsed.power_on_time -and
                        $null -ne $parsed.power_on_time.hours) {
                        $smartHours = ConvertTo-LongOrNull `
                            $parsed.power_on_time.hours
                    }
                    if ($attributes.Count -gt 0 -or
                        $null -ne $smartTemp) {
                        $entry = [ordered]@{
                            source       = "smartctl"
                            deviceType   = $(if ($attempt.Type) {
                                $attempt.Type } else { $null })
                            devicePath   = $attempt.Path
                            temperatureC = $smartTemp
                            powerOnHours = $smartHours
                            attributes   = @($attributes.ToArray())
                        }
                        $map[[string]$number] = $entry
                        $usedDeviceType = $attempt.Type
                        $usedDevicePath = $attempt.Path
                        $script:SmartDiskState[[int]$number] = @{
                            NextTryUtc = [DateTime]::MinValue
                            Failures   = 0
                            LastGood   = $entry
                            DeviceType = $attempt.Type
                            DevicePath = $attempt.Path
                            LastError  = $null
                        }
                        $gotAttributes = $true
                    } else {
                        $messages = @()
                        if ($parsed.smartctl -and
                            $parsed.smartctl.messages) {
                            foreach ($m in @($parsed.smartctl.messages)) {
                                if ($m.string) { $messages += [string]$m.string }
                            }
                        }
                        $detail = (@($messages) -join "; ")
                        if (-not $detail -and $capture.StdErr) {
                            $detail = (@($capture.StdErr -split "`r?`n") |
                                Where-Object { $_ -and $_.Trim() } |
                                Select-Object -First 1)
                        }
                        [void]$attemptErrors.Add(
                            "$label`: 属性なし(exit $($capture.ExitCode)) $detail")
                    }
                } catch {
                    [void]$attemptErrors.Add(
                        "$label`: $($_.Exception.Message)")
                    continue
                }
            }
            if (-not $gotAttributes) {
                $failures = 1
                $lastGood = $null
                if ($state) {
                    $failures = [int]$state.Failures + 1
                    $lastGood = $state.LastGood
                }
                $errorSummary = (@($attemptErrors.ToArray()) -join " / ")
                $script:SmartDiskState[[int]$number] = @{
                    NextTryUtc = [DateTime]::UtcNow.AddMinutes(10)
                    Failures   = $failures
                    LastGood   = $lastGood
                    DeviceType = $usedDeviceType
                    DevicePath = $usedDevicePath
                    LastError  = $errorSummary
                }
                try {
                    Write-Host ("[smartctl] ディスク{0}のSMARTを取得" +
                        "できませんでした: {1}") -f $number,
                        $errorSummary -ForegroundColor Yellow
                } catch { }
                if ($lastGood) { $map[[string]$number] = $lastGood }
            }
        }
        # Publish a one-line diagnostic summary for /api/health.
        try {
            $diagParts = New-Object System.Collections.ArrayList
            foreach ($key in @($script:SmartDiskState.Keys | Sort-Object)) {
                $st = $script:SmartDiskState[$key]
                if ($st.LastError) {
                    [void]$diagParts.Add(
                        "disk$key`: $($st.LastError)")
                } elseif ($st.DevicePath) {
                    [void]$diagParts.Add(("disk{0}: ok({1} {2})" -f
                        $key, $(if ($st.DeviceType) {
                            "-d " + $st.DeviceType } else { "既定" }),
                        $st.DevicePath))
                }
            }
            $script:RefreshState.SmartDiagnostics =
                (@($diagParts.ToArray()) -join "; ")
        } catch { }
        return @{ Map = $map }
    
}

function Produce-Processes {
        $rows = New-Object System.Collections.ArrayList
        $handles = $null
        try {
            $instances = @(Get-CimInstances -ClassName Win32_PerfFormattedData_PerfProc_Process -Property @("Name","HandleCount","PercentProcessorTime","WorkingSetPrivate","WorkingSet","IDProcess","IODataBytesPersec","ThreadCount","PageFaultsPersec"))
            $logical = $script:LogicalProcessors
            if ($logical -lt 1) { $logical = 1 }
            foreach ($instance in $instances) {
                if ($instance.Name -eq "_Total") {
                    $handles = ConvertTo-LongOrNull $instance.HandleCount
                    continue
                }
                if ($instance.Name -eq "Idle") { continue }
                $cpuPercent = [double]$instance.PercentProcessorTime / $logical
                if ($cpuPercent -gt 100) { $cpuPercent = 100 }
                if ($cpuPercent -lt 0) { $cpuPercent = 0 }
                $memoryBytes = ConvertTo-LongOrNull $instance.WorkingSetPrivate
                if ($null -eq $memoryBytes) {
                    $memoryBytes = ConvertTo-LongOrNull $instance.WorkingSet
                }
                $name = [string]$instance.Name -replace "#\d+$", ""
                [void]$rows.Add(@{
                    Name        = $name
                    Pid         = ConvertTo-IntOrNull $instance.IDProcess
                    CpuPercent  = [Math]::Round($cpuPercent, 1)
                    MemoryBytes = $memoryBytes
                    IoBytesPerSec = ConvertTo-LongOrNull $instance.IODataBytesPersec
                    Threads     = ConvertTo-IntOrNull $instance.ThreadCount
                    Handles     = ConvertTo-IntOrNull $instance.HandleCount
                    PageFaultsPerSec = Get-RoundedOrNull (ConvertTo-DoubleOrNull $instance.PageFaultsPersec) 0
                })
            }
        } catch {
            Add-AgentWarning ("プロセス一覧: {0}" -f $_.Exception.Message)
        }
        $top = New-Object System.Collections.ArrayList
        $sorted = @($rows | Sort-Object `
            @{ Expression = { $_.CpuPercent }; Descending = $true },
            @{ Expression = { $_.MemoryBytes }; Descending = $true } |
            Select-Object -First 8)
        foreach ($row in $sorted) {
            [void]$top.Add([ordered]@{
                name        = $row.Name
                pid         = $row.Pid
                cpuPercent  = $row.CpuPercent
                memoryBytes = $row.MemoryBytes
                ioBytesPerSec = $row.IoBytesPerSec
                threads     = $row.Threads
                handles     = $row.Handles
                pageFaultsPerSec = $row.PageFaultsPerSec
            })
        }
        $topMemory = New-Object System.Collections.ArrayList
        $sortedByMemory = @($rows | Sort-Object `
            @{ Expression = { $_.MemoryBytes }; Descending = $true } |
            Select-Object -First 8)
        foreach ($row in $sortedByMemory) {
            [void]$topMemory.Add([ordered]@{
                name        = $row.Name
                pid         = $row.Pid
                cpuPercent  = $row.CpuPercent
                memoryBytes = $row.MemoryBytes
                ioBytesPerSec = $row.IoBytesPerSec
            })
        }
        return @{
            Processes = @($top.ToArray())
            TopMemoryProcesses = @($topMemory.ToArray())
            Handles   = $handles
        }
    
}

function Produce-Battery {
        $battery = $null
        try {
            $batteries = @(Get-CimInstances -ClassName Win32_Battery -Property @("BatteryStatus","EstimatedChargeRemaining"))
            if ($batteries.Count -gt 0) {
                $first = $batteries[0]
                $statusText = $null
                switch ([int]$first.BatteryStatus) {
                    1 { $statusText = "Discharging" }
                    2 { $statusText = "AC" }
                    3 { $statusText = "FullyCharged" }
                    4 { $statusText = "Low" }
                    5 { $statusText = "Critical" }
                    6 { $statusText = "Charging" }
                    7 { $statusText = "ChargingAndHigh" }
                    8 { $statusText = "ChargingAndLow" }
                    9 { $statusText = "ChargingAndCritical" }
                    10 { $statusText = "Undefined" }
                    11 { $statusText = "PartiallyCharged" }
                    default { $statusText = [string]$first.BatteryStatus }
                }
                $designCapacity = $null
                $fullChargeCapacity = $null
                $cycleCount = $null
                try {
                    $staticData = Get-CimInstances -Namespace "root/wmi" `
                        -ClassName BatteryStaticData |
                        Select-Object -First 1
                    if ($staticData) {
                        $designCapacity = ConvertTo-LongOrNull $staticData.DesignedCapacity
                    }
                } catch { }
                try {
                    $fullData = Get-CimInstances -Namespace "root/wmi" `
                        -ClassName BatteryFullChargedCapacity |
                        Select-Object -First 1
                    if ($fullData) {
                        $fullChargeCapacity = ConvertTo-LongOrNull $fullData.FullChargedCapacity
                    }
                } catch { }
                try {
                    $cycleData = Get-CimInstances -Namespace "root/wmi" `
                        -ClassName BatteryCycleCount |
                        Select-Object -First 1
                    if ($cycleData) {
                        $cycleCount = ConvertTo-LongOrNull $cycleData.CycleCount
                    }
                } catch { }
                $battery = [ordered]@{
                    percent = ConvertTo-IntOrNull $first.EstimatedChargeRemaining
                    status  = $statusText
                    designCapacityMWh     = $designCapacity
                    fullChargeCapacityMWh = $fullChargeCapacity
                    cycleCount            = $cycleCount
                }
            }
        } catch {
            Add-AgentWarning ("バッテリー: {0}" -f $_.Exception.Message)
        }
        return @{ Battery = $battery }
    
}

function Produce-LhmSensors {
        $sensors = $null
        try {
            $request = [System.Net.HttpWebRequest]::Create(
                "http://127.0.0.1:8085/data.json")
            $request.Timeout = 300
            $request.ReadWriteTimeout = 1000
            $request.Method = "GET"
            $response = $request.GetResponse()
            try {
                $reader = New-Object System.IO.StreamReader(
                    $response.GetResponseStream())
                try { $body = $reader.ReadToEnd() }
                finally { $reader.Dispose() }
            } finally {
                $response.Close()
            }
            $parsed = $body | ConvertFrom-Json -ErrorAction Stop
            $items = New-Object System.Collections.ArrayList
            Add-LhmSensorItems -Node $parsed -Hardware $null -Depth 0 -Items $items
            if ($items.Count -gt 0) {
                $sensors = [ordered]@{
                    source = "LibreHardwareMonitor"
                    items  = @($items.ToArray())
                }
            }
        } catch {
            $sensors = $null
        }
        return @{ Sensors = $sensors }
    
}

# ------------------------------------------------------- system / CPU / RAM

function Get-SystemInfo {
    return Get-CachedValue -Key "system" -Seconds 300 -Async -ProducerName "Produce-SystemInfo"
}

function Get-SystemDetails {
    $servicesRunning = $null
    $serviceResult = Get-CachedValue -Key "services-running" -Seconds 60 -Async -ProducerName "Produce-ServicesRunning"
    if ($serviceResult) { $servicesRunning = $serviceResult.Count }

    $usbDeviceCount = $null
    $usbResult = Get-CachedValue -Key "usb-devices" -Seconds 120 -Async -ProducerName "Produce-UsbDevices"
    if ($usbResult) { $usbDeviceCount = $usbResult.Count }

    $eventErrors = $null
    $eventResult = Get-CachedValue -Key "event-errors" -Seconds 120 -Async -ProducerName "Produce-EventErrors"
    if ($eventResult) { $eventErrors = $eventResult.Count }

    $staticResult = Get-CachedValue -Key "system-details-static" -Seconds 300 -Async -ProducerName "Produce-SystemDetailsStatic"

    return @{
        ServicesRunning      = $servicesRunning
        UsbDeviceCount       = $usbDeviceCount
        EventErrorsLastHour  = $eventErrors
        PowerPlan            = $(if ($staticResult) { $staticResult.PowerPlan } else { $null })
        SecureBoot           = $(if ($staticResult) { $staticResult.SecureBoot } else { $null })
        TpmPresent           = $(if ($staticResult) { $staticResult.TpmPresent } else { $null })
        BootMode             = $(if ($staticResult) { $staticResult.BootMode } else { $null })
    }
}

function Get-CpuMetrics {
    param($SystemInfo, $Prefetched)
    $usage = $null
    $userPercent = $null; $privilegedPercent = $null
    $interruptPercent = $null; $dpcPercent = $null
    $perCore = New-Object System.Collections.ArrayList
    try {
        $instances = @(Get-VolatileInstances -Key "cpu" -Prefetched $Prefetched)
        $coreRows = New-Object System.Collections.ArrayList
        foreach ($instance in $instances) {
            if ($instance.Name -eq "_Total") {
                $usage = Limit-Percent $instance.PercentProcessorTime
                $userPercent = Limit-Percent $instance.PercentUserTime
                $privilegedPercent = Limit-Percent $instance.PercentPrivilegedTime
                $interruptPercent = Limit-Percent $instance.PercentInterruptTime
                $dpcPercent = Limit-Percent $instance.PercentDPCTime
            } elseif ($instance.Name -match "^(\d+)(,(\d+))?$") {
                $group = [int]$Matches[1]
                $core = 0
                if ($Matches[3]) { $core = [int]$Matches[3] }
                [void]$coreRows.Add(@{
                    SortKey = $group * 1000 + $core
                    Value   = Limit-Percent $instance.PercentProcessorTime
                })
            }
        }
        foreach ($row in @($coreRows | Sort-Object { $_.SortKey })) {
            if ($null -ne $row.Value) { [void]$perCore.Add([double]$row.Value) }
        }
    } catch {
        Add-AgentWarning ("CPU使用率: {0}" -f $_.Exception.Message)
    }

    $queueLength = $null
    $processCount = $null
    $threadCount = $null
    $contextSwitches = $null
    $systemCalls = $null
    # System counters come from the fast path when fresh;
    # otherwise the 2-second cached CIM producer supplies them.
    if ($script:FastSystemValues -and
        ([DateTime]::UtcNow - $script:FastSystemUtc).TotalSeconds -lt 3) {
        $queueLength = $script:FastSystemValues.QueueLength
        $processCount = $script:FastSystemValues.Processes
        $threadCount = $script:FastSystemValues.Threads
        $contextSwitches = $script:FastSystemValues.ContextSwitches
        $systemCalls = $script:FastSystemValues.SystemCalls
    }
    $systemResult = $null
    if ($null -eq $queueLength -and $null -eq $contextSwitches) {
        $systemResult = Get-CachedValue -Key "perfos-system" -Seconds 2 -Async -ProducerName "Produce-PerfOsSystem"
    }
    if ($systemResult) {
        $queueLength = $systemResult.QueueLength
        $processCount = $systemResult.Processes
        $threadCount = $systemResult.Threads
        $contextSwitches = $systemResult.ContextSwitches
        $systemCalls = $systemResult.SystemCalls
    }

    # Effective clock from Processor Information performance percentage.
    # Cached for 5 seconds: this counter class is comparatively slow and
    # the clock does not need sub-second freshness.
    $clockResult = Get-CachedValue -Key "cpu-clock" -Seconds 5 -Async -ProducerName "Produce-CpuClock" -ProducerArgs @{ MaxClockMHz = $(if ($SystemInfo -and $SystemInfo.MaxClockMHz) { [int]$SystemInfo.MaxClockMHz } else { 0 }) }
    $clockMHz = $null
    if ($clockResult) { $clockMHz = $clockResult.ClockMHz }
    if ($null -eq $clockMHz -and $SystemInfo) {
        $clockMHz = $SystemInfo.CurrentClockMHz
    }

    return @{
        UsagePercent = $usage
        PerCore      = @($perCore.ToArray())
        ClockMHz     = $clockMHz
        QueueLength  = $queueLength
        Processes    = $processCount
        ThreadsCount = $threadCount
        UserPercent        = $userPercent
        PrivilegedPercent  = $privilegedPercent
        InterruptPercent   = $interruptPercent
        DpcPercent         = $dpcPercent
        ContextSwitchesPerSec = $contextSwitches
        SystemCallsPerSec     = $systemCalls
    }
}

function Get-MemoryMetrics {
    param($SystemInfo, $Prefetched)
    $totalBytes = $null
    $freeBytes = $null
    if ($SystemInfo) {
        $totalBytes = ConvertTo-LongOrNull $SystemInfo.TotalMemoryBytes
        $freeBytes = ConvertTo-LongOrNull $SystemInfo.FreeMemoryBytes
    }
    $committedBytes = $null
    $commitLimitBytes = $null
    $cacheBytes = $null
    $availableBytes = $null
    $pageFaultsPerSec = $null; $pagesPerSec = $null
    $poolPagedBytes = $null; $poolNonpagedBytes = $null
    $standbyCacheBytes = $null; $modifiedPageListBytes = $null
    $freeZeroPageListBytes = $null
    try {
        $memory = Get-VolatileInstances -Key "memory" -Prefetched $Prefetched |
            Select-Object -First 1
        if ($null -ne $memory.AvailableBytes) {
            $freeBytes = [long]$memory.AvailableBytes
        }
        $committedBytes = ConvertTo-LongOrNull $memory.CommittedBytes
        $commitLimitBytes = ConvertTo-LongOrNull $memory.CommitLimit
        $cacheBytes = ConvertTo-LongOrNull $memory.CacheBytes
        $availableBytes = ConvertTo-LongOrNull $memory.AvailableBytes
        $pageFaultsPerSec = Get-RoundedOrNull (ConvertTo-DoubleOrNull $memory.PageFaultsPersec) 0
        $pagesPerSec = Get-RoundedOrNull (ConvertTo-DoubleOrNull $memory.PagesPersec) 0
        $poolPagedBytes = ConvertTo-LongOrNull $memory.PoolPagedBytes
        $poolNonpagedBytes = ConvertTo-LongOrNull $memory.PoolNonpagedBytes
        $standbyParts = @(
            (ConvertTo-LongOrNull $memory.StandbyCacheNormalPriorityBytes),
            (ConvertTo-LongOrNull $memory.StandbyCacheReserveBytes),
            (ConvertTo-LongOrNull $memory.StandbyCacheCoreBytes)
        ) | Where-Object { $null -ne $_ }
        if (@($standbyParts).Count -gt 0) {
            $standbyCacheBytes = [long](@($standbyParts) | Measure-Object -Sum).Sum
        }
        $modifiedPageListBytes = ConvertTo-LongOrNull $memory.ModifiedPageListBytes
        $freeZeroPageListBytes = ConvertTo-LongOrNull $memory.FreeAndZeroPageListBytes
    } catch {
        Add-AgentWarning ("メモリカウンター: {0}" -f $_.Exception.Message)
    }

    $usedBytes = $null
    $usagePercent = $null
    if ($null -ne $totalBytes -and $null -ne $freeBytes -and $totalBytes -gt 0) {
        $usedBytes = $totalBytes - $freeBytes
        if ($usedBytes -lt 0) { $usedBytes = 0 }
        $usagePercent = [Math]::Round($usedBytes / $totalBytes * 100.0, 1)
    }

    $pageFileResult = Get-CachedValue -Key "page-files" -Seconds 10 -Async -ProducerName "Produce-PageFiles"
    $pageFiles = @()
    if ($pageFileResult -and $pageFileResult.PageFiles) {
        $pageFiles = @($pageFileResult.PageFiles)
    }

    $dimmResult = Get-CachedValue -Key "memory-dimms" -Seconds 300 -Async -ProducerName "Produce-MemoryDimms"
    $dimms = @()
    if ($dimmResult -and $dimmResult.Dimms) { $dimms = @($dimmResult.Dimms) }

    return [ordered]@{
        totalBytes       = $totalBytes
        usedBytes        = $usedBytes
        freeBytes        = $freeBytes
        usagePercent     = $usagePercent
        committedBytes   = $committedBytes
        commitLimitBytes = $commitLimitBytes
        cacheBytes       = $cacheBytes
        pageFiles        = @($pageFiles)
        availableBytes   = $availableBytes
        pageFaultsPerSec = $pageFaultsPerSec
        pagesPerSec      = $pagesPerSec
        poolPagedBytes   = $poolPagedBytes
        poolNonpagedBytes = $poolNonpagedBytes
        standbyCacheBytes = $standbyCacheBytes
        modifiedPageListBytes = $modifiedPageListBytes
        freeZeroPageListBytes = $freeZeroPageListBytes
        dimms            = @($dimms)
    }
}

# --------------------------------------------------------------------- GPU

function ConvertTo-NvidiaTextOrNull {
    param($Value)
    $text = ConvertTo-TextOrNull $Value
    if ($null -eq $text -or $text -eq "[N/A]" -or $text -eq "N/A") { return $null }
    return $text
}

function ConvertTo-ThrottleReasons {
    param($Value)
    $text = ConvertTo-NvidiaTextOrNull $Value
    if ($null -eq $text) { return $null }
    $bits = 0L
    try {
        if ($text -match "^0x[0-9A-Fa-f]+$") {
            $bits = [Convert]::ToInt64($text.Substring(2), 16)
        } else {
            $bits = [long]$text
        }
    } catch {
        return $text
    }
    if ($bits -eq 0) { return "None" }
    $names = New-Object System.Collections.ArrayList
    if ($bits -band 0x1)   { [void]$names.Add("GPU idle") }
    if ($bits -band 0x2)   { [void]$names.Add("Applications clocks setting") }
    if ($bits -band 0x4)   { [void]$names.Add("SW power cap") }
    if ($bits -band 0x8)   { [void]$names.Add("HW slowdown") }
    if ($bits -band 0x10)  { [void]$names.Add("Sync boost") }
    if ($bits -band 0x20)  { [void]$names.Add("SW thermal slowdown") }
    if ($bits -band 0x40)  { [void]$names.Add("HW thermal slowdown") }
    if ($bits -band 0x80)  { [void]$names.Add("HW power brake slowdown") }
    if ($bits -band 0x100) { [void]$names.Add("Display clock setting") }
    if ($names.Count -eq 0) { return $text }
    return (@($names.ToArray()) -join ", ")
}

function Get-VideoControllers {
    return Get-CachedValue -Key "video-controllers" -Seconds 60 -Async -ProducerName "Produce-VideoControllers"
}

function Get-GpuMetrics {
    return Get-CachedValue -Key "gpu" -Seconds 1 -Async -ProducerName "Produce-Gpu"
}

# ----------------------------------------------------------------- network

function Get-NetworkStatic {
    return Get-CachedValue -Key "network-static" -Seconds 60 -Async -ProducerName "Produce-NetworkStatic"
}

function Get-GatewayLatency {
    param([string]$Gateway)
    if ([string]::IsNullOrWhiteSpace($Gateway)) { return $null }
    $result = Get-CachedValue -Key "gateway-ping" -Seconds 5 -Async -ProducerName "Produce-GatewayPing" -ProducerArgs @{ Gateway = $Gateway }
    if ($result) { return $result.LatencyMs }
    return $null
}

function Get-NetworkMetrics {
    param($Prefetched)
    $static = Get-NetworkStatic
    $formattedByKey = @{}
    $rawByKey = @{}
    try {
        foreach ($instance in @(Get-VolatileInstances -Key "network" -Prefetched $Prefetched)) {
            $formattedByKey[(Get-NormalizedName ([string]$instance.Name))] = $instance
        }
    } catch {
        Add-AgentWarning ("ネットワークカウンター: {0}" -f $_.Exception.Message)
    }
    # Raw rate counters hold cumulative byte totals. Totals do not need
    # sub-second freshness, so they are cached for 5 seconds; the
    # formatted per-second speeds above stay realtime.
    $rawResult = Get-CachedValue -Key "network-raw-totals" -Seconds 5 -Async -ProducerName "Produce-NetworkRawTotals"
    if ($rawResult -and $rawResult.Map) { $rawByKey = $rawResult.Map }

    $adapters = New-Object System.Collections.ArrayList
    $staticAdapters = @()
    if ($static -and $static.Adapters) { $staticAdapters = @($static.Adapters) }

    if ($staticAdapters.Count -gt 0) {
        foreach ($adapter in $staticAdapters) {
            $formatted = $null
            $raw = $null
            foreach ($key in @($adapter.Keys)) {
                if (-not $formatted -and $formattedByKey.ContainsKey($key)) {
                    $formatted = $formattedByKey[$key]
                }
                if (-not $raw -and $rawByKey.ContainsKey($key)) {
                    $raw = $rawByKey[$key]
                }
            }
            [void]$adapters.Add([ordered]@{
                name             = $adapter.Name
                description      = $adapter.Description
                status           = $adapter.Status
                linkSpeedBps     = $adapter.LinkSpeedBps
                recvBytesPerSec  = $(if ($formatted) { ConvertTo-LongOrNull $formatted.BytesReceivedPersec } else { $null })
                sentBytesPerSec  = $(if ($formatted) { ConvertTo-LongOrNull $formatted.BytesSentPersec } else { $null })
                recvTotalBytes   = $(if ($formatted -and $null -ne $formatted.RecvTotalBytes) { $formatted.RecvTotalBytes } elseif ($raw) { $raw.RecvTotal } else { $null })
                sentTotalBytes   = $(if ($formatted -and $null -ne $formatted.SentTotalBytes) { $formatted.SentTotalBytes } elseif ($raw) { $raw.SentTotal } else { $null })
                packetsRecvPerSec = $(if ($formatted) { Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.PacketsReceivedPersec) 0 } else { $null })
                packetsSentPerSec = $(if ($formatted) { Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.PacketsSentPersec) 0 } else { $null })
                errors           = $(if ($formatted) { (ConvertTo-LongOrNull $formatted.PacketsReceivedErrors) + (ConvertTo-LongOrNull $formatted.PacketsOutboundErrors) } else { $null })
                discards         = $(if ($formatted) { (ConvertTo-LongOrNull $formatted.PacketsReceivedDiscarded) + (ConvertTo-LongOrNull $formatted.PacketsOutboundDiscarded) } else { $null })
                ipv4             = $adapter.Ipv4
                macMasked        = $adapter.MacMasked
                dhcpEnabled      = $adapter.DhcpEnabled
            })
        }
    } else {
        foreach ($key in $formattedByKey.Keys) {
            $formatted = $formattedByKey[$key]
            if ($formatted.Name -match "isatap|Teredo|Loopback") { continue }
            $raw = $null
            if ($rawByKey.ContainsKey($key)) { $raw = $rawByKey[$key] }
            $bandwidth = ConvertTo-LongOrNull $formatted.CurrentBandwidth
            if ($null -ne $bandwidth -and $bandwidth -le 0) { $bandwidth = $null }
            [void]$adapters.Add([ordered]@{
                name             = ConvertTo-TextOrNull $formatted.Name
                description      = $null
                status           = $null
                linkSpeedBps     = $bandwidth
                recvBytesPerSec  = ConvertTo-LongOrNull $formatted.BytesReceivedPersec
                sentBytesPerSec  = ConvertTo-LongOrNull $formatted.BytesSentPersec
                recvTotalBytes   = $(if ($null -ne $formatted.RecvTotalBytes) { $formatted.RecvTotalBytes } elseif ($raw) { $raw.RecvTotal } else { $null })
                sentTotalBytes   = $(if ($null -ne $formatted.SentTotalBytes) { $formatted.SentTotalBytes } elseif ($raw) { $raw.SentTotal } else { $null })
                packetsRecvPerSec = Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.PacketsReceivedPersec) 0
                packetsSentPerSec = Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.PacketsSentPersec) 0
                errors           = (ConvertTo-LongOrNull $formatted.PacketsReceivedErrors) + (ConvertTo-LongOrNull $formatted.PacketsOutboundErrors)
                discards         = (ConvertTo-LongOrNull $formatted.PacketsReceivedDiscarded) + (ConvertTo-LongOrNull $formatted.PacketsOutboundDiscarded)
                ipv4             = $null
                macMasked        = $null
                dhcpEnabled      = $null
            })
        }
    }

    $tcpResult = Get-CachedValue -Key "tcp-connections" -Seconds 2 -Async -ProducerName "Produce-TcpConnections"

    $gateway = $null
    if ($static) { $gateway = $static.Gateway }
    return [ordered]@{
        adapters         = @($adapters.ToArray())
        gatewayLatencyMs = Get-GatewayLatency -Gateway $gateway
        tcpEstablished   = $(if ($tcpResult) { $tcpResult.Established } else { $null })
        tcpListening     = $(if ($tcpResult) { $tcpResult.Listening } else { $null })
    }
}

# ------------------------------------------------------------------- disks

function Get-DiskStatic {
    # Static disk identity/capacity. Every source is isolated: if the
    # Storage cmdlets (Get-Disk/Get-Volume/Get-PhysicalDisk) fail or
    # return nothing, Win32_DiskDrive + Win32_LogicalDisk still fill
    # model/capacity/free space, and an empty result is retried after
    # 3 seconds instead of being cached for the full period. (v1.2.0
    # regression: one empty result blanked every disk card for 20s.)
    return Get-CachedValue -Key "disk-static" -Seconds 60 -Async -ProducerName "Produce-DiskStatic" -AlternateMode "EmptyDisks" -AlternateSeconds 3
}

function Get-DiskReliability {
    return Get-CachedValue -Key "disk-reliability" -Seconds 60 -Async -ProducerName "Produce-DiskReliability"
}

function Find-Smartctl {
    $result = Get-CachedValue -Key "smartctl-path" -Seconds 3600 -Async -ProducerName "Produce-SmartctlPath"
    if ($result) { return $result.Path }
    return $null
}

function Get-DiskSmart {
    param([int[]]$DiskNumbers)
    # Optional smartmontools integration. Absence or failure yields an
    # empty map (smart: null per disk) and never adds warnings.
    return Get-CachedValue -Key "disk-smart" -Seconds 60 -Async -ProducerName "Produce-DiskSmart" -ProducerArgs @{ DiskNumbers = @($DiskNumbers) }
}


function Get-StorageCapacityHintGB {
    # Nominal capacity hint (GB) from an internal drive model
    # name, e.g. ST2000DM001 -> 2000, TOSHIBA DT01ACA100 -> 1000,
    # WD10EZEX -> 1000. Returns $null when no confident pattern.
    param([string]$Model)
    if ([string]::IsNullOrEmpty($Model)) { return $null }
    $upper = $Model.ToUpperInvariant()
    if ($upper -match "(\d+(?:\.\d+)?)\s*TB") {
        return [double]$Matches[1] * 1000.0
    }
    if ($upper -match "(\d{3,4})\s*GB") {
        return [double]$Matches[1]
    }
    if ($upper -match "^ST(\d{4})") { return [double]$Matches[1] }
    if ($upper -match "DT\d{2}AC[AE](\d{3})") {
        return [double]$Matches[1] * 10.0
    }
    if ($upper -match "^WD(\d{2})") {
        return [double]$Matches[1] * 100.0
    }
    if ($upper -match "HDS\d{4}(\d{3})") {
        return [double]$Matches[1] * 10.0
    }
    return $null
}

function Apply-LhmDiskTemperatures {
    # Fill temperatureC from LibreHardwareMonitor storage sensors
    # for disks that have none (typically USB HDD enclosures:
    # Windows reliability counters need admin and smartctl may
    # not pass the bridge, but LHM reads the internal drive, e.g.
    # ST2000DM001 / TOSHIBA DT01ACA100, while the disk card model
    # is the enclosure name I-O DATA HDCL-UT / BUFFALO HD-LXU3).
    # Assignment is deliberately conservative, in phases, and
    # only ever unique matches are applied:
    #   1. model-name containment (internal model == card model)
    #   2. sensor Total Space vs disk size (within 10%)
    #   3. sensor Used Space % vs disk usedPercent (within 1pt)
    #   4. capacity hint parsed from the sensor model name
    #      (within 12% of disk size)
    #   5. elimination: one sensor and one disk left, or equal
    #      counts with capacity hints ordering exactly like the
    #      remaining disk sizes
    # Anything ambiguous is left unassigned.
    param($Disks, $Sensors)
    if (-not $Sensors -or -not $Sensors.items) { return }
    $groups = @{}
    foreach ($item in @($Sensors.items)) {
        $hardware = [string]$item.hardware
        if ([string]::IsNullOrEmpty($hardware)) { continue }
        if (-not $groups.ContainsKey($hardware)) {
            $groups[$hardware] = @{
                Hardware = $hardware
                TempC    = $null
                UsedPct  = $null
                TotalGB  = $null
            }
        }
        $group = $groups[$hardware]
        if ($item.type -eq "Temperature" -and
            $item.name -match "Temperature|温度" -and
            $null -ne $item.value) {
            $v = [double]$item.value
            if ($v -gt 0 -and $v -lt 90) { $group.TempC = $v }
        }
        if ($item.name -match "Used Space|使用率|使用領域" -and
            $null -ne $item.value -and $item.unit -eq "%") {
            $group.UsedPct = [double]$item.value
        }
        if ($item.name -match "Total Space|総容量" -and
            $null -ne $item.value) {
            $group.TotalGB = [double]$item.value
        }
    }
    $candidates = New-Object System.Collections.ArrayList
    foreach ($group in @($groups.Values)) {
        if ($null -eq $group.TempC) { continue }
        if ($group.Hardware -match
            "CPU|Intel|AMD|NVIDIA|GeForce|Radeon|GPU|Motherboard|マザーボード") {
            continue
        }
        [void]$candidates.Add($group)
    }
    if ($candidates.Count -eq 0) { return }
    $remainingDisks = New-Object System.Collections.ArrayList
    foreach ($disk in @($Disks)) {
        if ($null -eq $disk.temperatureC) {
            [void]$remainingDisks.Add($disk)
        }
    }
    # Phase 1 runs against all disks (a matched SSD sensor must
    # not be elimination-assigned to a USB HDD later), but only
    # fills disks still missing a temperature.
    $usedSensors = @{}
    foreach ($disk in @($Disks)) {
        $diskKey = Get-NormalizedName ([string]$disk.model)
        if (-not $diskKey) { continue }
        foreach ($group in @($candidates.ToArray())) {
            if ($usedSensors.ContainsKey($group.Hardware)) { continue }
            $sensorKey = Get-NormalizedName $group.Hardware
            if ($sensorKey -and
                ($diskKey.Contains($sensorKey) -or
                 $sensorKey.Contains($diskKey))) {
                $usedSensors[$group.Hardware] = $true
                if ($null -eq $disk.temperatureC) {
                    $disk.temperatureC = [Math]::Round($group.TempC, 0)
                    $disk.temperatureSource = "LibreHardwareMonitor"
                }
                break
            }
        }
    }
    $remainingSensors = New-Object System.Collections.ArrayList
    foreach ($group in @($candidates.ToArray())) {
        if (-not $usedSensors.ContainsKey($group.Hardware)) {
            [void]$remainingSensors.Add($group)
        }
    }
    $stillDisks = New-Object System.Collections.ArrayList
    foreach ($disk in @($remainingDisks.ToArray())) {
        if ($null -eq $disk.temperatureC) {
            [void]$stillDisks.Add($disk)
        }
    }
    $remainingDisks = $stillDisks
    # Phases 2-4: unique numeric matches.
    foreach ($phase in @("total", "used", "hint")) {
        $assignedSensors = @{}
        $assignedDisks = @{}
        foreach ($group in @($remainingSensors.ToArray())) {
            $matches = New-Object System.Collections.ArrayList
            foreach ($disk in @($remainingDisks.ToArray())) {
                $sizeGB = $null
                if ($disk.sizeBytes) {
                    $sizeGB = [double]$disk.sizeBytes / 1e9
                }
                $hit = $false
                if ($phase -eq "total" -and $group.TotalGB -and $sizeGB) {
                    $ratio = $group.TotalGB / $sizeGB
                    if ($ratio -ge 0.9 -and $ratio -le 1.1) {
                        $hit = $true
                    }
                }
                if ($phase -eq "used" -and
                    $null -ne $group.UsedPct -and
                    $null -ne $disk.usedPercent) {
                    if ([Math]::Abs($group.UsedPct -
                            [double]$disk.usedPercent) -le 1.0) {
                        $hit = $true
                    }
                }
                if ($phase -eq "hint" -and $sizeGB) {
                    $hint = Get-StorageCapacityHintGB $group.Hardware
                    if ($hint) {
                        $ratio = $hint / $sizeGB
                        if ($ratio -ge 0.88 -and $ratio -le 1.12) {
                            $hit = $true
                        }
                    }
                }
                if ($hit) { [void]$matches.Add($disk) }
            }
            if ($matches.Count -eq 1) {
                $disk = $matches[0]
                # The disk must also match only this sensor.
                $rivals = 0
                foreach ($other in @($remainingSensors.ToArray())) {
                    if ($other.Hardware -eq $group.Hardware) { continue }
                    $sizeGB = [double]$disk.sizeBytes / 1e9
                    if ($phase -eq "total" -and $other.TotalGB -and
                        ($other.TotalGB / $sizeGB) -ge 0.9 -and
                        ($other.TotalGB / $sizeGB) -le 1.1) {
                        $rivals++
                    }
                    if ($phase -eq "used" -and
                        $null -ne $other.UsedPct -and
                        $null -ne $disk.usedPercent -and
                        [Math]::Abs($other.UsedPct -
                            [double]$disk.usedPercent) -le 1.0) {
                        $rivals++
                    }
                    if ($phase -eq "hint" -and $disk.sizeBytes) {
                        $hint = Get-StorageCapacityHintGB $other.Hardware
                        if ($hint -and
                            ($hint / $sizeGB) -ge 0.88 -and
                            ($hint / $sizeGB) -le 1.12) {
                            $rivals++
                        }
                    }
                }
                if ($rivals -eq 0) {
                    $disk.temperatureC = [Math]::Round($group.TempC, 0)
                    $disk.temperatureSource = "LibreHardwareMonitor"
                    $assignedSensors[$group.Hardware] = $true
                    $assignedDisks[[string]$disk.diskNumber] = $true
                }
            }
        }
        if ($assignedSensors.Count -gt 0) {
            $nextSensors = New-Object System.Collections.ArrayList
            foreach ($group in @($remainingSensors.ToArray())) {
                if (-not $assignedSensors.ContainsKey($group.Hardware)) {
                    [void]$nextSensors.Add($group)
                }
            }
            $remainingSensors = $nextSensors
            $nextDisks = New-Object System.Collections.ArrayList
            foreach ($disk in @($remainingDisks.ToArray())) {
                if (-not $assignedDisks.ContainsKey(
                        [string]$disk.diskNumber)) {
                    [void]$nextDisks.Add($disk)
                }
            }
            $remainingDisks = $nextDisks
        }
    }
    # Phase 5: elimination.
    if ($remainingSensors.Count -eq 1 -and
        $remainingDisks.Count -eq 1) {
        $disk = $remainingDisks[0]
        $disk.temperatureC =
            [Math]::Round($remainingSensors[0].TempC, 0)
        $disk.temperatureSource = "LibreHardwareMonitor"
        return
    }
    if ($remainingSensors.Count -gt 1 -and
        $remainingSensors.Count -eq $remainingDisks.Count) {
        $sensorHints = @($remainingSensors.ToArray() |
            ForEach-Object {
                @{ Group = $_
                   Hint = Get-StorageCapacityHintGB $_.Hardware } })
        $allHinted = $true
        foreach ($entry in $sensorHints) {
            if (-not $entry.Hint) { $allHinted = $false }
        }
        $diskSizes = @($remainingDisks.ToArray() | ForEach-Object {
            @{ Disk = $_
               SizeGB = $(if ($_.sizeBytes) {
                   [double]$_.sizeBytes / 1e9 } else { $null }) } })
        foreach ($entry in $diskSizes) {
            if (-not $entry.SizeGB) { $allHinted = $false }
        }
        if ($allHinted) {
            $sortedSensors = @($sensorHints |
                Sort-Object { $_.Hint })
            $sortedDisks = @($diskSizes |
                Sort-Object { $_.SizeGB })
            $rankOk = $true
            for ($i = 0; $i -lt $sortedSensors.Count; $i++) {
                $ratio = $sortedSensors[$i].Hint /
                    $sortedDisks[$i].SizeGB
                if ($ratio -lt 0.8 -or $ratio -gt 1.25) {
                    $rankOk = $false
                }
                if ($i -gt 0 -and
                    $sortedSensors[$i].Hint -eq
                        $sortedSensors[$i - 1].Hint) {
                    $rankOk = $false
                }
            }
            if ($rankOk) {
                for ($i = 0; $i -lt $sortedSensors.Count; $i++) {
                    $disk = $sortedDisks[$i].Disk
                    $disk.temperatureC = [Math]::Round(
                        $sortedSensors[$i].Group.TempC, 0)
                    $disk.temperatureSource = "LibreHardwareMonitor"
                }
            }
        }
    }
}

function Get-DiskMetrics {
    param($Prefetched, $Sensors)
    $static = Get-DiskStatic
    $reliability = Get-DiskReliability
    $reliabilityMap = @{}
    if ($reliability -and $reliability.Map) { $reliabilityMap = $reliability.Map }

    $formattedByNumber = @{}
    $instanceByNumber = @{}
    try {
        foreach ($instance in @(Get-VolatileInstances -Key "diskFormatted" -Prefetched $Prefetched)) {
            if ($instance.Name -eq "_Total") { continue }
            if ($instance.Name -match "^(\d+)\s*(.*)$") {
                $number = [int]$Matches[1]
                $formattedByNumber[$number] = $instance
                $instanceByNumber[$number] = [string]$instance.Name
            }
        }
    } catch {
        Add-AgentWarning ("ディスクカウンター: {0}" -f $_.Exception.Message)
    }

    # Latency from raw average-timer counter deltas (per instance).
    $latencyByNumber = @{}
    try {
        foreach ($raw in @(Get-VolatileInstances -Key "diskRaw" -Prefetched $Prefetched)) {
            if ($raw.Name -eq "_Total") { continue }
            if ($raw.Name -notmatch "^(\d+)\s*(.*)$") { continue }
            $number = [int]$Matches[1]
            $instanceName = [string]$raw.Name
            $readLatencyMs = $null
            $writeLatencyMs = $null
            if ($script:PrevDiskRaw.ContainsKey($instanceName) -and
                [double]$raw.Frequency_PerfTime -gt 0) {
                $prev = $script:PrevDiskRaw[$instanceName]
                $frequency = [double]$raw.Frequency_PerfTime
                $readBaseDelta = [double]$raw.AvgDisksecPerRead_Base - [double]$prev.ReadBase
                if ($readBaseDelta -gt 0) {
                    $readLatencyMs = [Math]::Round(
                        (([double]$raw.AvgDisksecPerRead - [double]$prev.ReadTime) / $frequency) /
                        $readBaseDelta * 1000.0, 2)
                }
                $writeBaseDelta = [double]$raw.AvgDisksecPerWrite_Base - [double]$prev.WriteBase
                if ($writeBaseDelta -gt 0) {
                    $writeLatencyMs = [Math]::Round(
                        (([double]$raw.AvgDisksecPerWrite - [double]$prev.WriteTime) / $frequency) /
                        $writeBaseDelta * 1000.0, 2)
                }
            }
            $script:PrevDiskRaw[$instanceName] = @{
                ReadTime  = [double]$raw.AvgDisksecPerRead
                ReadBase  = [double]$raw.AvgDisksecPerRead_Base
                WriteTime = [double]$raw.AvgDisksecPerWrite
                WriteBase = [double]$raw.AvgDisksecPerWrite_Base
            }
            $latencyByNumber[$number] = @{
                ReadMs  = $readLatencyMs
                WriteMs = $writeLatencyMs
            }
        }
    } catch {
        Add-AgentWarning ("ディスクレイテンシ: {0}" -f $_.Exception.Message)
    }

    # Fast-path rows carry latency directly (Avg. Disk sec/Read
    # NextValue); it wins over the raw-delta computation, which
    # only runs on the CIM fallback path.
    foreach ($number in @($formattedByNumber.Keys)) {
        $formattedRow = $formattedByNumber[$number]
        if ($null -ne $formattedRow.ReadLatencyMs -or
            $null -ne $formattedRow.WriteLatencyMs) {
            $latencyByNumber[[int]$number] = @{
                ReadMs  = $formattedRow.ReadLatencyMs
                WriteMs = $formattedRow.WriteLatencyMs
            }
        }
    }

    $staticDisks = @()
    if ($static -and $static.Disks) { $staticDisks = @($static.Disks) }
    $logicalFallback = @{}
    if ($static -and $static.LogicalByLetter) {
        $logicalFallback = $static.LogicalByLetter
    }
    $driveFallback = @{}
    if ($static -and $static.DriveByIndex) {
        $driveFallback = $static.DriveByIndex
    }
    # Union of static entries and performance-counter instances: a disk
    # missing from the static list (or vice versa) still gets a card,
    # supplemented below from the Win32 fallback maps.
    $staticNumbers = @{}
    foreach ($disk in $staticDisks) { $staticNumbers[[int]$disk.Number] = $true }
    $mergedDisks = New-Object System.Collections.ArrayList
    foreach ($disk in $staticDisks) { [void]$mergedDisks.Add($disk) }
    foreach ($number in @($formattedByNumber.Keys | Sort-Object)) {
        if ($staticNumbers.ContainsKey([int]$number)) { continue }
        [void]$mergedDisks.Add(@{
            Number = [int]$number
            Letters = @()
            Label = $null
            Filesystem = $null
            SizeBytes = $null
            FreeBytes = $null
            Model = $null
            MediaType = $null
            BusType = $null
            Health = $null
            OperationalStatus = $null
            Firmware = $null
            SerialMasked = $null
            PartitionStyle = $null
            SpindleRpm = $null
            LogicalSectorSize = $null
            PhysicalSectorSize = $null
            AllocatedSizeBytes = $null
            InterfaceType = $null
        })
    }
    $staticDisks = @($mergedDisks.ToArray() |
        Sort-Object { [int]$_.Number })
    $smartMap = @{}
    if ($staticDisks.Count -gt 0) {
        $numbers = @($staticDisks | ForEach-Object { [int]$_.Number })
        $smartResult = Get-DiskSmart -DiskNumbers $numbers
        if ($smartResult -and $smartResult.Map) { $smartMap = $smartResult.Map }
    }

    $disks = New-Object System.Collections.ArrayList
    foreach ($disk in $staticDisks) {
        $number = [int]$disk.Number
        $formatted = $null
        if ($formattedByNumber.ContainsKey($number)) {
            $formatted = $formattedByNumber[$number]
        }
        $instanceName = $null
        if ($instanceByNumber.ContainsKey($number)) {
            $instanceName = $instanceByNumber[$number]
        }
        $latency = $null
        if ($latencyByNumber.ContainsKey($number)) {
            $latency = $latencyByNumber[$number]
        }
        $reliabilityInfo = $null
        if ($reliabilityMap.ContainsKey([string]$number)) {
            $reliabilityInfo = $reliabilityMap[[string]$number]
        }

        # Supplement gaps from the counter instance name ("3 E:") and
        # the Win32 fallback maps. Works on a clone so the cached
        # static entry is never mutated. This is what keeps a disk
        # whose Get-Partition/Get-Volume mapping failed (E: blank
        # card) showing letter/model/capacity/free/health.
        $disk = $disk.Clone()
        $letterList = New-Object System.Collections.ArrayList
        foreach ($letter in @($disk.Letters)) {
            $upper = ([string]$letter).TrimEnd(":").ToUpperInvariant()
            if ($upper -match "^[A-Z]$" -and -not $letterList.Contains($upper)) {
                [void]$letterList.Add($upper)
            }
        }
        if ($instanceName) {
            foreach ($token in @($instanceName -split "\s+")) {
                if ($token -match "^([A-Za-z]):$") {
                    $upper = $Matches[1].ToUpperInvariant()
                    if (-not $letterList.Contains($upper)) {
                        [void]$letterList.Add($upper)
                    }
                }
            }
        }
        $disk.Letters = @($letterList.ToArray())
        if ($null -eq $disk.SizeBytes -or $null -eq $disk.FreeBytes -or
            -not $disk.Label -or -not $disk.Filesystem) {
            $fallbackSize = $null
            $fallbackFree = $null
            $fallbackLabels = New-Object System.Collections.ArrayList
            $fallbackFilesystems = New-Object System.Collections.ArrayList
            foreach ($letter in $letterList) {
                if (-not $logicalFallback.ContainsKey($letter)) { continue }
                $logical = $logicalFallback[$letter]
                if ($null -ne $logical.SizeBytes) {
                    if ($null -eq $fallbackSize) { $fallbackSize = [long]0 }
                    $fallbackSize += [long]$logical.SizeBytes
                }
                if ($null -ne $logical.FreeBytes) {
                    if ($null -eq $fallbackFree) { $fallbackFree = [long]0 }
                    $fallbackFree += [long]$logical.FreeBytes
                }
                if ($logical.Label -and
                    -not $fallbackLabels.Contains($logical.Label)) {
                    [void]$fallbackLabels.Add($logical.Label)
                }
                if ($logical.Filesystem -and
                    -not $fallbackFilesystems.Contains($logical.Filesystem)) {
                    [void]$fallbackFilesystems.Add($logical.Filesystem)
                }
            }
            if ($null -eq $disk.SizeBytes) { $disk.SizeBytes = $fallbackSize }
            if ($null -eq $disk.FreeBytes) { $disk.FreeBytes = $fallbackFree }
            if (-not $disk.Label -and $fallbackLabels.Count -gt 0) {
                $disk.Label = @($fallbackLabels.ToArray()) -join " / "
            }
            if (-not $disk.Filesystem -and $fallbackFilesystems.Count -gt 0) {
                $disk.Filesystem = @($fallbackFilesystems.ToArray()) -join " / "
            }
        }
        if ($driveFallback.ContainsKey($number)) {
            $driveInfo = $driveFallback[$number]
            if (-not $disk.Model) { $disk.Model = $driveInfo.Model }
            if (-not $disk.MediaType) { $disk.MediaType = $driveInfo.MediaType }
            if (-not $disk.BusType) { $disk.BusType = $driveInfo.BusType }
            if (-not $disk.Health) { $disk.Health = $driveInfo.Health }
            if (-not $disk.OperationalStatus) {
                $disk.OperationalStatus = $driveInfo.OperationalStatus
            }
            if (-not $disk.Firmware) { $disk.Firmware = $driveInfo.Firmware }
            if (-not $disk.SerialMasked) {
                $disk.SerialMasked = $driveInfo.SerialMasked
            }
            if (-not $disk.InterfaceType) {
                $disk.InterfaceType = $driveInfo.InterfaceType
            }
            if ($null -eq $disk.SizeBytes) {
                $disk.SizeBytes = $driveInfo.SizeBytes
            }
        }

        $usedPercent = $null
        if ($null -ne $disk.SizeBytes -and $null -ne $disk.FreeBytes -and
            [long]$disk.SizeBytes -gt 0) {
            $usedPercent = [Math]::Round(
                ([long]$disk.SizeBytes - [long]$disk.FreeBytes) /
                [long]$disk.SizeBytes * 100.0, 1)
        }

        [void]$disks.Add([ordered]@{
            instance          = $instanceName
            letters           = @($disk.Letters)
            label             = $disk.Label
            filesystem        = $disk.Filesystem
            sizeBytes         = ConvertTo-LongOrNull $disk.SizeBytes
            freeBytes         = ConvertTo-LongOrNull $disk.FreeBytes
            usedPercent       = $usedPercent
            activePercent     = $(if ($formatted) { Limit-Percent $formatted.PercentDiskTime } else { $null })
            readBytesPerSec   = $(if ($formatted) { ConvertTo-LongOrNull $formatted.DiskReadBytesPersec } else { $null })
            writeBytesPerSec  = $(if ($formatted) { ConvertTo-LongOrNull $formatted.DiskWriteBytesPersec } else { $null })
            readIops          = $(if ($formatted) { Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.DiskReadsPersec) 1 } else { $null })
            writeIops         = $(if ($formatted) { Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.DiskWritesPersec) 1 } else { $null })
            queueLength       = $(if ($formatted) { ConvertTo-IntOrNull $formatted.CurrentDiskQueueLength } else { $null })
            readLatencyMs     = $(if ($latency) { $latency.ReadMs } else { $null })
            writeLatencyMs    = $(if ($latency) { $latency.WriteMs } else { $null })
            avgTransferBytes  = $(if ($formatted) { ConvertTo-LongOrNull $formatted.AvgDiskBytesPerTransfer } else { $null })
            model             = $disk.Model
            mediaType         = $disk.MediaType
            busType           = $disk.BusType
            health            = $disk.Health
            operationalStatus = $disk.OperationalStatus
            temperatureC      = $(if ($reliabilityInfo -and $null -ne $reliabilityInfo.TemperatureC) { $reliabilityInfo.TemperatureC } elseif ($smartMap.ContainsKey([string]$number) -and $null -ne $smartMap[[string]$number].temperatureC) { [Math]::Round([double]$smartMap[[string]$number].temperatureC, 0) } else { $null })
            temperatureSource = $(if ($reliabilityInfo -and $null -ne $reliabilityInfo.TemperatureC) { "StorageReliabilityCounter" } elseif ($smartMap.ContainsKey([string]$number) -and $null -ne $smartMap[[string]$number].temperatureC) { "smartctl" } else { $null })
            wearPercent       = $(if ($reliabilityInfo) { $reliabilityInfo.WearPercent } else { $null })
            powerOnHours      = $(if ($reliabilityInfo -and $null -ne $reliabilityInfo.PowerOnHours) { $reliabilityInfo.PowerOnHours } elseif ($smartMap.ContainsKey([string]$number)) { $smartMap[[string]$number].powerOnHours } else { $null })
            readErrors        = $(if ($reliabilityInfo) { $reliabilityInfo.ReadErrors } else { $null })
            writeErrors       = $(if ($reliabilityInfo) { $reliabilityInfo.WriteErrors } else { $null })
            firmware          = $disk.Firmware
            serialMasked      = $disk.SerialMasked
            readQueue         = $(if ($formatted) { Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.AvgDiskReadQueueLength) 2 } else { $null })
            writeQueue        = $(if ($formatted) { Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.AvgDiskWriteQueueLength) 2 } else { $null })
            splitIoPerSec     = $(if ($formatted) { Get-RoundedOrNull (ConvertTo-DoubleOrNull $formatted.SplitIOPerSec) 1 } else { $null })
            idlePercent       = $(if ($formatted) { Limit-Percent $formatted.PercentIdleTime } else { $null })
            partitionStyle    = $disk.PartitionStyle
            diskNumber        = $number
            spindleRpm        = $disk.SpindleRpm
            logicalSectorSize = $disk.LogicalSectorSize
            physicalSectorSize = $disk.PhysicalSectorSize
            allocatedSizeBytes = $disk.AllocatedSizeBytes
            interfaceType     = $disk.InterfaceType
            smart             = $(if ($smartMap.ContainsKey([string]$number)) { $smartMap[[string]$number] } else { $null })
        })
    }
    # LibreHardwareMonitor storage temperatures fill the gaps
    # (USB HDD enclosures) before deciding what to warn about.
    try {
        Apply-LhmDiskTemperatures -Disks @($disks.ToArray()) `
            -Sensors $Sensors
    } catch {
        Add-AgentWarning ("センサー温度の割り当て: {0}" -f
            $_.Exception.Message)
    }
    if ($reliability -and $reliability.FailureCount -gt 0) {
        $noTemp = New-Object System.Collections.ArrayList
        $tempOnly = New-Object System.Collections.ArrayList
        foreach ($built in $disks) {
            if ($built.smart -and
                @($built.smart.attributes).Count -gt 0) { continue }
            $hasWear = ($null -ne $built.wearPercent -or
                $null -ne $built.powerOnHours)
            if ($hasWear) { continue }
            $label = $null
            if (@($built.letters).Count -gt 0) {
                $label = (@($built.letters) -join "/") + ":"
            } else {
                $label = "ディスク" + $built.diskNumber
            }
            if ($null -ne $built.temperatureC) {
                [void]$tempOnly.Add($label)
            } else {
                [void]$noTemp.Add($label)
            }
        }
        if ($noTemp.Count -gt 0) {
            Add-AgentWarning (("温度・消耗度を取得できないディスクがあります（{0}）。" +
                "StorageReliabilityCounterは管理者権限が必要な場合があり、" +
                "smartctlでも取得できませんでした。") -f
                (@($noTemp.ToArray()) -join "、"))
        }
        if ($tempOnly.Count -gt 0) {
            Add-AgentWarning (("消耗度を取得できないディスクがあります（{0}）。" +
                "温度は取得できています。") -f
                (@($tempOnly.ToArray()) -join "、"))
        }
    }
    return @($disks.ToArray())
}

# ------------------------------------------------------- processes / battery

function Get-ProcessMetrics {
    return Get-CachedValue -Key "processes" -Seconds 2 -Async -ProducerName "Produce-Processes"
}

function Get-BatteryMetrics {
    $result = Get-CachedValue -Key "battery" -Seconds 30 -Async -ProducerName "Produce-Battery"
    if ($result) { return $result.Battery }
    return $null
}

# ----------------------------------------------------------------- sensors

function Add-LhmSensorItems {
    param($Node, [string]$Hardware, [int]$Depth, $Items)
    if ($null -eq $Node -or $Items.Count -ge 300) { return }
    $currentHardware = $Hardware
    if ($Depth -eq 2 -and $Node.Text) { $currentHardware = [string]$Node.Text }
    $isSensor = $false
    if ($Node.Type -and $null -ne $Node.Value -and
        ([string]$Node.Value).Trim() -ne "") {
        $isSensor = $true
    }
    if ($isSensor) {
        $valueText = ([string]$Node.Value).Trim()
        $value = $null
        if ($valueText -match "-?\d+([.,]\d+)?") {
            $numberText = $Matches[0] -replace ",", "."
            $value = ConvertTo-DoubleOrNull $numberText
        }
        $unit = $null
        switch ([string]$Node.Type) {
            "Temperature" { $unit = "°C" }
            "Fan"         { $unit = "RPM" }
            "Voltage"     { $unit = "V" }
            "Power"       { $unit = "W" }
            "Load"        { $unit = "%" }
            "Clock"       { $unit = "MHz" }
            "Current"     { $unit = "A" }
            "Level"       { $unit = "%" }
            "Control"     { $unit = "%" }
            "Data"        { $unit = "GB" }
            "SmallData"   { $unit = "MB" }
            "Throughput"  { $unit = "B/s" }
            "Energy"      { $unit = "Wh" }
            "Noise"       { $unit = "dBA" }
            "Humidity"    { $unit = "%" }
            "Flow"        { $unit = "L/h" }
            "Factor"      { $unit = "" }
            default       { $unit = $null }
        }
        [void]$Items.Add([ordered]@{
            hardware = $currentHardware
            name     = ConvertTo-TextOrNull $Node.Text
            type     = ConvertTo-TextOrNull $Node.Type
            value    = $value
            unit     = $unit
        })
        return
    }
    if ($Node.Children) {
        foreach ($child in @($Node.Children)) {
            Add-LhmSensorItems -Node $child -Hardware $currentHardware `
                -Depth ($Depth + 1) -Items $Items
        }
    }
}

function Get-SensorMetrics {
    # Optional LibreHardwareMonitor integration (its built-in web server).
    # Unreachable means sensors: null and no warning.
    $result = Get-CachedValue -Key "lhm-sensors" -Seconds 2 -Async -ProducerName "Produce-LhmSensors" -AlternateMode "NoSensors" -AlternateSeconds 10
    if ($result) { return $result.Sensors }
    return $null
}

# ------------------------------------------------------------------ collect

function Get-MetricsJson {
    # Runs only in the background collector (or as a synchronous fallback
    # when no script path is available). The HTTP handler never calls this
    # in normal operation, so a slow collection cannot block a response.
    $now = Get-Date
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $sectionWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $breakdown = [ordered]@{
        cpuMs = 0; memoryMs = 0; gpuMs = 0; networkMs = 0
        diskMs = 0; processMs = 0; systemMs = 0; sensorsMs = 0; otherMs = 0
    }
    $script:Warnings = New-Object System.Collections.ArrayList

    $systemInfo = Get-SystemInfo
    if ($systemInfo -and $systemInfo.CpuThreads) {
        $script:LogicalProcessors = [int]$systemInfo.CpuThreads
    }
    $breakdown.systemMs += [long]$sectionWatch.ElapsedMilliseconds; $sectionWatch.Restart()
    # Volatile counters via the PerformanceCounter fast path
    # (v1.7.0), per-section CIM fallback. Breakdown entries are
    # each section's own fetch+merge time. collectionMode
    # (fast/mixed/serial) and agent.fastPath say which path
    # produced this snapshot.
    $prefetched = Invoke-VolatileFetch
    $collectionMode = $script:LastCollectionMode
    $script:SharedState.CollectionMode = $collectionMode
    $jobMs = @{}
    if ($prefetched) {
        foreach ($key in $prefetched.Keys) {
            $jobMs[$key] = [long]$prefetched[$key].DurationMs
        }
    }
    $sectionWatch.Restart()
    $cpu = Get-CpuMetrics -SystemInfo $systemInfo -Prefetched $prefetched
    $breakdown.cpuMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["cpu"]; $sectionWatch.Restart()
    $memory = Get-MemoryMetrics -SystemInfo $systemInfo -Prefetched $prefetched
    $breakdown.memoryMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["memory"]; $sectionWatch.Restart()
    $gpuResult = Get-GpuMetrics
    $breakdown.gpuMs = [long]$sectionWatch.ElapsedMilliseconds; $sectionWatch.Restart()
    $gpus = @()
    if ($gpuResult -and $gpuResult.Gpus) { $gpus = @($gpuResult.Gpus) }
    $network = Get-NetworkMetrics -Prefetched $prefetched
    $breakdown.networkMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["network"]; $sectionWatch.Restart()
    $sensors = Get-SensorMetrics
    $breakdown.sensorsMs = [long]$sectionWatch.ElapsedMilliseconds; $sectionWatch.Restart()
    $disks = @(Get-DiskMetrics -Prefetched $prefetched -Sensors $sensors)
    $breakdown.diskMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["diskFormatted"] + [long]$jobMs["diskRaw"]
    $sectionWatch.Restart()
    $processResult = Get-ProcessMetrics
    $breakdown.processMs = [long]$sectionWatch.ElapsedMilliseconds; $sectionWatch.Restart()
    $processes = @()
    $topMemoryProcesses = @()
    $handles = $null
    if ($processResult) {
        if ($processResult.Processes) { $processes = @($processResult.Processes) }
        if ($processResult.TopMemoryProcesses) {
            $topMemoryProcesses = @($processResult.TopMemoryProcesses)
        }
        $handles = $processResult.Handles
    }
    $battery = Get-BatteryMetrics
    $systemDetails = Get-SystemDetails
    $breakdown.systemMs += [long]$sectionWatch.ElapsedMilliseconds; $sectionWatch.Restart()
    $displays = @()
    if ($systemInfo -and $systemInfo.Displays) {
        $displays = @($systemInfo.Displays)
    }

    $uptimeSec = $null
    if ($systemInfo -and $systemInfo.BootTime) {
        $uptimeSec = [long][Math]::Max(0, ($now - $systemInfo.BootTime).TotalSeconds)
    }

    $stopwatch.Stop()
    $sectionTotal = $breakdown.cpuMs + $breakdown.memoryMs +
        $breakdown.gpuMs + $breakdown.networkMs + $breakdown.diskMs +
        $breakdown.processMs + $breakdown.systemMs +
        $breakdown.sensorsMs
    $breakdown.otherMs = [long][Math]::Max(0,
        $stopwatch.ElapsedMilliseconds - $sectionTotal)

    $metrics = [ordered]@{
        schema    = 1
        timestamp = $now.ToString("o")
        hostname  = $env:COMPUTERNAME
        uptimeSec = $uptimeSec
        os        = [ordered]@{
            caption      = $(if ($systemInfo) { $systemInfo.OsCaption } else { $null })
            version      = $(if ($systemInfo) { $systemInfo.OsVersion } else { $null })
            build        = $(if ($systemInfo) { $systemInfo.OsBuild } else { $null })
            architecture = $(if ($systemInfo) { $systemInfo.Architecture } else { $null })
        }
        cpu       = [ordered]@{
            name         = $(if ($systemInfo) { $systemInfo.CpuName } else { $null })
            cores        = $(if ($systemInfo) { $systemInfo.CpuCores } else { $null })
            threads      = $(if ($systemInfo) { $systemInfo.CpuThreads } else { $null })
            usagePercent = $cpu.UsagePercent
            perCore      = @($cpu.PerCore)
            clockMHz     = $cpu.ClockMHz
            maxClockMHz  = $(if ($systemInfo) { $systemInfo.MaxClockMHz } else { $null })
            queueLength  = $cpu.QueueLength
            processes    = $cpu.Processes
            threadsCount = $cpu.ThreadsCount
            handles      = $handles
            userPercent       = $cpu.UserPercent
            privilegedPercent = $cpu.PrivilegedPercent
            interruptPercent  = $cpu.InterruptPercent
            dpcPercent        = $cpu.DpcPercent
            contextSwitchesPerSec = $cpu.ContextSwitchesPerSec
            systemCallsPerSec     = $cpu.SystemCallsPerSec
            cacheL2KB    = $(if ($systemInfo) { $systemInfo.CpuCacheL2KB } else { $null })
            cacheL3KB    = $(if ($systemInfo) { $systemInfo.CpuCacheL3KB } else { $null })
            socket       = $(if ($systemInfo) { $systemInfo.CpuSocket } else { $null })
            manufacturer = $(if ($systemInfo) { $systemInfo.CpuManufacturer } else { $null })
            virtualizationFirmwareEnabled = $(if ($systemInfo) { $systemInfo.CpuVirtualizationFirmwareEnabled } else { $null })
            family       = $(if ($systemInfo) { $systemInfo.CpuFamily } else { $null })
            model        = $(if ($systemInfo) { $systemInfo.CpuModel } else { $null })
            stepping     = $(if ($systemInfo) { $systemInfo.CpuStepping } else { $null })
            architecture = $(if ($systemInfo) { $systemInfo.CpuArchitecture } else { $null })
            dataWidth    = $(if ($systemInfo) { $systemInfo.CpuDataWidth } else { $null })
            addressWidth = $(if ($systemInfo) { $systemInfo.CpuAddressWidth } else { $null })
            hypervisorPresent = $(if ($systemInfo) { $systemInfo.HypervisorPresent } else { $null })
        }
        memory    = $memory
        gpus      = @($gpus)
        network   = $network
        disks     = @($disks)
        processes = @($processes)
        topMemoryProcesses = @($topMemoryProcesses)
        battery   = $battery
        system    = [ordered]@{
            manufacturer = $(if ($systemInfo) { $systemInfo.SystemManufacturer } else { $null })
            model        = $(if ($systemInfo) { $systemInfo.SystemModel } else { $null })
            motherboard  = $(if ($systemInfo) { $systemInfo.Motherboard } else { $null })
            motherboardManufacturer = $(if ($systemInfo) { $systemInfo.MotherboardManufacturer } else { $null })
            motherboardSerialMasked = $(if ($systemInfo) { $systemInfo.MotherboardSerialMasked } else { $null })
            biosManufacturer = $(if ($systemInfo) { $systemInfo.BiosManufacturer } else { $null })
            biosVersion  = $(if ($systemInfo) { $systemInfo.BiosVersion } else { $null })
            biosDate     = $(if ($systemInfo) { $systemInfo.BiosDate } else { $null })
            installDate  = $(if ($systemInfo) { $systemInfo.InstallDate } else { $null })
            lastBoot     = $(if ($systemInfo) { $systemInfo.LastBoot } else { $null })
            displays     = @($displays)
            servicesRunning = $systemDetails.ServicesRunning
            usbDeviceCount  = $systemDetails.UsbDeviceCount
            eventErrorsLastHour = $systemDetails.EventErrorsLastHour
            timeZone     = $(if ($systemInfo) { $systemInfo.TimeZone } else { $null })
            locale       = $(if ($systemInfo) { $systemInfo.Locale } else { $null })
            powerPlan    = $systemDetails.PowerPlan
            secureBoot   = $systemDetails.SecureBoot
            tpmPresent   = $systemDetails.TpmPresent
            bootMode     = $systemDetails.BootMode
        }
        sensors   = $sensors
        agent     = [ordered]@{
            version      = $AgentVersion
            port         = $Port
            intervalMs   = $script:IntervalMs
            startedAt    = $script:StartedAt
            collectionMs = [long]$stopwatch.ElapsedMilliseconds
            collectionBreakdown = $breakdown
            collectionMode = $collectionMode
            fastPath     = $script:FastPathMap
            fastPathDetail = $(if ($script:SharedState.FastDetailObject) {
                $script:SharedState.FastDetailObject
            } else { $script:FastPathDetail })
            fastBreadcrumb = $(if ($script:SharedState.FastBreadcrumb) {
                [ordered]@{
                    section = $script:SharedState.FastBreadcrumb.Section
                    phase = $script:SharedState.FastBreadcrumb.Phase
                    counter = $script:SharedState.FastBreadcrumb.Counter
                    sinceUtc = ([DateTime]$script:SharedState.FastBreadcrumb.SinceUtc).ToString("o")
                }
            } else { $null })
            lastFastHang = $script:SharedState.LastFastHang
            asyncRefreshMs = $script:RefreshState.LastDurationMs
            asyncRefreshKey = $script:RefreshState.LastKey
            asyncPendingCount = $script:RefreshState.Pending.Count
            # Placeholder replaced by the HTTP handler with the real age
            # of this snapshot at response time.
            snapshotAgeMs = "__SNAPSHOT_AGE_MS__"
            warnings     = @($script:Warnings.ToArray())
        }
    }

    $json = $metrics | ConvertTo-Json -Depth 8 -Compress
    return $json
}

function Invoke-RefreshLoop {
    # Background refresh worker (own runspace, two of them). Runs the
    # heavy cache producers queued by Request-AsyncRefresh and stores
    # finished values into the shared cache. A slow or hung producer
    # blocks only this worker; the collector keeps serving the last
    # completed value (stale-while-revalidate).
    try {
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::BelowNormal
    } catch { }
    $state = $script:RefreshState
    while (-not $state.Stop -and -not $script:SharedState.Stop) {
        $job = $null
        [System.Threading.Monitor]::Enter($state.Queue.SyncRoot)
        try {
            if ($state.Queue.Count -gt 0) { $job = $state.Queue.Dequeue() }
        } finally {
            [System.Threading.Monitor]::Exit($state.Queue.SyncRoot)
        }
        if (-not $job) {
            Start-Sleep -Milliseconds 50
            continue
        }
        $script:Warnings = New-Object System.Collections.ArrayList
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $oldEntry = $null
        if ($state.Cache.ContainsKey($job.Key)) {
            $oldEntry = $state.Cache[$job.Key]
        }
        try {
            $data = Invoke-Producer -ProducerName $job.ProducerName `
                -ProducerArgs $job.Args
            $effectiveSeconds = [double]$job.Seconds
            if ($job.AlternateMode -and $job.AlternateSeconds -gt 0 -and
                (Test-AlternateMode -Mode $job.AlternateMode -Data $data)) {
                $effectiveSeconds = [double]$job.AlternateSeconds
            }
            $watch.Stop()
            $state.Cache[$job.Key] = @{
                Data       = $data
                ExpiresUtc = [DateTime]::UtcNow.AddSeconds($effectiveSeconds)
                Warnings   = @($script:Warnings.ToArray())
                UpdatedUtc = [DateTime]::UtcNow
                DurationMs = [long]$watch.ElapsedMilliseconds
            }
        } catch {
            # Keep serving the previous value; retry in 15 seconds.
            $watch.Stop()
            $warnings = New-Object System.Collections.ArrayList
            if ($oldEntry) {
                foreach ($w in @($oldEntry.Warnings)) {
                    [void]$warnings.Add($w)
                }
            }
            foreach ($w in @($script:Warnings.ToArray())) {
                if (-not $warnings.Contains($w)) { [void]$warnings.Add($w) }
            }
            $message = "{0}: {1}" -f $job.Key, $_.Exception.Message
            if (-not $warnings.Contains($message)) {
                [void]$warnings.Add($message)
            }
            $state.Cache[$job.Key] = @{
                Data       = $(if ($oldEntry) { $oldEntry.Data } else { $null })
                ExpiresUtc = [DateTime]::UtcNow.AddSeconds(15)
                Warnings   = @($warnings.ToArray())
                UpdatedUtc = $(if ($oldEntry) { $oldEntry.UpdatedUtc } else { [DateTime]::UtcNow })
                DurationMs = [long]$watch.ElapsedMilliseconds
            }
            [System.Threading.Monitor]::Enter($state.SyncRoot)
            try { $state.Errors = [int]$state.Errors + 1 }
            finally { [System.Threading.Monitor]::Exit($state.SyncRoot) }
        }
        [System.Threading.Monitor]::Enter($state.SyncRoot)
        try {
            $state.LastDurationMs = [long]$watch.ElapsedMilliseconds
            $state.LastKey = [string]$job.Key
            $state.Completed = [int]$state.Completed + 1
            $state.LastCompletedUtc = [DateTime]::UtcNow
        } finally {
            [System.Threading.Monitor]::Exit($state.SyncRoot)
        }
        [System.Threading.Monitor]::Enter($state.Pending.SyncRoot)
        try { $state.Pending.Remove($job.Key) }
        finally { [System.Threading.Monitor]::Exit($state.Pending.SyncRoot) }
    }
}

function Invoke-CollectorLoop {
    # Background collection loop (own runspace). Publishes a finished
    # JSON snapshot every -IntervalMs; a longer collection simply
    # delays the next cycle. Only the active generation may publish:
    # if the watchdog abandoned this collector and started a new one,
    # this loop exits instead of fighting it.
    try {
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::BelowNormal
    } catch { }
    $myGeneration = $CollectorGeneration
    while (-not $script:SharedState.Stop -and
           [int]$script:SharedState.ActiveGeneration -eq $myGeneration) {
        $loopStart = Get-Date
        $script:SharedState.CollectorHeartbeatUtc = [DateTime]::UtcNow
        try {
            $json = Get-MetricsJson
            if (-not $script:SharedState.Ready -and
                $script:RefreshState.Available) {
                # First snapshot warmup (v1.6.1): the pass above only
                # enqueued the async producers, so its snapshot has
                # null disk-static / processes / sensors and the UI
                # shows 状態不明 everywhere. Wait (max 5s) for the
                # key producers, then collect once more and publish
                # that instead. /api/metrics keeps answering 503
                # warming_up meanwhile, which the UI already handles.
                $warmupKeys = @("system", "disk-static",
                    "processes", "lhm-sensors")
                $warmupDeadline = [DateTime]::UtcNow.AddSeconds(5)
                while ([DateTime]::UtcNow -lt $warmupDeadline -and
                       -not $script:SharedState.Stop -and
                       [int]$script:SharedState.ActiveGeneration -eq
                           $myGeneration) {
                    $missing = @($warmupKeys | Where-Object {
                        -not $script:RefreshState.Cache.ContainsKey($_) })
                    if ($missing.Count -eq 0) { break }
                    Start-Sleep -Milliseconds 100
                }
                if ([int]$script:SharedState.ActiveGeneration -eq
                        $myGeneration -and
                    -not $script:SharedState.Stop) {
                    $json = Get-MetricsJson
                }
            }
            if ([int]$script:SharedState.ActiveGeneration -eq
                    $myGeneration) {
                $script:SharedState.Json = $json
                $script:SharedState.SnapshotUtc = [DateTime]::UtcNow
                $script:SharedState.LastCollectionUtc =
                    [DateTime]::UtcNow
                $script:SharedState.CollectorHeartbeatUtc =
                    [DateTime]::UtcNow
                $script:SharedState.Ready = $true
                $script:SharedState.Error = $null
                $script:SharedState.ConsecutiveErrors = 0
            }
        } catch {
            if ([int]$script:SharedState.ActiveGeneration -eq
                    $myGeneration) {
                # Keep serving the previous snapshot; record why stale.
                $script:SharedState.Error = $_.Exception.Message
                $script:SharedState.ConsecutiveErrors =
                    [int]$script:SharedState.ConsecutiveErrors + 1
            }
        }
        $elapsedMs = ((Get-Date) - $loopStart).TotalMilliseconds
        $sleepMs = $script:IntervalMs - $elapsedMs
        if ($script:SharedState.Error) {
            $sleepMs = [Math]::Max($sleepMs, 1000)
        }
        if ($sleepMs -lt 0) { $sleepMs = 0 }
        $slept = 0
        while ($slept -lt $sleepMs -and -not $script:SharedState.Stop -and
               [int]$script:SharedState.ActiveGeneration -eq
                   $myGeneration) {
            $slice = [Math]::Min(50, $sleepMs - $slept)
            Start-Sleep -Milliseconds $slice
            $slept += $slice
        }
    }
}

if ($RefreshWorker) {
    Invoke-RefreshLoop
    return
}

if ($CollectorWorker) {
    Invoke-CollectorLoop
    return
}

if ($FastReaderWorker) {
    Invoke-FastReaderLoop
    return
}

# --------------------------------------------------------------------- HTTP

function Test-AllowedOrigin {
    param([string]$Origin)
    if ([string]::IsNullOrWhiteSpace($Origin)) { return $true }
    if ($Origin -eq "https://aoi-avent.github.io") { return $true }
    if ($Origin -match "^http://(127\.0\.0\.1|localhost)(:\d+)?$") { return $true }
    return $false
}

function Send-Response {
    param(
        $Context,
        [int]$StatusCode,
        [string]$ContentType,
        [string]$Body,
        [string]$Origin
    )
    $response = $Context.Response
    try {
        $response.StatusCode = $StatusCode
        if ($ContentType) { $response.ContentType = $ContentType }
        if (-not [string]::IsNullOrWhiteSpace($Origin) -and
            (Test-AllowedOrigin -Origin $Origin)) {
            $response.Headers["Access-Control-Allow-Origin"] = $Origin
            $response.Headers["Access-Control-Allow-Private-Network"] = "true"
            $response.Headers["Access-Control-Allow-Methods"] = "GET, OPTIONS"
            $response.Headers["Access-Control-Allow-Headers"] = "Content-Type"
            $response.Headers["Access-Control-Max-Age"] = "600"
            $response.Headers["Vary"] = "Origin"
        }
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $response.ContentLength64 = $bytes.Length
        if ($bytes.Length -gt 0) {
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
        }
    } catch {
        # Client disconnected etc. Nothing useful to do.
    } finally {
        try { $response.OutputStream.Close() } catch { }
        try { $response.Close() } catch { }
    }
}

function Get-RootPageHtml {
    $uptimeMinutes = [int][Math]::Floor(((Get-Date) - $script:StartedAtDate).TotalMinutes)
    $html = @"
<!DOCTYPE html>
<html lang="ja">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Aoi PC Monitor Agent</title>
<style>
body { font-family: "Segoe UI", "Yu Gothic UI", sans-serif; margin: 2rem; line-height: 1.7; }
code { background: #eee; padding: 0.1em 0.4em; border-radius: 4px; }
</style>
</head>
<body>
<h1>Aoi PC Monitor Agent</h1>
<p>ローカル監視エージェントは動作中です（読み取り専用、127.0.0.1のみ）。</p>
<ul>
<li>バージョン: $AgentVersion</li>
<li>ポート: $Port</li>
<li>起動時刻: $($script:StartedAtDate.ToString("yyyy-MM-dd HH:mm:ss"))</li>
<li>稼働時間: 約 $uptimeMinutes 分</li>
<li>メトリクスAPI: <code>/api/metrics</code></li>
<li>ヘルスチェック: <code>/api/health</code></li>
<li>収集方式: 背景収集（$($script:IntervalMs)ms周期、応答は最新スナップショットを即返します）。重い項目は別スレッドで更新し、収集周期では前回値を返します</li>
</ul>
<p><a href="https://aoi-avent.github.io/">スタートページを開く</a>（PCモニターはそちらで表示します）</p>
</body>
</html>
"@
    return $html
}

function Get-SnapshotAgeMs {
    if (-not $script:SharedState.Ready -or -not $script:SharedState.SnapshotUtc) {
        return $null
    }
    $age = ([DateTime]::UtcNow - [DateTime]$script:SharedState.SnapshotUtc).TotalMilliseconds
    if ($age -lt 0) { $age = 0 }
    return [long][Math]::Round($age)
}

function Add-WarningToSnapshotJson {
    param([string]$Json, [string]$Message)
    $encoded = $Message | ConvertTo-Json -Compress
    if ($Json.Contains('"warnings":[]')) {
        return $Json.Replace('"warnings":[]', '"warnings":[' + $encoded + ']')
    }
    if ($Json.Contains('"warnings":[')) {
        return $Json.Replace('"warnings":[', '"warnings":[' + $encoded + ',')
    }
    return $Json
}

$script:RefresherWorkers = New-Object System.Collections.ArrayList
$script:RefresherLastStart = [DateTime]::MinValue

function Start-RefresherWorker {
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $runspace.SessionStateProxy.SetVariable(
        "CollectorSharedState", $script:SharedState)
    $runspace.SessionStateProxy.SetVariable(
        "RefreshSharedState", $script:RefreshState)
    $worker = [powershell]::Create()
    $worker.Runspace = $runspace
    $escapedPath = $PSCommandPath -replace "'", "''"
    [void]$worker.AddScript(
        "Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force; " +
        "& '$escapedPath' -Port $Port -IntervalMs $script:IntervalMs -RefreshWorker")
    $async = $worker.BeginInvoke()
    return @{ PowerShell = $worker; Runspace = $runspace; Async = $async }
}

function Start-Refresher {
    # Two workers so one hung producer (e.g. smartctl on a sleeping USB
    # enclosure) cannot block every other refresh. If this fails, the
    # collector falls back to inline (synchronous) cache production.
    if ([string]::IsNullOrEmpty($PSCommandPath)) { return }
    try {
        for ($i = 0; $i -lt 2; $i++) {
            [void]$script:RefresherWorkers.Add((Start-RefresherWorker))
        }
        $script:RefreshState.Available = $true
        $script:RefresherLastStart = Get-Date
    } catch {
        $script:RefreshState.Available = $false
        Write-Host ("背景リフレッシュを開始できませんでした: {0}" -f
            $_.Exception.Message) -ForegroundColor Yellow
        Write-Host "重い項目も収集周期内で取得します（鮮度が落ちる場合があります）。"
    }
}

function Test-RefresherAlive {
    # Watchdog, checked on each request. Dead workers are restarted
    # (throttled); queued/pending jobs are dropped so they re-enqueue
    # cleanly against the new worker.
    if (-not $script:RefreshState.Available) { return }
    # Hung-worker watchdog (v1.6.1): workers can report "Running"
    # forever inside a stuck producer. If jobs have been pending
    # 60s+ with no completion at all in 60s, abandon both workers
    # (never Stop()/Close() them synchronously -- that can block on
    # the same stuck call) and start fresh ones.
    $pendingOldestSec = $null
    foreach ($enqueuedUtc in @($script:RefreshState.Pending.Values)) {
        $ageSec = ([DateTime]::UtcNow -
            [DateTime]$enqueuedUtc).TotalSeconds
        if ($null -eq $pendingOldestSec -or $ageSec -gt $pendingOldestSec) {
            $pendingOldestSec = $ageSec
        }
    }
    $lastCompletedAgeSec = $null
    if ($script:RefreshState.LastCompletedUtc) {
        $lastCompletedAgeSec = ([DateTime]::UtcNow -
            [DateTime]$script:RefreshState.LastCompletedUtc).TotalSeconds
    }
    $sinceWorkerRestartSec = 999999
    if ($script:RefreshState.LastWorkerRestartUtc) {
        $sinceWorkerRestartSec = ([DateTime]::UtcNow -
            [DateTime]$script:RefreshState.LastWorkerRestartUtc).TotalSeconds
    }
    if ($null -ne $pendingOldestSec -and $pendingOldestSec -gt 60 -and
        ($null -eq $lastCompletedAgeSec -or
         $lastCompletedAgeSec -gt 60) -and
        $sinceWorkerRestartSec -gt 30 -and
        $script:RefresherWorkers.Count -gt 0) {
        $script:RefreshState.WorkerRestarts =
            [int]$script:RefreshState.WorkerRestarts + 1
        $script:RefreshState.LastWorkerRestartUtc = [DateTime]::UtcNow
        Write-Host ("[watchdog] 背景リフレッシュが60秒以上完了して" +
            "いないため、ワーカーを放棄して再起動します" +
            "（$($script:RefreshState.WorkerRestarts)回目）。") `
            -ForegroundColor Yellow
        foreach ($entry in @($script:RefresherWorkers.ToArray())) {
            try {
                [void]$entry.PowerShell.BeginStop($null, $null)
            } catch { }
        }
        $script:RefresherWorkers.Clear()
        [System.Threading.Monitor]::Enter(
            $script:RefreshState.Pending.SyncRoot)
        try {
            $script:RefreshState.Pending.Clear()
            [System.Threading.Monitor]::Enter(
                $script:RefreshState.Queue.SyncRoot)
            try { $script:RefreshState.Queue.Clear() }
            finally {
                [System.Threading.Monitor]::Exit(
                    $script:RefreshState.Queue.SyncRoot)
            }
        } finally {
            [System.Threading.Monitor]::Exit(
                $script:RefreshState.Pending.SyncRoot)
        }
        try {
            for ($i = 0; $i -lt 2; $i++) {
                [void]$script:RefresherWorkers.Add(
                    (Start-RefresherWorker))
            }
            $script:RefresherLastStart = Get-Date
        } catch {
            if ($script:RefresherWorkers.Count -eq 0) {
                $script:RefreshState.Available = $false
            }
        }
        return
    }
    $dead = @()
    foreach ($entry in @($script:RefresherWorkers.ToArray())) {
        $state = $entry.PowerShell.InvocationStateInfo.State
        if ($state -ne "Running" -and $state -ne "NotStarted") {
            $dead += $entry
        }
    }
    if ($dead.Count -eq 0) { return }
    if (((Get-Date) - $script:RefresherLastStart).TotalSeconds -lt 10) {
        return
    }
    Write-Host "背景リフレッシュが停止しました（再起動します）。" -ForegroundColor Yellow
    [System.Threading.Monitor]::Enter($script:RefreshState.Pending.SyncRoot)
    try {
        $script:RefreshState.Pending.Clear()
        [System.Threading.Monitor]::Enter($script:RefreshState.Queue.SyncRoot)
        try { $script:RefreshState.Queue.Clear() }
        finally {
            [System.Threading.Monitor]::Exit($script:RefreshState.Queue.SyncRoot)
        }
    } finally {
        [System.Threading.Monitor]::Exit($script:RefreshState.Pending.SyncRoot)
    }
    foreach ($entry in $dead) {
        try { $entry.PowerShell.Dispose() } catch { }
        try { $entry.Runspace.Close() } catch { }
        try { $entry.Runspace.Dispose() } catch { }
        $script:RefresherWorkers.Remove($entry)
        try {
            [void]$script:RefresherWorkers.Add((Start-RefresherWorker))
        } catch {
            if ($script:RefresherWorkers.Count -eq 0) {
                $script:RefreshState.Available = $false
            }
        }
    }
    $script:RefresherLastStart = Get-Date
}

function Stop-Refresher {
    # BeginStop only: a synchronous Stop()/Close() could block
    # shutdown forever on a stuck producer (v1.6.1).
    $script:RefreshState.Stop = $true
    foreach ($entry in @($script:RefresherWorkers.ToArray())) {
        try { [void]$entry.PowerShell.BeginStop($null, $null) } catch { }
    }
    $script:RefresherWorkers.Clear()
}

$script:FastReaderPowerShell = $null
$script:FastReaderRunspace = $null
$script:FastReaderAsync = $null
$script:FastReaderLastStart = [DateTime]::MinValue
$script:FastReaderLastRestart = [DateTime]::MinValue

function Start-FastReader {
    # Dedicated PerformanceCounter reader runspace (v1.7.2).
    # If it cannot start, FastReaderAvailable=$false and the
    # collector falls back to the legacy inline fast path.
    if ([string]::IsNullOrEmpty($PSCommandPath)) {
        $script:SharedState.FastReaderAvailable = $false
        return
    }
    try {
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.Open()
        $runspace.SessionStateProxy.SetVariable(
            "CollectorSharedState", $script:SharedState)
        $runspace.SessionStateProxy.SetVariable(
            "RefreshSharedState", $script:RefreshState)
        $worker = [powershell]::Create()
        $worker.Runspace = $runspace
        $generation = [int]$script:SharedState.FastReaderGeneration + 1
        $script:SharedState.FastReaderGeneration = $generation
        $escapedPath = $PSCommandPath -replace "'", "''"
        [void]$worker.AddScript(
            "Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force; " +
            "& '$escapedPath' -Port $Port -IntervalMs $script:IntervalMs -FastReaderWorker -FastReaderGeneration $generation")
        $script:FastReaderRunspace = $runspace
        $script:FastReaderPowerShell = $worker
        $script:FastReaderAsync = $worker.BeginInvoke()
        $script:FastReaderLastStart = Get-Date
        $script:SharedState.FastReaderAvailable = $true
        $script:SharedState.FastReaderHeartbeatUtc = [DateTime]::UtcNow
    } catch {
        $script:SharedState.FastReaderAvailable = $false
        Write-Host ("[fastpath] 高速リーダーを開始できませんでした" +
            "（インライン取得に切替）: " + $_.Exception.Message) `
            -ForegroundColor Yellow
    }
}

function Restart-FastReader {
    # Abandon (BeginStop, never awaited -- a synchronous Stop or
    # Close could block on the very counter that hung) and start
    # a fresh reader. The abandoned runspace may wake up later;
    # it only writes FastRows/detail, and its sections are either
    # disabled or re-read by the new reader, so a late write is
    # at worst one stale-but-timestamped row the collector's
    # freshness check rejects.
    if ($script:FastReaderPowerShell) {
        try {
            [void]$script:FastReaderPowerShell.BeginStop($null, $null)
        } catch { }
    }
    $script:FastReaderPowerShell = $null
    $script:FastReaderRunspace = $null
    $script:FastReaderLastRestart = Get-Date
    $script:SharedState.FastReaderRestarts =
        [int]$script:SharedState.FastReaderRestarts + 1
    Start-FastReader
}

function Test-FastReaderAlive {
    # Fast-reader watchdog (v1.7.2), checked on each request and
    # in the 1s listener slices. A breadcrumb older than its
    # phase threshold means the reader is blocked inside that
    # section/counter: disable ONLY that section (3 min, doubling
    # per strike to 30 min; the reader retries it afterwards),
    # record the breadcrumb, and restart the reader so the other
    # sections keep running fast. The collector has been covering
    # the section via CIM since its rows went stale, so snapshots
    # never stall while this happens.
    if ($script:SharedState.FastReaderAvailable -ne $true) { return }
    if (-not $script:FastReaderPowerShell) { return }
    $now = [DateTime]::UtcNow
    $breadcrumb = $script:SharedState.FastBreadcrumb
    $hangSection = $null
    $hangAgeSec = $null
    if ($breadcrumb -and $breadcrumb.Section -and $breadcrumb.SinceUtc) {
        $ageSec = ($now - [DateTime]$breadcrumb.SinceUtc).TotalSeconds
        # Category resolution may enumerate the whole catalog;
        # give it longer than a plain counter read.
        $limitSec = 6
        if ($breadcrumb.Phase -eq "resolve") { $limitSec = 30 }
        if ($ageSec -gt $limitSec) {
            $hangSection = [string]$breadcrumb.Section
            $hangAgeSec = $ageSec
        }
    }
    $heartbeatAgeSec = $null
    if ($script:SharedState.FastReaderHeartbeatUtc) {
        $heartbeatAgeSec = ($now -
            [DateTime]$script:SharedState.FastReaderHeartbeatUtc
            ).TotalSeconds
    }
    $readerDead = $false
    try {
        $state = $script:FastReaderPowerShell.InvocationStateInfo.State
        if ($state -ne "Running" -and $state -ne "NotStarted") {
            $readerDead = $true
        }
    } catch { }
    $heartbeatHung = (-not $hangSection -and
        $null -ne $heartbeatAgeSec -and $heartbeatAgeSec -gt 10 -and
        ((Get-Date) - $script:FastReaderLastStart).TotalSeconds -gt 15)
    if (-not $hangSection -and -not $readerDead -and
        -not $heartbeatHung) {
        return
    }
    # Throttle restarts so a reader that hangs immediately on a
    # different section still gets identified one section at a
    # time instead of churn-looping.
    if (((Get-Date) - $script:FastReaderLastRestart).TotalSeconds -lt 8 -and
        $script:FastReaderLastRestart -ne [DateTime]::MinValue) {
        return
    }
    if ($hangSection) {
        $phase = [string]$breadcrumb.Phase
        $counter = [string]$breadcrumb.Counter
        $script:SharedState.LastFastHang = [ordered]@{
            section = $hangSection
            phase   = $phase
            counter = $counter
            ageSec  = [Math]::Round($hangAgeSec, 1)
            atUtc   = $now.ToString("o")
        }
        $strikes = 1
        try {
            if ($script:SharedState.FastDisabled.ContainsKey($hangSection)) {
                $strikes = [int]$script:SharedState.FastDisabled[$hangSection].Strikes + 1
            }
        } catch { }
        $disableMin = [Math]::Min(30,
            3 * [Math]::Pow(2, $strikes - 1))
        $script:SharedState.FastDisabled[$hangSection] = @{
            UntilUtc = $now.AddMinutes($disableMin)
            Strikes  = $strikes
            Reason   = ("停止検知（{0} / {1}、約{2}秒）" -f
                $phase, $counter, [Math]::Round($hangAgeSec))
        }
        Write-Host ("[fastpath] 高速取得が停止しました: " +
            "{0}（{1} / {2}、約{3}秒）。このセクションだけ" +
            "約{4}分間CIM取得に切り替え、リーダーを再起動します。" -f
            $hangSection, $phase, $counter,
            [Math]::Round($hangAgeSec), $disableMin) `
            -ForegroundColor Yellow
        # Drop the stale rows so the collector does not keep
        # serving them as fresh after the restart.
        try {
            if ($script:SharedState.FastRows.ContainsKey($hangSection)) {
                $script:SharedState.FastRows.Remove($hangSection)
            }
        } catch { }
    } else {
        Write-Host ("[fastpath] 高速リーダーが停止していたため" +
            "再起動します。") -ForegroundColor Yellow
    }
    $script:SharedState.FastBreadcrumb = $null
    Restart-FastReader
}

function Stop-FastReader {
    # BeginStop only, same reason as Stop-Refresher.
    if ($script:FastReaderPowerShell) {
        try {
            [void]$script:FastReaderPowerShell.BeginStop($null, $null)
        } catch { }
    }
}

$script:CollectorPowerShell = $null
$script:CollectorRunspace = $null
$script:CollectorAsync = $null
$script:CollectorLastStart = [DateTime]::MinValue
$script:CollectorAvailable = $false
$script:CollectorRestarts = 0

function Start-Collector {
    if ([string]::IsNullOrEmpty($PSCommandPath)) {
        # No script file to re-invoke (interactive paste etc.).
        # The handler falls back to synchronous collection.
        $script:CollectorAvailable = $false
        return
    }
    try {
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.Open()
        $runspace.SessionStateProxy.SetVariable(
            "CollectorSharedState", $script:SharedState)
        $worker = [powershell]::Create()
        $worker.Runspace = $runspace
        $generation = [int]$script:SharedState.ActiveGeneration + 1
        $script:SharedState.ActiveGeneration = $generation
        $escapedPath = $PSCommandPath -replace "'", "''"
        [void]$worker.AddScript(
            "Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force; " +
            "& '$escapedPath' -Port $Port -IntervalMs $script:IntervalMs -CollectorWorker -CollectorGeneration $generation")
        $script:CollectorRunspace = $runspace
        $script:CollectorPowerShell = $worker
        $script:CollectorAsync = $worker.BeginInvoke()
        $script:CollectorLastStart = Get-Date
        $script:CollectorAvailable = $true
    } catch {
        $script:CollectorAvailable = $false
        $script:SharedState.Error =
            "背景収集を開始できませんでした: " + $_.Exception.Message
        Write-Host $script:SharedState.Error -ForegroundColor Yellow
        Write-Host "同期収集モードで動作します（応答が遅くなる場合があります）。"
    }
}

function Test-CollectorAlive {
    # Watchdog, checked on each request. If the collector runspace died,
    # restart it (throttled) while the previous snapshot keeps serving.
    if (-not $script:CollectorAvailable) { return }
    if (-not $script:CollectorPowerShell) { return }
    # Stale-snapshot watchdog (v1.6.1): a collector stuck inside a
    # native WMI call still reports "Running", so liveness alone
    # cannot detect the v1.6.0 freeze. If the snapshot has not
    # updated for 10s (15s before the first one, to allow warmup),
    # abandon this collector -- BeginStop requested, never awaited,
    # no Stop()/Close()/Dispose() that could block on the stuck
    # call -- force serial collection, and start a new generation.
    # The abandoned collector can no longer publish (generation
    # check), so a late wake-up cannot overwrite fresh data.
    $staleSec = $null
    $staleLimitSec = 10
    if ($script:SharedState.Ready -and $script:SharedState.SnapshotUtc) {
        $staleSec = ([DateTime]::UtcNow -
            [DateTime]$script:SharedState.SnapshotUtc).TotalSeconds
    } else {
        $staleLimitSec = 15
        $staleSec = ((Get-Date) -
            $script:CollectorLastStart).TotalSeconds
    }
    if ($null -ne $staleSec -and $staleSec -le $staleLimitSec) {
        $script:SharedState.ConsecutiveWatchdogRestarts = 0
    } elseif ($null -ne $staleSec) {
        $consecutive =
            [int]$script:SharedState.ConsecutiveWatchdogRestarts
        $throttleSec = [Math]::Min(60,
            10 * [Math]::Pow(2, [Math]::Max(0, $consecutive - 1)))
        $sinceRestartSec = 999999
        if ($script:SharedState.LastWatchdogRestartUtc) {
            $sinceRestartSec = ([DateTime]::UtcNow -
                [DateTime]$script:SharedState.LastWatchdogRestartUtc
                ).TotalSeconds
        }
        if ($sinceRestartSec -ge $throttleSec) {
            $script:SharedState.WatchdogRestarts =
                [int]$script:SharedState.WatchdogRestarts + 1
            $script:SharedState.ConsecutiveWatchdogRestarts =
                $consecutive + 1
            $script:SharedState.LastWatchdogRestartUtc =
                [DateTime]::UtcNow
            # v1.7.2: no more 60s all-serial penalty. Fast reads
            # live in their own runspace with per-section disable,
            # so a collector restart alone is the right recovery.
            $script:SharedState.Error =
                "収集が約$([Math]::Round($staleSec))秒停止したため" +
                "コレクターを再起動しました。"
            Write-Host ("[watchdog] スナップショットが約" +
                "$([Math]::Round($staleSec))秒更新されていません。" +
                "コレクターを放棄して再起動します" +
                "（$($script:SharedState.WatchdogRestarts)回目）。") `
                -ForegroundColor Yellow
            try {
                [void]$script:CollectorPowerShell.BeginStop($null, $null)
            } catch { }
            $script:CollectorPowerShell = $null
            $script:CollectorRunspace = $null
            Start-Collector
            return
        }
    }
    $state = $script:CollectorPowerShell.InvocationStateInfo.State
    if ($state -eq "Running" -or $state -eq "NotStarted") { return }
    if (((Get-Date) - $script:CollectorLastStart).TotalSeconds -lt 10) { return }
    $script:CollectorRestarts++
    if ($script:CollectorRestarts -gt 3 -and -not $script:SharedState.Ready) {
        # Collector keeps dying before the first snapshot (e.g. execution
        # policy). Fall back to synchronous collection so the UI still
        # works, just slower, instead of serving 503 forever.
        $script:CollectorAvailable = $false
        $script:SharedState.Error =
            "背景収集を開始できないため同期収集モードに切り替えました。"
        Write-Host $script:SharedState.Error -ForegroundColor Yellow
        try { $script:CollectorPowerShell.Dispose() } catch { }
        try { $script:CollectorRunspace.Close() } catch { }
        try { $script:CollectorRunspace.Dispose() } catch { }
        $script:CollectorPowerShell = $null
        $script:CollectorRunspace = $null
        return
    }
    $reason = $script:CollectorPowerShell.InvocationStateInfo.Reason
    if ($reason) {
        $script:SharedState.Error =
            "背景収集が停止しました（再起動します）: " + $reason.Message
    } else {
        $script:SharedState.Error = "背景収集が停止しました（再起動します）。"
    }
    Write-Host $script:SharedState.Error -ForegroundColor Yellow
    try { $script:CollectorPowerShell.Dispose() } catch { }
    try { $script:CollectorRunspace.Close() } catch { }
    try { $script:CollectorRunspace.Dispose() } catch { }
    $script:CollectorPowerShell = $null
    $script:CollectorRunspace = $null
    Start-Collector
}

function Stop-Collector {
    # BeginStop only, same reason as Stop-Refresher.
    $script:SharedState.Stop = $true
    if ($script:CollectorPowerShell) {
        try {
            [void]$script:CollectorPowerShell.BeginStop($null, $null)
        } catch { }
    }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
try {
    $listener.Start()
} catch {
    Write-Host "エージェントを起動できませんでした: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "ポート $Port が他のアプリに使われていないか確認してください。"
    Write-Host "権限エラーの場合は、管理者PowerShellで次を一度だけ実行すると使えるようになります:"
    Write-Host "  netsh http add urlacl url=http://127.0.0.1:$Port/ user=$env:USERNAME"
    exit 1
}

Write-Host "Aoi PC Monitor Agent v$AgentVersion" -ForegroundColor Cyan
Write-Host "  http://127.0.0.1:$Port/  (127.0.0.1のみ、読み取り専用)"
Write-Host "  収集間隔: $($script:IntervalMs)ms（-IntervalMs で変更可）"
Write-Host "  スタートページ https://aoi-avent.github.io/ のPCモニターから接続できます。"
Write-Host "  終了するには Ctrl+C を押してください。"
Start-Refresher
Start-FastReader
Start-Collector

try {
    while ($listener.IsListening) {
        $context = $null
        try {
            # Wait for a request in 1s slices so the watchdogs run
            # even when no client is polling (v1.6.1).
            $asyncContext = $listener.BeginGetContext($null, $null)
            while (-not $asyncContext.AsyncWaitHandle.WaitOne(1000)) {
                Test-CollectorAlive
                Test-FastReaderAlive
                Test-RefresherAlive
            }
            $context = $listener.EndGetContext($asyncContext)
        } catch {
            break
        }
        try {
            $request = $context.Request
            $path = $request.Url.AbsolutePath
            if ($path.Length -gt 1) { $path = $path.TrimEnd("/") }
            $method = $request.HttpMethod.ToUpperInvariant()
            $origin = $request.Headers["Origin"]
            $isApi = $path.StartsWith("/api/")

            if ($isApi -and -not (Test-AllowedOrigin -Origin $origin)) {
                $body = [ordered]@{
                    error = "origin_not_allowed"
                    message = "このOriginからのアクセスは許可されていません。"
                } | ConvertTo-Json -Depth 4 -Compress
                Send-Response -Context $context -StatusCode 403 `
                    -ContentType "application/json; charset=utf-8" -Body $body -Origin $null
                continue
            }

            if ($method -eq "OPTIONS") {
                Send-Response -Context $context -StatusCode 204 `
                    -ContentType $null -Body "" -Origin $origin
                continue
            }

            if ($method -ne "GET") {
                $body = [ordered]@{
                    error = "method_not_allowed"
                    message = "GETのみ対応しています。"
                } | ConvertTo-Json -Depth 4 -Compress
                Send-Response -Context $context -StatusCode 405 `
                    -ContentType "application/json; charset=utf-8" -Body $body -Origin $origin
                continue
            }

            switch ($path) {
                "/api/metrics" {
                    Test-CollectorAlive
                    Test-FastReaderAlive
                    Test-RefresherAlive
                    if (-not $script:CollectorAvailable) {
                        # Synchronous fallback (no script path / runspace
                        # could not start). Correct but may be slow.
                        try {
                            $json = Get-MetricsJson
                            $json = $json.Replace(
                                '"snapshotAgeMs":"__SNAPSHOT_AGE_MS__"',
                                '"snapshotAgeMs":0')
                            Send-Response -Context $context -StatusCode 200 `
                                -ContentType "application/json; charset=utf-8" `
                                -Body $json -Origin $origin
                        } catch {
                            $body = [ordered]@{
                                error = "collection_failed"
                                message = $_.Exception.Message
                            } | ConvertTo-Json -Depth 4 -Compress
                            Send-Response -Context $context -StatusCode 500 `
                                -ContentType "application/json; charset=utf-8" `
                                -Body $body -Origin $origin
                        }
                    } elseif (-not $script:SharedState.Ready -or
                              -not $script:SharedState.Json) {
                        $body = [ordered]@{
                            error = "warming_up"
                            message = "最初の収集中です。数秒待って再試行してください。"
                        } | ConvertTo-Json -Depth 4 -Compress
                        Send-Response -Context $context -StatusCode 503 `
                            -ContentType "application/json; charset=utf-8" `
                            -Body $body -Origin $origin
                    } else {
                        $ageMs = Get-SnapshotAgeMs
                        $json = [string]$script:SharedState.Json
                        $json = $json.Replace(
                            '"snapshotAgeMs":"__SNAPSHOT_AGE_MS__"',
                            '"snapshotAgeMs":' + [string]$ageMs)
                        if ($script:SharedState.Error) {
                            $json = Add-WarningToSnapshotJson -Json $json `
                                -Message ("背景収集エラー（前回値を表示中）: " +
                                    [string]$script:SharedState.Error)
                        } elseif ($null -ne $ageMs -and $ageMs -gt 15000) {
                            $json = Add-WarningToSnapshotJson -Json $json `
                                -Message ("スナップショットが " +
                                    [Math]::Round($ageMs / 1000) +
                                    " 秒前から更新されていません。")
                        }
                        Send-Response -Context $context -StatusCode 200 `
                            -ContentType "application/json; charset=utf-8" `
                            -Body $json -Origin $origin
                    }
                }
                "/api/health" {
                    Test-CollectorAlive
                    Test-FastReaderAlive
                    Test-RefresherAlive
                    $heartbeatAgeMs = $null
                    if ($script:SharedState.CollectorHeartbeatUtc) {
                        $heartbeatAgeMs = [long][Math]::Max(0,
                            ([DateTime]::UtcNow -
                             [DateTime]$script:SharedState.CollectorHeartbeatUtc
                            ).TotalMilliseconds)
                    }
                    $asyncCompletedAgeMs = $null
                    if ($script:RefreshState.LastCompletedUtc) {
                        $asyncCompletedAgeMs = [long][Math]::Max(0,
                            ([DateTime]::UtcNow -
                             [DateTime]$script:RefreshState.LastCompletedUtc
                            ).TotalMilliseconds)
                    }
                    $collectorState = $null
                    if ($script:CollectorPowerShell) {
                        $collectorState = [string]$script:CollectorPowerShell.InvocationStateInfo.State
                    }
                    $body = [ordered]@{
                        status    = "ok"
                        version   = $AgentVersion
                        port      = $Port
                        intervalMs = $script:IntervalMs
                        startedAt = $script:StartedAt
                        uptimeSec = [long][Math]::Max(0, ((Get-Date) - $script:StartedAtDate).TotalSeconds)
                        timestamp = (Get-Date).ToString("o")
                        snapshotReady = [bool]$script:SharedState.Ready
                        snapshotAgeMs = Get-SnapshotAgeMs
                        collectorError = $script:SharedState.Error
                        asyncPendingCount = $script:RefreshState.Pending.Count
                        asyncLastRefreshMs = $script:RefreshState.LastDurationMs
                        asyncLastRefreshKey = $script:RefreshState.LastKey
                        collectorState = $collectorState
                        collectorAvailable = [bool]$script:CollectorAvailable
                        collectorGeneration = [int]$script:SharedState.ActiveGeneration
                        collectorHeartbeatAgeMs = $heartbeatAgeMs
                        lastCollectionUtc = $(if ($script:SharedState.LastCollectionUtc) { ([DateTime]$script:SharedState.LastCollectionUtc).ToString("o") } else { $null })
                        collectionMode = $script:SharedState.CollectionMode
                        fastPath = $script:SharedState.FastPath
                        fastPathDetail = $script:SharedState.FastPathDetail
                        smartDiagnostics = $script:RefreshState.SmartDiagnostics
                        poolState = $script:SharedState.PoolState
                        forceSerial = [bool]$script:SharedState.ForceSerial
                        fastReaderAvailable = $script:SharedState.FastReaderAvailable
                        fastReaderRestarts = [int]$script:SharedState.FastReaderRestarts
                        fastReaderHeartbeatAgeMs = $(if ($script:SharedState.FastReaderHeartbeatUtc) {
                            [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.FastReaderHeartbeatUtc).TotalMilliseconds)
                        } else { $null })
                        fastBreadcrumb = $(if ($script:SharedState.FastBreadcrumb) {
                            [ordered]@{
                                section = $script:SharedState.FastBreadcrumb.Section
                                phase = $script:SharedState.FastBreadcrumb.Phase
                                counter = $script:SharedState.FastBreadcrumb.Counter
                                ageMs = [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.FastBreadcrumb.SinceUtc).TotalMilliseconds)
                            }
                        } else { $null })
                        fastDisabled = $(@(
                            foreach ($k in @($script:SharedState.FastDisabled.Keys)) {
                                $e = $script:SharedState.FastDisabled[$k]
                                if ($e -and $e.UntilUtc -gt [DateTime]::UtcNow) {
                                    "{0} until {1} (strikes {2})" -f $k,
                                        ([DateTime]$e.UntilUtc).ToString("o"),
                                        $e.Strikes
                                }
                            }) -join "; ")
                        lastFastHang = $script:SharedState.LastFastHang
                        watchdogRestarts = [int]$script:SharedState.WatchdogRestarts
                        consecutiveWatchdogRestarts = [int]$script:SharedState.ConsecutiveWatchdogRestarts
                        refresherWorkerRestarts = [int]$script:RefreshState.WorkerRestarts
                        asyncLastCompletedAgeMs = $asyncCompletedAgeMs
                    } | ConvertTo-Json -Depth 4 -Compress
                    Send-Response -Context $context -StatusCode 200 `
                        -ContentType "application/json; charset=utf-8" `
                        -Body $body -Origin $origin
                }
                "/" {
                    Send-Response -Context $context -StatusCode 200 `
                        -ContentType "text/html; charset=utf-8" `
                        -Body (Get-RootPageHtml) -Origin $origin
                }
                default {
                    $body = [ordered]@{
                        error = "not_found"
                        message = "見つかりません。"
                    } | ConvertTo-Json -Depth 4 -Compress
                    Send-Response -Context $context -StatusCode 404 `
                        -ContentType "application/json; charset=utf-8" `
                        -Body $body -Origin $origin
                }
            }
        } catch {
            Write-Host ("リクエスト処理エラー: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            if ($context) {
                try {
                    $body = [ordered]@{
                        error = "internal_error"
                        message = $_.Exception.Message
                    } | ConvertTo-Json -Depth 4 -Compress
                    Send-Response -Context $context -StatusCode 500 `
                        -ContentType "application/json; charset=utf-8" -Body $body -Origin $null
                } catch { }
            }
        }
    }
} finally {
    Stop-Collector
    Stop-FastReader
    Stop-Refresher
    try { $listener.Stop() } catch { }
    try { $listener.Close() } catch { }
    Write-Host "エージェントを終了しました。"
}
