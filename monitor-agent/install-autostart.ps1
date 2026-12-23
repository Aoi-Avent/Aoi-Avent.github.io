<#
.SYNOPSIS
  Aoi PC Monitor Agent の自動起動（ログオン時）を登録／解除します。
.DESCRIPTION
  スケジュールタスク「AoiPcMonitor」を現在のユーザーで登録します。
  管理者権限は不要です。エージェントは非表示ウィンドウで起動します。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -RemoteAccess -FileRoot "C:\,D:\,E:\,G:\"
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Uninstall
#>
param(
    [switch]$Uninstall,
    [int]$Port = 17321,
    [int]$IntervalMs = 500,
    # v1.9.1: agent options passed through to the scheduled task,
    # so remote access / file exchange survive logon autostart.
    [switch]$RemoteAccess,
    [switch]$RequireLocalAuth,
    [string[]]$FileRoot = @(),
    [int]$MaxUploadMB = 0
)

$ErrorActionPreference = "Stop"
$TaskName = "AoiPcMonitor"
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ScriptDir)) {
    $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$AgentPath = Join-Path $ScriptDir "pc-monitor-agent.ps1"

if ($Uninstall) {
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-Host "スケジュールタスク「$TaskName」は登録されていません。"
        return
    }
    try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch { }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "自動起動を解除しました（タスク「$TaskName」を削除）。"
    Write-Host "※すでに起動中のエージェントがある場合は、そのウィンドウで Ctrl+C を押すか、タスクマネージャーで powershell.exe を終了してください。"
    return
}

if (-not (Test-Path -LiteralPath $AgentPath)) {
    Write-Host "pc-monitor-agent.ps1 が見つかりません: $AgentPath" -ForegroundColor Red
    Write-Host "このスクリプトと同じフォルダに置いてから、もう一度実行してください。"
    exit 1
}

$userId = "$env:USERDOMAIN\$env:USERNAME"
$agentArgs = "-Port $Port -IntervalMs $IntervalMs"
if ($RemoteAccess) { $agentArgs += " -RemoteAccess" }
if ($RequireLocalAuth) { $agentArgs += " -RequireLocalAuth" }
if ($FileRoot -and $FileRoot.Count -gt 0) {
    # Normalize to a comma-joined list without trailing backslashes
    # (a trailing \" would escape the closing quote on the task
    # command line). The agent splits commas and restores drive
    # roots like "C:" to "C:\".
    $roots = @()
    foreach ($r in $FileRoot) {
        foreach ($part in ($r -split ",")) {
            $t = $part.Trim().TrimEnd("\")
            if ($t) { $roots += $t }
        }
    }
    if ($roots.Count -gt 0) {
        $agentArgs += " -FileRoot `"" + ($roots -join ",") + "`""
    }
}
if ($MaxUploadMB -gt 0) { $agentArgs += " -MaxUploadMB $MaxUploadMB" }
$arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$AgentPath`" $agentArgs"
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument $arguments -WorkingDirectory $ScriptDir
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$principal = New-ScheduledTaskPrincipal -UserId $userId `
    -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero)

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force | Out-Null

Write-Host "自動起動を登録しました（タスク「$TaskName」、次回ログオン時から非表示で起動）。" -ForegroundColor Green
Write-Host "起動引数: $agentArgs"
Write-Host "失敗時は1分間隔で自動再起動します。ターミナルを開いたままにする必要はありません。"

# Start now unless something already listens on the port.
$listening = $null
try {
    $listening = Get-NetTCPConnection -LocalAddress "127.0.0.1" `
        -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1
} catch {
    $listening = $null
}
if ($listening) {
    Write-Host "ポート $Port はすでに使用中のため、今すぐの起動はしませんでした（手動起動したエージェントが動いている可能性があります）。"
    Write-Host "自動起動側へ切り替えるには、手動起動のターミナルを閉じてから、タスクスケジューラで「$TaskName」を実行するか、次回ログオンを待ってください。"
} else {
    try {
        Start-ScheduledTask -TaskName $TaskName
        Write-Host "エージェントを今すぐ起動しました。http://127.0.0.1:$Port/ で確認できます。"
    } catch {
        Write-Host "今すぐの起動に失敗しました: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "次回ログオン時には自動で起動します。手動で試す場合は start-pc-monitor.bat を実行してください。"
    }
}
Write-Host "解除するには: powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Uninstall"
