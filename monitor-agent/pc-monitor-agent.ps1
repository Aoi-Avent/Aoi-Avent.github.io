<#
.SYNOPSIS
  Aoi PC Monitor Agent (localhost by default; optional
  Tailscale-only remote access with password, v1.9.1)
.DESCRIPTION
  Serves PC metrics as JSON at http://127.0.0.1:17321/api/metrics
  for the start page at https://aoi-avent.github.io/
  Binds to 127.0.0.1 only by default. With -RemoteAccess it also
  binds the Tailscale address (100.64.0.0/10) and requires a
  password login token for non-loopback requests. Optional file
  exchange is limited to allow-listed folders (-FileRoot /
  data\file-roots.json), list/download/upload only, token always
  required. Other writes are its own files under data\.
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
    # v1.9.0: also listen on the Tailscale address (100.64.0.0/10)
    # for access from your own devices. Non-loopback requests
    # then require a password login token. Never binds LAN/0.0.0.0.
    [switch]$RemoteAccess,
    # v1.9.0: require the password token even from 127.0.0.1
    # (file API always requires it regardless).
    [switch]$RequireLocalAuth,
    # v1.9.0: set/change the remote-access password (masked
    # console input, stored hashed in data\auth.json), then exit.
    [switch]$SetPassword,
    # v1.9.0: revoke all issued login tokens, then exit.
    [switch]$RevokeTokens,
    # v1.9.0: allow-listed folder(s) for file exchange. Repeatable:
    #   -FileRoot "D:\share","C:\Users\aoi\Downloads"
    # Merged with data\file-roots.json. Default: none (disabled).
    [string[]]$FileRoot = @(),
    # v1.9.0: upload size limit in MB (default 2048 = 2GB).
    [int]$MaxUploadMB = 2048,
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
    [int]$CollectorGeneration = 0,
    # Internal: per-section CIM fallback worker (v1.8.0). One
    # runspace per volatile section; a hung CIM query stalls only
    # that section's freshness, never snapshot production.
    [switch]$CimWorker,
    [string]$CimSection = "",
    [int]$CimGeneration = 0,
    # Internal: disk usage treemap scan worker (v1.8.0).
    [switch]$DiskMapWorker,
    [string]$DiskMapDrive = "",
    [int]$DiskMapGeneration = 0,
    # Internal: file search index worker (v1.8.0).
    [switch]$SearchIndexWorker,
    [int]$SearchIndexGeneration = 0,
    # Internal: storage history recorder (v1.8.0).
    [switch]$HistoryWorker
)

