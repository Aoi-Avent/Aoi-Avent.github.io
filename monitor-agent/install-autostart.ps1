<#
.SYNOPSIS
  Aoi PC Monitor Agent の自動起動（ログオン時）を登録／解除します。
.DESCRIPTION
  スケジュールタスク「AoiPcMonitor」を現在のユーザーで登録します。
  管理者権限は不要です。エージェントは非表示ウィンドウで起動します。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1
  powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Uninstall
#>
param(
    [switch]$Uninstall,
    [int]$Port = 17321,
    [int]$IntervalMs = 500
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
$arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$AgentPath`" -Port $Port -IntervalMs $IntervalMs"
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
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero)

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Force | Out-Null

Write-Host "自動起動を登録しました（タスク「$TaskName」、次回ログオン時から非表示で起動）。" -ForegroundColor Green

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
    Write-Host "ポート $Port はすでに使用中のため、今すぐの起動はしませんでした（エージェントが動いている可能性があります）。"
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
