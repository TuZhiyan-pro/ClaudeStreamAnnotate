; 启动 terminal-annotator（开机自启用）
; 注意：AHK v2 没有 A_LocalAppData / A_ProgramFilesX86，
;       必须用 EnvGet() 读环境变量，否则会弹 "variable never assigned" 警告。

localAppData := EnvGet("LOCALAPPDATA")
programFiles := EnvGet("ProgramFiles")
programFilesX86 := EnvGet("ProgramFiles(x86)")

ahkPaths := [
    localAppData . "\Programs\AutoHotkey\v2\AutoHotkey64.exe",
    localAppData . "\Programs\AutoHotkey\v2\AutoHotkey32.exe",
    programFiles . "\AutoHotkey\v2\AutoHotkey64.exe",
    programFilesX86 . "\AutoHotkey\v2\AutoHotkey64.exe"
]

ahkExe := ""
for p in ahkPaths {
    if (p != "" && FileExist(p)) {
        ahkExe := p
        break
    }
}

if (ahkExe = "") {
    MsgBox("找不到 AutoHotkey v2，请先安装。`n`n已尝试：`n" . localAppData . "\Programs\AutoHotkey\v2\", "terminal-annotator", "Icon!")
    ExitApp(1)
}

script := A_ScriptDir . "\annotator.ahk"
if !FileExist(script) {
    MsgBox("找不到 annotator.ahk`n路径: " . script, "terminal-annotator", "Icon!")
    ExitApp(1)
}

Run('"' . ahkExe . '" "' . script . '"')
ExitApp(0)
