# terminal-annotator SessionStart hook
# Claude Code 启动时被调用：确保 annotator 正在运行（没跑就拉起来）。
# 注意：annotator.ahk 有 #SingleInstance Force，重复启动会替换掉旧的实例，
#      所以我们先检查是否已经在跑，在跑就不再启动。

$ErrorActionPreference = 'SilentlyContinue'

$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ahk = Join-Path $env:LOCALAPPDATA 'Programs\AutoHotkey\v2\AutoHotkey64.exe'

if (-not (Test-Path $ahk)) {
    # AutoHotkey 没装：静默退出，别让 Claude Code 在这里报错
    exit 0
}

$script = Join-Path $dir 'annotator.ahk'
if (-not (Test-Path $script)) {
    exit 0
}

# 已经在跑（命令行里带 annotator.ahk）？那就别动它
$running = Get-CimInstance Win32_Process -Filter "Name='AutoHotkey64.exe'" |
    Where-Object { $_.CommandLine -like '*annotator.ahk*' }
if ($running) {
    exit 0
}

Start-Process -FilePath $ahk -ArgumentList ('"' + $script + '"') -WindowStyle Hidden
exit 0