$ErrorActionPreference = "Continue"
$AgentVersion = "1.9.1"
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
        FastReaderLastError = $null
        # v1.8.0: latest value per volatile section, written by
        # the fast reader or the per-section CIM workers. The
        # collector ONLY reads this store (plus SWR cache), so no
        # synchronous query can stall a snapshot.
        Volatile          = [hashtable]::Synchronized(@{})
        CimStatus         = [hashtable]::Synchronized(@{})
        CimGeneration     = [hashtable]::Synchronized(@{})
        DiskMaps          = [hashtable]::Synchronized(@{})
        SearchState       = [hashtable]::Synchronized(@{
            State = "unavailable"; Source = $null
            IndexedAt = $null; Count = 0; Progress = $null
            Index = $null; EverythingPath = $null
            EverythingCheckedUtc = $null
            ReindexRequested = $false; Error = $null
            HeartbeatUtc = $null
        })
        SearchIndexGeneration = 0
        DiskSummary       = $null
        HistoryRecords    = @()
        HistoryState      = [hashtable]::Synchronized(@{
            LastRecordUtc = $null; Error = $null; Count = 0
        })
        NativeAvailable   = $null
        # v1.8.2 diagnostics: collector phase/cycle timing,
        # per-producer write stats, permanently excluded
        # counters (repeat hangers) and their hang counts.
        CollectorPhase    = $null
        CollectorCycleMs  = $null
        CollectorCycleMaxMs = $null
        CollectorPublishCount = 0
        ProducerStats     = [hashtable]::Synchronized(@{})
        FastExcludedCounters = [hashtable]::Synchronized(@{})
        FastHangCounts    = [hashtable]::Synchronized(@{})
        # v1.8.3: JSON serialization timing/size, fast-path
        # resolution caches shared across reader restarts (so a
        # restart never re-enumerates the whole category
        # catalog), and the last fast-reader restart reason.
        CollectorJsonMs   = $null
        CollectorJsonMaxMs = $null
        SnapshotBytes     = $null
        FastCatalogCache  = $null
        FastCatalogCacheUtc = $null
        FastResolvedCache = [hashtable]::Synchronized(@{})
        FastReaderLastRestartReason = $null
        # v1.8.4: JSON fallback accounting (the silent
        # ConvertTo-Json fallback was the 46s stall),
        # per-phase collector timing, fast-reader restart
        # budget, and the search build request flag.
        CollectorJsonFallbacks = 0
        CollectorLastJsonError = $null
        CollectorPhaseMs  = $null
        CollectorAssembleMs = $null
        FastReaderRestartTimes = @()
        FastReaderDisabledUntilUtc = $null
        SearchBuildRequested = $false
        # v1.8.5: measured collector wait + inline publish
        # fallback accounting (see Publish-InlineSnapshotIfStale).
        CollectorWaitMs   = $null
        CollectorWaitMaxMs = $null
        CollectorInlinePublishes = 0
        CollectorLastInlineUtc = $null
        CollectorLastInlineMs = $null
        CollectorLastInlineError = $null
        # v1.8.6: fast-reader progress proof. Heartbeat alone
        # said "alive" while no section had written for 351s
        # on the real PC; cycle/write counters cannot lie.
        FastReaderCycleCount = 0
        FastSectionWriteUtc = [hashtable]::Synchronized(@{})
        FastReaderLastWriteUtc = $null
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
    @("FastReaderGeneration", 0), @("FastReaderLastError", $null),
    @("Volatile", [hashtable]::Synchronized(@{})),
    @("CimStatus", [hashtable]::Synchronized(@{})),
    @("CimGeneration", [hashtable]::Synchronized(@{})),
    @("DiskMaps", [hashtable]::Synchronized(@{})),
    @("SearchState", [hashtable]::Synchronized(@{
        State = "unavailable"; Source = $null; IndexedAt = $null
        Count = 0; Progress = $null; Index = $null
        EverythingPath = $null; EverythingCheckedUtc = $null
        ReindexRequested = $false; Error = $null
        HeartbeatUtc = $null })),
    @("SearchIndexGeneration", 0), @("DiskSummary", $null),
    @("HistoryRecords", @()),
    @("HistoryState", [hashtable]::Synchronized(@{
        LastRecordUtc = $null; Error = $null; Count = 0 })),
    @("NativeAvailable", $null),
    @("CollectorPhase", $null), @("CollectorCycleMs", $null),
    @("CollectorCycleMaxMs", $null),
    @("CollectorPublishCount", 0),
    @("ProducerStats", [hashtable]::Synchronized(@{})),
    @("FastExcludedCounters", [hashtable]::Synchronized(@{})),
    @("FastHangCounts", [hashtable]::Synchronized(@{})),
    @("CollectorJsonMs", $null), @("CollectorJsonMaxMs", $null),
    @("SnapshotBytes", $null), @("FastCatalogCache", $null),
    @("FastCatalogCacheUtc", $null),
    @("FastResolvedCache", [hashtable]::Synchronized(@{})),
    @("FastReaderLastRestartReason", $null),
    @("CollectorJsonFallbacks", 0),
    @("CollectorLastJsonError", $null),
    @("CollectorPhaseMs", $null),
    @("CollectorAssembleMs", $null),
    @("FastReaderRestartTimes", @()),
    @("FastReaderDisabledUntilUtc", $null),
    @("SearchBuildRequested", $false),
    @("CollectorWaitMs", $null), @("CollectorWaitMaxMs", $null),
    @("CollectorInlinePublishes", 0),
    @("CollectorLastInlineUtc", $null),
    @("CollectorLastInlineMs", $null),
    @("CollectorLastInlineError", $null),
    @("FastReaderCycleCount", 0),
    @("FastSectionWriteUtc", [hashtable]::Synchronized(@{})),
    @("FastReaderLastWriteUtc", $null))) {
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
# True only in the synchronous fallback (no script path / workers
# could not start at all), where the HTTP handler collects inline.
# In normal operation the collector never runs a query itself.
$script:SyncFallbackMode = $false
# Own cache/history files live in data\ next to this script.
$script:AgentDir = $null
if ($PSCommandPath) {
    $script:AgentDir = Split-Path -Parent $PSCommandPath
}
if (-not $script:AgentDir) { $script:AgentDir = (Get-Location).Path }
$script:DataDir = Join-Path $script:AgentDir "data"
function Get-DataDir {
    if (-not (Test-Path -LiteralPath $script:DataDir)) {
        [void](New-Item -ItemType Directory -Path $script:DataDir `
            -Force -ErrorAction SilentlyContinue)
    }
    return $script:DataDir
}

# v1.9.1: append-only agent log (data\agent.log) so autostart
# (hidden window) runs still leave startup / error / listen
# address records. Rotates at 1MB, keeping one previous file.
function Write-AgentLog {
    param([string]$Message)
    try {
        $logPath = Join-Path (Get-DataDir) "agent.log"
        if ((Test-Path -LiteralPath $logPath) -and
                (Get-Item -LiteralPath $logPath).Length -gt 1MB) {
            Move-Item -LiteralPath $logPath `
                -Destination ($logPath + ".1") -Force `
                -ErrorAction SilentlyContinue
        }
        $line = "{0} {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $Message
        [System.IO.File]::AppendAllText($logPath, $line + "`r`n",
            [System.Text.Encoding]::UTF8)
    } catch { }
}

# ---------- v1.9.0: remote access (Tailscale only) + password + files ----------
# Security model:
# - Default bind is 127.0.0.1 only (unchanged). -RemoteAccess adds
#   ONLY the detected Tailscale address (100.64.0.0/10). Never
#   0.0.0.0, never a LAN address.
# - Any non-loopback request requires a Bearer token obtained from
#   POST /api/login with the password set via -SetPassword.
#   The file API requires a token even from loopback.
# - Password is stored as salt + PBKDF2-HMAC-SHA256 in
#   data\auth.json; tokens are stored as SHA-256 hashes only.
$script:AuthData = $null
$script:LoginAttempts = @{}
$script:FileRoots = @()
$script:ListenAddresses = @("127.0.0.1")
$script:RemoteAccessActive = $false
$script:MaxUploadBytes = [long]2GB

function Get-AuthFilePath {
    return (Join-Path (Get-DataDir) "auth.json")
}
function ConvertTo-HexString {
    param([byte[]]$Bytes)
    return ([System.BitConverter]::ToString($Bytes) -replace "-", "").ToLowerInvariant()
}
function Get-RandomBytes {
    param([int]$Count)
    $bytes = New-Object byte[] $Count
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return $bytes
}
function Get-PasswordHashBytes {
    param([string]$Password, [byte[]]$Salt, [int]$Iterations)
    try {
        $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
            $Password, $Salt, $Iterations,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    } catch {
        # Very old .NET Framework without the HashAlgorithmName ctor.
        $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
            $Password, $Salt, $Iterations)
    }
    try { return $derive.GetBytes(32) } finally { $derive.Dispose() }
}
function Test-FixedTimeEqual {
    param([byte[]]$A, [byte[]]$B)
    if ($null -eq $A -or $null -eq $B -or $A.Length -ne $B.Length) {
        return $false
    }
    $diff = 0
    for ($i = 0; $i -lt $A.Length; $i++) {
        $diff = $diff -bor ($A[$i] -bxor $B[$i])
    }
    return ($diff -eq 0)
}
function Load-AuthData {
    $path = Get-AuthFilePath
    $script:AuthData = $null
    if (Test-Path -LiteralPath $path) {
        try {
            $raw = [System.IO.File]::ReadAllText($path,
                [System.Text.Encoding]::UTF8)
            $script:AuthData = $raw | ConvertFrom-Json
        } catch {
            Write-Host ("[auth] auth.json を読めませんでした: " +
                $_.Exception.Message) -ForegroundColor Yellow
            $script:AuthData = $null
        }
    }
    return $script:AuthData
}
function Save-AuthData {
    $path = Get-AuthFilePath
    $tmp = $path + ".tmp"
    $json = $script:AuthData | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($tmp, $json,
        (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}
function Test-PasswordConfigured {
    return ($null -ne $script:AuthData -and
        $null -ne $script:AuthData.password -and
        [bool]$script:AuthData.password.hash)
}
function Set-AgentPassword {
    # Interactive setup (-SetPassword). Masked input, stored hashed.
    [void](Load-AuthData)
    Write-Host "PCモニターのリモートアクセス用パスワードを設定します。"
    Write-Host "8文字以上にしてください（外出先で入力します）。"
    $secure1 = Read-Host "新しいパスワード" -AsSecureString
    $secure2 = Read-Host "もう一度入力" -AsSecureString
    $plain1 = [System.Net.NetworkCredential]::new("", $secure1).Password
    $plain2 = [System.Net.NetworkCredential]::new("", $secure2).Password
    if ($plain1.Length -lt 8) {
        Write-Host "短すぎます。8文字以上にしてください。" -ForegroundColor Red
        return $false
    }
    if ($plain1 -ne $plain2) {
        Write-Host "2回の入力が一致しません。" -ForegroundColor Red
        return $false
    }
    $salt = Get-RandomBytes -Count 16
    $iterations = 210000
    $hash = Get-PasswordHashBytes -Password $plain1 -Salt $salt `
        -Iterations $iterations
    $tokens = @()
    if ($script:AuthData -and $script:AuthData.tokens) {
        $tokens = @($script:AuthData.tokens)
    }
    $script:AuthData = [ordered]@{
        version = 1
        password = [ordered]@{
            algo = "PBKDF2-HMAC-SHA256"
            iterations = $iterations
            salt = [Convert]::ToBase64String($salt)
            hash = [Convert]::ToBase64String($hash)
        }
        tokens = $tokens
    }
    Save-AuthData
    Write-Host "パスワードを設定しました（ハッシュのみ保存）。"
    Write-Host "次に -RemoteAccess を付けて起動してください。"
    return $true
}
function Test-AgentPassword {
    param([string]$Password)
    if (-not (Test-PasswordConfigured)) { return $false }
    if ([string]::IsNullOrEmpty($Password)) { return $false }
    try {
        $salt = [Convert]::FromBase64String(
            [string]$script:AuthData.password.salt)
        $expected = [Convert]::FromBase64String(
            [string]$script:AuthData.password.hash)
        $iterations = [int]$script:AuthData.password.iterations
        if ($iterations -lt 10000) { $iterations = 210000 }
        $actual = Get-PasswordHashBytes -Password $Password `
            -Salt $salt -Iterations $iterations
        return (Test-FixedTimeEqual -A $actual -B $expected)
    } catch { return $false }
}
function Get-TokenHashHex {
    param([string]$Token)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes($Token))
    } finally { $sha.Dispose() }
    return (ConvertTo-HexString -Bytes $bytes)
}
function New-AgentToken {
    $raw = Get-RandomBytes -Count 32
    $token = [Convert]::ToBase64String($raw).TrimEnd("=") `
        -replace "\+", "-" -replace "/", "_"
    $now = [DateTime]::UtcNow
    $entry = [ordered]@{
        hash = Get-TokenHashHex -Token $token
        createdUtc = $now.ToString("o")
        expiresUtc = $now.AddDays(30).ToString("o")
        lastUsedUtc = $now.ToString("o")
    }
    $kept = New-Object System.Collections.ArrayList
    if ($script:AuthData.tokens) {
        foreach ($t in @($script:AuthData.tokens)) {
            try {
                if ([DateTime]::Parse([string]$t.expiresUtc) -gt $now) {
                    [void]$kept.Add($t)
                }
            } catch { }
        }
    }
    [void]$kept.Add($entry)
    # Cap stored tokens so auth.json cannot grow without bound.
    while ($kept.Count -gt 20) { $kept.RemoveAt(0) }
    $script:AuthData.tokens = @($kept.ToArray())
    Save-AuthData
    return $token
}
function Test-AgentToken {
    param([string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return $false }
    if (-not $script:AuthData -or -not $script:AuthData.tokens) {
        return $false
    }
    $hash = Get-TokenHashHex -Token $Token.Trim()
    $now = [DateTime]::UtcNow
    foreach ($t in @($script:AuthData.tokens)) {
        if ([string]$t.hash -eq $hash) {
            try {
                if ([DateTime]::Parse([string]$t.expiresUtc) -le $now) {
                    return $false
                }
            } catch { return $false }
            return $true
        }
    }
    return $false
}
function Remove-AgentToken {
    param([string]$Token)
    if (-not $script:AuthData -or -not $script:AuthData.tokens) { return }
    $hash = Get-TokenHashHex -Token $Token.Trim()
    $kept = @($script:AuthData.tokens | Where-Object {
        [string]$_.hash -ne $hash })
    $script:AuthData.tokens = $kept
    Save-AuthData
}
function Get-RequestToken {
    param($Request)
    $header = $Request.Headers["Authorization"]
    if ($header -and $header -match "^Bearer\s+(.+)$") {
        return $Matches[1].Trim()
    }
    return $null
}
function Test-IsLoopbackRequest {
    param($Request)
    try {
        $addr = $Request.RemoteEndPoint.Address
        return [System.Net.IPAddress]::IsLoopback($addr)
    } catch { return $false }
}
function Get-TailscaleAddresses {
    # Tailscale assigns 100.64.0.0/10 (CGNAT range). Only addresses
    # in that range are ever bound for remote access.
    $found = New-Object System.Collections.ArrayList
    try {
        foreach ($ip in @(Get-NetIPAddress -AddressFamily IPv4 `
                -ErrorAction Stop)) {
            $text = [string]$ip.IPAddress
            if ($text -match "^100\.(\d+)\.") {
                $second = [int]$Matches[1]
                if ($second -ge 64 -and $second -le 127) {
                    [void]$found.Add($text)
                }
            }
        }
    } catch {
        try {
            foreach ($addr in [System.Net.Dns]::GetHostAddresses(
                    [System.Net.Dns]::GetHostName())) {
                if ($addr.AddressFamily -eq
                        [System.Net.Sockets.AddressFamily]::InterNetwork) {
                    $text = $addr.ToString()
                    if ($text -match "^100\.(\d+)\.") {
                        $second = [int]$Matches[1]
                        if ($second -ge 64 -and $second -le 127) {
                            [void]$found.Add($text)
                        }
                    }
                }
            }
        } catch { }
    }
    return @($found.ToArray() | Select-Object -Unique)
}
function Read-RequestBodyText {
    param($Request, [long]$MaxBytes)
    if ($Request.ContentLength64 -gt $MaxBytes) { return $null }
    $stream = $Request.InputStream
    $buffer = New-Object byte[] 8192
    $memory = New-Object System.IO.MemoryStream
    try {
        $total = 0
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $total += $read
            if ($total -gt $MaxBytes) { return $null }
            $memory.Write($buffer, 0, $read)
        }
        return [System.Text.Encoding]::UTF8.GetString($memory.ToArray())
    } finally { $memory.Dispose() }
}
function Send-JsonObject {
    param($Context, [int]$StatusCode, $Object, [string]$Origin)
    $body = $Object | ConvertTo-Json -Depth 6 -Compress
    Send-Response -Context $Context -StatusCode $StatusCode `
        -ContentType "application/json; charset=utf-8" `
        -Body $body -Origin $Origin
}
function Invoke-LoginRequest {
    param($Context, [string]$Origin)
    $request = $Context.Request
    $remoteIp = "unknown"
    try { $remoteIp = $request.RemoteEndPoint.Address.ToString() }
    catch { }
    $now = [DateTime]::UtcNow
    $attempt = $script:LoginAttempts[$remoteIp]
    if ($attempt -and $attempt.LockedUntilUtc -gt $now) {
        $waitSec = [int][Math]::Ceiling(
            ($attempt.LockedUntilUtc - $now).TotalSeconds)
        Send-JsonObject -Context $Context -StatusCode 429 -Origin $Origin `
            -Object ([ordered]@{
                error = "locked"
                message = ("ログイン試行が多すぎます。" +
                    "約{0}秒後に再試行してください。" -f $waitSec)
            })
        return
    }
    if (-not (Test-PasswordConfigured)) {
        Send-JsonObject -Context $Context -StatusCode 403 -Origin $Origin `
            -Object ([ordered]@{
                error = "password_not_set"
                message = ("パスワードが未設定です。PC側で " +
                    "-SetPassword を実行してください。")
            })
        return
    }
    $bodyText = Read-RequestBodyText -Request $request -MaxBytes 16384
    $password = $null
    if ($bodyText) {
        try { $password = [string](($bodyText | ConvertFrom-Json).password) }
        catch { $password = $null }
    }
    if (Test-AgentPassword -Password $password) {
        $script:LoginAttempts.Remove($remoteIp)
        $token = New-AgentToken
        Write-Host ("[auth] ログイン成功: {0}" -f $remoteIp)
        Send-JsonObject -Context $Context -StatusCode 200 -Origin $Origin `
            -Object ([ordered]@{
                token = $token
                expiresInDays = 30
                message = "ログインしました。"
            })
        return
    }
    # Failure: count, delay, and lock after 5 failures for 15 min.
    if (-not $attempt) {
        $attempt = @{ Failures = 0; LockedUntilUtc = [DateTime]::MinValue }
        $script:LoginAttempts[$remoteIp] = $attempt
    }
    $attempt.Failures++
    if ($attempt.Failures -ge 5) {
        $attempt.LockedUntilUtc = $now.AddMinutes(15)
        $attempt.Failures = 0
        Write-Host ("[auth] ログイン失敗が続いたため15分ロック: {0}" `
            -f $remoteIp) -ForegroundColor Yellow
    } else {
        Write-Host ("[auth] ログイン失敗 ({0}回目): {1}" -f `
            $attempt.Failures, $remoteIp) -ForegroundColor Yellow
    }
    Start-Sleep -Milliseconds 500
    Send-JsonObject -Context $Context -StatusCode 401 -Origin $Origin `
        -Object ([ordered]@{
            error = "invalid_password"
            message = "パスワードが違います。"
        })
}

# ----- file exchange (allow-listed folders only) -----
function Load-FileRoots {
    param([string[]]$ParamRoots)
    $roots = New-Object System.Collections.ArrayList
    $configPath = Join-Path (Get-DataDir) "file-roots.json"
    if (Test-Path -LiteralPath $configPath) {
        try {
            $config = ([System.IO.File]::ReadAllText($configPath,
                [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
            if ($config.maxUploadBytes) {
                $script:MaxUploadBytes = [long]$config.maxUploadBytes
            }
            foreach ($entry in @($config.roots)) {
                if ($entry -is [string]) {
                    [void]$roots.Add(@{ Name = $null; Path = [string]$entry })
                } elseif ($entry.path) {
                    [void]$roots.Add(@{
                        Name = [string]$entry.name
                        Path = [string]$entry.path })
                }
            }
        } catch {
            Write-Host ("[files] file-roots.json を読めませんでした: " +
                $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    foreach ($p in @($ParamRoots)) {
        if (-not [string]::IsNullOrWhiteSpace($p)) {
            # v1.9.1: accept comma-joined roots in one string
            # (-FileRoot "C:\,D:\") as well as separate values.
            foreach ($part in ($p -split ",")) {
                $t = $part.Trim()
                if ($t -match "^[A-Za-z]:$") { $t += "\" }
                if ($t) {
                    [void]$roots.Add(@{ Name = $null; Path = $t })
                }
            }
        }
    }
    $resolved = New-Object System.Collections.ArrayList
    $usedNames = @{}
    foreach ($entry in $roots) {
        $full = $null
        try {
            $full = [System.IO.Path]::GetFullPath([string]$entry.Path)
        } catch { }
        if (-not $full -or
                -not (Test-Path -LiteralPath $full -PathType Container)) {
            Write-Host (("[files] 許可フォルダが見つからないため" +
                "無効化します: {0}") -f $entry.Path) `
                -ForegroundColor Yellow
            continue
        }
        $name = [string]$entry.Name
        if ([string]::IsNullOrWhiteSpace($name)) {
            $name = Split-Path -Leaf $full.TrimEnd("\")
            if ([string]::IsNullOrWhiteSpace($name)) {
                $name = $full.TrimEnd("\")
            }
        }
        $baseName = $name
        $suffix = 2
        while ($usedNames.ContainsKey($name)) {
            $name = "{0} ({1})" -f $baseName, $suffix
            $suffix++
        }
        $usedNames[$name] = $true
        $storedPath = $full.TrimEnd("\")
        if ($storedPath -match "^[A-Za-z]:$") { $storedPath += "\" }
        [void]$resolved.Add(@{ Name = $name; Path = $storedPath })
    }
    $script:FileRoots = @($resolved.ToArray())
    return $script:FileRoots
}
function Get-FileRootByName {
    param([string]$Name)
    foreach ($root in $script:FileRoots) {
        if ($root.Name -eq $Name) { return $root }
    }
    return $null
}
function Resolve-AllowedPath {
    # Returns the full path if $RelativePath stays inside $RootPath
    # and no component below the root is a junction/symlink.
    # Returns $null otherwise. The root itself may be a junction
    # (the user explicitly allow-listed it).
    param([string]$RootPath, [string]$RelativePath)
    if ($null -eq $RelativePath) { $RelativePath = "" }
    $rel = $RelativePath -replace "/", "\"
    if ($rel -match "^[A-Za-z]:") { return $null }
    if ($rel.StartsWith("\")) { return $null }
    $segments = @($rel -split "\\" | Where-Object {
        $_ -ne "" -and $_ -ne "." })
    foreach ($seg in $segments) {
        if ($seg -eq "..") { return $null }
    }
    $rootFull = [System.IO.Path]::GetFullPath($RootPath).TrimEnd("\")
    if ($rootFull -match "^[A-Za-z]:$") { $rootFull += "\" }
    $candidate = $rootFull
    if ($segments.Count -gt 0) {
        $candidate = [System.IO.Path]::GetFullPath(
            (Join-Path $rootFull ($segments -join "\")))
    }
    $rootPrefix = $rootFull
    if (-not $rootPrefix.EndsWith("\")) { $rootPrefix += "\" }
    if ($candidate -ne $rootFull.TrimEnd("\") -and
            $candidate -ne $rootFull -and
            -not $candidate.StartsWith($rootPrefix,
                [System.StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }
    # Reject reparse points (junction/symlink) below the root so a
    # link inside the folder cannot escape the allow-list.
    $current = $rootFull
    foreach ($seg in $segments) {
        $current = Join-Path $current $seg
        if (Test-Path -LiteralPath $current) {
            try {
                $item = Get-Item -LiteralPath $current -Force `
                    -ErrorAction Stop
                if ($item.Attributes -band
                        [System.IO.FileAttributes]::ReparsePoint) {
                    return $null
                }
            } catch { return $null }
        } else {
            break
        }
    }
    return $candidate
}
function Invoke-FilesListRequest {
    param($Context, [string]$Origin)
    $query = $Context.Request.Url.Query
    $rootName = Get-QueryParam -Query $query -Name "root"
    $relPath = Get-QueryParam -Query $query -Name "path"
    if (-not $rootName) {
        $rootList = @($script:FileRoots | ForEach-Object {
            [ordered]@{ name = $_.Name; path = $_.Path } })
        Send-JsonObject -Context $Context -StatusCode 200 `
            -Origin $Origin -Object ([ordered]@{
                roots = $rootList
                maxUploadBytes = $script:MaxUploadBytes
            })
        return
    }
    $root = Get-FileRootByName -Name $rootName
    if (-not $root) {
        Send-JsonObject -Context $Context -StatusCode 404 `
            -Origin $Origin -Object ([ordered]@{
                error = "root_not_found"
                message = "許可フォルダが見つかりません。" })
        return
    }
    $target = Resolve-AllowedPath -RootPath $root.Path `
        -RelativePath $relPath
    if (-not $target -or
            -not (Test-Path -LiteralPath $target -PathType Container)) {
        Send-JsonObject -Context $Context -StatusCode 404 `
            -Origin $Origin -Object ([ordered]@{
                error = "not_found"
                message = "フォルダが見つかりません。" })
        return
    }
    $entries = New-Object System.Collections.ArrayList
    $truncated = $false
    try {
        $items = @(Get-ChildItem -LiteralPath $target -Force `
            -ErrorAction Stop | Sort-Object `
            @{ Expression = { -not $_.PSIsContainer } }, Name)
    } catch {
        Send-JsonObject -Context $Context -StatusCode 500 `
            -Origin $Origin -Object ([ordered]@{
                error = "list_failed"
                message = $_.Exception.Message })
        return
    }
    foreach ($item in $items) {
        if ($entries.Count -ge 2000) { $truncated = $true; break }
        $isReparse = [bool]($item.Attributes -band
            [System.IO.FileAttributes]::ReparsePoint)
        [void]$entries.Add([ordered]@{
            name = $item.Name
            isDir = [bool]$item.PSIsContainer
            size = $(if ($item.PSIsContainer) { $null }
                     else { [long]$item.Length })
            modified = $item.LastWriteTime.ToString("o")
            isLink = $isReparse
        })
    }
    Send-JsonObject -Context $Context -StatusCode 200 `
        -Origin $Origin -Object ([ordered]@{
            root = $root.Name
            path = $(if ($relPath) { $relPath } else { "" })
            entries = @($entries.ToArray())
            truncated = $truncated
            maxUploadBytes = $script:MaxUploadBytes
        })
}
function Invoke-FilesDownloadRequest {
    param($Context, [string]$Origin)
    $query = $Context.Request.Url.Query
    $rootName = Get-QueryParam -Query $query -Name "root"
    $relPath = Get-QueryParam -Query $query -Name "path"
    $root = Get-FileRootByName -Name $rootName
    if (-not $root -or -not $relPath) {
        Send-JsonObject -Context $Context -StatusCode 404 `
            -Origin $Origin -Object ([ordered]@{
                error = "not_found"
                message = "ファイルが見つかりません。" })
        return
    }
    $target = Resolve-AllowedPath -RootPath $root.Path `
        -RelativePath $relPath
    if (-not $target -or
            -not (Test-Path -LiteralPath $target -PathType Leaf)) {
        Send-JsonObject -Context $Context -StatusCode 404 `
            -Origin $Origin -Object ([ordered]@{
                error = "not_found"
                message = "ファイルが見つかりません。" })
        return
    }
    $response = $Context.Response
    $fileStream = $null
    try {
        $fileInfo = New-Object System.IO.FileInfo($target)
        $fileStream = [System.IO.File]::OpenRead($target)
        $response.StatusCode = 200
        $response.ContentType = "application/octet-stream"
        $encodedName = [System.Uri]::EscapeDataString($fileInfo.Name)
        $response.Headers["Content-Disposition"] =
            "attachment; filename*=UTF-8''" + $encodedName
        if (-not [string]::IsNullOrWhiteSpace($Origin) -and
                (Test-AllowedOrigin -Origin $Origin)) {
            $response.Headers["Access-Control-Allow-Origin"] = $Origin
            $response.Headers["Access-Control-Allow-Private-Network"] =
                "true"
            $response.Headers["Access-Control-Expose-Headers"] =
                "Content-Disposition"
            $response.Headers["Vary"] = "Origin"
        }
        $response.ContentLength64 = $fileInfo.Length
        $buffer = New-Object byte[] 65536
        while (($read = $fileStream.Read(
                $buffer, 0, $buffer.Length)) -gt 0) {
            $response.OutputStream.Write($buffer, 0, $read)
        }
    } catch {
        # Client disconnected mid-download etc.
    } finally {
        if ($fileStream) { try { $fileStream.Dispose() } catch { } }
        try { $response.OutputStream.Close() } catch { }
        try { $response.Close() } catch { }
    }
}
function Invoke-FilesUploadRequest {
    param($Context, [string]$Origin)
    $request = $Context.Request
    $query = $request.Url.Query
    $rootName = Get-QueryParam -Query $query -Name "root"
    $relPath = Get-QueryParam -Query $query -Name "path"
    $root = Get-FileRootByName -Name $rootName
    if (-not $root) {
        Send-JsonObject -Context $Context -StatusCode 404 `
            -Origin $Origin -Object ([ordered]@{
                error = "root_not_found"
                message = "許可フォルダが見つかりません。" })
        return
    }
    $dirTarget = Resolve-AllowedPath -RootPath $root.Path `
        -RelativePath $relPath
    if (-not $dirTarget -or
            -not (Test-Path -LiteralPath $dirTarget -PathType Container)) {
        Send-JsonObject -Context $Context -StatusCode 404 `
            -Origin $Origin -Object ([ordered]@{
                error = "not_found"
                message = "アップロード先フォルダが見つかりません。" })
        return
    }
    $rawName = $request.Headers["X-File-Name"]
    $fileName = $null
    if ($rawName) {
        try {
            $fileName = [System.Uri]::UnescapeDataString($rawName)
        } catch { $fileName = $rawName }
    }
    if ($fileName) {
        $fileName = [System.IO.Path]::GetFileName(
            ($fileName -replace "/", "\"))
    }
    if ([string]::IsNullOrWhiteSpace($fileName) -or
            $fileName -match '[<>:"/\\|?*]') {
        Send-JsonObject -Context $Context -StatusCode 400 `
            -Origin $Origin -Object ([ordered]@{
                error = "invalid_name"
                message = "ファイル名が不正です。" })
        return
    }
    if ($request.ContentLength64 -gt $script:MaxUploadBytes) {
        Send-JsonObject -Context $Context -StatusCode 413 `
            -Origin $Origin -Object ([ordered]@{
                error = "too_large"
                message = ("ファイルが大きすぎます（上限 {0} バイト）。" `
                    -f $script:MaxUploadBytes) })
        return
    }
    # Never overwrite: pick "name (1).ext" style unique name.
    $finalPath = Join-Path $dirTarget $fileName
    if (Test-Path -LiteralPath $finalPath) {
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($fileName)
        $ext = [System.IO.Path]::GetExtension($fileName)
        $n = 1
        do {
            $candidateName = "{0} ({1}){2}" -f $stem, $n, $ext
            $finalPath = Join-Path $dirTarget $candidateName
            $n++
        } while ((Test-Path -LiteralPath $finalPath) -and $n -lt 10000)
        $fileName = $candidateName
    }
    $tempPath = Join-Path $dirTarget (
        ".uploading-" + [Guid]::NewGuid().ToString("N") + ".tmp")
    $outStream = $null
    $total = [long]0
    $tooLarge = $false
    try {
        $outStream = [System.IO.File]::Create($tempPath)
        $buffer = New-Object byte[] 65536
        $inStream = $request.InputStream
        while (($read = $inStream.Read(
                $buffer, 0, $buffer.Length)) -gt 0) {
            $total += $read
            if ($total -gt $script:MaxUploadBytes) {
                $tooLarge = $true
                break
            }
            $outStream.Write($buffer, 0, $read)
        }
    } catch {
        if ($outStream) { try { $outStream.Dispose() } catch { } }
        try { Remove-Item -LiteralPath $tempPath -Force `
            -ErrorAction SilentlyContinue } catch { }
        Send-JsonObject -Context $Context -StatusCode 500 `
            -Origin $Origin -Object ([ordered]@{
                error = "upload_failed"
                message = $_.Exception.Message })
        return
    }
    if ($outStream) { try { $outStream.Dispose() } catch { } }
    if ($tooLarge) {
        try { Remove-Item -LiteralPath $tempPath -Force `
            -ErrorAction SilentlyContinue } catch { }
        Send-JsonObject -Context $Context -StatusCode 413 `
            -Origin $Origin -Object ([ordered]@{
                error = "too_large"
                message = ("ファイルが大きすぎます（上限 {0} バイト）。" `
                    -f $script:MaxUploadBytes) })
        return
    }
    try {
        Move-Item -LiteralPath $tempPath -Destination $finalPath
    } catch {
        try { Remove-Item -LiteralPath $tempPath -Force `
            -ErrorAction SilentlyContinue } catch { }
        Send-JsonObject -Context $Context -StatusCode 500 `
            -Origin $Origin -Object ([ordered]@{
                error = "upload_failed"
                message = $_.Exception.Message })
        return
    }
    Write-Host ("[files] アップロード受信: {0} ({1} バイト)" -f `
        $finalPath, $total)
    Send-JsonObject -Context $Context -StatusCode 200 `
        -Origin $Origin -Object ([ordered]@{
            ok = $true
            name = $fileName
            size = $total
            message = "アップロードしました（同名がある場合は自動リネーム）。"
        })
}
# Small native helper (compiled once per process, shared by all
# runspaces) for the search index: substring search over up to
# ~1M paths and streaming JSON(.gz) save/load are too slow in
# pure PowerShell loops. Everything degrades to PowerShell
# fallbacks when compilation is unavailable.
function Initialize-NativeHelper {
    if ($null -ne $script:SharedState.NativeAvailable) {
        return [bool]$script:SharedState.NativeAvailable
    }
    try {
        if (-not ([System.Management.Automation.PSTypeName]`
                "AoiMonitorNative").Type) {
            Add-Type -Language CSharp -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;
public static class AoiMonitorNative {
    public static string[] ToLowerArray(string[] values) {
        string[] result = new string[values.Length];
        for (int i = 0; i < values.Length; i++) {
            result[i] = values[i] == null ? "" :
                values[i].ToLowerInvariant();
        }
        return result;
    }
    public static int[] SearchPaths(string[] pathsLower,
            string[] terms, int limit, out int total) {
        List<int> hits = new List<int>();
        total = 0;
        for (int i = 0; i < pathsLower.Length; i++) {
            string p = pathsLower[i];
            bool ok = true;
            for (int t = 0; t < terms.Length; t++) {
                if (p.IndexOf(terms[t],
                        StringComparison.Ordinal) < 0) {
                    ok = false; break;
                }
            }
            if (ok) {
                total++;
                if (hits.Count < limit) hits.Add(i);
            }
        }
        return hits.ToArray();
    }
    // v1.8.3: fast JSON serialization for the metrics
    // snapshot. ConvertTo-Json in PS 5.1 took seconds (41s
    // under contention on the real PC) for this payload;
    // this walks plain hashtables/arrays/primitives in
    // native code. PSObject wrappers are unwrapped by
    // reflection so producer values cannot blow it up.
    public static string SerializeJson(object value) {
        StringBuilder sb = new StringBuilder(65536);
        WriteJsonValue(sb, value, 0);
        return sb.ToString();
    }
    static void WriteJsonValue(StringBuilder sb, object v,
            int depth) {
        if (v == null || depth > 12) { sb.Append("null"); return; }
        string str = v as string;
        if (str != null) { WriteJsonStringSb(sb, str); return; }
        if (v is bool) {
            sb.Append((bool)v ? "true" : "false"); return;
        }
        if (v is DateTime) {
            WriteJsonStringSb(sb,
                ((DateTime)v).ToString("o")); return;
        }
        System.Collections.IDictionary dict =
            v as System.Collections.IDictionary;
        if (dict != null) {
            // v1.8.4: snapshot the entries under SyncRoot
            // first. Producer data can contain synchronized
            // hashtables / ArrayLists that another runspace
            // mutates; enumerating them live threw
            // InvalidOperationException, which silently fell
            // back to PS 5.1 ConvertTo-Json and stalled the
            // collector for tens of seconds (2026-12-24
            // diagnostics: phase=json 46s, jsonMs=1).
            System.Collections.ArrayList entries =
                new System.Collections.ArrayList();
            try {
                lock (dict.SyncRoot) {
                    foreach (System.Collections.DictionaryEntry e
                            in dict) {
                        entries.Add(e);
                    }
                }
            } catch {
                try {
                    foreach (System.Collections.DictionaryEntry e
                            in dict) {
                        entries.Add(e);
                    }
                } catch { }
            }
            sb.Append('{');
            bool first = true;
            foreach (object rawEntry in entries) {
                System.Collections.DictionaryEntry e =
                    (System.Collections.DictionaryEntry)rawEntry;
                if (!first) sb.Append(',');
                first = false;
                try {
                    WriteJsonStringSb(sb,
                        e.Key == null ? "" : e.Key.ToString());
                } catch {
                    WriteJsonStringSb(sb, "");
                }
                sb.Append(':');
                try {
                    WriteJsonValue(sb, e.Value, depth + 1);
                } catch {
                    sb.Append("null");
                }
            }
            sb.Append('}');
            return;
        }
        System.Collections.IEnumerable seq =
            v as System.Collections.IEnumerable;
        if (seq != null) {
            System.Collections.ArrayList items =
                new System.Collections.ArrayList();
            System.Collections.ICollection coll =
                v as System.Collections.ICollection;
            try {
                if (coll != null) {
                    lock (coll.SyncRoot) {
                        foreach (object item in seq) {
                            items.Add(item);
                        }
                    }
                } else {
                    foreach (object item in seq) {
                        items.Add(item);
                        if (items.Count > 100000) break;
                    }
                }
            } catch { }
            sb.Append('[');
            bool first = true;
            foreach (object item in items) {
                if (!first) sb.Append(',');
                first = false;
                try {
                    WriteJsonValue(sb, item, depth + 1);
                } catch {
                    sb.Append("null");
                }
            }
            sb.Append(']');
            return;
        }
        if (v is char) {
            WriteJsonStringSb(sb, v.ToString()); return;
        }
        Type t = v.GetType();
        if (t.IsEnum) {
            sb.Append(Convert.ToInt64(v).ToString(
                System.Globalization.CultureInfo
                    .InvariantCulture));
            return;
        }
        if (t.IsPrimitive || v is decimal) {
            double d = Convert.ToDouble(v);
            if (double.IsNaN(d) || double.IsInfinity(d)) {
                sb.Append("null");
            } else if (v is float || v is double ||
                    v is decimal) {
                sb.Append(d.ToString("R",
                    System.Globalization.CultureInfo
                        .InvariantCulture));
            } else {
                sb.Append(Convert.ToInt64(v).ToString(
                    System.Globalization.CultureInfo
                        .InvariantCulture));
            }
            return;
        }
        // PSObject / PSCustomObject: serialize its note
        // properties; anything else becomes its string form.
        try {
            System.Reflection.PropertyInfo baseProp =
                t.GetProperty("BaseObject");
            if (baseProp != null) {
                object baseObj = baseProp.GetValue(v, null);
                if (baseObj != null && baseObj != v &&
                        baseObj.GetType().FullName !=
                          "System.Management.Automation.PSCustomObject") {
                    WriteJsonValue(sb, baseObj, depth + 1);
                    return;
                }
            }
            System.Reflection.PropertyInfo propsProp =
                t.GetProperty("Properties");
            if (propsProp != null) {
                System.Collections.IEnumerable props =
                    propsProp.GetValue(v, null) as
                    System.Collections.IEnumerable;
                if (props != null) {
                    sb.Append('{');
                    bool first = true;
                    foreach (object prop in props) {
                        Type pt = prop.GetType();
                        object name = pt.GetProperty("Name")
                            .GetValue(prop, null);
                        object val = null;
                        try {
                            val = pt.GetProperty("Value")
                                .GetValue(prop, null);
                        } catch { }
                        if (!first) sb.Append(',');
                        first = false;
                        WriteJsonStringSb(sb,
                            name == null ? "" :
                            name.ToString());
                        sb.Append(':');
                        WriteJsonValue(sb, val, depth + 1);
                    }
                    sb.Append('}');
                    return;
                }
            }
        } catch { }
        WriteJsonStringSb(sb, v.ToString());
    }
    static void WriteJsonStringSb(StringBuilder sb, string s) {
        sb.Append('"');
        foreach (char c in s) {
            switch (c) {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                case '\b': sb.Append("\\b"); break;
                case '\f': sb.Append("\\f"); break;
                default:
                    if (c < 0x20) {
                        sb.Append("\\u");
                        sb.Append(((int)c).ToString("x4"));
                    } else { sb.Append(c); }
                    break;
            }
        }
        sb.Append('"');
    }
    static void WriteJsonString(StreamWriter w, string s) {
        w.Write('"');
        foreach (char c in s) {
            switch (c) {
                case '"': w.Write("\\\""); break;
                case '\\': w.Write("\\\\"); break;
                case '\n': w.Write("\\n"); break;
                case '\r': w.Write("\\r"); break;
                case '\t': w.Write("\\t"); break;
                default:
                    if (c < 0x20) {
                        w.Write("\\u");
                        w.Write(((int)c).ToString("x4"));
                    } else { w.Write(c); }
                    break;
            }
        }
        w.Write('"');
    }
    public static void SaveIndex(string path, bool gzip,
            string indexedAt, string[] paths, long[] sizes,
            long[] modifiedTicks, bool[] isDir) {
        using (FileStream fs = new FileStream(path,
                FileMode.Create, FileAccess.Write)) {
            Stream stream = fs;
            GZipStream gz = null;
            if (gzip) {
                gz = new GZipStream(fs, CompressionMode.Compress);
                stream = gz;
            }
            using (StreamWriter w = new StreamWriter(stream,
                    new UTF8Encoding(false))) {
                w.Write("{\"indexedAt\":");
                WriteJsonString(w, indexedAt);
                w.Write(",\"count\":");
                w.Write(paths.Length);
                w.Write(",\"entries\":[");
                for (int i = 0; i < paths.Length; i++) {
                    if (i > 0) w.Write(',');
                    w.Write('[');
                    WriteJsonString(w, paths[i]);
                    w.Write(',');
                    w.Write(sizes[i]);
                    w.Write(',');
                    w.Write(modifiedTicks[i]);
                    w.Write(',');
                    w.Write(isDir[i] ? "true" : "false");
                    w.Write(']');
                }
                w.Write("]}");
            }
            if (gz != null) gz.Dispose();
        }
    }
    static string ReadJsonString(string text, ref int pos) {
        StringBuilder sb = new StringBuilder();
        pos++; // opening quote
        while (pos < text.Length) {
            char c = text[pos++];
            if (c == '"') break;
            if (c == '\\' && pos < text.Length) {
                char e = text[pos++];
                switch (e) {
                    case 'n': sb.Append('\n'); break;
                    case 'r': sb.Append('\r'); break;
                    case 't': sb.Append('\t'); break;
                    case 'u':
                        if (pos + 4 <= text.Length) {
                            sb.Append((char)Convert.ToInt32(
                                text.Substring(pos, 4), 16));
                            pos += 4;
                        }
                        break;
                    default: sb.Append(e); break;
                }
            } else { sb.Append(c); }
        }
        return sb.ToString();
    }
    static long ReadJsonLong(string text, ref int pos) {
        while (pos < text.Length &&
                (text[pos] == ' ' || text[pos] == ',' ||
                 text[pos] == '[')) pos++;
        int start = pos;
        if (pos < text.Length && text[pos] == '-') pos++;
        while (pos < text.Length &&
                char.IsDigit(text[pos])) pos++;
        long value = 0;
        long.TryParse(text.Substring(start, pos - start),
            out value);
        return value;
    }
    public static bool LoadIndex(string path, bool gzip,
            out string indexedAt, out string[] paths,
            out long[] sizes, out long[] modifiedTicks,
            out bool[] isDir) {
        indexedAt = null; paths = null; sizes = null;
        modifiedTicks = null; isDir = null;
        string text;
        using (FileStream fs = new FileStream(path,
                FileMode.Open, FileAccess.Read)) {
            Stream stream = fs;
            GZipStream gz = null;
            if (gzip) {
                gz = new GZipStream(fs,
                    CompressionMode.Decompress);
                stream = gz;
            }
            using (StreamReader r = new StreamReader(stream,
                    Encoding.UTF8)) {
                text = r.ReadToEnd();
            }
            if (gz != null) gz.Dispose();
        }
        int pos = text.IndexOf("\"indexedAt\"",
            StringComparison.Ordinal);
        if (pos >= 0) {
            pos = text.IndexOf(':', pos) + 1;
            while (pos < text.Length && text[pos] == ' ') pos++;
            if (pos < text.Length && text[pos] == '"') {
                indexedAt = ReadJsonString(text, ref pos);
            }
        }
        pos = text.IndexOf("\"entries\"",
            StringComparison.Ordinal);
        if (pos < 0) return false;
        pos = text.IndexOf('[', pos);
        if (pos < 0) return false;
        pos++;
        List<string> pathList = new List<string>();
        List<long> sizeList = new List<long>();
        List<long> tickList = new List<long>();
        List<bool> dirList = new List<bool>();
        while (pos < text.Length) {
            while (pos < text.Length &&
                    (text[pos] == ' ' || text[pos] == ',' ||
                     text[pos] == '\n' || text[pos] == '\r' ||
                     text[pos] == '\t')) pos++;
            if (pos >= text.Length || text[pos] == ']') break;
            if (text[pos] != '[') return false;
            pos++;
            while (pos < text.Length && text[pos] == ' ') pos++;
            if (pos >= text.Length || text[pos] != '"') {
                return false;
            }
            pathList.Add(ReadJsonString(text, ref pos));
            sizeList.Add(ReadJsonLong(text, ref pos));
            tickList.Add(ReadJsonLong(text, ref pos));
            while (pos < text.Length &&
                    (text[pos] == ' ' || text[pos] == ',')) pos++;
            bool dir = false;
            if (pos + 4 <= text.Length &&
                    text.Substring(pos, 4) == "true") {
                dir = true; pos += 4;
            } else if (pos + 5 <= text.Length &&
                    text.Substring(pos, 5) == "false") {
                pos += 5;
            }
            dirList.Add(dir);
            while (pos < text.Length && text[pos] != ']') pos++;
            if (pos < text.Length) pos++;
        }
        paths = pathList.ToArray();
        sizes = sizeList.ToArray();
        modifiedTicks = tickList.ToArray();
        isDir = dirList.ToArray();
        return true;
    }
}
"@
        }
        $script:SharedState.NativeAvailable = $true
    } catch {
        $script:SharedState.NativeAvailable = $false
    }
    return [bool]$script:SharedState.NativeAvailable
}

function ConvertTo-FastJson {
    # v1.8.3: native JSON serialization with ConvertTo-Json
    # fallback. The metrics snapshot is plain
    # hashtables/arrays/primitives by construction, which the
    # native serializer walks in well under 100ms; the PS 5.1
    # ConvertTo-Json needed seconds for the same payload and
    # was where the collector spent 41s on the real PC
    # (collectorPhase=json in the 2026-12-23 diagnostics).
    param($Value)
    # v1.8.4: NO ConvertTo-Json fallback. The v1.8.3 fallback
    # was silent and took tens of seconds on this payload, so
    # one native-serializer exception (e.g. a collection
    # mutated by another runspace mid-enumeration) froze
    # publishing while health still showed jsonMs=1 from the
    # previous cycle. A failure now returns a minimal
    # snapshot immediately and is counted in health
    # (collectorJsonFallbacks / collectorLastJsonError), so
    # the display keeps updating and the cause is visible.
    try {
        if (Initialize-NativeHelper) {
            return [AoiMonitorNative]::SerializeJson($Value)
        }
        throw "ネイティブ補助を利用できません"
    } catch {
        try {
            $script:SharedState.CollectorJsonFallbacks =
                [long]$script:SharedState.CollectorJsonFallbacks + 1
            $script:SharedState.CollectorLastJsonError =
                $_.Exception.Message
        } catch { }
        $message = $_.Exception.Message -replace '["\\]', " "
        return ('{"schema":1,"timestamp":"' +
            (Get-Date).ToString("o") +
            '","hostname":null,"uptimeSec":null,"os":null,' +
            '"cpu":null,"memory":null,"gpus":[],"network":null,' +
            '"disks":[],"processes":[],"topMemoryProcesses":[],' +
            '"battery":null,"system":null,"sensors":null,' +
            '"alerts":[],"agent":{"version":"' + $AgentVersion +
            '","port":' + $Port +
            ',"intervalMs":' + $script:IntervalMs +
            ',"collectionMs":"__COLLECTION_MS__",' +
            '"jsonMs":"__JSON_MS__","snapshotAgeMs":' +
            '"__SNAPSHOT_AGE_MS__","warnings":["JSON化に失敗' +
            'しました（最小スナップショットを表示中）: ' +
            $message + '"]}}')
    }
}

# ---------------------------------------------------------------- helpers

function Add-AgentWarning {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) { return }
    if (-not $script:Warnings.Contains($Message)) {
        [void]$script:Warnings.Add($Message)
    }
}

function Set-ProducerStat {
    # v1.8.2: per-producer last-write / loop count / last error,
    # surfaced in /api/health so a stalled producer is
    # identifiable without guessing. Cheap: one synchronized
    # hashtable write per producer cycle.
    param([string]$Name, [string]$ErrorMessage, [switch]$AttemptOnly)
    try {
        $stats = $script:SharedState.ProducerStats
        $entry = $null
        if ($stats.ContainsKey($Name)) { $entry = $stats[$Name] }
        if ($AttemptOnly) {
            # v1.8.6: record the attempt/error WITHOUT counting
            # it as a write. A CIM fetch that kept failing was
            # invisible in health (loops=1, lastError="") while
            # the section value aged for 351s.
            $stats[$Name] = @{
                LastWriteUtc   = $(if ($entry) {
                    $entry.LastWriteUtc } else { $null })
                Loops          = $(if ($entry -and $entry.Loops) {
                    [long]$entry.Loops } else { 0 })
                LastError      = $ErrorMessage
                LastAttemptUtc = [DateTime]::UtcNow
            }
            return
        }
        $loops = 1
        if ($entry -and $entry.Loops) {
            $loops = [long]$entry.Loops + 1
        }
        $stats[$Name] = @{
            LastWriteUtc   = [DateTime]::UtcNow
            Loops          = $loops
            LastError      = $ErrorMessage
            LastAttemptUtc = [DateTime]::UtcNow
        }
    } catch { }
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
        if ($state.Queue.Count -gt 200) { return }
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
    # v1.8.0: the collector never runs a producer inline, even
    # when the refresh workers are momentarily unavailable; the
    # job is queued and the last value (or default) is served.
    # Inline execution remains only inside refresh workers
    # (nested producer calls) and in synchronous fallback mode.
    if ($Async -and $ProducerName -and -not $script:InRefresher -and
        -not $script:SyncFallbackMode -and $script:RefreshState) {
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
$script:VolatileAgeMs = @{}
$script:VolatileSource = @{}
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
           Property = @("Name","Frequency_PerfTime","AvgDisksecPerRead","AvgDisksecPerRead_Base","AvgDisksecPerWrite","AvgDisksecPerWrite_Base") },
        @{ Key = "system"; ClassName = "Win32_PerfFormattedData_PerfOS_System"
           Property = @("ProcessorQueueLength","Processes","Threads","ContextSwitchesPersec","SystemCallsPersec") }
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
    # v1.8.3: reuse the catalog a previous reader generation
    # built. Enumerating every category is the expensive part
    # of resolution; losing it on every watchdog restart made
    # restarts self-perpetuating under contention.
    try {
        if ($script:SharedState.FastCatalogCache -and
            $script:SharedState.FastCatalogCacheUtc -and
            ([DateTime]::UtcNow -
                [DateTime]$script:SharedState.FastCatalogCacheUtc
            ).TotalMinutes -lt 30) {
            $script:FastCategoryCatalog =
                $script:SharedState.FastCatalogCache
            $script:FastCategoryCatalogUtc =
                [DateTime]$script:SharedState.FastCatalogCacheUtc
            return $script:FastCategoryCatalog
        }
    } catch { }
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
    try {
        $script:SharedState.FastCatalogCache =
            $script:FastCategoryCatalog
        $script:SharedState.FastCatalogCacheUtc =
            $script:FastCategoryCatalogUtc
    } catch { }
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
    # v1.8.3: called on every successful read; identical
    # repeats only churn shared state, so skip them.
    if ($script:FastPathDetail.Contains($Key)) {
        $existing = $script:FastPathDetail[$Key]
        if ($existing.status -eq $Status -and
            $existing.category -eq $Category -and
            $existing.method -eq $Method -and
            $existing.reason -eq $Reason) {
            return
        }
    }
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
        # v1.8.2: a counter that hung the reader twice is
        # permanently excluded (process lifetime); the section
        # keeps running fast without it, property stays null.
        try {
            $excludeKey = "{0}|{1}|{2}" -f $Key, $InstanceName,
                $property
            if ($script:SharedState.FastExcludedCounters.ContainsKey(
                    $excludeKey)) { continue }
        } catch { }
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
        # v1.8.3: a previous reader generation may already
        # have resolved this section; reuse it instead of
        # re-running (possibly catalog-wide) resolution.
        try {
            if ($script:SharedState.FastResolvedCache.ContainsKey(
                    $Key)) {
                $state.Resolved =
                    $script:SharedState.FastResolvedCache[$Key]
                $state.LastEnumerateUtc = [DateTime]::MinValue
            }
        } catch { }
    }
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
        try {
            $script:SharedState.FastResolvedCache[$Key] =
                $state.Resolved
        } catch { }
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


function Publish-VolatileRows {
    # Publish one section's rows into the shared volatile store
    # (v1.8.0). Called by the fast reader (performance-counter)
    # and by the per-section CIM workers (cim). The collector
    # only ever reads this store.
    param(
        [string]$Section,
        $Rows,
        [long]$DurationMs,
        [string]$Source
    )
    $entry = @{
        Rows       = @($Rows)
        ReadUtc    = [DateTime]::UtcNow
        DurationMs = $DurationMs
        Source     = $Source
    }
    if ($Section -eq "disk") {
        $script:SharedState.Volatile["diskFormatted"] = $entry
        if ($Source -eq "performance-counter") {
            # Latency rides on the formatted rows; no raw rows.
            $script:SharedState.Volatile["diskRaw"] = @{
                Rows = @(); ReadUtc = [DateTime]::UtcNow
                DurationMs = 0; Source = $Source
            }
        }
    } else {
        $script:SharedState.Volatile[$Section] = $entry
    }
}

function Invoke-VolatileFetch {
    # Collector side (v1.8.0): assemble the volatile sections
    # purely from the shared store. NO synchronous query of any
    # kind runs here -- not CIM, not PerformanceCounter, not an
    # external process -- so snapshot production cannot stall on
    # a hung counter or WMI provider. Sections are kept fresh by
    # the fast reader and, where that cannot run, by dedicated
    # per-section CIM workers; a hung worker only makes its own
    # section's value older, which is surfaced via ageMs and a
    # warning. Synchronous inline collection remains only in
    # the no-workers fallback mode.
    if ($script:SyncFallbackMode) {
        return Invoke-VolatileFetchInline
    }
    $results = @{}
    $fastCount = 0
    $script:VolatileAgeMs = @{}
    $script:VolatileSource = @{}
    $disabledParts = New-Object System.Collections.ArrayList
    $stuckParts = New-Object System.Collections.ArrayList
    $detailObject = $script:SharedState.FastDetailObject
    $staleLimitMs = [Math]::Max(5000, $script:IntervalMs * 10)
    $uptimeSec = ((Get-Date) - $script:StartedAtDate).TotalSeconds
    foreach ($section in @("cpu", "memory", "network", "disk")) {
        $storeKey = $section
        if ($section -eq "disk") { $storeKey = "diskFormatted" }
        $entry = $null
        try {
            if ($script:SharedState.Volatile.ContainsKey($storeKey)) {
                $entry = $script:SharedState.Volatile[$storeKey]
            }
        } catch { }
        $ageMs = $null
        if ($entry -and $entry.ReadUtc) {
            $ageMs = [long][Math]::Max(0, ([DateTime]::UtcNow -
                [DateTime]$entry.ReadUtc).TotalMilliseconds)
        }
        $script:VolatileAgeMs[$section] = $ageMs
        $source = $null
        if ($entry -and $entry.Source) { $source = [string]$entry.Source }
        $script:VolatileSource[$section] = $source
        if ($source) { $script:FastPathMap[$section] = $source }
        if ($source -eq "performance-counter") { $fastCount++ }
        if ($entry) {
            $results[$storeKey] = @{
                Instances  = @($entry.Rows)
                DurationMs = [long]$entry.DurationMs
                Error      = $null
                Timeout    = $false
                AgeMs      = $ageMs
                Source     = $source
            }
            if ($section -eq "disk") {
                $rawEntry = $null
                try {
                    if ($script:SharedState.Volatile.ContainsKey("diskRaw")) {
                        $rawEntry = $script:SharedState.Volatile["diskRaw"]
                    }
                } catch { }
                if ($rawEntry) {
                    $results["diskRaw"] = @{
                        Instances  = @($rawEntry.Rows)
                        DurationMs = [long]$rawEntry.DurationMs
                        Error      = $null
                        Timeout    = $false
                        AgeMs      = $ageMs
                        Source     = $source
                    }
                } else {
                    $results["diskRaw"] = @{
                        Instances = @(); DurationMs = 0
                        Error = $null; Timeout = $false
                        AgeMs = $ageMs; Source = $source
                    }
                }
            }
            if ($null -ne $ageMs -and $ageMs -gt $staleLimitMs) {
                $staleMessage = ("{0} の値が{1}秒前から" +
                    "更新されていません。") -f $section,
                    [Math]::Round($ageMs / 1000)
                # v1.8.2: name the exact counter the fast
                # reader is stuck on, when known.
                try {
                    $crumb = $script:SharedState.FastBreadcrumb
                    if ($crumb -and $crumb.Section -eq $section) {
                        $crumbAge = [Math]::Round(
                            ([DateTime]::UtcNow -
                                [DateTime]$crumb.SinceUtc
                            ).TotalSeconds)
                        $staleMessage += (" 高速取得は {0} / {1}" +
                            " で約{2}秒停止中です。") -f
                            $crumb.Phase, $crumb.Counter,
                            $crumbAge
                    }
                } catch { }
                Add-AgentWarning $staleMessage
            }
        } else {
            $results[$storeKey] = @{
                Instances = @(); DurationMs = 0
                Error = "揮発性カウンターの準備中です"
                Timeout = $false; AgeMs = $null; Source = $null
            }
            if ($section -eq "disk") {
                $results["diskRaw"] = @{
                    Instances = @(); DurationMs = 0
                    Error = "揮発性カウンターの準備中です"
                    Timeout = $false; AgeMs = $null; Source = $null
                }
            }
            if ($uptimeSec -gt 20) {
                Add-AgentWarning (("{0} の値をまだ取得できて" +
                    "いません。") -f $section)
            }
        }
        # Fast-path health warnings (disabled / unresolved),
        # independent of which source produced the value.
        $disabled = Get-FastDisabledEntry -Section $section
        if ($disabled) {
            $remainMin = [Math]::Max(1, [Math]::Ceiling(
                ([DateTime]$disabled.UntilUtc -
                    [DateTime]::UtcNow).TotalMinutes))
            [void]$disabledParts.Add(
                ("{0}（約{1}分後に再試行）" -f $section, $remainMin))
        } elseif ($source -ne "performance-counter") {
            $fastEntry = $null
            try {
                if ($script:SharedState.FastRows.ContainsKey($section)) {
                    $fastEntry = $script:SharedState.FastRows[$section]
                }
            } catch { }
            if ($fastEntry -and $fastEntry.Error -and
                [int]$fastEntry.ErrorStreak -ge 2) {
                $reason = $null
                if ($detailObject -and $detailObject.Contains($section)) {
                    $reason = $detailObject[$section].reason
                }
                if (-not $reason) { $reason = [string]$fastEntry.Error }
                $shortReason = ($reason -split " 試行:")[0]
                [void]$stuckParts.Add(
                    ("{0}: {1}" -f $section, $shortReason))
            }
        }
    }
    # System counters from the shared store.
    try {
        $systemEntry = $null
        if ($script:SharedState.Volatile.ContainsKey("system")) {
            $systemEntry = $script:SharedState.Volatile["system"]
        }
        if ($systemEntry -and $systemEntry.ReadUtc -and
            ([DateTime]::UtcNow -
                [DateTime]$systemEntry.ReadUtc).TotalMilliseconds -le
                [Math]::Max(3000, $script:IntervalMs * 6)) {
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
                $script:FastSystemUtc = [DateTime]$systemEntry.ReadUtc
            }
        }
    } catch { }
    if ($disabledParts.Count -gt 0) {
        Add-AgentWarning (("高速取得の一部を一時停止中です（{0}）。" +
            "その項目はCIM取得で代替中です。") -f
            (@($disabledParts.ToArray()) -join "、"))
    }
    if ($stuckParts.Count -gt 0) {
        Add-AgentWarning (("高速取得を使えません（{0}）。" +
            "CIM取得で代替中です。") -f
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
    $script:SharedState.PoolState = "async-sections"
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
        # v1.8.3: fast reader at AboveNormal (with collector).
        # v1.8.1: volatile producers run at Normal priority.
        # Scan/index jobs are Lowest + duty-cycled (see
        # Wait-HeavyJobTurn); when everything was BelowNormal,
        # the tight scan/index loops starved this reader and
        # the CIM workers for tens of seconds on the real PC.
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::AboveNormal
    } catch { }
    $baseOrder = @("memory", "cpu", "system", "disk", "network")
    $cycleCount = 0
    $enabled = @{}
    $successCycles = @{}
    foreach ($section in $baseOrder) {
        $enabled[$section] = $false
        $successCycles[$section] = 0
        # v1.8.3: publish a pending state for every section
        # up front, so health/UI never show only the sections
        # the reader happened to reach before a restart.
        $sharedDetail = $script:SharedState.FastDetailObject
        if (-not $script:FastPathDetail.Contains($section) -and
            -not ($sharedDetail -and
                $sharedDetail.Contains($section) -and
                $sharedDetail[$section].status -eq
                    "performance-counter")) {
            Set-FastDetail -Key $section -Status "pending" `
                -Category $null -Method $null `
                -Reason "高速取得の解決待ち（CIM取得で代替中）" `
                -Matched 0 -Missing @()
        }
    }
    try {
    while (-not $script:SharedState.Stop -and
           [int]$script:SharedState.FastReaderGeneration -eq
               $FastReaderGeneration) {
        $loopStart = [DateTime]::UtcNow
        $script:SharedState.FastReaderHeartbeatUtc = [DateTime]::UtcNow
        # v1.8.2: rotate the read order each cycle. With a fixed
        # order, a hang in cpu starved disk/network on every
        # restart (memory updated, the rest never did -- the
        # v1.8.1 real-PC symptom).
        $cycleCount++
        $offset = $cycleCount % $baseOrder.Count
        $order = @($baseOrder[$offset..($baseOrder.Count - 1)])
        if ($offset -gt 0) {
            $order += @($baseOrder[0..($offset - 1)])
        }
        # Stage in one pending section per cycle, in fixed
        # base order (v1.8.6): rotating the staging scan could
        # leave the last sections "pending" indefinitely when
        # earlier sections kept being re-staged after disables.
        foreach ($section in $baseOrder) {
            if ($enabled[$section]) { continue }
            if (Get-FastDisabledEntry -Section $section) {
                Set-FastDetail -Key $section -Status "disabled" `
                    -Category $null -Method $null `
                    -Reason "停止検知のため一時無効化中（自動再試行します）" `
                    -Matched 0 -Missing @()
                continue
            }
            $enabled[$section] = $true
            $sharedDetail2 = $script:SharedState.FastDetailObject
            if (-not ($sharedDetail2 -and
                    $sharedDetail2.Contains($section) -and
                    $sharedDetail2[$section].status -eq
                        "performance-counter")) {
                Set-FastDetail -Key $section -Status "staging" `
                    -Category $null -Method $null `
                    -Reason "段階的に有効化中" -Matched 0 -Missing @()
            }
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
                $script:SharedState.FastReaderHeartbeatUtc =
                    [DateTime]::UtcNow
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
                Publish-VolatileRows -Section $section -Rows $rows `
                    -DurationMs ([long]$watch.ElapsedMilliseconds) `
                    -Source "performance-counter"
                try {
                    $script:SharedState.FastSectionWriteUtc[$section] =
                        [DateTime]::UtcNow
                    $script:SharedState.FastReaderLastWriteUtc =
                        [DateTime]::UtcNow
                } catch { }
                Set-ProducerStat -Name ("fast:" + $section)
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
                    } else {
                        # v1.8.5: unresolved sections (memory
                        # stayed "pending" with no reason in
                        # the 2026-12-24 diagnostics) must
                        # surface why resolution failed.
                        Set-FastDetail -Key $section `
                            -Status "unresolved" `
                            -Category $null -Method $null `
                            -Reason $message -Matched 0 `
                            -Missing @()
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
                Set-ProducerStat -Name ("fast:" + $section) `
                    -ErrorMessage $message
            }
        }
        Set-FastBreadcrumb -Section $null -Phase $null -Counter $null
        $script:SharedState.FastReaderHeartbeatUtc = [DateTime]::UtcNow
        try {
            $script:SharedState.FastReaderCycleCount =
                [long]$script:SharedState.FastReaderCycleCount + 1
        } catch { }
        $elapsedMs = ([DateTime]::UtcNow - $loopStart).TotalMilliseconds
        $sleepMs = $script:IntervalMs - $elapsedMs
        if ($sleepMs -lt 0) { $sleepMs = 0 }
        # v1.8.6: hard cap, same as the collector wait. An
        # uncapped sleep whose slices keep refreshing the
        # heartbeat looks exactly like the real-PC symptom
        # (heartbeatAgeMs=0, no writes for 351s).
        if ($sleepMs -gt $script:IntervalMs) {
            $sleepMs = $script:IntervalMs
        }
        $slept = 0
        while ($slept -lt $sleepMs -and
               -not $script:SharedState.Stop) {
            $slice = [Math]::Min(50, $sleepMs - $slept)
            Start-Sleep -Milliseconds $slice
            $slept += $slice
            $script:SharedState.FastReaderHeartbeatUtc =
                [DateTime]::UtcNow
        }
    }
    } catch {
        # v1.8.0: never die silently. The watchdog restarts the
        # reader with exponential backoff; the reason stays in
        # the console log and /api/health fastReaderLastError.
        if ([int]$script:SharedState.FastReaderGeneration -eq
                $FastReaderGeneration -and
            -not $script:SharedState.Stop) {
            $message = $_.Exception.Message
            try {
                $script:SharedState.FastReaderLastError = [ordered]@{
                    message = $message
                    atUtc   = [DateTime]::UtcNow.ToString("o")
                }
            } catch { }
            try {
                Write-Host (("[fastpath] 高速リーダーが例外で" +
                    "停止しました: {0}") -f $message) `
                    -ForegroundColor Yellow
            } catch { }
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
    if (-not $script:SyncFallbackMode) {
        # v1.8.0: the collector never queries CIM itself. The
        # per-section CIM workers keep the store fresh; until
        # they do, show the previous value or nothing.
        if ($script:LastVolatile.ContainsKey($Key)) {
            return @($script:LastVolatile[$Key])
        }
        if ($Prefetched -and $Prefetched.ContainsKey($Key) -and
            $Prefetched[$Key].Error) {
            throw $Prefetched[$Key].Error
        }
        throw "揮発性カウンターの準備中です: $Key"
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
        $systemResult = Get-CachedValue -Key "perfos-system" -Seconds 5 -Async -ProducerName "Produce-PerfOsSystem"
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
    $clockResult = Get-CachedValue -Key "cpu-clock" -Seconds 10 -Async -ProducerName "Produce-CpuClock" -ProducerArgs @{ MaxClockMHz = $(if ($SystemInfo -and $SystemInfo.MaxClockMHz) { [int]$SystemInfo.MaxClockMHz } else { 0 }) }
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

    $pageFileResult = Get-CachedValue -Key "page-files" -Seconds 30 -Async -ProducerName "Produce-PageFiles"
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
    return Get-CachedValue -Key "gpu" -Seconds 2 -Async -ProducerName "Produce-Gpu"
}

# ----------------------------------------------------------------- network

function Get-NetworkStatic {
    return Get-CachedValue -Key "network-static" -Seconds 60 -Async -ProducerName "Produce-NetworkStatic"
}

function Get-GatewayLatency {
    param([string]$Gateway)
    if ([string]::IsNullOrWhiteSpace($Gateway)) { return $null }
    $result = Get-CachedValue -Key "gateway-ping" -Seconds 10 -Async -ProducerName "Produce-GatewayPing" -ProducerArgs @{ Gateway = $Gateway }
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
    $rawResult = Get-CachedValue -Key "network-raw-totals" -Seconds 10 -Async -ProducerName "Produce-NetworkRawTotals"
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

    $tcpResult = Get-CachedValue -Key "tcp-connections" -Seconds 5 -Async -ProducerName "Produce-TcpConnections"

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
                Hardware  = $hardware
                TempC     = $null
                TempExact = $null
                TempOther = $null
                UsedPct   = $null
                TotalGB   = $null
            }
        }
        $group = $groups[$hardware]
        if ($item.type -eq "Temperature" -and
            $item.name -match "Temperature|温度" -and
            $null -ne $item.value) {
            # v1.8.1: NVMe devices expose several temperature
            # sensors (composite, sensor #2, warning/critical
            # thresholds such as 85C). Last-wins picked the
            # threshold. Prefer the exact "Temperature"/"温度"
            # sensor, exclude threshold-ish names, and take
            # the minimum of the rest.
            $v = [double]$item.value
            $sensorName = [string]$item.name
            if ($v -gt 0 -and $v -lt 90 -and
                $sensorName -notmatch
                    "Warning|Critical|Threshold|上限|警告|限界") {
                if ($sensorName -match
                        "^\s*(Temperature|温度)\s*$") {
                    if ($null -eq $group.TempExact) {
                        $group.TempExact = $v
                    }
                } elseif ($null -eq $group.TempOther -or
                        $v -lt $group.TempOther) {
                    $group.TempOther = $v
                }
            }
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
        $group.TempC = $group.TempExact
        if ($null -eq $group.TempC) {
            $group.TempC = $group.TempOther
        }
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
                "smartctlのアクセスが拒否されました（Error=5）。" +
                "エージェントを管理者として実行すると取得できる" +
                "可能性があります。") -f
                (@($noTemp.ToArray()) -join "、"))
        }
        if ($tempOnly.Count -gt 0) {
            Add-AgentWarning (("消耗度を取得できないディスクがあります（{0}）。" +
                "温度はLibre Hardware Monitorで取得できています。" +
                "smartctlのアクセスが拒否されました（Error=5）。" +
                "エージェントを管理者として実行すると取得できる" +
                "可能性があります。") -f
                (@($tempOnly.ToArray()) -join "、"))
        }
    }
    return @($disks.ToArray())
}

# ------------------------------------------------------- processes / battery

function Get-ProcessMetrics {
    return Get-CachedValue -Key "processes" -Seconds 3 -Async -ProducerName "Produce-Processes"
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
    $result = Get-CachedValue -Key "lhm-sensors" -Seconds 3 -Async -ProducerName "Produce-LhmSensors" -AlternateMode "NoSensors" -AlternateSeconds 10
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
    # v1.8.2: phase breadcrumb so /api/health shows exactly
    # where the collector is if a cycle ever stalls.
    $setPhase = {
        param([string]$Phase)
        try {
            $script:SharedState.CollectorPhase = @{
                Phase    = $Phase
                SinceUtc = [DateTime]::UtcNow
                Generation = $CollectorGeneration
            }
        } catch { }
    }
    & $setPhase "system-info"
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
    & $setPhase "volatile-fetch"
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
    & $setPhase "cpu-merge"
    $cpu = Get-CpuMetrics -SystemInfo $systemInfo -Prefetched $prefetched
    $breakdown.cpuMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["cpu"]; $sectionWatch.Restart()
    $memory = Get-MemoryMetrics -SystemInfo $systemInfo -Prefetched $prefetched
    $breakdown.memoryMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["memory"]; $sectionWatch.Restart()
    & $setPhase "gpu"
    $gpuResult = Get-GpuMetrics
    $breakdown.gpuMs = [long]$sectionWatch.ElapsedMilliseconds; $sectionWatch.Restart()
    $gpus = @()
    if ($gpuResult -and $gpuResult.Gpus) { $gpus = @($gpuResult.Gpus) }
    $network = Get-NetworkMetrics -Prefetched $prefetched
    $breakdown.networkMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["network"]; $sectionWatch.Restart()
    & $setPhase "sensors"
    $sensors = Get-SensorMetrics
    $breakdown.sensorsMs = [long]$sectionWatch.ElapsedMilliseconds; $sectionWatch.Restart()
    & $setPhase "disk-merge"
    $disks = @(Get-DiskMetrics -Prefetched $prefetched -Sensors $sensors)
    $breakdown.diskMs = [long]$sectionWatch.ElapsedMilliseconds +
        [long]$jobMs["diskFormatted"] + [long]$jobMs["diskRaw"]
    $sectionWatch.Restart()
    $alerts = @(Get-DiskAlerts -Disks $disks)
    # Publish the disk summary for the history recorder (pure
    # memory hand-off; file IO happens in its own runspace).
    try {
        $summary = New-Object System.Collections.ArrayList
        foreach ($disk in $disks) {
            $freePercent = $null
            if ($null -ne $disk.sizeBytes -and
                $null -ne $disk.freeBytes -and
                [long]$disk.sizeBytes -gt 0) {
                $freePercent = [Math]::Round(
                    [double]$disk.freeBytes /
                    [double]$disk.sizeBytes * 100.0, 2)
            }
            [void]$summary.Add(@{
                letter       = $(if (@($disk.letters).Count -gt 0) {
                    [string]$disk.letters[0] } else { $null })
                freeBytes    = $disk.freeBytes
                totalBytes   = $disk.sizeBytes
                freePercent  = $freePercent
                temperatureC = $disk.temperatureC
                temperatureSource = $disk.temperatureSource
                wearPercent  = $disk.wearPercent
                health       = $disk.health
                powerOnHours = $disk.powerOnHours
            })
        }
        $script:SharedState.DiskSummary = @($summary.ToArray())
    } catch { }
    & $setPhase "processes"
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

    $sectionTotal = $breakdown.cpuMs + $breakdown.memoryMs +
        $breakdown.gpuMs + $breakdown.networkMs + $breakdown.diskMs +
        $breakdown.processMs + $breakdown.systemMs +
        $breakdown.sensorsMs
    $breakdown.otherMs = [long][Math]::Max(0,
        $stopwatch.ElapsedMilliseconds - $sectionTotal)

    # fastPathDetail with per-section value freshness (ageMs)
    # and producing source (v1.8.0).
    $fastPathDetailMerged = [ordered]@{}
    $detailSource = $script:SharedState.FastDetailObject
    if (-not $detailSource) { $detailSource = $script:FastPathDetail }
    foreach ($section in @("cpu", "memory", "network", "disk",
            "system")) {
        $entry = [ordered]@{
            status = $null; category = $null; method = $null
            matched = $null; missing = @(); reason = $null
        }
        if ($detailSource -and $detailSource.Contains($section)) {
            $original = $detailSource[$section]
            foreach ($key in @($original.Keys)) {
                $entry[$key] = $original[$key]
            }
        }
        if ($section -eq "system") {
            $systemAgeMs = $null
            try {
                if ($script:SharedState.Volatile.ContainsKey("system")) {
                    $systemEntry =
                        $script:SharedState.Volatile["system"]
                    if ($systemEntry.ReadUtc) {
                        $systemAgeMs = [long][Math]::Max(0,
                            ([DateTime]::UtcNow -
                                [DateTime]$systemEntry.ReadUtc
                            ).TotalMilliseconds)
                    }
                    $entry["source"] = $systemEntry.Source
                }
            } catch { }
            $entry["ageMs"] = $systemAgeMs
        } else {
            $entry["ageMs"] = $script:VolatileAgeMs[$section]
            $entry["source"] = $script:VolatileSource[$section]
        }
        if (-not $entry.status -and $entry.source) {
            $entry.status = $entry.source
        }
        if (-not $entry.status) {
            # v1.8.3: every section always reports a state,
            # even before the fast reader first touches it.
            $entry.status = "pending"
            if (-not $entry.reason) {
                $entry.reason = "高速取得の解決待ち（CIM取得で代替中）"
            }
        }
        $fastPathDetailMerged[$section] = $entry
    }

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
        alerts    = @($alerts)
        agent     = [ordered]@{
            version      = $AgentVersion
            port         = $Port
            intervalMs   = $script:IntervalMs
            startedAt    = $script:StartedAt
            # Placeholder: replaced after ConvertTo-Json so the
            # reported collection time includes serialization
            # (v1.8.0 stopped the watch before it, hiding the
            # real collector cycle length).
            collectionMs = "__COLLECTION_MS__"
            jsonMs = "__JSON_MS__"
            collectionBreakdown = $breakdown
            collectionMode = $collectionMode
            fastPath     = $script:FastPathMap
            fastPathDetail = $fastPathDetailMerged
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

    & $setPhase "json"
    # v1.8.3: native serialization (see ConvertTo-FastJson).
    # PS 5.1 ConvertTo-Json was the 41s collector stall.
    $jsonWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $json = ConvertTo-FastJson -Value $metrics
    $jsonWatch.Stop()
    $jsonMs = [long]$jsonWatch.ElapsedMilliseconds
    try {
        $script:SharedState.CollectorJsonMs = $jsonMs
        if ($null -eq $script:SharedState.CollectorJsonMaxMs -or
            $jsonMs -gt
                [long]$script:SharedState.CollectorJsonMaxMs) {
            $script:SharedState.CollectorJsonMaxMs = $jsonMs
        }
        $script:SharedState.SnapshotBytes =
            [System.Text.Encoding]::UTF8.GetByteCount($json)
    } catch { }
    $totalMs = [long]$stopwatch.ElapsedMilliseconds
    try {
        $script:SharedState.CollectorAssembleMs =
            [long][Math]::Max(0, $totalMs - $jsonMs)
    } catch { }
    $json = $json.Replace('"collectionMs":"__COLLECTION_MS__"',
        '"collectionMs":' + [string]$totalMs)
    $json = $json.Replace('"jsonMs":"__JSON_MS__"',
        '"jsonMs":' + [string]$jsonMs)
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
        # v1.8.3: the collector outranks producers/heavy jobs;
        # its cycle is assembly + JSON only and must not be
        # starved by scan/index/WMI contention.
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::AboveNormal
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
                    $volatileMissing = @(
                        @("cpu", "memory", "network",
                            "diskFormatted") | Where-Object {
                            -not $script:SharedState.Volatile.`
                                ContainsKey($_) })
                    if ($missing.Count -eq 0 -and
                        $volatileMissing.Count -eq 0) { break }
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
                # v1.8.4: phase细分. "json" previously covered
                # everything after assembly (publish + wait
                # included), which hid where the collector
                # actually spent 46s.
                try {
                    $script:SharedState.CollectorPhase = @{
                        Phase = "publish"
                        SinceUtc = [DateTime]::UtcNow
                        Generation = $myGeneration }
                } catch { }
                $publishWatch =
                    [System.Diagnostics.Stopwatch]::StartNew()
                # v1.8.2: real cycle time (assembly + publish),
                # for /api/health and the 60s console summary.
                $cycleMs = [long]((Get-Date) -
                    $loopStart).TotalMilliseconds
                $script:SharedState.CollectorCycleMs = $cycleMs
                if ($null -eq
                        $script:SharedState.CollectorCycleMaxMs -or
                    $cycleMs -gt
                        [long]$script:SharedState.CollectorCycleMaxMs) {
                    $script:SharedState.CollectorCycleMaxMs =
                        $cycleMs
                }
                $script:SharedState.CollectorPublishCount =
                    [long]$script:SharedState.CollectorPublishCount + 1
                Set-ProducerStat -Name "collector"
                $script:SharedState.Json = $json
                $script:SharedState.SnapshotUtc = [DateTime]::UtcNow
                $script:SharedState.LastCollectionUtc =
                    [DateTime]::UtcNow
                $script:SharedState.CollectorHeartbeatUtc =
                    [DateTime]::UtcNow
                $script:SharedState.Ready = $true
                $script:SharedState.Error = $null
                $script:SharedState.ConsecutiveErrors = 0
                $publishWatch.Stop()
                try {
                    $script:SharedState.CollectorPhaseMs =
                        [ordered]@{
                            assembleMs =
                                $script:SharedState.CollectorAssembleMs
                            jsonMs =
                                $script:SharedState.CollectorJsonMs
                            publishMs = [long]$publishWatch.ElapsedMilliseconds
                            waitMs = $script:CollectorLastWaitMs
                        }
                } catch { }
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
        # v1.8.5: the wait is hard-capped at IntervalMs and
        # measured with a stopwatch deadline. The 2026-12-24
        # diagnostics showed phase=wait for 30s even though
        # this sleep could only ever request <=500ms: the
        # phase label was left over from a watchdog-abandoned
        # generation while its replacement was still parsing
        # this script, and/or the thread was starved. The
        # measured wait + generation tag + the inline publish
        # fallback in the HTTP handler now make that visible
        # and harmless.
        $elapsedMs = ((Get-Date) - $loopStart).TotalMilliseconds
        $sleepMs = $script:IntervalMs - $elapsedMs
        if ($sleepMs -gt $script:IntervalMs) {
            $sleepMs = $script:IntervalMs
        }
        if ($sleepMs -lt 0) { $sleepMs = 0 }
        try {
            $script:SharedState.CollectorPhase = @{
                Phase = "wait"; SinceUtc = [DateTime]::UtcNow
                Generation = $myGeneration }
            $script:SharedState.CollectorHeartbeatUtc =
                [DateTime]::UtcNow
        } catch { }
        $waitWatch =
            [System.Diagnostics.Stopwatch]::StartNew()
        while ($waitWatch.ElapsedMilliseconds -lt $sleepMs -and
               -not $script:SharedState.Stop -and
               [int]$script:SharedState.ActiveGeneration -eq
                   $myGeneration) {
            $slice = [Math]::Min(50,
                $sleepMs - $waitWatch.ElapsedMilliseconds)
            if ($slice -le 0) { break }
            Start-Sleep -Milliseconds ([int][Math]::Ceiling($slice))
            try {
                $script:SharedState.CollectorHeartbeatUtc =
                    [DateTime]::UtcNow
            } catch { }
        }
        $waitWatch.Stop()
        $script:CollectorLastWaitMs =
            [long]$waitWatch.ElapsedMilliseconds
        try {
            $script:SharedState.CollectorWaitMs =
                [long]$waitWatch.ElapsedMilliseconds
            if ($null -eq
                    $script:SharedState.CollectorWaitMaxMs -or
                $waitWatch.ElapsedMilliseconds -gt
                    [long]$script:SharedState.CollectorWaitMaxMs) {
                $script:SharedState.CollectorWaitMaxMs =
                    [long]$waitWatch.ElapsedMilliseconds
            }
        } catch { }
    }
}

# ------------------------------------------------- CIM section workers
# v1.8.0: one dedicated runspace per volatile section (+ system)
# runs the CIM fallback queries. The collector never queries
# anything itself; it assembles snapshots from the shared
# volatile store. A CIM query that hangs (observed on the
# reference PC: mixed -> 7-11s stall -> serial) therefore only
# makes its own section older. The watchdog abandons (BeginStop,
# never synchronous Stop/Close) and restarts a worker whose
# in-flight query exceeds the limit, with exponential backoff;
# the generation guard stops an abandoned worker from publishing
# stale rows if it ever wakes up.

function Set-CimStatus {
    param(
        [string]$Section,
        $InFlightSinceUtc,
        $LastFetchUtc,
        [string]$ErrorMessage,
        [int]$ErrorStreak,
        $LastFetchDurationMs
    )
    try {
        # v1.8.4: preserve last fetch duration when a caller
        # (heartbeat during wait) does not supply one.
        if ($null -eq $LastFetchDurationMs -and
            $script:SharedState.CimStatus.ContainsKey($Section)) {
            $LastFetchDurationMs =
                $script:SharedState.CimStatus[$Section].LastFetchDurationMs
        }
        # v1.8.6: a heartbeat/loop-top call passing no error
        # must not erase the last fetch error while the streak
        # is nonzero -- health kept reading error="" for a
        # section that had not fetched in 351s.
        if (-not $ErrorMessage -and $ErrorStreak -gt 0 -and
            $script:SharedState.CimStatus.ContainsKey($Section)) {
            $ErrorMessage =
                $script:SharedState.CimStatus[$Section].Error
        }
        $script:SharedState.CimStatus[$Section] = @{
            HeartbeatUtc     = [DateTime]::UtcNow
            InFlightSinceUtc = $InFlightSinceUtc
            LastFetchUtc     = $LastFetchUtc
            Error            = $ErrorMessage
            ErrorStreak      = $ErrorStreak
            LastFetchDurationMs = $LastFetchDurationMs
            Generation       = $CimGeneration
        }
    } catch { }
}

function Invoke-CimWorkerLoop {
    param([string]$Section)
    try {
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::Normal
    } catch { }
    $jobKeys = @($Section)
    if ($Section -eq "disk") {
        $jobKeys = @("diskFormatted", "diskRaw")
    }
    $definitions = @{}
    foreach ($definition in @(Get-VolatileJobDefinitions)) {
        $definitions[$definition.Key] = $definition
    }
    $errorStreak = 0
    $lastFetchUtc = $null
    $lastFetchDurationMs = $null
    $freshLimitMs = [Math]::Max(2000, $script:IntervalMs * 4)
    # v1.8.2: CIM fallback pacing. Five workers querying WMI
    # every 500ms (plus ~10 refresh producers) saturated the
    # WMI provider on the real PC: every query took ~270ms+
    # and producers stalled for tens of seconds. Fallback
    # values only need ~2s freshness; stagger the sections so
    # they never fire in the same instant.
    $minFetchIntervalMs = 2000
    $lastFetchStartUtc = [DateTime]::MinValue
    $staggerMs = switch ($Section) {
        "cpu" { 0 } "memory" { 400 } "network" { 800 }
        "disk" { 1200 } default { 1600 }
    }
    Start-Sleep -Milliseconds $staggerMs
    while (-not $script:SharedState.Stop -and
           [int]$script:SharedState.CimGeneration[$Section] -eq
               $CimGeneration) {
      try {
        $loopStart = [DateTime]::UtcNow
        Set-CimStatus -Section $Section -InFlightSinceUtc $null `
            -LastFetchUtc $lastFetchUtc -ErrorMessage $null `
            -ErrorStreak $errorStreak
        # Skip while the fast reader is supplying this section.
        $fastFresh = $false
        try {
            $fastEntry = $null
            if ($script:SharedState.FastRows.ContainsKey($Section)) {
                $fastEntry = $script:SharedState.FastRows[$Section]
            }
            if ($fastEntry -and -not $fastEntry.Error -and
                $fastEntry.ReadUtc -and
                ([DateTime]::UtcNow -
                    [DateTime]$fastEntry.ReadUtc).TotalMilliseconds -le
                    $freshLimitMs -and
                -not (Get-FastDisabledEntry -Section $Section)) {
                $fastFresh = $true
            }
        } catch { }
        # Defensive (v1.8.1): if the published volatile value is
        # stale, query via CIM even when FastRows look fresh --
        # the store is what the UI sees.
        if ($fastFresh) {
            try {
                $storeKey = $Section
                if ($Section -eq "disk") {
                    $storeKey = "diskFormatted"
                }
                if ($script:SharedState.Volatile.ContainsKey(
                        $storeKey)) {
                    $volatileEntry =
                        $script:SharedState.Volatile[$storeKey]
                    if ($volatileEntry.ReadUtc -and
                        ([DateTime]::UtcNow -
                            [DateTime]$volatileEntry.ReadUtc
                        ).TotalMilliseconds -gt 3000) {
                        $fastFresh = $false
                    }
                } else {
                    $fastFresh = $false
                }
            } catch { }
        }
        $pacedOut = (([DateTime]::UtcNow -
            $lastFetchStartUtc).TotalMilliseconds -lt
            $minFetchIntervalMs)
        # v1.8.6 freshness guarantee: if the published value is
        # over 5s old (or missing), fetch NOW regardless of the
        # fast-fresh judgement and pacing. On the real PC the
        # cpu value aged 351s while its CIM worker looped with
        # a fresh heartbeat: every skip path must lose to age.
        $forceFetch = $false
        try {
            $forceKey = $Section
            if ($Section -eq "disk") { $forceKey = "diskFormatted" }
            if ($script:SharedState.Volatile.ContainsKey($forceKey)) {
                $forceEntry = $script:SharedState.Volatile[$forceKey]
                if (-not $forceEntry.ReadUtc -or
                    ([DateTime]::UtcNow -
                        [DateTime]$forceEntry.ReadUtc
                    ).TotalMilliseconds -gt 5000) {
                    $forceFetch = $true
                }
            } else {
                $forceFetch = $true
            }
        } catch { $forceFetch = $true }
        if ($forceFetch) { $fastFresh = $false; $pacedOut = $false }
        if (-not $fastFresh -and -not $pacedOut) {
            $lastFetchStartUtc = [DateTime]::UtcNow
            $fetchStartUtc = [DateTime]::UtcNow
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                Set-CimStatus -Section $Section `
                    -InFlightSinceUtc ([DateTime]::UtcNow) `
                    -LastFetchUtc $lastFetchUtc -ErrorMessage $null `
                    -ErrorStreak $errorStreak
                $fetched = @{}
                foreach ($jobKey in $jobKeys) {
                    $definition = $definitions[$jobKey]
                    if (-not $definition) {
                        throw "不明な揮発性クエリです: $jobKey"
                    }
                    $instances = @(Get-CimInstances `
                        -ClassName $definition.ClassName `
                        -Property $definition.Property)
                    # Plain hashtable rows, same shape as the
                    # fast-path rows, so merge code is identical.
                    $rows = New-Object System.Collections.ArrayList
                    foreach ($instance in $instances) {
                        $row = @{}
                        foreach ($property in $definition.Property) {
                            $row[$property] = $instance.$property
                        }
                        [void]$rows.Add($row)
                    }
                    $fetched[$jobKey] = @($rows.ToArray())
                }
                $watch.Stop()
                $lastFetchDurationMs =
                    [long]$watch.ElapsedMilliseconds
                if ([int]$script:SharedState.CimGeneration[$Section] -ne
                        $CimGeneration) { return }
                # If the fast reader delivered while CIM was
                # querying, keep its fresher value instead of
                # overwriting it with the CIM result.
                $fastDelivered = $false
                try {
                    $fastEntry = $null
                    if ($script:SharedState.FastRows.ContainsKey($Section)) {
                        $fastEntry =
                            $script:SharedState.FastRows[$Section]
                    }
                    if ($fastEntry -and -not $fastEntry.Error -and
                        $fastEntry.ReadUtc -and
                        ([DateTime]::UtcNow -
                            [DateTime]$fastEntry.ReadUtc
                        ).TotalMilliseconds -le $freshLimitMs -and
                        -not (Get-FastDisabledEntry `
                            -Section $Section)) {
                        $fastDelivered = $true
                    }
                } catch { }
                # Never overwrite a volatile value published
                # after this fetch started (fresher fast read).
                if (-not $fastDelivered) {
                    try {
                        $storeKey2 = $Section
                        if ($Section -eq "disk") {
                            $storeKey2 = "diskFormatted"
                        }
                        if ($script:SharedState.Volatile.ContainsKey(
                                $storeKey2)) {
                            $currentEntry =
                                $script:SharedState.Volatile[$storeKey2]
                            if ($currentEntry.ReadUtc -and
                                [DateTime]$currentEntry.ReadUtc -gt
                                    $fetchStartUtc -and
                                $currentEntry.Source -eq
                                    "performance-counter") {
                                $fastDelivered = $true
                            }
                        }
                    } catch { }
                }
                if ($fastDelivered -and -not $forceFetch) {
                    $errorStreak = 0
                    $lastFetchUtc = [DateTime]::UtcNow
                    Set-CimStatus -Section $Section `
                        -InFlightSinceUtc $null `
                        -LastFetchUtc $lastFetchUtc `
                        -ErrorMessage $null -ErrorStreak 0 `
                        -LastFetchDurationMs ([long]$watch.ElapsedMilliseconds)
                    continue
                }
                if ($Section -eq "disk") {
                    Publish-VolatileRows -Section "disk" `
                        -Rows $fetched["diskFormatted"] `
                        -DurationMs ([long]$watch.ElapsedMilliseconds) `
                        -Source "cim"
                    $script:SharedState.Volatile["diskRaw"] = @{
                        Rows       = @($fetched["diskRaw"])
                        ReadUtc    = [DateTime]::UtcNow
                        DurationMs = [long]$watch.ElapsedMilliseconds
                        Source     = "cim"
                    }
                } else {
                    Publish-VolatileRows -Section $Section `
                        -Rows $fetched[$Section] `
                        -DurationMs ([long]$watch.ElapsedMilliseconds) `
                        -Source "cim"
                }
                $errorStreak = 0
                $lastFetchUtc = [DateTime]::UtcNow
                Set-ProducerStat -Name ("cim:" + $Section)
                Set-CimStatus -Section $Section `
                    -InFlightSinceUtc $null `
                    -LastFetchUtc $lastFetchUtc -ErrorMessage $null `
                    -ErrorStreak 0 `
                    -LastFetchDurationMs $lastFetchDurationMs
            } catch {
                $watch.Stop()
                $lastFetchDurationMs =
                    [long]$watch.ElapsedMilliseconds
                $errorStreak++
                Set-CimStatus -Section $Section `
                    -InFlightSinceUtc $null `
                    -LastFetchUtc $lastFetchUtc `
                    -ErrorMessage $_.Exception.Message `
                    -ErrorStreak $errorStreak `
                    -LastFetchDurationMs ([long]$watch.ElapsedMilliseconds)
                Set-ProducerStat -Name ("cim:" + $Section) `
                    -ErrorMessage $_.Exception.Message -AttemptOnly
                if ($errorStreak -eq 1 -or ($errorStreak % 20) -eq 0) {
                    try {
                        Write-Host (("[cim] {0} のCIM取得に失敗" +
                            "（{1}回連続）: {2}") -f $Section,
                            $errorStreak, $_.Exception.Message) `
                            -ForegroundColor Yellow
                    } catch { }
                }
            }
        }
        $elapsedMs = ([DateTime]::UtcNow - $loopStart).TotalMilliseconds
        $sleepMs = $script:IntervalMs - $elapsedMs
        if ($sleepMs -lt 0) { $sleepMs = 0 }
        if ($sleepMs -gt $script:IntervalMs) {
            $sleepMs = $script:IntervalMs
        }
        $slept = 0
        while ($slept -lt $sleepMs -and
               -not $script:SharedState.Stop -and
               [int]$script:SharedState.CimGeneration[$Section] -eq
                   $CimGeneration) {
            $slice = [Math]::Min(50, $sleepMs - $slept)
            Start-Sleep -Milliseconds $slice
            $slept += $slice
            # v1.8.6: heartbeat on EVERY slice. The v1.8.4
            # condition (($slept % 250) -lt 50) with 50ms
            # slices only fired at slept=250,500,... so a
            # normal <=200ms wait never heartbeated and
            # heartbeatAgeMs stayed identical to
            # lastFetchAgeMs for memory/network/disk.
            Set-CimStatus -Section $Section `
                -InFlightSinceUtc $null `
                -LastFetchUtc $lastFetchUtc `
                -ErrorMessage $null `
                -ErrorStreak $errorStreak
        }
      } catch {
        # v1.8.3: never die silently. Record and keep looping;
        # the heartbeat watchdog is the backstop.
        $errorStreak++
        try {
            Set-CimStatus -Section $Section `
                -InFlightSinceUtc $null `
                -LastFetchUtc $lastFetchUtc `
                -ErrorMessage $_.Exception.Message `
                -ErrorStreak $errorStreak
            Set-ProducerStat -Name ("cim:" + $Section) `
                -ErrorMessage $_.Exception.Message
            Write-Host ("[cim] {0} ワーカーで例外（継続します）: {1}" -f
                $Section, $_.Exception.Message) `
                -ForegroundColor Yellow
        } catch { }
        Start-Sleep -Milliseconds 1000
      }
    }
}

function Wait-HeavyJobTurn {
    # Fixed duty-cycle gate for the heavy background walks
    # (disk map scan, search index build), v1.8.2. The caller
    # invokes this after ~50ms of work; we always sleep ~50ms,
    # independent of volatile freshness. v1.8.1 waited while
    # any section was stale, which -- with producers already
    # stalled -- nearly stopped the walks entirely (17 files
    # in 60s on the real PC) without fixing the producers.
    # A bounded 50/50 duty cycle keeps WinSxS-scale walks at
    # practical speed while leaving half the CPU to producers.
    Start-Sleep -Milliseconds 50
}

# ------------------------------------------------------- disk treemap
# WizTree-like folder-size tree (v1.8.0). Scanning runs in a
# dedicated low-priority runspace; the API returns progress
# while scanning and the finished tree afterwards. Results are
# cached in data\diskmap-<drive>.json and reloaded at startup.
# Reparse points (symlinks/junctions) are never followed, and
# access-denied entries are skipped and counted.

$script:DiskMapNodeCount = 0
$script:DiskMapNodeCap = 20000

function Complete-DiskMapNode {
    # Bottom-up subtree totals.
    param($Node)
    $size = [long]$Node.FileBytes
    $files = [long]$Node.FileCount
    $dirs = [long]0
    foreach ($child in @($Node.Children.Values)) {
        Complete-DiskMapNode -Node $child
        $size += [long]$child.Size
        $files += [long]$child.Files
        $dirs += 1 + [long]$child.Dirs
    }
    $Node.Size = $size
    $Node.Files = $files
    $Node.Dirs = $dirs
}

function ConvertTo-DiskMapTree {
    # Prune to a JSON-friendly tree: children sorted by size
    # descending; nodes beyond the top 50 that are also below
    # 0.05% of the parent (and anything past the global node
    # cap) are folded into a single "(その他)" node. Large
    # files kept during the scan appear as leaf nodes.
    param($Node)
    $script:DiskMapNodeCount++
    $candidates = New-Object System.Collections.ArrayList
    foreach ($child in @($Node.Children.Values)) {
        [void]$candidates.Add(@{
            Kind = "dir"; Node = $child; Size = [long]$child.Size
            Files = [long]$child.Files; Dirs = [long]$child.Dirs
        })
    }
    $topFileBytes = [long]0
    foreach ($file in @($Node.TopFiles.ToArray())) {
        $topFileBytes += [long]$file.Size
        [void]$candidates.Add(@{
            Kind = "file"; File = $file; Size = [long]$file.Size
            Files = [long]1; Dirs = [long]0
        })
    }
    $sorted = @($candidates.ToArray() |
        Sort-Object { [long]$_.Size } -Descending)
    $children = New-Object System.Collections.ArrayList
    $otherSize = [long]$Node.FileBytes - $topFileBytes
    if ($otherSize -lt 0) { $otherSize = 0 }
    $otherFiles = [long]$Node.FileCount -
        [long]$Node.TopFiles.Count
    if ($otherFiles -lt 0) { $otherFiles = 0 }
    $otherDirs = [long]0
    $threshold = [double]$Node.Size * 0.0005
    $rank = 0
    foreach ($candidate in $sorted) {
        $rank++
        $keep = ($rank -le 50 -or
            [double]$candidate.Size -ge $threshold)
        if ($keep -and
            $script:DiskMapNodeCount -ge $script:DiskMapNodeCap) {
            $keep = $false
        }
        if (-not $keep) {
            $otherSize += [long]$candidate.Size
            $otherFiles += [long]$candidate.Files
            if ($candidate.Kind -eq "dir") {
                $otherDirs += 1 + [long]$candidate.Dirs
            }
            continue
        }
        if ($candidate.Kind -eq "dir") {
            [void]$children.Add(
                (ConvertTo-DiskMapTree -Node $candidate.Node))
        } else {
            $script:DiskMapNodeCount++
            [void]$children.Add([ordered]@{
                name     = $candidate.File.Name
                path     = $candidate.File.Path
                size     = [long]$candidate.File.Size
                files    = 1
                dirs     = 0
                children = @()
            })
        }
    }
    if ($otherSize -gt 0 -or $otherFiles -gt 0 -or
        $otherDirs -gt 0) {
        $script:DiskMapNodeCount++
        [void]$children.Add([ordered]@{
            name     = "(その他)"
            path     = $null
            size     = $otherSize
            files    = $otherFiles
            dirs     = $otherDirs
            children = @()
        })
    }
    $orderedChildren = @($children.ToArray() |
        Sort-Object { [long]$_.size } -Descending)
    return [ordered]@{
        name     = $Node.Name
        path     = $Node.Path
        size     = [long]$Node.Size
        files    = [long]$Node.Files
        dirs     = [long]$Node.Dirs
        children = @($orderedChildren)
    }
}

function Invoke-DiskMapScan {
    # Worker body (own runspace). Iterative stack walk so deep
    # trees cannot blow the call stack during enumeration.
    param([string]$Drive)
    try {
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::Lowest
    } catch { }
    $letter = $Drive.ToUpperInvariant()
    $entry = $script:SharedState.DiskMaps[$letter]
    if (-not $entry) { return }
    $rootPath = $letter + ":\"
    try {
        $driveInfo = New-Object System.IO.DriveInfo($letter)
        $totalBytes = [long]$driveInfo.TotalSize
        $freeBytes = [long]$driveInfo.TotalFreeSpace
        $root = @{
            Name = $rootPath; Path = $rootPath
            FileBytes = [long]0; FileCount = [long]0
            Children = @{}
            TopFiles = New-Object System.Collections.ArrayList
            TopMinSize = [long]-1
            Size = [long]0; Files = [long]0; Dirs = [long]0
        }
        $stack = New-Object System.Collections.Stack
        $stack.Push(@{
            Node = $root
            Dir  = (New-Object System.IO.DirectoryInfo($rootPath))
        })
        $fileTotal = [long]0
        $dirTotal = [long]0
        $byteTotal = [long]0
        $skipped = [long]0
        $progressWatch = [System.Diagnostics.Stopwatch]::StartNew()
        $dutyWatch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($stack.Count -gt 0) {
            if ($script:SharedState.Stop -or
                [int]$entry.Generation -ne $DiskMapGeneration) {
                return
            }
            if ($dutyWatch.ElapsedMilliseconds -ge 50) {
                $dutyWatch.Restart()
                Wait-HeavyJobTurn
            }
            $item = $stack.Pop()
            $node = $item.Node
            $dir = $item.Dir
            $dirTotal++
            try {
                foreach ($file in $dir.EnumerateFiles()) {
                    # Duty check inside huge single folders
                    # (WinSxS) too, not just per directory.
                    if (($fileTotal -band 511) -eq 0 -and
                        $dutyWatch.ElapsedMilliseconds -ge 50) {
                        $dutyWatch.Restart()
                        Wait-HeavyJobTurn
                    }
                    try {
                        $length = [long]$file.Length
                    } catch {
                        $skipped++
                        continue
                    }
                    $node.FileBytes += $length
                    $node.FileCount++
                    $fileTotal++
                    $byteTotal += $length
                    # Keep the 20 largest files per folder as
                    # treemap leaves; the rest folds into
                    # "(その他)" at finalize time.
                    if ($node.TopFiles.Count -lt 20) {
                        [void]$node.TopFiles.Add(@{
                            Name = $file.Name
                            Path = $file.FullName
                            Size = $length
                        })
                        if ($node.TopMinSize -lt 0 -or
                            $length -lt $node.TopMinSize) {
                            $node.TopMinSize = $length
                        }
                    } elseif ($length -gt $node.TopMinSize) {
                        $minIndex = 0
                        for ($i = 1; $i -lt $node.TopFiles.Count;
                                $i++) {
                            if ($node.TopFiles[$i].Size -lt
                                    $node.TopFiles[$minIndex].Size) {
                                $minIndex = $i
                            }
                        }
                        $node.TopFiles[$minIndex] = @{
                            Name = $file.Name
                            Path = $file.FullName
                            Size = $length
                        }
                        $newMin = [long]::MaxValue
                        foreach ($kept in $node.TopFiles) {
                            if ($kept.Size -lt $newMin) {
                                $newMin = [long]$kept.Size
                            }
                        }
                        $node.TopMinSize = $newMin
                    }
                }
            } catch {
                $skipped++
            }
            try {
                foreach ($sub in $dir.EnumerateDirectories()) {
                    try {
                        if (($sub.Attributes -band
                                [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                            continue
                        }
                    } catch {
                        $skipped++
                        continue
                    }
                    $child = @{
                        Name = $sub.Name; Path = $sub.FullName
                        FileBytes = [long]0; FileCount = [long]0
                        Children = @{}
                        TopFiles = New-Object `
                            System.Collections.ArrayList
                        TopMinSize = [long]-1
                        Size = [long]0; Files = [long]0
                        Dirs = [long]0
                    }
                    $node.Children[$sub.Name] = $child
                    $stack.Push(@{ Node = $child; Dir = $sub })
                }
            } catch {
                $skipped++
            }
            if ($progressWatch.ElapsedMilliseconds -ge 500) {
                $progressWatch.Restart()
                if ([int]$entry.Generation -ne
                        $DiskMapGeneration) { return }
                $entry.Progress = [ordered]@{
                    files       = $fileTotal
                    dirs        = $dirTotal
                    bytes       = $byteTotal
                    currentPath = $dir.FullName
                }
                $entry.SkippedDirs = $skipped
                $entry.HeartbeatUtc = [DateTime]::UtcNow
            }
        }
        Complete-DiskMapNode -Node $root
        $script:DiskMapNodeCount = 0
        $tree = ConvertTo-DiskMapTree -Node $root
        if ([int]$entry.Generation -ne $DiskMapGeneration) {
            return
        }
        $scannedAt = (Get-Date).ToString("o")
        $response = [ordered]@{
            drive       = $letter
            state       = "ready"
            progress    = [ordered]@{
                files       = $fileTotal
                dirs        = $dirTotal
                bytes       = $byteTotal
                currentPath = $null
            }
            scannedAt   = $scannedAt
            totalBytes  = $totalBytes
            freeBytes   = $freeBytes
            skippedDirs = $skipped
            error       = $null
            tree        = $tree
        }
        # v1.8.4: native serializer (ConvertTo-Json -Depth 100
        # on the treemap was another multi-second stall).
        $json = ConvertTo-FastJson -Value $response
        try {
            $dataDir = Get-DataDir
            $cachePath = Join-Path $dataDir `
                ("diskmap-" + $letter + ".json")
            $tempPath = $cachePath + ".tmp"
            [System.IO.File]::WriteAllText($tempPath, $json,
                (New-Object System.Text.UTF8Encoding($false)))
            Move-Item -LiteralPath $tempPath `
                -Destination $cachePath -Force
        } catch {
            try {
                Write-Host ("[diskmap] キャッシュ保存に失敗: {0}" -f
                    $_.Exception.Message) -ForegroundColor Yellow
            } catch { }
        }
        $entry.State = "ready"
        $entry.Progress = $response.progress
        $entry.ScannedAt = $scannedAt
        $entry.TotalBytes = $totalBytes
        $entry.FreeBytes = $freeBytes
        $entry.SkippedDirs = $skipped
        $entry.Error = $null
        $entry.Tree = $tree
        $entry.Json = $json
        $entry.HeartbeatUtc = [DateTime]::UtcNow
        try {
            Write-Host (("[diskmap] {0}: 走査完了 " +
                "（ファイル{1}件、フォルダ{2}件、スキップ{3}件）") -f
                $letter, $fileTotal, $dirTotal, $skipped) `
                -ForegroundColor DarkGray
        } catch { }
    } catch {
        if ([int]$entry.Generation -eq $DiskMapGeneration) {
            $entry.State = "error"
            $entry.Error = $_.Exception.Message
            $entry.HeartbeatUtc = [DateTime]::UtcNow
        }
        try {
            Write-Host ("[diskmap] {0}: 走査に失敗: {1}" -f
                $letter, $_.Exception.Message) `
                -ForegroundColor Yellow
        } catch { }
    }
}

function Load-DiskMapCache {
    # Startup: reload cached trees so the API can answer
    # state=ready immediately, before any new scan.
    try {
        $dataDir = Get-DataDir
        foreach ($file in @(Get-ChildItem -LiteralPath $dataDir `
                -Filter "diskmap-?.json" -ErrorAction SilentlyContinue)) {
            if ($file.Name -notmatch "^diskmap-([A-Za-z])\.json$") {
                continue
            }
            $letter = $Matches[1].ToUpperInvariant()
            try {
                $json = [System.IO.File]::ReadAllText($file.FullName,
                    [System.Text.Encoding]::UTF8)
                $parsed = $json | ConvertFrom-Json
                if (-not $parsed.tree) { continue }
                $script:SharedState.DiskMaps[$letter] = @{
                    State       = "ready"
                    Progress    = $parsed.progress
                    ScannedAt   = $parsed.scannedAt
                    TotalBytes  = $parsed.totalBytes
                    FreeBytes   = $parsed.freeBytes
                    SkippedDirs = $parsed.skippedDirs
                    Error       = $null
                    Tree        = $parsed.tree
                    Json        = $json
                    Generation  = 0
                    HeartbeatUtc = [DateTime]::UtcNow
                }
            } catch {
                continue
            }
        }
    } catch { }
}

# ------------------------------------------------------ file search
# Everything (es.exe) when available, otherwise a self-built
# in-memory index over all fixed + removable drives, persisted
# to data\search-index.json(.gz). Index arrays are plain typed
# arrays (paths / lowercase paths / sizes / modified ticks /
# isDir) so ~1M entries stay manageable; substring search runs
# in the native helper when compiled, else a PowerShell loop.

function Find-Everything {
    $state = $script:SharedState.SearchState
    if ($state.EverythingPath) { return $state.EverythingPath }
    if ($state.EverythingCheckedUtc -and
        ([DateTime]::UtcNow -
            [DateTime]$state.EverythingCheckedUtc).TotalSeconds -lt 60) {
        return $null
    }
    $state.EverythingCheckedUtc = [DateTime]::UtcNow
    $found = $null
    try {
        $command = Get-Command "es.exe" -ErrorAction SilentlyContinue
        if ($command) { $found = $command.Source }
    } catch { }
    if (-not $found) {
        $candidates = New-Object System.Collections.ArrayList
        [void]$candidates.Add((Join-Path $script:AgentDir "es.exe"))
        foreach ($baseDir in @($env:ProgramFiles,
                ${env:ProgramFiles(x86)})) {
            if ($baseDir) {
                [void]$candidates.Add(
                    (Join-Path $baseDir "Everything\es.exe"))
            }
        }
        if ($env:LOCALAPPDATA) {
            [void]$candidates.Add((Join-Path $env:LOCALAPPDATA `
                "Programs\Everything\es.exe"))
            [void]$candidates.Add((Join-Path $env:LOCALAPPDATA `
                "Everything\es.exe"))
        }
        foreach ($candidate in $candidates) {
            if ($candidate -and
                (Test-Path -LiteralPath $candidate)) {
                $found = $candidate
                break
            }
        }
    }
    if ($found) { $state.EverythingPath = $found }
    return $found
}

function ConvertTo-SearchResultItem {
    param([string]$Path, $Size, $Modified, [bool]$IsDir)
    $name = $Path
    try {
        $leaf = Split-Path -Leaf $Path
        if ($leaf) { $name = $leaf }
    } catch { }
    return [ordered]@{
        path     = $Path
        name     = $name
        size     = $(if ($IsDir) { $null } else { $Size })
        modified = $Modified
        isDir    = $IsDir
    }
}

function Invoke-EverythingSearch {
    # Returns a response object, or $null to fall back to the
    # self-built index. es.exe stdout uses the OEM code page
    # (mojibake for non-ASCII paths), so results are captured
    # through a UTF-8 CSV export file in data\ instead.
    param([string]$EsPath, [string]$Query, [int]$Limit)
    $tempPath = $null
    try {
        $dataDir = Get-DataDir
        $tempPath = Join-Path $dataDir ("es-export-" +
            [System.Guid]::NewGuid().ToString("N") + ".csv")
        $quotedQuery = '"' + ($Query -replace '"', '\"') + '"'
        $arguments = "-export-csv `"$tempPath`" -n " +
            ($Limit + 1) + " -no-header " + $quotedQuery
        $result = Invoke-ProcessCapture -FilePath $EsPath `
            -Arguments $arguments -TimeoutMs 1800
        if (-not $result -or $result.ExitCode -ne 0 -or
            -not (Test-Path -LiteralPath $tempPath)) {
            return $null
        }
        $paths = New-Object System.Collections.ArrayList
        $csvText = [System.IO.File]::ReadAllText($tempPath,
            [System.Text.Encoding]::UTF8)
        if ($csvText.Trim().Length -gt 0) {
            foreach ($row in @($csvText |
                    ConvertFrom-Csv -Header "Path")) {
                if ($row.Path) { [void]$paths.Add([string]$row.Path) }
            }
        }
        $truncated = ($paths.Count -gt $Limit)
        $total = $paths.Count
        if ($truncated) {
            $countResult = Invoke-ProcessCapture -FilePath $EsPath `
                -Arguments ("-get-result-count " + $quotedQuery) `
                -TimeoutMs 1000
            $parsedTotal = $null
            if ($countResult -and $countResult.ExitCode -eq 0 -and
                $countResult.StdOut -match "(\d+)") {
                $parsedTotal = ConvertTo-LongOrNull $Matches[1]
            }
            if ($null -ne $parsedTotal) {
                $total = $parsedTotal
            } else {
                $total = $Limit + 1
            }
            while ($paths.Count -gt $Limit) {
                $paths.RemoveAt($paths.Count - 1)
            }
        }
        $results = New-Object System.Collections.ArrayList
        foreach ($path in $paths) {
            $isDir = $false
            $size = $null
            $modified = $null
            try {
                if ([System.IO.Directory]::Exists($path)) {
                    $isDir = $true
                    $modified = ([System.IO.Directory]::`
                        GetLastWriteTime($path)).ToString("o")
                } elseif ([System.IO.File]::Exists($path)) {
                    $info = New-Object System.IO.FileInfo($path)
                    $size = [long]$info.Length
                    $modified = $info.LastWriteTime.ToString("o")
                }
            } catch { }
            [void]$results.Add((ConvertTo-SearchResultItem `
                -Path $path -Size $size -Modified $modified `
                -IsDir $isDir))
        }
        return [ordered]@{
            state     = "ready"
            source    = "everything"
            indexedAt = $script:SharedState.SearchState.IndexedAt
            total     = $total
            truncated = [bool]$truncated
            results   = @($results.ToArray())
        }
    } catch {
        return $null
    } finally {
        if ($tempPath) {
            try {
                Remove-Item -LiteralPath $tempPath -Force `
                    -ErrorAction SilentlyContinue
            } catch { }
        }
    }
}

function Save-SearchIndex {
    param($Index)
    $dataDir = Get-DataDir
    $useGzip = ($Index.Count -gt 50000)
    $fileName = "search-index.json"
    if ($useGzip) { $fileName = "search-index.json.gz" }
    $path = Join-Path $dataDir $fileName
    $tempPath = $path + ".tmp"
    if (Initialize-NativeHelper) {
        [AoiMonitorNative]::SaveIndex($tempPath, $useGzip,
            [string]$Index.IndexedAt, $Index.Paths, $Index.Sizes,
            $Index.Ticks, $Index.IsDir)
    } else {
        $fileStream = New-Object System.IO.FileStream($tempPath,
            [System.IO.FileMode]::Create,
            [System.IO.FileAccess]::Write)
        $stream = $fileStream
        $gzipStream = $null
        if ($useGzip) {
            $gzipStream = New-Object `
                System.IO.Compression.GZipStream($fileStream,
                    [System.IO.Compression.CompressionMode]::Compress)
            $stream = $gzipStream
        }
        $writer = New-Object System.IO.StreamWriter($stream,
            (New-Object System.Text.UTF8Encoding($false)))
        try {
            $writer.Write('{"indexedAt":')
            $writer.Write(($Index.IndexedAt |
                ConvertTo-Json -Compress))
            $writer.Write(',"count":')
            $writer.Write($Index.Count)
            $writer.Write(',"entries":[')
            for ($i = 0; $i -lt $Index.Count; $i++) {
                if ($i -gt 0) { $writer.Write(',') }
                $escaped = $Index.Paths[$i] -replace '\\', '\\\\' `
                    -replace '"', '\"'
                $writer.Write('["')
                $writer.Write($escaped)
                $writer.Write('",')
                $writer.Write($Index.Sizes[$i])
                $writer.Write(',')
                $writer.Write($Index.Ticks[$i])
                $writer.Write(',')
                if ($Index.IsDir[$i]) {
                    $writer.Write('true]')
                } else {
                    $writer.Write('false]')
                }
            }
            $writer.Write(']}')
        } finally {
            $writer.Dispose()
            if ($gzipStream) { $gzipStream.Dispose() }
            $fileStream.Dispose()
        }
    }
    Move-Item -LiteralPath $tempPath -Destination $path -Force
    $otherName = "search-index.json.gz"
    if ($useGzip) { $otherName = "search-index.json" }
    $otherPath = Join-Path $dataDir $otherName
    if (Test-Path -LiteralPath $otherPath) {
        Remove-Item -LiteralPath $otherPath -Force `
            -ErrorAction SilentlyContinue
    }
}

function Load-SearchIndex {
    # Returns an index object or $null.
    $dataDir = Get-DataDir
    $candidates = @(
        @{ Path = (Join-Path $dataDir "search-index.json.gz")
           Gzip = $true },
        @{ Path = (Join-Path $dataDir "search-index.json")
           Gzip = $false }
    )
    foreach ($candidate in $candidates) {
        if (-not (Test-Path -LiteralPath $candidate.Path)) {
            continue
        }
        try {
            $indexedAt = $null
            $paths = $null; $sizes = $null
            $ticks = $null; $isDir = $null
            if (Initialize-NativeHelper) {
                $ok = [AoiMonitorNative]::LoadIndex(
                    $candidate.Path, [bool]$candidate.Gzip,
                    [ref]$indexedAt, [ref]$paths, [ref]$sizes,
                    [ref]$ticks, [ref]$isDir)
                if (-not $ok -or -not $paths) { continue }
            } else {
                $text = $null
                if ($candidate.Gzip) {
                    $fileStream = New-Object System.IO.FileStream(
                        $candidate.Path, [System.IO.FileMode]::Open,
                        [System.IO.FileAccess]::Read)
                    $gzipStream = New-Object `
                        System.IO.Compression.GZipStream($fileStream,
                            [System.IO.Compression.CompressionMode]::`
                                Decompress)
                    $reader = New-Object System.IO.StreamReader(
                        $gzipStream, [System.Text.Encoding]::UTF8)
                    try { $text = $reader.ReadToEnd() }
                    finally {
                        $reader.Dispose()
                        $gzipStream.Dispose()
                        $fileStream.Dispose()
                    }
                } else {
                    $text = [System.IO.File]::ReadAllText(
                        $candidate.Path,
                        [System.Text.Encoding]::UTF8)
                }
                $parsed = $text | ConvertFrom-Json
                if (-not $parsed.entries) { continue }
                $indexedAt = $parsed.indexedAt
                $pathList = New-Object System.Collections.ArrayList
                $sizeList = New-Object System.Collections.ArrayList
                $tickList = New-Object System.Collections.ArrayList
                $dirList = New-Object System.Collections.ArrayList
                foreach ($entry in @($parsed.entries)) {
                    [void]$pathList.Add([string]$entry[0])
                    [void]$sizeList.Add([long]$entry[1])
                    [void]$tickList.Add([long]$entry[2])
                    [void]$dirList.Add([bool]$entry[3])
                }
                $paths = [string[]]$pathList.ToArray([string])
                $sizes = [long[]]$sizeList.ToArray([long])
                $ticks = [long[]]$tickList.ToArray([long])
                $isDir = [bool[]]$dirList.ToArray([bool])
            }
            $pathsLower = $null
            if (Initialize-NativeHelper) {
                $pathsLower = [AoiMonitorNative]::ToLowerArray($paths)
            } else {
                $pathsLower = [string[]]::new($paths.Length)
                for ($i = 0; $i -lt $paths.Length; $i++) {
                    $pathsLower[$i] =
                        $paths[$i].ToLowerInvariant()
                }
            }
            return @{
                Paths      = $paths
                PathsLower = $pathsLower
                Sizes      = $sizes
                Ticks      = $ticks
                IsDir      = $isDir
                Count      = $paths.Length
                IndexedAt  = $indexedAt
            }
        } catch {
            continue
        }
    }
    return $null
}

function Build-SearchIndex {
    # Full walk of fixed + removable drives. Runs in the search
    # worker runspace at low priority; progress and heartbeat go
    # to shared state. Reparse points are not followed.
    $state = $script:SharedState.SearchState
    # Typed lists: ArrayList boxes every long/bool, which at
    # ~1M entries means heavy GC pressure shared with the
    # volatile producers (v1.8.1).
    $paths = New-Object 'System.Collections.Generic.List[string]'
    $sizes = New-Object 'System.Collections.Generic.List[long]'
    $ticks = New-Object 'System.Collections.Generic.List[long]'
    $isDir = New-Object 'System.Collections.Generic.List[bool]' 
    $fileTotal = [long]0
    $dirTotal = [long]0
    # v1.8.3: discovered directory ENTRIES (what the index
    # actually holds), as opposed to $dirTotal = directories
    # already popped/visited. Progress and count now use the
    # same basis everywhere (v1.8.2 health showed 12371 vs
    # 30393 for the same build).
    $dirEntryTotal = [long]0
    $skipped = [long]0
    $progressWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $dutyWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $partialPublishUtc = [DateTime]::UtcNow
    foreach ($drive in @([System.IO.DriveInfo]::GetDrives())) {
        try {
            if (-not $drive.IsReady) { continue }
            if ($drive.DriveType -ne
                    [System.IO.DriveType]::Fixed -and
                $drive.DriveType -ne
                    [System.IO.DriveType]::Removable) {
                continue
            }
        } catch { continue }
        $stack = New-Object System.Collections.Stack
        $stack.Push((New-Object System.IO.DirectoryInfo(
            $drive.RootDirectory.FullName)))
        while ($stack.Count -gt 0) {
            if ($script:SharedState.Stop -or
                [int]$script:SharedState.SearchIndexGeneration -ne
                    $SearchIndexGeneration) {
                return $null
            }
            if ($dutyWatch.ElapsedMilliseconds -ge 50) {
                $dutyWatch.Restart()
                Wait-HeavyJobTurn
            }
            $dir = $stack.Pop()
            $dirTotal++
            try {
                foreach ($file in $dir.EnumerateFiles()) {
                    if (($fileTotal -band 511) -eq 0 -and
                        $dutyWatch.ElapsedMilliseconds -ge 50) {
                        $dutyWatch.Restart()
                        Wait-HeavyJobTurn
                    }
                    try {
                        $paths.Add($file.FullName)
                        $sizes.Add([long]$file.Length)
                        $ticks.Add($file.LastWriteTimeUtc.Ticks)
                        $isDir.Add($false)
                        $fileTotal++
                    } catch {
                        $skipped++
                    }
                }
            } catch {
                $skipped++
            }
            try {
                foreach ($sub in $dir.EnumerateDirectories()) {
                    try {
                        if (($sub.Attributes -band
                                [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                            continue
                        }
                        $paths.Add($sub.FullName)
                        $sizes.Add([long]0)
                        $ticks.Add($sub.LastWriteTimeUtc.Ticks)
                        $isDir.Add($true)
                        $dirEntryTotal++
                        $stack.Push($sub)
                    } catch {
                        $skipped++
                    }
                }
            } catch {
                $skipped++
            }
            if ($progressWatch.ElapsedMilliseconds -ge 500) {
                $progressWatch.Restart()
                $state.Progress = [ordered]@{
                    files       = $fileTotal
                    dirs        = $dirEntryTotal
                    currentPath = $dir.FullName
                }
                $state.Count = $fileTotal + $dirEntryTotal
                $state.HeartbeatUtc = [DateTime]::UtcNow
                # Publish a partial index about every 20s so
                # search works while the full walk continues
                # (USB HDDs can take many minutes).
                if (([DateTime]::UtcNow -
                        $partialPublishUtc).TotalSeconds -ge 20 -and
                    $paths.Count -gt 0) {
                    $partialPublishUtc = [DateTime]::UtcNow
                    try {
                        $partialPaths = $paths.ToArray()
                        $partialLower = $null
                        if (Initialize-NativeHelper) {
                            $partialLower =
                                [AoiMonitorNative]::ToLowerArray(
                                    $partialPaths)
                        } else {
                            $partialLower =
                                [string[]]::new(
                                    $partialPaths.Length)
                            for ($i = 0;
                                    $i -lt $partialPaths.Length;
                                    $i++) {
                                $partialLower[$i] =
                                    $partialPaths[$i].
                                        ToLowerInvariant()
                            }
                        }
                        $state.Index = @{
                            Paths      = $partialPaths
                            PathsLower = $partialLower
                            Sizes      = $sizes.ToArray()
                            Ticks      = $ticks.ToArray()
                            IsDir      = $isDir.ToArray()
                            Count      = $partialPaths.Length
                            IndexedAt  = $null
                            Partial    = $true
                            Skipped    = $skipped
                        }
                        $state.Count = $partialPaths.Length
                    } catch { }
                }
            }
        }
    }
    $pathArray = $paths.ToArray()
    $pathsLower = $null
    if (Initialize-NativeHelper) {
        $pathsLower = [AoiMonitorNative]::ToLowerArray($pathArray)
    } else {
        $pathsLower = [string[]]::new($pathArray.Length)
        for ($i = 0; $i -lt $pathArray.Length; $i++) {
            $pathsLower[$i] = $pathArray[$i].ToLowerInvariant()
        }
    }
    return @{
        Paths      = $pathArray
        PathsLower = $pathsLower
        Sizes      = $sizes.ToArray()
        Ticks      = $ticks.ToArray()
        IsDir      = $isDir.ToArray()
        Partial    = $false
        Count      = $pathArray.Length
        IndexedAt  = (Get-Date).ToString("o")
        Skipped    = $skipped
    }
}

function Invoke-SearchIndexLoop {
    # Search index worker (own runspace). Loads the persisted
    # index, builds one when missing (unless Everything covers
    # search, to avoid hammering the disks for a fallback), and
    # rebuilds on request.
    try {
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::Lowest
    } catch { }
    $state = $script:SharedState.SearchState
    try {
        [void](Initialize-NativeHelper)
        $everything = Find-Everything
        $loaded = Load-SearchIndex
        if ($loaded) {
            $state.Index = $loaded
            $state.IndexedAt = $loaded.IndexedAt
            $state.Count = $loaded.Count
        }
        if ($everything) {
            $state.State = "ready"
            $state.Source = "everything"
        } elseif ($loaded) {
            $state.State = "ready"
            $state.Source = "index"
        } else {
            # v1.8.4: do not start the full-disk index walk at
            # boot; it competed with every producer during the
            # fragile startup window. Build after 120s, or
            # immediately when search/reindex is requested.
            $state.State = "indexing"
            $script:SearchAutoBuildDueUtc =
                [DateTime]::UtcNow.AddSeconds(120)
        }
        while (-not $script:SharedState.Stop -and
               [int]$script:SharedState.SearchIndexGeneration -eq
                   $SearchIndexGeneration) {
            $state.HeartbeatUtc = [DateTime]::UtcNow
            if (-not $state.Index -and -not (Find-Everything) -and
                -not $state.ReindexRequested -and
                ($script:SharedState.SearchBuildRequested -or
                 ($script:SearchAutoBuildDueUtc -and
                  [DateTime]::UtcNow -ge
                      $script:SearchAutoBuildDueUtc))) {
                $state.ReindexRequested = $true
            }
            if ($state.ReindexRequested) {
                $state.ReindexRequested = $false
                $state.State = "indexing"
                $state.Progress = [ordered]@{
                    files = 0; dirs = 0; currentPath = $null
                }
                try {
                    Write-Host ("[search] ファイルインデックスを" +
                        "構築します。") -ForegroundColor DarkGray
                } catch { }
                $built = Build-SearchIndex
                if ($built -and
                    [int]$script:SharedState.SearchIndexGeneration -eq
                        $SearchIndexGeneration) {
                    $state.Index = $built
                    $state.IndexedAt = $built.IndexedAt
                    $state.Count = $built.Count
                    $state.Error = $null
                    try {
                        Save-SearchIndex -Index $built
                    } catch {
                        $state.Error = "インデックス保存に失敗: " +
                            $_.Exception.Message
                        try {
                            Write-Host ("[search] {0}" -f
                                $state.Error) `
                                -ForegroundColor Yellow
                        } catch { }
                    }
                    try {
                        Write-Host (("[search] インデックス構築完了" +
                            "（{0}件）。") -f $built.Count) `
                            -ForegroundColor DarkGray
                    } catch { }
                }
                if (Find-Everything) {
                    $state.State = "ready"
                    $state.Source = "everything"
                } elseif ($state.Index) {
                    $state.State = "ready"
                    $state.Source = "index"
                } else {
                    $state.State = "unavailable"
                    $state.Source = $null
                }
                $state.Progress = $null
            }
            Start-Sleep -Milliseconds 500
        }
    } catch {
        $state.Error = $_.Exception.Message
        if (-not $state.Index -and -not (Find-Everything)) {
            $state.State = "unavailable"
        }
        try {
            Write-Host (("[search] インデックスワーカーが例外で" +
                "停止しました: {0}") -f $_.Exception.Message) `
                -ForegroundColor Yellow
        } catch { }
    }
}

function Invoke-IndexSearch {
    param($Index, [string]$Query, [int]$Limit)
    $terms = @($Query.ToLowerInvariant() -split "\s+" |
        Where-Object { $_ -ne "" })
    if ($terms.Count -eq 0) {
        return [ordered]@{
            state = "ready"; source = "index"
            indexedAt = $Index.IndexedAt; total = 0
            truncated = $false; results = @()
        }
    }
    $total = 0
    $indices = @()
    if (Initialize-NativeHelper) {
        $indices = @([AoiMonitorNative]::SearchPaths(
            $Index.PathsLower, [string[]]$terms, $Limit,
            [ref]$total))
    } else {
        $hits = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt $Index.Count; $i++) {
            $candidate = $Index.PathsLower[$i]
            $matched = $true
            foreach ($term in $terms) {
                if ($candidate.IndexOf($term,
                        [System.StringComparison]::Ordinal) -lt 0) {
                    $matched = $false
                    break
                }
            }
            if ($matched) {
                $total++
                if ($hits.Count -lt $Limit) {
                    [void]$hits.Add($i)
                }
            }
        }
        $indices = @($hits.ToArray())
    }
    $results = New-Object System.Collections.ArrayList
    foreach ($index in $indices) {
        $modified = $null
        try {
            $modified = ([DateTime]::new(
                [long]$Index.Ticks[$index],
                [DateTimeKind]::Utc)).ToLocalTime().ToString("o")
        } catch { }
        [void]$results.Add((ConvertTo-SearchResultItem `
            -Path $Index.Paths[$index] `
            -Size ([long]$Index.Sizes[$index]) `
            -Modified $modified `
            -IsDir ([bool]$Index.IsDir[$index])))
    }
    return [ordered]@{
        state     = $(if ($Index.Partial) { "indexing" }
                      else { "ready" })
        source    = "index"
        indexedAt = $Index.IndexedAt
        partial   = [bool]$Index.Partial
        total     = $total
        truncated = [bool]($total -gt $results.Count)
        results   = @($results.ToArray())
    }
}

function Get-SearchResponse {
    param([string]$Query, [int]$Limit)
    $state = $script:SharedState.SearchState
    $everything = Find-Everything
    if ($everything -and $Query.Trim().Length -gt 0) {
        $response = Invoke-EverythingSearch -EsPath $everything `
            -Query $Query -Limit $Limit
        if ($response) { return $response }
        $state.Error = "Everything検索に失敗したため" +
            "自前インデックスへ切り替えました。"
        if (-not $state.Index -and
            $state.State -ne "indexing") {
            $state.ReindexRequested = $true
        }
    }
    if ($state.Index) {
        return Invoke-IndexSearch -Index $state.Index `
            -Query $Query -Limit $Limit
    }
    if ($everything) {
        # Empty query with Everything available: ready, no rows.
        return [ordered]@{
            state = "ready"; source = "everything"
            indexedAt = $state.IndexedAt; total = 0
            truncated = $false; results = @()
        }
    }
    $responseState = "unavailable"
    if ($state.State -eq "indexing") {
        $responseState = "indexing"
    } else {
        $state.ReindexRequested = $true
        $responseState = "indexing"
    }
    # v1.8.2: source is always present so the UI can label
    # where results (or the lack of them) came from.
    return [ordered]@{
        state     = $responseState
        source    = "index"
        indexedAt = $state.IndexedAt
        partial   = $true
        total     = 0
        truncated = $false
        results   = @()
    }
}

function Get-SearchStatusObject {
    $state = $script:SharedState.SearchState
    $everything = Find-Everything
    $source = $null
    if ($everything) {
        $source = "everything"
    } elseif ($state.Index) {
        $source = "index"
    }
    $statusState = [string]$state.State
    if (-not $statusState) { $statusState = "unavailable" }
    if ($statusState -eq "unavailable" -and $source) {
        $statusState = "ready"
    }
    $countValue = [long]$state.Count
    if ($statusState -eq "indexing" -and $state.Progress) {
        # v1.8.1: show live progress count; v1.8.0 kept
        # reporting the old index count (0 on first build),
        # so the UI looked stuck at 0 forever.
        $countValue = [long]$state.Progress.files +
            [long]$state.Progress.dirs
    }
    return [ordered]@{
        state               = $statusState
        source              = $source
        indexedAt           = $state.IndexedAt
        count               = $countValue
        progress            = $state.Progress
        partial             = [bool]($state.Index -and
                                $state.Index.Partial)
        everythingAvailable = [bool]$everything
        error               = $state.Error
    }
}

# ------------------------------------------------- history + alerts
# Storage health history (v1.8.0): one record per disk at
# startup and then hourly, appended to data\history.jsonl and
# pruned to 90 days. The recorder runs in its own runspace and
# reads the disk summary the collector publishes each cycle, so
# file IO never touches the collection cycle. Free-space
# alerts ride along in /api/metrics as a top-level alerts array.

$script:HistoryWarnFreePercent = 5
$script:HistoryCritFreePercent = 2

function Get-DiskAlerts {
    param($Disks)
    $alerts = New-Object System.Collections.ArrayList
    foreach ($disk in @($Disks)) {
        if ($null -eq $disk.sizeBytes -or
            $null -eq $disk.freeBytes -or
            [long]$disk.sizeBytes -le 0) { continue }
        $freePercent = [double]$disk.freeBytes /
            [double]$disk.sizeBytes * 100.0
        $level = $null
        if ($freePercent -lt $script:HistoryCritFreePercent) {
            $level = "crit"
        } elseif ($freePercent -lt
                $script:HistoryWarnFreePercent) {
            $level = "warn"
        }
        if (-not $level) { continue }
        $label = $null
        if (@($disk.letters).Count -gt 0) {
            $label = (@($disk.letters) -join "/") + ":"
        } else {
            $label = "ディスク" + $disk.diskNumber
        }
        $message = ("{0} の空き容量が {1}%（{2} GB）です" -f
            $label, [Math]::Round($freePercent, 1),
            # GiB, matching the UI card's fmtBytes (1024^3);
            # v1.8.0 divided by 1e9 so the banner disagreed
            # with the card for the same byte count.
            [Math]::Round([double]$disk.freeBytes / 1073741824.0, 1))
        [void]$alerts.Add([ordered]@{
            drive   = $label
            level   = $level
            message = $message
        })
    }
    return @($alerts.ToArray())
}

function Load-HistoryCache {
    $records = New-Object System.Collections.ArrayList
    try {
        $path = Join-Path (Get-DataDir) "history.jsonl"
        if (Test-Path -LiteralPath $path) {
            foreach ($line in [System.IO.File]::ReadAllLines($path,
                    [System.Text.Encoding]::UTF8)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                try {
                    [void]$records.Add(($line | ConvertFrom-Json))
                } catch { continue }
            }
        }
    } catch { }
    $script:SharedState.HistoryRecords = @($records.ToArray())
    $script:SharedState.HistoryState.Count = $records.Count
}

function Invoke-HistoryLoop {
    try {
        [System.Threading.Thread]::CurrentThread.Priority =
            [System.Threading.ThreadPriority]::Lowest
    } catch { }
    Load-HistoryCache
    $lastPruneUtc = [DateTime]::MinValue
    $nextRecordUtc = [DateTime]::UtcNow
    $loopStartUtc = [DateTime]::UtcNow
    $firstRecordDone = $false
    while (-not $script:SharedState.Stop) {
        if ([DateTime]::UtcNow -ge $nextRecordUtc) {
            $summary = $script:SharedState.DiskSummary
            # v1.8.1: the first record used to race producer
            # startup and could capture a fallback temperature
            # (C: 85C from a threshold sensor while the card
            # later showed smartctl 42C). Wait until every
            # lettered disk has a temperature, max 60s.
            if (-not $firstRecordDone -and $summary -and
                ([DateTime]::UtcNow -
                    $loopStartUtc).TotalSeconds -lt 60) {
                $missingTemp = @(@($summary) | Where-Object {
                    $_.letter -and $null -eq $_.temperatureC })
                if ($missingTemp.Count -gt 0) {
                    $nextRecordUtc =
                        [DateTime]::UtcNow.AddSeconds(5)
                    $summary = $null
                }
            }
            if ($summary -and @($summary).Count -gt 0) {
                try {
                    $nowText = (Get-Date).ToString("o")
                    $newRecords = New-Object `
                        System.Collections.ArrayList
                    $lines = New-Object System.Collections.ArrayList
                    foreach ($disk in @($summary)) {
                        # v1.8.2: never write a null-capacity
                        # record (disk-static not ready yet).
                        # Fill from the previous record for the
                        # same letter when available, else skip
                        # this disk this round and retry sooner.
                        if ($null -eq $disk.freeBytes -or
                            $null -eq $disk.totalBytes -or
                            [long]$disk.totalBytes -le 0) {
                            $prev = $null
                            foreach ($old in
                                    @($script:SharedState.HistoryRecords)) {
                                if ($old.letter -eq $disk.letter -and
                                    $null -ne $old.freeBytes -and
                                    $null -ne $old.totalBytes) {
                                    $prev = $old
                                }
                            }
                            if ($prev) {
                                $disk = @{
                                    letter = $disk.letter
                                    freeBytes = $prev.freeBytes
                                    totalBytes = $prev.totalBytes
                                    freePercent = $prev.freePercent
                                    temperatureC = $disk.temperatureC
                                    temperatureSource = $disk.temperatureSource
                                    wearPercent = $disk.wearPercent
                                    health = $disk.health
                                    powerOnHours = $disk.powerOnHours
                                }
                            } else {
                                continue
                            }
                        }
                        $record = [ordered]@{
                            t              = $nowText
                            letter         = $disk.letter
                            freeBytes      = $disk.freeBytes
                            totalBytes     = $disk.totalBytes
                            freePercent    = $disk.freePercent
                            temperatureC   = $disk.temperatureC
                            temperatureSource = $disk.temperatureSource
                            wearPercent    = $disk.wearPercent
                            health         = $disk.health
                            powerOnHours   = $disk.powerOnHours
                        }
                        [void]$newRecords.Add($record)
                        [void]$lines.Add(($record |
                            ConvertTo-Json -Depth 4 -Compress))
                    }
                    $path = Join-Path (Get-DataDir) "history.jsonl"
                    [System.IO.File]::AppendAllText($path,
                        ((@($lines.ToArray()) -join "`n") + "`n"),
                        (New-Object System.Text.UTF8Encoding($false)))
                    $all = New-Object System.Collections.ArrayList
                    foreach ($record in
                            @($script:SharedState.HistoryRecords)) {
                        [void]$all.Add($record)
                    }
                    foreach ($record in $newRecords) {
                        [void]$all.Add($record)
                    }
                    # Prune to 90 days at most once a day.
                    if (([DateTime]::UtcNow -
                            $lastPruneUtc).TotalDays -ge 1) {
                        $lastPruneUtc = [DateTime]::UtcNow
                        $cutoff = (Get-Date).AddDays(-90)
                        $kept = New-Object `
                            System.Collections.ArrayList
                        foreach ($record in $all) {
                            $recordTime = $null
                            try {
                                $recordTime = [DateTime]$record.t
                            } catch { }
                            if ($recordTime -and
                                $recordTime -ge $cutoff) {
                                [void]$kept.Add($record)
                            }
                        }
                        if ($kept.Count -lt $all.Count) {
                            $tempPath = $path + ".tmp"
                            $keptLines = @($kept.ToArray() |
                                ForEach-Object {
                                    $_ | ConvertTo-Json -Depth 4 `
                                        -Compress })
                            [System.IO.File]::WriteAllText(
                                $tempPath,
                                ((@($keptLines) -join "`n") + "`n"),
                                (New-Object `
                                    System.Text.UTF8Encoding($false)))
                            Move-Item -LiteralPath $tempPath `
                                -Destination $path -Force
                            $all = $kept
                        }
                    }
                    $script:SharedState.HistoryRecords =
                        @($all.ToArray())
                    $script:SharedState.HistoryState.Count =
                        $all.Count
                    $script:SharedState.HistoryState.LastRecordUtc =
                        [DateTime]::UtcNow
                    $script:SharedState.HistoryState.Error = $null
                    if ($newRecords.Count -eq 0) {
                        # Nothing recordable yet; retry in 30s
                        # instead of waiting an hour.
                        $nextRecordUtc =
                            [DateTime]::UtcNow.AddSeconds(30)
                    } else {
                        $firstRecordDone = $true
                        $nextRecordUtc =
                            [DateTime]::UtcNow.AddHours(1)
                    }
                } catch {
                    $script:SharedState.HistoryState.Error =
                        $_.Exception.Message
                    try {
                        Write-Host ("[history] 記録に失敗: {0}" -f
                            $_.Exception.Message) `
                            -ForegroundColor Yellow
                    } catch { }
                    $nextRecordUtc =
                        [DateTime]::UtcNow.AddMinutes(5)
                }
            } else {
                # Collector has not published a summary yet.
                $nextRecordUtc = [DateTime]::UtcNow.AddSeconds(10)
            }
        }
        $slept = 0
        while ($slept -lt 1000 -and
               -not $script:SharedState.Stop) {
            Start-Sleep -Milliseconds 100
            $slept += 100
        }
    }
}

function Get-HistoryResponseObject {
    param([int]$Days)
    if ($Days -lt 1) { $Days = 1 }
    if ($Days -gt 90) { $Days = 90 }
    $cutoff = (Get-Date).AddDays(-$Days)
    $records = New-Object System.Collections.ArrayList
    foreach ($record in @($script:SharedState.HistoryRecords)) {
        $recordTime = $null
        try { $recordTime = [DateTime]$record.t } catch { }
        if ($recordTime -and $recordTime -ge $cutoff) {
            [void]$records.Add($record)
        }
    }
    return [ordered]@{
        thresholds = [ordered]@{
            warnFreePercent = $script:HistoryWarnFreePercent
            critFreePercent = $script:HistoryCritFreePercent
        }
        records = @($records.ToArray())
    }
}

if ($CimWorker) {
    Invoke-CimWorkerLoop -Section $CimSection
    return
}

if ($DiskMapWorker) {
    Invoke-DiskMapScan -Drive $DiskMapDrive
    return
}

if ($SearchIndexWorker) {
    Invoke-SearchIndexLoop
    return
}

if ($HistoryWorker) {
    Invoke-HistoryLoop
    return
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
            $response.Headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
            $response.Headers["Access-Control-Allow-Headers"] = "Content-Type, Authorization, X-File-Name"
            $response.Headers["Access-Control-Expose-Headers"] = "Content-Disposition"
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
<p>PC監視エージェントは動作中です（既定は127.0.0.1のみ。-RemoteAccess時はTailscaleアドレスでも待ち受け、パスワード認証必須）。</p>
<ul>
<li>バージョン: $AgentVersion</li>
<li>ポート: $Port</li>
<li>起動時刻: $($script:StartedAtDate.ToString("yyyy-MM-dd HH:mm:ss"))</li>
<li>稼働時間: 約 $uptimeMinutes 分</li>
<li>メトリクスAPI: <code>/api/metrics</code></li>
<li>ヘルスチェック: <code>/api/health</code></li>
<li>ディスク使用量ツリーマップ: <code>/api/diskmap?drive=D</code>（走査開始は <code>&amp;scan=1</code>）</li>
<li>ファイル検索: <code>/api/search?q=文字列</code> / 状態: <code>/api/search/status</code> / 再構築: <code>/api/search/reindex</code></li>
<li>ストレージ履歴: <code>/api/history?days=30</code></li>
<li>キャッシュ・履歴はスクリプト横の <code>data</code> フォルダに保存されます</li>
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
    $script:RefresherLastStart = Get-Date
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
    if (-not $script:RefreshState.Available) {
        # v1.8.0: the collector queues jobs and serves last
        # values instead of running producers inline, so retry
        # starting the workers periodically.
        if ($PSCommandPath -and
            ((Get-Date) - $script:RefresherLastStart).TotalSeconds -gt 30) {
            $script:RefresherLastStart = Get-Date
            Start-Refresher
        }
        return
    }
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
$script:FastReaderConsecutiveRestarts = 0
$script:FastReaderRestartPending = $false
$script:FastReaderRestartDueUtc = [DateTime]::MinValue
$script:FastReaderStartAttemptUtc = [DateTime]::MinValue

function Start-FastReader {
    # Dedicated PerformanceCounter reader runspace (v1.7.2).
    # If it cannot start, FastReaderAvailable=$false and the
    # collector falls back to the legacy inline fast path.
    $script:FastReaderStartAttemptUtc = [DateTime]::UtcNow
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
    # Fast-reader watchdog (v1.7.2, hardened in v1.8.0), checked
    # on each request and in the 1s listener slices. A breadcrumb
    # older than its phase threshold means the reader is blocked
    # inside that section/counter: disable ONLY that section
    # (3 min, doubling per strike to 30 min; the reader retries
    # it afterwards) and restart the reader so the other
    # sections keep running fast. Restarts use exponential
    # backoff (2s doubling to 60s) so a reader that dies
    # immediately cannot churn-loop -- the v1.7.2 console showed
    # repeated restarts with no reason recorded. Death reasons
    # go to the console and /api/health fastReaderLastError.
    # The CIM section workers cover every section meanwhile, so
    # snapshots never stall while this happens.
    if ($script:SharedState.Stop) { return }
    $now = [DateTime]::UtcNow
    # v1.8.4: restart budget. Six restarts in 109s on the real
    # PC (each re-parsing this script) added more load than
    # the reader saved; CIM covers every section, so after 6
    # restarts in 10 minutes the reader rests for 10 minutes.
    if ($script:SharedState.FastReaderDisabledUntilUtc -and
        $now -lt [DateTime]$script:SharedState.FastReaderDisabledUntilUtc) {
        return
    }
    if ($script:FastReaderRestartPending) {
        if ($now -ge $script:FastReaderRestartDueUtc) {
            $script:FastReaderRestartPending = $false
            Restart-FastReader
        }
        return
    }
    if ($script:SharedState.FastReaderAvailable -ne $true) {
        # Retry starting the reader at most once a minute; the
        # CIM workers cover all sections in the meantime (the
        # collector no longer reads counters inline).
        if ($PSCommandPath -and
            ($now - $script:FastReaderStartAttemptUtc).TotalSeconds -gt 60) {
            Start-FastReader
        }
        return
    }
    if (-not $script:FastReaderPowerShell) { return }
    $heartbeatAgeSec = $null
    if ($script:SharedState.FastReaderHeartbeatUtc) {
        $heartbeatAgeSec = ($now -
            [DateTime]$script:SharedState.FastReaderHeartbeatUtc
            ).TotalSeconds
    }
    # Stable again: earn the backoff back.
    if ($script:FastReaderConsecutiveRestarts -gt 0 -and
        $null -ne $heartbeatAgeSec -and $heartbeatAgeSec -lt 2 -and
        ((Get-Date) - $script:FastReaderLastStart).TotalSeconds -gt 60) {
        $script:FastReaderConsecutiveRestarts = 0
    }
    $breadcrumb = $script:SharedState.FastBreadcrumb
    $hangSection = $null
    $hangAgeSec = $null
    if ($breadcrumb -and $breadcrumb.Section -and $breadcrumb.SinceUtc) {
        $ageSec = ($now - [DateTime]$breadcrumb.SinceUtc).TotalSeconds
        # Category resolution may enumerate the whole catalog;
        # give it longer than a plain counter read.
        $limitSec = 3.5
        if ($breadcrumb.Phase -eq "resolve") { $limitSec = 60 }
        if ($ageSec -gt $limitSec) {
            $hangSection = [string]$breadcrumb.Section
            $hangAgeSec = $ageSec
        }
    }
    $readerDead = $false
    $deadReason = $null
    try {
        $state = $script:FastReaderPowerShell.InvocationStateInfo.State
        if ($state -ne "Running" -and $state -ne "NotStarted") {
            $readerDead = $true
            $reasonObject =
                $script:FastReaderPowerShell.InvocationStateInfo.Reason
            if ($reasonObject) {
                $deadReason = $reasonObject.Message
            }
        }
    } catch { }
    # A stale heartbeat with a FRESH breadcrumb means the reader
    # is legitimately busy (e.g. resolving categories); only a
    # stale heartbeat with no breadcrumb counts as hung. The
    # v1.7.2 check restarted the reader in that busy state.
    # v1.8.3: threshold raised 10s -> 20s. Under heavy
    # contention the reader thread can be starved for >10s
    # between cycles; restarting then (re-parse + re-resolve)
    # made contention worse (16 restarts in 286s, no reason
    # recorded). Resolution caches now survive restarts too.
    $heartbeatHung = (-not $hangSection -and -not $breadcrumb -and
        $null -ne $heartbeatAgeSec -and $heartbeatAgeSec -gt 30 -and
        ((Get-Date) - $script:FastReaderLastStart).TotalSeconds -gt 30)
    # v1.8.6: write-stall. The real PC showed heartbeatAgeMs=0
    # and restarts=0 while no fast section had written for
    # 351s -- heartbeat proved the sleep slices ran, not that
    # sections were read. If the reader has been up >30s and
    # its last section write is >20s old (or never), restart
    # it with that reason recorded.
    $writeStalled = $false
    if (-not $hangSection -and -not $readerDead -and
        -not $breadcrumb -and
        ((Get-Date) - $script:FastReaderLastStart
        ).TotalSeconds -gt 30) {
        $lastWrite = $script:SharedState.FastReaderLastWriteUtc
        if (-not $lastWrite -or
            ($now - [DateTime]$lastWrite).TotalSeconds -gt 20) {
            $writeStalled = $true
        }
    }
    if (-not $hangSection -and -not $readerDead -and
        -not $heartbeatHung -and -not $writeStalled) {
        return
    }
    $restartTimes = @(@($script:SharedState.FastReaderRestartTimes) |
        Where-Object { ($now - [DateTime]$_).TotalMinutes -lt 10 })
    $restartTimes += $now
    $script:SharedState.FastReaderRestartTimes = $restartTimes
    if ($restartTimes.Count -ge 6) {
        $script:SharedState.FastReaderDisabledUntilUtc =
            $now.AddMinutes(10)
        $script:SharedState.FastReaderLastRestartReason =
            "再起動が10分間に6回に達したため、高速リーダーを" +
            "10分間休止します（CIM取得で代替中）"
        Write-Host ("[fastpath] 再起動が続いたため高速リーダーを" +
            "10分間休止します（CIM取得で代替中）。") `
            -ForegroundColor Yellow
    }
    $backoff = Get-BackoffSeconds `
        -Consecutive $script:FastReaderConsecutiveRestarts `
        -CapSeconds 30
    $script:FastReaderConsecutiveRestarts =
        [int]$script:FastReaderConsecutiveRestarts + 1
    $script:FastReaderRestartPending = $true
    $script:FastReaderRestartDueUtc = $now.AddSeconds($backoff)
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
        # v1.8.2: if the SAME counter hangs twice, exclude
        # just that counter permanently and keep the section
        # on the fast path; only section-level hangs (resolve /
        # enumerate, no counter named) disable the section.
        $excludedCounter = $false
        if ($counter -and $counter.Contains("/")) {
            $hangKey = "{0}|{1}" -f $hangSection,
                ($counter -replace "/", "|")
            $hangCount = 1
            try {
                if ($script:SharedState.FastHangCounts.ContainsKey(
                        $hangKey)) {
                    $hangCount = [int]$script:SharedState.`
                        FastHangCounts[$hangKey] + 1
                }
                $script:SharedState.FastHangCounts[$hangKey] =
                    $hangCount
            } catch { }
            if ($hangCount -ge 2) {
                try {
                    $script:SharedState.FastExcludedCounters[
                        $hangKey] = $now.ToString("o")
                } catch { }
                $excludedCounter = $true
            }
        }
        if ($excludedCounter) {
            Write-Host (("[fastpath] 高速取得が同じカウンターで" +
                "繰り返し停止しました: {0}（{1} / {2}）。" +
                "このカウンターだけ恒久除外し、セクションは" +
                "高速取得を続けます。リーダーを約{3}秒後に" +
                "再起動します。") -f
                $hangSection, $phase, $counter, $backoff) `
                -ForegroundColor Yellow
        } else {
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
            Write-Host (("[fastpath] 高速取得が停止しました: " +
                "{0}（{1} / {2}、約{3}秒）。このセクションだけ" +
                "約{4}分間CIM取得に切り替え、リーダーを約{5}秒後に" +
                "再起動します。") -f
                $hangSection, $phase, $counter,
                [Math]::Round($hangAgeSec), $disableMin, $backoff) `
                -ForegroundColor Yellow
        }
        try {
            if ($script:SharedState.FastRows.ContainsKey($hangSection)) {
                $script:SharedState.FastRows.Remove($hangSection)
            }
        } catch { }
    } elseif ($readerDead) {
        if (-not $deadReason -and
            $script:SharedState.FastReaderLastError) {
            $deadReason =
                [string]$script:SharedState.FastReaderLastError.message
        }
        if (-not $deadReason) {
            $deadReason = "リーダーの実行状態が終了しました" +
                "（例外情報なし）"
        }
        $script:SharedState.FastReaderLastError = [ordered]@{
            message = $deadReason
            atUtc   = $now.ToString("o")
        }
        $script:SharedState.FastReaderLastRestartReason =
            "停止: " + $deadReason
        Write-Host (("[fastpath] 高速リーダーが停止していたため" +
            "約{0}秒後に再起動します。理由: {1}") -f $backoff,
            $deadReason) `
            -ForegroundColor Yellow
    } elseif ($writeStalled) {
        $lastWriteText = "なし"
        if ($script:SharedState.FastReaderLastWriteUtc) {
            $lastWriteText = ("約{0}秒前" -f [Math]::Round(
                ($now - [DateTime]$script:SharedState.`
                    FastReaderLastWriteUtc).TotalSeconds))
        }
        $reasonText = (("高速リーダーは動作中ですが、" +
            "セクション書き込みが止まっています" +
            "（最終書き込み: {0}、周期回数: {1}）") -f
            $lastWriteText,
            [long]$script:SharedState.FastReaderCycleCount)
        $script:SharedState.FastReaderLastError = [ordered]@{
            message = $reasonText
            atUtc   = $now.ToString("o")
        }
        $script:SharedState.FastReaderLastRestartReason =
            $reasonText
        Write-Host (("[fastpath] {0}。約{1}秒後に" +
            "再起動します。") -f $reasonText, $backoff) `
            -ForegroundColor Yellow
    } else {
        # v1.8.3: heartbeat-hung restarts previously recorded
        # no reason anywhere (lastError/lastFastHang stayed
        # null through 16 restarts on the real PC).
        $reasonText = (("ハートビートが約{0}秒途絶えました" +
            "（ブレッドクラムなし）") -f
            [Math]::Round($heartbeatAgeSec))
        $script:SharedState.FastReaderLastError = [ordered]@{
            message = $reasonText
            atUtc   = $now.ToString("o")
        }
        $script:SharedState.FastReaderLastRestartReason =
            $reasonText
        Write-Host (("[fastpath] 高速リーダーの応答がないため" +
            "約{0}秒後に再起動します。理由: {1}") -f $backoff,
            $reasonText) `
            -ForegroundColor Yellow
    }
    if ($hangSection) {
        $script:SharedState.FastReaderLastRestartReason =
            ("停止検知: {0} / {1} / {2}" -f $hangSection,
                [string]$breadcrumb.Phase,
                [string]$breadcrumb.Counter)
    }
    $script:SharedState.FastBreadcrumb = $null
    # Abandon now; the replacement starts after the backoff.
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
}

function Stop-FastReader {
    # BeginStop only, same reason as Stop-Refresher.
    if ($script:FastReaderPowerShell) {
        try {
            [void]$script:FastReaderPowerShell.BeginStop($null, $null)
        } catch { }
    }
}

# ------------------------------------------- v1.8.0 worker management
# Main-process side of the CIM section workers, disk map scans,
# search index worker and history recorder. All restarts abandon
# the old runspace with BeginStop (never awaited) and use
# exponential backoff capped at 60s, so a repeatedly dying or
# hanging worker cannot churn-loop.

function New-AgentWorker {
    param([string]$Arguments)
    if ([string]::IsNullOrEmpty($PSCommandPath)) { return $null }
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
        "& '$escapedPath' -Port $Port -IntervalMs $script:IntervalMs " +
        $Arguments)
    $async = $worker.BeginInvoke()
    return @{
        PowerShell = $worker; Runspace = $runspace; Async = $async
        StartedUtc = [DateTime]::UtcNow
    }
}

function Get-BackoffSeconds {
    param([int]$Consecutive, [int]$CapSeconds = 60)
    return [Math]::Min($CapSeconds,
        [Math]::Pow(2, $Consecutive + 1))
}

$script:CimWorkers = @{}
$script:CimRestartState = @{}

function Start-CimWorker {
    param([string]$Section)
    try {
        $generation = 1
        if ($script:SharedState.CimGeneration.ContainsKey($Section)) {
            $generation = [int]$script:SharedState.CimGeneration[$Section] + 1
        }
        $script:SharedState.CimGeneration[$Section] = $generation
        $entry = New-AgentWorker -Arguments (
            "-CimWorker -CimSection $Section " +
            "-CimGeneration $generation")
        if ($entry) { $script:CimWorkers[$Section] = $entry }
    } catch {
        Write-Host ("[cim] {0} ワーカーを開始できませんでした: {1}" -f
            $Section, $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Start-CimWorkers {
    foreach ($section in @("cpu", "memory", "network", "disk",
            "system")) {
        $script:CimRestartState[$section] = @{
            Consecutive = 0; Pending = $false
            DueUtc = [DateTime]::MinValue
        }
        Start-CimWorker -Section $section
    }
}

function Test-CimWorkersAlive {
    $now = [DateTime]::UtcNow
    foreach ($section in @("cpu", "memory", "network", "disk",
            "system")) {
        $restart = $script:CimRestartState[$section]
        if (-not $restart) { continue }
        if ($restart.Pending) {
            if ($now -ge $restart.DueUtc) {
                $restart.Pending = $false
                Start-CimWorker -Section $section
            }
            continue
        }
        $entry = $script:CimWorkers[$section]
        if (-not $entry) {
            if ($PSCommandPath) { Start-CimWorker -Section $section }
            continue
        }
        $status = $null
        try {
            if ($script:SharedState.CimStatus.ContainsKey($section)) {
                $status = $script:SharedState.CimStatus[$section]
            }
        } catch { }
        # Stable again: earn the backoff back.
        if ($restart.Consecutive -gt 0 -and $status -and
            $status.LastFetchUtc -and
            ($now - [DateTime]$status.LastFetchUtc).TotalSeconds -lt 10 -and
            ($now - $entry.StartedUtc).TotalSeconds -gt 60) {
            $restart.Consecutive = 0
        }
        $dead = $false
        try {
            $state = $entry.PowerShell.InvocationStateInfo.State
            if ($state -ne "Running" -and $state -ne "NotStarted") {
                $dead = $true
            }
        } catch { }
        $inFlightSec = $null
        if ($status -and $status.InFlightSinceUtc) {
            $inFlightSec = ($now -
                [DateTime]$status.InFlightSinceUtc).TotalSeconds
        }
        $hung = ($null -ne $inFlightSec -and $inFlightSec -gt 8)
        # v1.8.3: heartbeat watchdog. v1.8.2 only restarted on
        # death or an in-flight query over 8s; a worker whose
        # loop stopped advancing for any other reason (the
        # real PC showed loops=1 after 286s with no error)
        # was never recovered.
        $heartbeatStale = $false
        if (-not $hung -and $status -and $status.HeartbeatUtc -and
            ($now - $entry.StartedUtc).TotalSeconds -gt 20 -and
            ($now - [DateTime]$status.HeartbeatUtc
            ).TotalSeconds -gt 12) {
            $hung = $true
            $heartbeatStale = $true
        }
        # v1.8.6: a worker that heartbeats but never publishes
        # (skip-path bug, invisible fetch failures) is just as
        # hung. If the section value is >20s old and this
        # worker has been up >30s, abandon and restart it.
        if (-not $hung -and
            ($now - $entry.StartedUtc).TotalSeconds -gt 30) {
            try {
                $staleKey = $section
                if ($section -eq "disk") {
                    $staleKey = "diskFormatted"
                }
                $staleAgeSec = $null
                if ($script:SharedState.Volatile.ContainsKey(
                        $staleKey)) {
                    $staleEntry =
                        $script:SharedState.Volatile[$staleKey]
                    if ($staleEntry.ReadUtc) {
                        $staleAgeSec = ($now -
                            [DateTime]$staleEntry.ReadUtc
                        ).TotalSeconds
                    }
                }
                if ($null -eq $staleAgeSec -or
                    $staleAgeSec -gt 20) {
                    $hung = $true
                    $heartbeatStale = $true
                }
            } catch { }
        }
        if (-not $dead -and -not $hung) { continue }
        $backoff = Get-BackoffSeconds `
            -Consecutive $restart.Consecutive -CapSeconds 15
        $restart.Consecutive = [int]$restart.Consecutive + 1
        $restart.Pending = $true
        $restart.DueUtc = $now.AddSeconds($backoff)
        if ($hung) {
            if ($heartbeatStale) {
                Write-Host (("[cim] {0} ワーカーの応答が約{1}秒" +
                    "ありません。放棄して約{2}秒後に再起動します。" +
                    "その項目は前回値を表示中です。") -f $section,
                    [Math]::Round(($now -
                        [DateTime]$status.HeartbeatUtc
                    ).TotalSeconds), $backoff) `
                    -ForegroundColor Yellow
            } else {
            Write-Host (("[cim] {0} のCIM取得が約{1}秒固まっている" +
                "ため、ワーカーを放棄して約{2}秒後に再起動します。" +
                "その項目は前回値を表示中です。") -f $section,
                [Math]::Round($inFlightSec), $backoff) `
                -ForegroundColor Yellow
            }
        } else {
            $reason = $null
            try {
                $reasonObject =
                    $entry.PowerShell.InvocationStateInfo.Reason
                if ($reasonObject) { $reason = $reasonObject.Message }
            } catch { }
            Write-Host (("[cim] {0} ワーカーが停止しました" +
                "（約{1}秒後に再起動）: {2}") -f $section, $backoff,
                $reason) -ForegroundColor Yellow
        }
        try {
            [void]$entry.PowerShell.BeginStop($null, $null)
        } catch { }
        $script:CimWorkers.Remove($section)
    }
}

function Stop-CimWorkers {
    foreach ($section in @($script:CimWorkers.Keys)) {
        try {
            [void]$script:CimWorkers[$section].PowerShell.BeginStop(
                $null, $null)
        } catch { }
    }
    $script:CimWorkers.Clear()
}

$script:DiskMapWorkers = @{}

function Start-DiskMapScan {
    param([string]$Drive)
    $letter = $Drive.ToUpperInvariant()
    $entry = $null
    if ($script:SharedState.DiskMaps.ContainsKey($letter)) {
        $entry = $script:SharedState.DiskMaps[$letter]
    }
    if ($entry -and $entry.State -eq "scanning") { return $false }
    $generation = 1
    if ($entry -and $entry.Generation) {
        $generation = [int]$entry.Generation + 1
    }
    if (-not $entry) {
        $entry = @{
            State = "idle"; Progress = $null; ScannedAt = $null
            TotalBytes = $null; FreeBytes = $null
            SkippedDirs = 0; Error = $null; Tree = $null
            Json = $null; Generation = 0
            HeartbeatUtc = [DateTime]::UtcNow
        }
        $script:SharedState.DiskMaps[$letter] = $entry
    }
    $entry.Generation = $generation
    $entry.State = "scanning"
    $entry.Error = $null
    $entry.Progress = [ordered]@{
        files = 0; dirs = 0; bytes = 0; currentPath = $null
    }
    $entry.HeartbeatUtc = [DateTime]::UtcNow
    try {
        $worker = New-AgentWorker -Arguments (
            "-DiskMapWorker -DiskMapDrive $letter " +
            "-DiskMapGeneration $generation")
        if (-not $worker) { throw "ワーカーを開始できません" }
        $script:DiskMapWorkers[$letter] = $worker
        return $true
    } catch {
        $entry.State = "error"
        $entry.Error = $_.Exception.Message
        return $false
    }
}

function Test-DiskMapWorkersAlive {
    $now = [DateTime]::UtcNow
    foreach ($letter in @($script:DiskMapWorkers.Keys)) {
        $worker = $script:DiskMapWorkers[$letter]
        $entry = $null
        if ($script:SharedState.DiskMaps.ContainsKey($letter)) {
            $entry = $script:SharedState.DiskMaps[$letter]
        }
        $dead = $false
        try {
            $state = $worker.PowerShell.InvocationStateInfo.State
            if ($state -ne "Running" -and $state -ne "NotStarted") {
                $dead = $true
            }
        } catch { }
        if ($dead) {
            if ($entry -and $entry.State -eq "scanning") {
                $entry.State = "error"
                $entry.Error = "走査ワーカーが停止しました。"
            }
            $script:DiskMapWorkers.Remove($letter)
            continue
        }
        if ($entry -and $entry.State -eq "scanning" -and
            $entry.HeartbeatUtc -and
            ($now - [DateTime]$entry.HeartbeatUtc).TotalSeconds -gt 120) {
            Write-Host (("[diskmap] {0}: 走査の進捗が120秒以上" +
                "止まっているため放棄します。") -f $letter) `
                -ForegroundColor Yellow
            try {
                [void]$worker.PowerShell.BeginStop($null, $null)
            } catch { }
            $entry.State = "error"
            $entry.Error = "走査が停止したため放棄しました。" +
                "再走査できます。"
            $entry.Generation = [int]$entry.Generation + 1
            $script:DiskMapWorkers.Remove($letter)
        }
    }
}

function Stop-DiskMapWorkers {
    foreach ($letter in @($script:DiskMapWorkers.Keys)) {
        try {
            [void]$script:DiskMapWorkers[$letter].PowerShell.BeginStop(
                $null, $null)
        } catch { }
    }
    $script:DiskMapWorkers.Clear()
}

$script:SearchWorker = $null
$script:SearchRestartState = @{
    Consecutive = 0; Pending = $false
    DueUtc = [DateTime]::MinValue
}

function Start-SearchIndexWorker {
    try {
        $generation = [int]$script:SharedState.SearchIndexGeneration + 1
        $script:SharedState.SearchIndexGeneration = $generation
        $script:SearchWorker = New-AgentWorker -Arguments (
            "-SearchIndexWorker " +
            "-SearchIndexGeneration $generation")
    } catch {
        Write-Host ("[search] ワーカーを開始できませんでした: {0}" -f
            $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Test-SearchIndexWorkerAlive {
    $now = [DateTime]::UtcNow
    $restart = $script:SearchRestartState
    if ($restart.Pending) {
        if ($now -ge $restart.DueUtc) {
            $restart.Pending = $false
            Start-SearchIndexWorker
        }
        return
    }
    if (-not $script:SearchWorker) {
        if ($PSCommandPath) { Start-SearchIndexWorker }
        return
    }
    $dead = $false
    try {
        $state = $script:SearchWorker.PowerShell.InvocationStateInfo.State
        if ($state -ne "Running" -and $state -ne "NotStarted") {
            $dead = $true
        }
    } catch { }
    $searchState = $script:SharedState.SearchState
    $hung = ($searchState.State -eq "indexing" -and
        $searchState.HeartbeatUtc -and
        ($now - [DateTime]$searchState.HeartbeatUtc).TotalSeconds -gt 180)
    if (-not $dead -and -not $hung) {
        if ($restart.Consecutive -gt 0 -and
            ($now - $script:SearchWorker.StartedUtc).TotalSeconds -gt 120) {
            $restart.Consecutive = 0
        }
        return
    }
    $backoff = Get-BackoffSeconds -Consecutive $restart.Consecutive
    $restart.Consecutive = [int]$restart.Consecutive + 1
    $restart.Pending = $true
    $restart.DueUtc = $now.AddSeconds($backoff)
    Write-Host (("[search] インデックスワーカーを放棄して" +
        "約{0}秒後に再起動します。") -f $backoff) `
        -ForegroundColor Yellow
    try {
        [void]$script:SearchWorker.PowerShell.BeginStop($null, $null)
    } catch { }
    $script:SearchWorker = $null
    if ($hung) { $searchState.ReindexRequested = $true }
}

function Stop-SearchIndexWorker {
    if ($script:SearchWorker) {
        try {
            [void]$script:SearchWorker.PowerShell.BeginStop(
                $null, $null)
        } catch { }
        $script:SearchWorker = $null
    }
}

$script:HistoryWorkerEntry = $null
$script:HistoryWorkerLastStart = [DateTime]::MinValue

function Start-HistoryWorker {
    try {
        $script:HistoryWorkerEntry = New-AgentWorker `
            -Arguments "-HistoryWorker"
        $script:HistoryWorkerLastStart = [DateTime]::UtcNow
    } catch {
        Write-Host ("[history] ワーカーを開始できませんでした: {0}" -f
            $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Test-HistoryWorkerAlive {
    if (-not $script:HistoryWorkerEntry) {
        if ($PSCommandPath -and
            ([DateTime]::UtcNow -
                $script:HistoryWorkerLastStart).TotalSeconds -gt 30) {
            Start-HistoryWorker
        }
        return
    }
    $dead = $false
    try {
        $state = $script:HistoryWorkerEntry.PowerShell.`
            InvocationStateInfo.State
        if ($state -ne "Running" -and $state -ne "NotStarted") {
            $dead = $true
        }
    } catch { }
    if ($dead -and
        ([DateTime]::UtcNow -
            $script:HistoryWorkerLastStart).TotalSeconds -gt 30) {
        Write-Host "[history] ワーカーが停止したため再起動します。" `
            -ForegroundColor Yellow
        $script:HistoryWorkerEntry = $null
        Start-HistoryWorker
    }
}

function Stop-HistoryWorker {
    if ($script:HistoryWorkerEntry) {
        try {
            [void]$script:HistoryWorkerEntry.PowerShell.BeginStop(
                $null, $null)
        } catch { }
        $script:HistoryWorkerEntry = $null
    }
}

function Get-QueryParam {
    param([string]$Query, [string]$Name)
    if ([string]::IsNullOrEmpty($Query)) { return $null }
    $text = $Query.TrimStart("?")
    foreach ($pair in ($text -split "&")) {
        if (-not $pair) { continue }
        $parts = $pair -split "=", 2
        $key = [System.Uri]::UnescapeDataString(
            ($parts[0] -replace "\+", " "))
        if ($key -eq $Name) {
            if ($parts.Count -lt 2) { return "" }
            return [System.Uri]::UnescapeDataString(
                ($parts[1] -replace "\+", " "))
        }
    }
    return $null
}

$script:CollectorPowerShell = $null
$script:CollectorRunspace = $null
$script:CollectorAsync = $null
$script:CollectorLastStart = [DateTime]::MinValue
$script:CollectorAvailable = $false
$script:CollectorRestarts = 0

function Publish-InlineSnapshotIfStale {
    # v1.8.5 structural guarantee: if the background
    # collector has not published for >3 intervals (thread
    # starvation, watchdog restart re-parsing this script,
    # a hung assembly), the HTTP main thread assembles and
    # publishes a snapshot itself. Assembly only reads the
    # shared volatile store + SWR cache (measured ~128ms on
    # the real PC) and runs no synchronous query, so this
    # cannot stall on WMI/counters. Throttled to one attempt
    # per interval; counted in health so it stays visible.
    try {
        if (-not $script:CollectorAvailable) { return }
        $ageMs = Get-SnapshotAgeMs
        $staleLimitMs = [Math]::Max(1500, $script:IntervalMs * 3)
        if ($null -ne $ageMs -and $ageMs -le $staleLimitMs) {
            return
        }
        if ($null -eq $ageMs -and $script:SharedState.Ready) {
            return
        }
        $lastInline = $script:SharedState.CollectorLastInlineUtc
        if ($lastInline -and
            ([DateTime]::UtcNow -
                [DateTime]$lastInline).TotalMilliseconds -lt
                $script:IntervalMs) {
            return
        }
        $script:SharedState.CollectorLastInlineUtc =
            [DateTime]::UtcNow
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $json = Get-MetricsJson
        $script:SharedState.Json = $json
        $script:SharedState.SnapshotUtc = [DateTime]::UtcNow
        $script:SharedState.LastCollectionUtc =
            [DateTime]::UtcNow
        $script:SharedState.Ready = $true
        $script:SharedState.CollectorPublishCount =
            [long]$script:SharedState.CollectorPublishCount + 1
        $script:SharedState.CollectorInlinePublishes =
            [long]$script:SharedState.CollectorInlinePublishes + 1
        $watch.Stop()
        $script:SharedState.CollectorLastInlineMs =
            [long]$watch.ElapsedMilliseconds
        $script:SharedState.CollectorLastInlineError = $null
        try {
            $script:SharedState.CollectorPhase = @{
                Phase = "inline-publish"
                SinceUtc = [DateTime]::UtcNow
                Generation = 0 }
        } catch { }
    } catch {
        try {
            $script:SharedState.CollectorLastInlineError =
                $_.Exception.Message
        } catch { }
    }
}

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
        # v1.8.5: never leave a previous generation's phase
        # label in place while the new collector parses this
        # script; health must show "starting" + generation.
        try {
            $script:SharedState.CollectorPhase = @{
                Phase = "starting"
                SinceUtc = [DateTime]::UtcNow
                Generation = $generation }
            $script:SharedState.CollectorHeartbeatUtc =
                [DateTime]::UtcNow
        } catch { }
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
        # v1.8.2: only earn the backoff back after SUSTAINED
        # freshness (60s since the last restart). v1.8.1 reset
        # the counter the moment one fresh snapshot appeared,
        # so the throttle was always 10s and a collector that
        # published once then hung restarted every ~11s --
        # exactly the observed snapshot cadence -- each restart
        # re-parsing this whole script in a new runspace and
        # adding to the contention that caused the hang.
        $sinceRestartSec = 999999
        if ($script:SharedState.LastWatchdogRestartUtc) {
            $sinceRestartSec = ([DateTime]::UtcNow -
                [DateTime]$script:SharedState.LastWatchdogRestartUtc
                ).TotalSeconds
        }
        if ($sinceRestartSec -gt 60) {
            $script:SharedState.ConsecutiveWatchdogRestarts = 0
        }
    } elseif ($null -ne $staleSec) {
        $consecutive =
            [int]$script:SharedState.ConsecutiveWatchdogRestarts
        $throttleSec = [Math]::Min(120,
            15 * [Math]::Pow(2, [Math]::Max(0, $consecutive - 1)))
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

# v1.9.0: one-shot password / token management, then exit.
if ($SetPassword) {
    if (Set-AgentPassword) { exit 0 } else { exit 1 }
}
if ($RevokeTokens) {
    [void](Load-AuthData)
    if ($script:AuthData) {
        $script:AuthData.tokens = @()
        Save-AuthData
        Write-Host "発行済みトークンをすべて失効しました。"
    } else {
        Write-Host "auth.json がありません（パスワード未設定）。"
    }
    exit 0
}
[void](Load-AuthData)
if ($MaxUploadMB -gt 0) {
    $script:MaxUploadBytes = [long]$MaxUploadMB * 1MB
}
[void](Load-FileRoots -ParamRoots $FileRoot)
$script:RemoteAccessActive = $false
$tailscaleAddresses = @()
if ($RemoteAccess) {
    $tailscaleAddresses = @(Get-TailscaleAddresses)
    if ($tailscaleAddresses.Count -eq 0) {
        Write-Host ("[remote] Tailscaleアドレス（100.64.0.0/10）が" +
            "見つかりません。Tailscaleが接続されているか確認して" +
            "ください。リモート待受はせず、127.0.0.1のみで" +
            "起動します。") -ForegroundColor Yellow
    } elseif (-not (Test-PasswordConfigured)) {
        Write-Host ("[remote] パスワード未設定のため、リモート" +
            "アクセスは全て拒否されます。先に -SetPassword を" +
            "実行してください。") -ForegroundColor Yellow
    }
}
# v1.9.1: double-start guard. If something already listens on
# the loopback port, assume an agent instance is running and
# exit quietly (exit 0 so the scheduled task does not restart
# this copy in a loop).
$portInUse = $false
try {
    $existing = Get-NetTCPConnection -LocalAddress "127.0.0.1" `
        -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($existing) { $portInUse = $true }
} catch { }
if ($portInUse) {
    $msg = "[startup] ポート $Port は既に使用中のため起動しません" +
        "（エージェントが既に動いている可能性があります）。"
    Write-Host $msg -ForegroundColor Yellow
    Write-AgentLog $msg
    exit 0
}
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
foreach ($tsAddr in $tailscaleAddresses) {
    $listener.Prefixes.Add("http://${tsAddr}:$Port/")
}
try {
    $listener.Start()
    if ($tailscaleAddresses.Count -gt 0) {
        $script:RemoteAccessActive = $true
        $script:ListenAddresses =
            @("127.0.0.1") + $tailscaleAddresses
    }
} catch {
    if ($tailscaleAddresses.Count -gt 0) {
        # Binding a non-loopback prefix can need a urlacl
        # reservation. Fall back to loopback only and explain.
        Write-Host ("[remote] Tailscaleアドレスで待ち受けでき" +
            "ませんでした: $($_.Exception.Message)") `
            -ForegroundColor Yellow
        foreach ($tsAddr in $tailscaleAddresses) {
            Write-Host ("  管理者PowerShellで一度だけ実行: " +
                "netsh http add urlacl " +
                "url=http://${tsAddr}:$Port/ user=$env:USERNAME")
        }
        Write-Host "  127.0.0.1のみで起動を続けます。"
        $listener = New-Object System.Net.HttpListener
        $listener.Prefixes.Add("http://127.0.0.1:$Port/")
        try { $listener.Start() } catch {
            Write-Host "エージェントを起動できませんでした: $($_.Exception.Message)" -ForegroundColor Red
            Write-AgentLog ("[startup] 起動失敗: " + $_.Exception.Message)
            exit 1
        }
    } else {
        Write-Host "エージェントを起動できませんでした: $($_.Exception.Message)" -ForegroundColor Red
        Write-AgentLog ("[startup] 起動失敗: " + $_.Exception.Message)
        Write-Host "ポート $Port が他のアプリに使われていないか確認してください。"
        Write-Host "権限エラーの場合は、管理者PowerShellで次を一度だけ実行すると使えるようになります:"
        Write-Host "  netsh http add urlacl url=http://127.0.0.1:$Port/ user=$env:USERNAME"
        exit 1
    }
}

Write-Host "Aoi PC Monitor Agent v$AgentVersion" -ForegroundColor Cyan
Write-AgentLog ("Aoi PC Monitor Agent v$AgentVersion 起動 " +
    "(RemoteAccess=$([bool]$RemoteAccess), " +
    "listen=$($script:ListenAddresses -join ','), " +
    "fileRoots=$($script:FileRoots.Count))")
if ($script:RemoteAccessActive) {
    foreach ($listenAddr in $script:ListenAddresses) {
        Write-Host "  http://${listenAddr}:$Port/"
    }
    Write-Host "  リモートアクセス有効（Tailscale内のみ、パスワード認証必須）"
} else {
    Write-Host "  http://127.0.0.1:$Port/  (127.0.0.1のみ)"
}
if ($script:FileRoots.Count -gt 0) {
    Write-Host ("  ファイルやり取り: 許可フォルダ {0} 件" +
        "（一覧・ダウンロード・アップロードのみ、認証必須）" -f `
        $script:FileRoots.Count)
    foreach ($fr in $script:FileRoots) {
        Write-Host "    - $($fr.Name): $($fr.Path)"
    }
} else {
    Write-Host "  ファイルやり取り: 無効（-FileRoot で許可フォルダを指定）"
}
Write-Host "  収集間隔: $($script:IntervalMs)ms（-IntervalMs で変更可）"
Write-Host "  スタートページ https://aoi-avent.github.io/ のPCモニターから接続できます。"
Write-Host "  終了するには Ctrl+C を押してください。"
if (-not (Initialize-NativeHelper)) {
    Write-Host ("[search] ネイティブ補助をコンパイルできません" +
        "でした。検索・インデックス保存はPowerShell実装で" +
        "動作します（低速になる場合があります）。") `
        -ForegroundColor Yellow
}
Load-DiskMapCache
Load-HistoryCache
Start-Refresher
Start-FastReader
Start-CimWorkers
Start-SearchIndexWorker
Start-HistoryWorker
Start-Collector

$script:LastSummaryLogUtc = [DateTime]::UtcNow
try {
    while ($listener.IsListening) {
        $context = $null
        try {
            # Wait for a request in 1s slices so the watchdogs run
            # even when no client is polling (v1.6.1).
            $asyncContext = $listener.BeginGetContext($null, $null)
            while (-not $asyncContext.AsyncWaitHandle.WaitOne(1000)) {
                # v1.8.2: one summary line per minute so the
                # console alone shows cycle time, section ages
                # and mode during a stall.
                if (([DateTime]::UtcNow -
                        $script:LastSummaryLogUtc).TotalSeconds -ge
                        60) {
                    $script:LastSummaryLogUtc = [DateTime]::UtcNow
                    try {
                        $ageParts = New-Object `
                            System.Collections.ArrayList
                        foreach ($ageKey in @("cpu", "memory",
                                "network", "diskFormatted")) {
                            $ageText = "?"
                            if ($script:SharedState.Volatile.ContainsKey($ageKey)) {
                                $ageText = [string][Math]::Round(
                                    ([DateTime]::UtcNow -
                                        [DateTime]$script:SharedState.Volatile[$ageKey].ReadUtc
                                    ).TotalSeconds) + "s"
                            }
                            [void]$ageParts.Add(
                                ("{0}={1}" -f $ageKey, $ageText))
                        }
                        $crumbText = ""
                        if ($script:SharedState.FastBreadcrumb) {
                            $crumbText = " crumb={0}/{1}/{2}" -f
                                $script:SharedState.FastBreadcrumb.Section,
                                $script:SharedState.FastBreadcrumb.Phase,
                                $script:SharedState.FastBreadcrumb.Counter
                        }
                        Write-Host (("[summary] cycle={0}ms " +
                            "snapshotAge={1}ms mode={2} ages: {3}{4}") -f
                            $script:SharedState.CollectorCycleMs,
                            (Get-SnapshotAgeMs),
                            $script:SharedState.CollectionMode,
                            (@($ageParts.ToArray()) -join " "),
                            $crumbText) -ForegroundColor DarkGray
                    } catch { }
                }
                Test-CollectorAlive
                Publish-InlineSnapshotIfStale
                Test-FastReaderAlive
                Test-RefresherAlive
                Test-CimWorkersAlive
                Test-DiskMapWorkersAlive
                Test-SearchIndexWorkerAlive
                Test-HistoryWorkerAlive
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

            $postPaths = @("/api/login", "/api/logout",
                "/api/files/upload")
            if ($method -ne "GET" -and
                    -not ($method -eq "POST" -and
                        $postPaths -contains $path)) {
                $body = [ordered]@{
                    error = "method_not_allowed"
                    message = "このメソッドは対応していません。"
                } | ConvertTo-Json -Depth 4 -Compress
                Send-Response -Context $context -StatusCode 405 `
                    -ContentType "application/json; charset=utf-8" -Body $body -Origin $origin
                continue
            }

            # v1.9.0 auth gate: non-loopback always needs a token;
            # file API always needs one; -RequireLocalAuth extends
            # it to loopback. /api/login is the only exemption.
            $isLoopback = Test-IsLoopbackRequest -Request $request
            $isFileApi = $path.StartsWith("/api/files")
            $needsAuth = (-not $isLoopback) -or $isFileApi -or `
                [bool]$RequireLocalAuth
            if ($needsAuth -and $path -ne "/api/login") {
                $token = Get-RequestToken -Request $request
                if (-not (Test-AgentToken -Token $token)) {
                    $body = [ordered]@{
                        error = "unauthorized"
                        authRequired = $true
                        passwordSet = [bool](Test-PasswordConfigured)
                        message = ("パスワード認証が必要です。" +
                            "スタートページでログインしてください。")
                    } | ConvertTo-Json -Depth 4 -Compress
                    Send-Response -Context $context -StatusCode 401 `
                        -ContentType "application/json; charset=utf-8" -Body $body -Origin $origin
                    continue
                }
            }

            switch ($path) {
                "/api/login" {
                    if ($method -ne "POST") {
                        Send-JsonObject -Context $context `
                            -StatusCode 405 -Origin $origin `
                            -Object ([ordered]@{
                                error = "method_not_allowed"
                                message = "POSTのみ対応しています。" })
                    } else {
                        Invoke-LoginRequest -Context $context `
                            -Origin $origin
                    }
                }
                "/api/logout" {
                    $token = Get-RequestToken -Request $request
                    if ($token) { Remove-AgentToken -Token $token }
                    Send-JsonObject -Context $context `
                        -StatusCode 200 -Origin $origin `
                        -Object ([ordered]@{
                            ok = $true
                            message = "ログアウトしました。" })
                }
                "/api/files" {
                    Invoke-FilesListRequest -Context $context `
                        -Origin $origin
                }
                "/api/files/download" {
                    Invoke-FilesDownloadRequest -Context $context `
                        -Origin $origin
                }
                "/api/files/upload" {
                    if ($method -ne "POST") {
                        Send-JsonObject -Context $context `
                            -StatusCode 405 -Origin $origin `
                            -Object ([ordered]@{
                                error = "method_not_allowed"
                                message = "POSTのみ対応しています。" })
                    } else {
                        Invoke-FilesUploadRequest -Context $context `
                            -Origin $origin
                    }
                }
                "/api/metrics" {
                    Test-CollectorAlive
                    Publish-InlineSnapshotIfStale
                    Test-FastReaderAlive
                    Test-RefresherAlive
                    # v1.8.6: CIM watchdog must run under polling
                    # load too. It previously ran only in idle
                    # listener slices and /api/health, so with
                    # the UI polling every 250ms a stalled CIM
                    # worker was never restarted.
                    Test-CimWorkersAlive
                    if (-not $script:CollectorAvailable) {
                        # Synchronous fallback (no script path / runspace
                        # could not start). Correct but may be slow.
                        # This is the ONLY path where collection runs
                        # queries inline (v1.8.0).
                        try {
                            $script:SyncFallbackMode = $true
                            try {
                                $json = Get-MetricsJson
                            } finally {
                                $script:SyncFallbackMode = $false
                            }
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
                    Test-CimWorkersAlive
                    Test-DiskMapWorkersAlive
                    Test-SearchIndexWorkerAlive
                    Test-HistoryWorkerAlive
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
                    $producerStatsObject = [ordered]@{}
                    foreach ($producerName in @(
                            $script:SharedState.ProducerStats.Keys |
                            Sort-Object)) {
                        $pEntry = $script:SharedState.ProducerStats[
                            $producerName]
                        $producerStatsObject[$producerName] =
                            [ordered]@{
                            lastWriteAgeMs = $(if ($pEntry.LastWriteUtc) {
                                [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$pEntry.LastWriteUtc).TotalMilliseconds)
                            } else { $null })
                            loops = $pEntry.Loops
                            lastError = $pEntry.LastError
                            lastAttemptAgeMs = $(if ($pEntry.LastAttemptUtc) {
                                [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$pEntry.LastAttemptUtc).TotalMilliseconds)
                            } else { $null })
                        }
                    }
                    # v1.8.3: one search-status computation so
                    # search.count and heavyJobs.searchCount
                    # can never disagree again.
                    $searchStatus = Get-SearchStatusObject
                    # v1.8.3: fastPathDetail always lists all
                    # five sections with a state, even ones
                    # the reader has not reached yet.
                    $fastDetailText = $script:SharedState.FastPathDetail
                    try {
                        $detailObj =
                            $script:SharedState.FastDetailObject
                        $detailParts = New-Object `
                            System.Collections.ArrayList
                        foreach ($secName in @("cpu", "memory",
                                "network", "disk", "system")) {
                            $secDetail = $null
                            if ($detailObj -and
                                $detailObj.Contains($secName)) {
                                $secDetail = $detailObj[$secName]
                            }
                            if ($secDetail) {
                                $secText = "{0}={1}" -f $secName,
                                    $secDetail.status
                                if ($secDetail.category) {
                                    $secText +=
                                        "($($secDetail.category))"
                                }
                                if ($secDetail.reason) {
                                    $secText +=
                                        ": $($secDetail.reason)"
                                }
                            } else {
                                $secText = (("{0}=pending: " +
                                    "高速取得の解決待ち" +
                                    "（CIM取得で代替中）") -f
                                    $secName)
                            }
                            [void]$detailParts.Add($secText)
                        }
                        $fastDetailText =
                            (@($detailParts.ToArray()) -join "; ")
                    } catch { }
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
                        fastPathDetail = $fastDetailText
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
                        fastReaderLastError = $script:SharedState.FastReaderLastError
                        nativeAvailable = $script:SharedState.NativeAvailable
                        volatileAgeMs = [ordered]@{
                            cpu = $(if ($script:SharedState.Volatile.ContainsKey("cpu")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["cpu"].ReadUtc).TotalMilliseconds) } else { $null })
                            memory = $(if ($script:SharedState.Volatile.ContainsKey("memory")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["memory"].ReadUtc).TotalMilliseconds) } else { $null })
                            network = $(if ($script:SharedState.Volatile.ContainsKey("network")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["network"].ReadUtc).TotalMilliseconds) } else { $null })
                            disk = $(if ($script:SharedState.Volatile.ContainsKey("diskFormatted")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["diskFormatted"].ReadUtc).TotalMilliseconds) } else { $null })
                            system = $(if ($script:SharedState.Volatile.ContainsKey("system")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["system"].ReadUtc).TotalMilliseconds) } else { $null })
                        }
                        cimStatus = $(@(
                            foreach ($sectionName in @("cpu", "memory", "network", "disk", "system")) {
                                $cimEntry = $null
                                if ($script:SharedState.CimStatus.ContainsKey($sectionName)) {
                                    $cimEntry = $script:SharedState.CimStatus[$sectionName]
                                }
                                if ($cimEntry) {
                                    "{0}: gen={7} streak={1} lastFetchAgeMs={2} inFlightAgeMs={3} heartbeatAgeMs={4} lastFetchDurationMs={5} error={6}" -f $sectionName, $cimEntry.ErrorStreak, $(if ($cimEntry.LastFetchUtc) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$cimEntry.LastFetchUtc).TotalMilliseconds) } else { "null" }), $(if ($cimEntry.InFlightSinceUtc) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$cimEntry.InFlightSinceUtc).TotalMilliseconds) } else { "null" }), $(if ($cimEntry.HeartbeatUtc) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$cimEntry.HeartbeatUtc).TotalMilliseconds) } else { "null" }), $(if ($null -ne $cimEntry.LastFetchDurationMs) { [long]$cimEntry.LastFetchDurationMs } else { "null" }), $cimEntry.Error, $cimEntry.Generation
                                } else {
                                    "{0}: (未開始)" -f $sectionName
                                }
                            }) -join "; ")
                        search = $searchStatus
                        diskMaps = $(@(
                            foreach ($driveLetter in @($script:SharedState.DiskMaps.Keys | Sort-Object)) {
                                "{0}={1}" -f $driveLetter, $script:SharedState.DiskMaps[$driveLetter].State
                            }) -join "; ")
                        history = [ordered]@{
                            count = [int]$script:SharedState.HistoryState.Count
                            lastRecordUtc = $(if ($script:SharedState.HistoryState.LastRecordUtc) { ([DateTime]$script:SharedState.HistoryState.LastRecordUtc).ToString("o") } else { $null })
                            error = $script:SharedState.HistoryState.Error
                        }
                        collectorCycleMs = $script:SharedState.CollectorCycleMs
                        collectorCycleMaxMs = $script:SharedState.CollectorCycleMaxMs
                        collectorJsonMs = $script:SharedState.CollectorJsonMs
                        collectorJsonMaxMs = $script:SharedState.CollectorJsonMaxMs
                        collectorJsonFallbacks = [long]$script:SharedState.CollectorJsonFallbacks
                        collectorLastJsonError = $script:SharedState.CollectorLastJsonError
                        collectorPhaseMs = $script:SharedState.CollectorPhaseMs
                        collectorWaitMs = $script:SharedState.CollectorWaitMs
                        collectorWaitMaxMs = $script:SharedState.CollectorWaitMaxMs
                        collectorInlinePublishes = [long]$script:SharedState.CollectorInlinePublishes
                        collectorLastInlineMs = $script:SharedState.CollectorLastInlineMs
                        collectorLastInlineError = $script:SharedState.CollectorLastInlineError
                        snapshotBytes = $script:SharedState.SnapshotBytes
                        fastReaderLastRestartReason = $script:SharedState.FastReaderLastRestartReason
                        collectorLastPublishAgeMs = Get-SnapshotAgeMs
                        collectorPublishCount = [long]$script:SharedState.CollectorPublishCount
                        collectorPhase = $(if ($script:SharedState.CollectorPhase) {
                            [ordered]@{
                                phase = $script:SharedState.CollectorPhase.Phase
                                generation = $script:SharedState.CollectorPhase.Generation
                                ageMs = [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.CollectorPhase.SinceUtc).TotalMilliseconds)
                            }
                        } else { $null })
                        sectionWriteAgeMs = [ordered]@{
                            cpu = $(if ($script:SharedState.Volatile.ContainsKey("cpu")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["cpu"].ReadUtc).TotalMilliseconds) } else { $null })
                            memory = $(if ($script:SharedState.Volatile.ContainsKey("memory")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["memory"].ReadUtc).TotalMilliseconds) } else { $null })
                            network = $(if ($script:SharedState.Volatile.ContainsKey("network")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["network"].ReadUtc).TotalMilliseconds) } else { $null })
                            disk = $(if ($script:SharedState.Volatile.ContainsKey("diskFormatted")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["diskFormatted"].ReadUtc).TotalMilliseconds) } else { $null })
                            system = $(if ($script:SharedState.Volatile.ContainsKey("system")) { [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.Volatile["system"].ReadUtc).TotalMilliseconds) } else { $null })
                        }
                        fastReaderCycleCount = [long]$script:SharedState.FastReaderCycleCount
                        fastReaderLastWriteAgeMs = $(if ($script:SharedState.FastReaderLastWriteUtc) {
                            [long][Math]::Max(0, ([DateTime]::UtcNow - [DateTime]$script:SharedState.FastReaderLastWriteUtc).TotalMilliseconds)
                        } else { $null })
                        producers = $producerStatsObject
                        fastExcludedCounters = @($script:SharedState.FastExcludedCounters.Keys)
                        heavyJobs = [ordered]@{
                            diskMaps = $(@(
                                foreach ($driveLetter in @($script:SharedState.DiskMaps.Keys | Sort-Object)) {
                                    $dmEntry = $script:SharedState.DiskMaps[$driveLetter]
                                    $dmFiles = $null
                                    if ($dmEntry.Progress) { $dmFiles = $dmEntry.Progress.files }
                                    "{0}={1} files={2}" -f $driveLetter, $dmEntry.State, $dmFiles
                                }) -join "; ")
                            searchState = [string]$script:SharedState.SearchState.State
                            searchCount = [long]$searchStatus.count
                            searchProgress = $script:SharedState.SearchState.Progress
                        }
                        remoteAccess = [bool]$script:RemoteAccessActive
                        listenAddresses = @($script:ListenAddresses)
                        authConfigured = [bool](Test-PasswordConfigured)
                        requireLocalAuth = [bool]$RequireLocalAuth
                        fileRootCount = [int]$script:FileRoots.Count
                        fileApiEnabled = [bool]($script:FileRoots.Count -gt 0)
                        watchdogRestarts = [int]$script:SharedState.WatchdogRestarts
                        consecutiveWatchdogRestarts = [int]$script:SharedState.ConsecutiveWatchdogRestarts
                        refresherWorkerRestarts = [int]$script:RefreshState.WorkerRestarts
                        asyncLastCompletedAgeMs = $asyncCompletedAgeMs
                    }
                    $body = ConvertTo-FastJson -Value $body
                    Send-Response -Context $context -StatusCode 200 `
                        -ContentType "application/json; charset=utf-8" `
                        -Body $body -Origin $origin
                }
                "/api/diskmap" {
                    Test-DiskMapWorkersAlive
                    $queryText = $request.Url.Query
                    $driveParam = Get-QueryParam -Query $queryText `
                        -Name "drive"
                    $scanParam = Get-QueryParam -Query $queryText `
                        -Name "scan"
                    if (-not $driveParam -or
                        $driveParam -notmatch "^[A-Za-z]$") {
                        $body = [ordered]@{
                            error = "invalid_drive"
                            message = "drive にはドライブ文字1文字（例: D）を指定してください。"
                        } | ConvertTo-Json -Depth 4 -Compress
                        Send-Response -Context $context `
                            -StatusCode 400 `
                            -ContentType "application/json; charset=utf-8" `
                            -Body $body -Origin $origin
                    } else {
                        $letter = $driveParam.ToUpperInvariant()
                        if ($scanParam -eq "1") {
                            [void](Start-DiskMapScan -Drive $letter)
                        }
                        $entry = $null
                        if ($script:SharedState.DiskMaps.ContainsKey($letter)) {
                            $entry = $script:SharedState.DiskMaps[$letter]
                        }
                        if ($entry -and $entry.State -eq "ready" -and
                            $entry.Json) {
                            Send-Response -Context $context `
                                -StatusCode 200 `
                                -ContentType "application/json; charset=utf-8" `
                                -Body ([string]$entry.Json) `
                                -Origin $origin
                        } else {
                            $totalBytes = $null
                            $freeBytes = $null
                            $stateName = "idle"
                            $progress = [ordered]@{
                                files = 0; dirs = 0; bytes = 0
                                currentPath = $null
                            }
                            $scannedAt = $null
                            $skippedDirs = 0
                            $errorText = $null
                            if ($entry) {
                                $stateName = [string]$entry.State
                                if ($entry.Progress) {
                                    $progress = $entry.Progress
                                }
                                $scannedAt = $entry.ScannedAt
                                $totalBytes = $entry.TotalBytes
                                $freeBytes = $entry.FreeBytes
                                $skippedDirs = $entry.SkippedDirs
                                $errorText = $entry.Error
                            }
                            if ($null -eq $totalBytes) {
                                try {
                                    $driveInfo = New-Object `
                                        System.IO.DriveInfo($letter)
                                    if ($driveInfo.IsReady) {
                                        $totalBytes =
                                            [long]$driveInfo.TotalSize
                                        $freeBytes =
                                            [long]$driveInfo.TotalFreeSpace
                                    } elseif ($stateName -eq "idle") {
                                        $stateName = "error"
                                        $errorText =
                                            "ドライブが見つかりません。"
                                    }
                                } catch {
                                    if ($stateName -eq "idle") {
                                        $stateName = "error"
                                        $errorText =
                                            "ドライブが見つかりません。"
                                    }
                                }
                            }
                            $body = [ordered]@{
                                drive       = $letter
                                state       = $stateName
                                progress    = $progress
                                scannedAt   = $scannedAt
                                totalBytes  = $totalBytes
                                freeBytes   = $freeBytes
                                skippedDirs = $skippedDirs
                                error       = $errorText
                                tree        = $null
                            }
                            $body = ConvertTo-FastJson -Value $body
                            Send-Response -Context $context `
                                -StatusCode 200 `
                                -ContentType "application/json; charset=utf-8" `
                                -Body $body -Origin $origin
                        }
                    }
                }
                "/api/search" {
                    Test-SearchIndexWorkerAlive
                    $queryText = $request.Url.Query
                    $searchQuery = Get-QueryParam -Query $queryText `
                        -Name "q"
                    if ($null -eq $searchQuery) { $searchQuery = "" }
                    $limitParam = Get-QueryParam -Query $queryText `
                        -Name "limit"
                    $limit = 200
                    $parsedLimit = ConvertTo-IntOrNull $limitParam
                    if ($null -ne $parsedLimit) {
                        $limit = [Math]::Max(1,
                            [Math]::Min(1000, $parsedLimit))
                    }
                    $script:SharedState.SearchBuildRequested = $true
                    $body = ConvertTo-FastJson -Value (
                        Get-SearchResponse -Query $searchQuery `
                            -Limit $limit)
                    Send-Response -Context $context -StatusCode 200 `
                        -ContentType "application/json; charset=utf-8" `
                        -Body $body -Origin $origin
                }
                "/api/search/status" {
                    Test-SearchIndexWorkerAlive
                    $body = ConvertTo-FastJson -Value (
                        Get-SearchStatusObject)
                    Send-Response -Context $context -StatusCode 200 `
                        -ContentType "application/json; charset=utf-8" `
                        -Body $body -Origin $origin
                }
                "/api/search/reindex" {
                    Test-SearchIndexWorkerAlive
                    $script:SharedState.SearchState.ReindexRequested =
                        $true
                    if ($script:SharedState.SearchState.State -ne
                            "indexing") {
                        $script:SharedState.SearchState.State =
                            "indexing"
                    }
                    $body = ConvertTo-FastJson -Value (
                        Get-SearchStatusObject)
                    Send-Response -Context $context -StatusCode 200 `
                        -ContentType "application/json; charset=utf-8" `
                        -Body $body -Origin $origin
                }
                "/api/history" {
                    Test-HistoryWorkerAlive
                    $daysParam = Get-QueryParam `
                        -Query $request.Url.Query -Name "days"
                    $days = 30
                    $parsedDays = ConvertTo-IntOrNull $daysParam
                    if ($null -ne $parsedDays) { $days = $parsedDays }
                    $body = ConvertTo-FastJson -Value (
                        Get-HistoryResponseObject -Days $days)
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
    Stop-CimWorkers
    Stop-DiskMapWorkers
    Stop-SearchIndexWorker
    Stop-HistoryWorker
    Stop-Refresher
    try { $listener.Stop() } catch { }
    try { $listener.Close() } catch { }
    Write-Host "エージェントを終了しました。"
}
