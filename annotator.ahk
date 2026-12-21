#Requires AutoHotkey v2.0
; #SingleInstance Ignore：已经在跑时再启动会被忽略（旧实例不动）。
; 这样 Claude Code 的 SessionStart hook 可以无条件执行它，不会顶掉正在用的实例。
; 改完脚本想生效：托盘菜单 →「重新加载脚本」，或退出后再跑一遍。
#SingleInstance Ignore
; ============================================================================
;  terminal-annotator  v0.1.0
;  在 Claude Code（或任意终端）里划词批注：
;    选中文字 → Alt+Q（可改） → 小窗里打批注 → Enter
;  内容以 "> 原文 + 批注：" 粘进输入框，但不自动发送，
;  可以连续批注多段，最后自己按 Enter 一次发出。
; ============================================================================

; ---------------------------- 常量区（改这里就够了） ------------------------
DEFAULT_HOTKEY    := "!q"           ; 默认热键：Alt+Q（用户可在设置里改，存到配置文件）
HK_ANNOTATE       := DEFAULT_HOTKEY ; 当前生效的热键（启动时从配置读，读不到就用默认）
CONFIG_FILE       := A_ScriptDir . "\annotator-config.ini"
QUOTE_PREFIX      := "> "           ; 原文每行的前缀
ANNOT_LABEL       := "批注："        ; 批注标签
WIN_W             := 620            ; 小窗宽度
WIN_H             := 300            ; 小窗高度
FONT_NAME         := "Microsoft YaHei UI"
FONT_SIZE         := 11
COPY_KEYS         := ["^+c", "^c"]  ; 依次尝试的复制按键（第一版的方案，实测可用）
                                    ; Ctrl+Shift+C = Claude Code fullscreen 的 selection:copy
                                    ; Ctrl+C       = 有选区时也是复制（不会取消任务）
COPY_WAIT_MS      := 180            ; 每次按键后等剪贴板变化的毫秒数
USE_STALE_CLIP    := true           ; 复制失败时，若剪贴板里有文本就用它
PASTE_KEY         := "^v"           ; 粘贴按键（由 Windows Terminal 处理）
TERMINAL_CLASSES  := ["CASCADIA_HOSTING_WINDOW_CLASS", "ConsoleWindowClass", "mintty"]  ; 认定为"终端"的窗口类
DEBUG_LOG         := true           ; true = 把推送过程写进 %TEMP%\annotator-debug.txt
RESET_IME         := false          ; 默认关闭！它用 WM_INPUTLANGCHANGEREQUEST 切英文，
                                    ; 效果等于替你按了一次 Win+Space，会把中文输入法切走。
                                    ; 只有遇到"符号模式吃键"时才改成 true。
RELEASE_MODIFIERS := true           ; true = 发键前释放卡住的 Alt/Ctrl（防止 Alt 粘滞）
TRAILING_NEWLINE  := true           ; true = 粘贴内容的末尾自带一个换行符
                                    ; （换行拼进剪贴板，不发 Enter —— Claude Code 里 Enter 是发送）
WIN_ALPHA         := 235            ; 整个小窗的透明度 0-255（255 完全不透明，0 全透明）
                                    ; 235 ≈ 92% 不透明：看得出半透，文字仍清晰
EDIT_ALPHA_DEF    := 200            ; 【文字背景（Edit 控件）的透明度】0-255，255=不透明
                                    ; 单独给 Edit 设 WS_EX_LAYERED + alpha（Win8+ 的控件可以）
                                    ; 可在设置窗口里用滑块调，存 config 的 edit_alpha
GEAR_GLYPH        := Chr(0xE713)    ; Windows 11 的「设置」齿轮（Segoe MDL2 Assets）
GEAR_FONT         := "Segoe MDL2 Assets"  ; ⚙ (U+2699) 在雅黑下像莲花 → 换 MDL2 的齿轮
DARK_OVERLAY_COLOR := "181818"      ; 【深色主题】盖在背景图上的那层灰色遮罩的颜色
DARK_OVERLAY_ALPHA := 120           ; 遮罩的 alpha（0-255）；越大越暗。120 ≈ 大半透的灰
                                    ; 只有 theme=dark 才加；浅色不加。
; ---------------------------------------------------------------------------

; ---------------------------- 自测模式 -------------------------------------
; 用法：AutoHotkey64.exe annotator.ahk --selftest
; 只跑格式逻辑，不弹窗、不发按键、不碰剪贴板。
if (A_Args.Length && A_Args[1] = "--selftest") {
    SelfTest()
    ExitApp()
}

G_QuotedText := ""
G_Editor     := ""
G_Win        := ""
G_DragHwnd   := 0
G_TargetHwnd := 0
G_ClipSerial := 0
G_ClipText   := ""
G_SetWin     := 0
G_Capturing  := false
G_NewHotkey  := ""
G_KeyDisp    := 0
G_IH         := 0
G_AlphaSlider := 0
G_AlphaVal    := 0
; --- 小窗的控件引用 & 位置/尺寸（resize 重排要用）---
G_BgPic      := 0
G_Drag       := 0
G_Hint       := 0
G_Gear       := 0
G_BtnOk      := 0
G_BtnCancel  := 0
G_WinX       := 0
G_WinY       := 0
G_WinW       := 0
G_WinH       := 0
G_BgImgW     := 0   ; 背景图原始尺寸（像素）
G_BgImgH     := 0
G_InSizeEvt  := false  ; 自己做 show/初始 时触发的 Size 事件不要理
G_Overlay    := 0   ; 深色主题的「半透明灰遮罩」控件（盖在背景图上）
G_PendingW   := 0   ; 拖大小去抖：待处理的宽高
G_PendingH   := 0
G_BgPath     := ""  ; 背景图路径（重新设 Picture.Value 时要带）

; 绝不能把"桌面/任务栏"当成粘贴目标：激活它们等于"显示桌面"，会把所有窗口最小化
IsRealWindow(hwnd) {
    if (!hwnd || hwnd = 0)
        return false
    if !DllCall("IsWindow", "Ptr", hwnd)
        return false
    try cls := WinGetClass("ahk_id " . hwnd)
    catch
        return false
    ; Progman/WorkerW/#32769 = 桌面；Shell_TrayWnd = 任务栏
    if (cls = "Progman" || cls = "WorkerW" || cls = "#32769" || cls = "Shell_TrayWnd" || cls = "Shell_SecondaryTrayWnd")
        return false
    return true
}

OnClipboardChange(ClipChanged)
OnMessage(0x0201, WM_LBUTTONDOWN)   ; 拖动条按下 → 拖整个窗口
HK_ANNOTATE := ReadConfig()
Hotkey(HK_ANNOTATE, DoAnnotate)
BuildTrayMenu()
TrayTip("已启动：选中文字后按 " . PrettyHotkey(HK_ANNOTATE), "terminal-annotator", 1)
return

; 托盘菜单：加一个"设置热键..."
BuildTrayMenu() {
    A_TrayMenu.Delete()
    A_TrayMenu.Add("设置热键...", (*) => ShowSettings())
    A_TrayMenu.Add("重新加载脚本", (*) => Reload())
    A_TrayMenu.Add()
    A_TrayMenu.Add("退出", (*) => ExitApp())
    A_TrayMenu.Default := "设置热键..."
}

; ============================ 纯逻辑：拼装小窗内容 ==========================
; 输入：原文（可能多行）
; 输出："> 第1行\n> 第2行\n\n批注："
BuildBody(text) {
    global QUOTE_PREFIX, ANNOT_LABEL
    body := ""
    for line in StrSplit(text, "`n", "`r")
        body .= QUOTE_PREFIX . RTrim(line, "`r") . "`n"
    body .= "`n" . ANNOT_LABEL
    return body
}

SelfTest() {
    global g_OutPath
    log := ""
    ok := 0, fail := 0

    Check(name, cond, detail := "") {
        if cond {
            log .= "PASS  " . name . "`n"
            ok += 1
        } else {
            log .= "FAIL  " . name . (detail != "" ? "  [" . detail . "]" : "") . "`n"
            fail += 1
        }
    }

    ; --- 用例1：单行 ---
    b := BuildBody("hello")
    Check("单行：原文有 > 前缀", InStr(b, "> hello"), b)
    Check("单行：有空行分隔", InStr(b, "hello`n`n批注："), b)
    Check("单行：以「批注：」结尾", SubStr(b, StrLen(b) - StrLen("批注：") + 1) = "批注：", b)

    ; --- 用例2：多行 ---
    b2 := BuildBody("line one`nline two`nline three")
    Check("多行：每行都有前缀", InStr(b2, "> line one`n> line two`n> line three"), b2)
    Check("多行：只有一个空行", !InStr(b2, "`n`n`n"), b2)

    ; --- 用例3：含 CRLF ---
    b3 := BuildBody("a`r`nb")
    Check("CRLF：不残留 \r", !InStr(b3, "`r"), b3)
    Check("CRLF：两行都加前缀", InStr(b3, "> a`n> b"), b3)

    ; --- 用例4：中文 ---
    b4 := BuildBody("这是一段中文")
    Check("中文：前缀正确", InStr(b4, "> 这是一段中文"), b4)

    ; --- 用例5：空行保留 ---
    b5 := BuildBody("a`n`nb")
    Check("空行：中间空行也加前缀", InStr(b5, "> a`n> `n> b"), b5)

    ; --- 用例6：热键格式化 ---
    Check("热键显示 ^!a",   PrettyHotkey("^!a")  = "Ctrl+Alt+a",   PrettyHotkey("^!a"))
    Check("热键显示 !q",    PrettyHotkey("!q")   = "Alt+q",        PrettyHotkey("!q"))
    Check("热键显示 ^+c",   PrettyHotkey("^+c")  = "Ctrl+Shift+c",  PrettyHotkey("^+c"))
    Check("热键显示 ^!+x",  PrettyHotkey("^!+x") = "Ctrl+Alt+Shift+x", PrettyHotkey("^!+x"))
    Check("热键显示 !+q",   PrettyHotkey("!+q")  = "Alt+Shift+q",  PrettyHotkey("!+q"))
    Check("热键显示 #q",    PrettyHotkey("#q")   = "Win+q",        PrettyHotkey("#q"))

    ; --- 用例7：热键校验 ---
    Check("校验：!q 合法",       IsValidHotkey("!q"))
    Check("校验：^!a 合法",      IsValidHotkey("^!a"))
    Check("校验：q 无修饰 非法", !IsValidHotkey("q"))
    Check("校验：! 只有修饰 非法", !IsValidHotkey("!"))
    Check("校验：空串 非法",     !IsValidHotkey(""))

    ; --- 用例8：VkToKeyName（vk转AHK键名；之前 Chr(vk).ToLower() 是 JS 写法会报错）---
    Check("vk→键名: A",       VkToKeyName(0x41) = "a", VkToKeyName(0x41))
    Check("vk→键名: Q",       VkToKeyName(0x51) = "q", VkToKeyName(0x51))
    Check("vk→键名: 0",       VkToKeyName(0x30) = "0", VkToKeyName(0x30))
    Check("vk→键名: F5",      VkToKeyName(0x74) = "F5", VkToKeyName(0x74))
    Check("vk→键名: 未知键空", VkToKeyName(0x99) = "",  VkToKeyName(0x99))

    ; --- 用例9：主题颜色 ---
    cD := ThemeColors("dark")
    cL := ThemeColors("light")
    Check("主题 dark 有 bg",  cD.bg != "", cD.bg)
    Check("主题 light 有 bg", cL.bg != "", cL.bg)
    Check("dark 和 light 的 bg 不同", cD.bg != cL.bg, cD.bg . " vs " . cL.bg)
    Check("主题两套都有 text", cD.text != "" && cL.text != "")

    ; --- 用例10：文字背景透明度 clamp ---
    Check("alpha 正常值", ClampAlpha(200) = 200)
    Check("alpha 上界 255", ClampAlpha(300) = 255)
    Check("alpha 下界 0", ClampAlpha(-5) = 0)
    Check("alpha 空串用默认", ClampAlpha("") = 200)
    Check("alpha 非数字用默认", ClampAlpha("abc") = 200)

    ; --- 用例11：背景图 cover 中心裁剪（等比缩放到「至少一边顶满」，按中心裁多余）---
    ; 4:3 的图 (2000×1500) 放进 16:9 的窗 (1600×900) → scale=max(1600/2000,900/1500)=0.8
    ; → sx=1600(顶满), sy=1200(超出 300，上下各裁 150)
    b1 := BgBox(2000, 1500, 1600, 900)
    Check("BgBox cover 长边顶满 sx", b1.sx = 1600, b1.sx)
    Check("BgBox cover 高按比例", b1.sy = 1200, b1.sy)
    Check("BgBox cover 居中 x 偏移 0", b1.ox = 0, b1.ox)
    Check("BgBox cover 居中 y 偏移", b1.oy = -150, b1.oy)   ; -(1200-900)/2
    ; 一张大图 (2559×1439) 进 620×300 的窗：k=max(620/2559,300/1439)=0.2423 → sy=0.2423*1439=348.6→349
    ; 只需要确认「至少一边顶满」+ 等比 + 居中
    b2 := BgBox(2559, 1439, 620, 300)
    Check("BgBox 大图 cover 一边顶满", b2.sx = 620 || b2.sy = 300, b2.sx . "x" . b2.sy)
    Check("BgBox 大图 cover 比例近似", Abs(b2.sx / b2.sy - 2559 / 1439) < 0.002)
    Check("BgBox 大图 cover 偏移<=0", b2.ox <= 0 && b2.oy <= 0)
    ; 图片比窗口小 → 也是 cover（等比放大）
    b3 := BgBox(300, 100, 600, 300)
    Check("BgBox 小图 cover 等比", b3.sx = 900 && b3.sy = 300, b3.sx . "x" . b3.sy)
    Check("BgBox 小图 cover 居中", b3.ox = -150 && b3.oy = 0, b3.ox . "," . b3.oy)
    ; 坏图 (0,0) → 不自爆
    b4 := BgBox(0, 0, 620, 300)
    Check("BgBox 空尺寸兜底", b4.sx = 620 && b4.sy = 300)

    log := "===== terminal-annotator selftest =====`n"
         . "PASS=" . ok . "  FAIL=" . fail . "`n`n" . log

    out := A_ScriptDir . "\_selftest.txt"
    try FileDelete(out)
    FileAppend(log, out, "UTF-8")
    return
}

ClipChanged(dataType) {
    global G_ClipSerial, G_ClipText
    G_ClipSerial += 1
    if (dataType = 1)
        G_ClipText := A_Clipboard
}

; 拖动：鼠标按在拖动条上 → 让 Windows 当成"抓住标题栏"来拖整个窗口
; 注意：Static 控件必须带 SS_NOTIFY(0x100)，否则它根本不接收鼠标点击，
;       本函数永远不会被调用（这是"有拖动条却拖不动"的根因）。
WM_LBUTTONDOWN(wParam, lParam, msg, hwnd) {
    global G_Win, G_DragHwnd
    if (!IsObject(G_Win))
        return
    if (hwnd = G_DragHwnd) {
        PostMessage(0x00A1, 2, 0, , "ahk_id " . G_Win.Hwnd)  ; WM_NCLBUTTONDOWN / HTCAPTION
        return 0
    }
}

PrettyHotkey(hk) {
    ; 逐字符扫描 AHK 修饰符：^=Ctrl  !=Alt  +=Shift  #=Win
    ; 例：^!a → Ctrl+Alt+a    !q → Alt+q    ^+c → Ctrl+Shift+c
    mods := ""
    i := 1
    while (i <= StrLen(hk)) {
        ch := SubStr(hk, i, 1)
        if (ch = "^")
            mods .= "Ctrl+"
        else if (ch = "!")
            mods .= "Alt+"
        else if (ch = "+")
            mods .= "Shift+"
        else if (ch = "#")
            mods .= "Win+"
        else
            break
        i += 1
    }
    key := SubStr(hk, i)
    if (StrLen(key) > 0)
        key := StrUpper(SubStr(key, 1, 1)) . SubStr(key, 2)
    return mods . key
}

; ============================ 配置：读 / 写 =================================
; 配置是一个纯文本文件（UTF-8），一行一条：
;     hotkey=!q
; 用 FileRead/FileWrite 读写（不走 IniRead/IniWrite）——
; 因为 AHK 的 INI 函数只支持 ANSI / UTF-16，且新文件会写 UTF-16 BOM，容易出乱子。
; 这样配置也能直接用记事本看和改。
ReadConfig() {
    global CONFIG_FILE, DEFAULT_HOTKEY
    hk := ""
    try {
        if FileExist(CONFIG_FILE) {
            txt := FileRead(CONFIG_FILE, "UTF-8")
            for line in StrSplit(txt, "`n", "`r") {
                line := Trim(line, " `t`r`n")
                if (StrLower(SubStr(line, 1, 7)) = "hotkey=") {
                    hk := Trim(SubStr(line, 8), " `t")
                    break
                }
            }
        }
    } catch {
        hk := ""
    }
    if (hk = "" || !IsValidHotkey(hk))
        return DEFAULT_HOTKEY
    return hk
}

; 读一个 key=value 配置项（找不到就返回 def）
ReadConf(key, def := "") {
    global CONFIG_FILE
    try {
        if FileExist(CONFIG_FILE) {
            txt := FileRead(CONFIG_FILE, "UTF-8")
            klen := StrLen(key) + 1
            for line in StrSplit(txt, "`n", "`r") {
                line := Trim(line, " `t`r`n")
                if (StrLower(SubStr(line, 1, klen)) = StrLower(key . "="))
                    return Trim(SubStr(line, klen + 1), " `t")
            }
        }
    } catch {
    }
    return def
}

; 写一个 key=value 配置项（保留其他项）
WriteConf(key, value) {
    global CONFIG_FILE
    try {
        kv := Map()
        if FileExist(CONFIG_FILE) {
            txt := FileRead(CONFIG_FILE, "UTF-8")
            for line in StrSplit(txt, "`n", "`r") {
                line := Trim(line, " `t`r`n")
                p := InStr(line, "=")
                if (p > 1)
                    kv[StrLower(SubStr(line, 1, p - 1))] := SubStr(line, p + 1)
            }
        }
        kv[StrLower(key)] := value
        out := ""
        for k, v in kv
            out .= k . "=" . v . "`n"
        if FileExist(CONFIG_FILE)
            FileDelete(CONFIG_FILE)
        FileAppend(out, CONFIG_FILE, "UTF-8")
        return true
    } catch as e {
        return false
    }
}

SaveConfig(hk) {
    ; 只写 hotkey 这一项；其他项（theme/background）保持不动
    return WriteConf("hotkey", hk)
}

; ---------------------------- 主题 / 外观 -----------------------------------
; theme: "dark" | "light" | "auto"(跟 Windows 应用主题)
; background: 图片路径（png/jpg/bmp/gif），空 = 不用背景图

; 读 Windows 当前是否浅色（AppsUseLightTheme = 1 就是浅色）
IsSystemLightTheme() {
    try {
        v := RegRead("HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme")
        return (v = 1)
    } catch {
        return false
    }
}

; 返回主题名（"dark" 或 "light"）；"auto" 会按系统判断
ResolveTheme() {
    t := ReadConf("theme", "dark")
    if (t = "auto")
        return IsSystemLightTheme() ? "light" : "dark"
    if (t = "light")
        return "light"
    return "dark"
}

; 把任意输入变成 0-255 的 alpha（纯函数、给 selftest 用）
ClampAlpha(v, def := 200) {
    try {
        n := Integer(Trim(v))
    } catch {
        return def
    }
    if (n < 0)
        return 0
    if (n > 255)
        return 255
    return n
}

; 读 config 的 edit_alpha（文字背景透明度 0-255；没配 / 不合法 → EDIT_ALPHA_DEF）
GetEditAlpha() {
    global EDIT_ALPHA_DEF
    if (ReadConf("edit_alpha", "") != "")
        return ClampAlpha(ReadConf("edit_alpha", ""), EDIT_ALPHA_DEF)
    return EDIT_ALPHA_DEF
}

; 小窗尺寸：config 有 win_w / win_h 就用它（用户拖过大小），否则用 WIN_W / WIN_H
GetWinSize() {
    global WIN_W, WIN_H
    w := WIN_W, h := WIN_H
    s := ReadConf("win_w", "")
    if s != ""
        try w := Integer(s)
    s := ReadConf("win_h", "")
    if s != ""
        try h := Integer(s)
    if w < 200
        w := WIN_W
    if h < 120
        h := WIN_H
    return [w, h]
}

; 读图片的原始像素尺寸（不加载到窗口）：LoadPicture 拿 HBITMAP，GetObject 读 BITMAP 结构。
; 读不到（文件坏了/格式不支持）返回 [0,0]。
GetImageSize(path) {
    try {
        hbm := LoadPicture(path)
        buf := Buffer(A_PtrSize = 8 ? 32 : 24, 0)
        DllCall("GetObject", "Ptr", hbm, "Int", buf.Size, "Ptr", buf)
        w := NumGet(buf, 4, "Int")
        h := NumGet(buf, 8, "Int")
        DllCall("DeleteObject", "Ptr", hbm)
        return [w, h]
    } catch {
        return [0, 0]
    }
}

; 【中心裁剪】给定图片尺寸 iw×ih 和窗口 w×h，返回把图片「等比铺满窗口再居中裁掉多余」的
; 摆放方式：返回 {sx: 缩放后图片宽, sy: 缩放后图片高, ox: 图片左上角的 x(<=0), oy: ...}
; —— 关键：比例不变（等比缩放），不会像以前 AddPicture(w,h) 那样被压扁。
; 如果图片比窗口小，就等比放大到刚好盖住窗口（cover），一样是中心锚定。
CoverBox(iw, ih, w, h) {
    if (iw <= 0 || ih <= 0)
        return {sx: w, sy: h, ox: 0, oy: 0}
    k := (w / iw > h / ih) ? (w / iw) : (h / ih)   ; cover：取大的那个 scale
    sx := Round(iw * k), sy := Round(ih * k)
    if sx < w
        sx := w
    if sy < h
        sy := h
    return {sx: sx, sy: sy, ox: -((sx - w) // 2), oy: -((sy - h) // 2)}
}

; 一组颜色：值都是 AHK 的 RGB 十六进制串（不带 #）
; 用中性灰（去掉之前的蓝调）。bg 同时是「色键色」（会被 WinSetTransColor 变透明）。
; 说明：色键色故意用不常见的颜色，避免界面里别的灰色被一并变透明。
ThemeColors(theme) {
    if (theme = "light") {
        return {bg: "F4F4F4", editBg: "F4F4F4", text: "101010", hint: "808080",
                dragBg: "E0E0E0", dragText: "909090"}
    }
    return {bg: "202020", editBg: "202020", text: "E8E8E8", hint: "909090",
            dragBg: "333333", dragText: "A0A0A0"}
}

; 简单校验：至少含 1 个修饰符 + 1 个键（AHK 的 Hotkey() 自己也会校验语法）
IsValidHotkey(hk) {
    if (hk = "" || StrLen(hk) < 2)
        return false
    ; 必须有修饰符
    if !(InStr(hk, "^") || InStr(hk, "!") || InStr(hk, "+") || InStr(hk, "#"))
        return false
    ; 不能只有修饰符
    last := SubStr(hk, StrLen(hk), 1)
    if InStr("^!+#", last)
        return false
    return true
}

; 注册/切换热键为 hk：先卸掉旧的，再注册新的
ApplyHotkey(hk) {
    global HK_ANNOTATE
    old := HK_ANNOTATE
    Dbg("ApplyHotkey 进入 old=" . old . " new=" . hk)
    ; 关键：先清掉可能残留的 HotIf 条件，否则新的全局热键会被注册到
    ; 某个 "仅当某窗口激活" 的上下文里 —— 那个窗口一关，热键就"失效"了。
    HotIf()
    try {
        if (old != "")
            Hotkey(old, "Off")
        Dbg("  old 已 Off")
    }
    try {
        ; 注意：AHK v2 文档说「用 Hotkey 设了回调，若热键此前已被 Hotkey(...,"Off") 禁用，
        ; 它会保持禁用 —— 必须传 "On" 才会重新启用」。
        ; 之前 old == hk（只改了主题/背景、没改热键）时：Off 之后 Hotkey(hk, DoAnnotate)
        ; 不会把热键重新打开 → 热键就永久失效了（每次改设置后 Alt+Q 没反应）。
        Hotkey(hk, DoAnnotate, "On")
        Dbg("  new 已注册")
    } catch as e {
        Dbg("  new 注册失败: " . e.Message)
        ; 注册失败（被占用/非法）→ 回滚到旧热键
        if (old != "")
            try Hotkey(old, DoAnnotate, "On")
        return {ok: false, msg: e.Message}
    }
    HK_ANNOTATE := hk
    if (old != hk)
        TrayTip("热键已改为 " . PrettyHotkey(hk), "terminal-annotator", 1)
        ; ^ TrayTip 的签名是 (Text, Title, Options)；以前把 Text/Title 写反了。
        ; 而且只改了主题/背景时不该再喊"热键已改为"（会连着 SaveSettings 的提示
        ; 一起在右下角反复弹）。
    Dbg("ApplyHotkey 离开 -> " . HK_ANNOTATE)
    return {ok: true, msg: ""}
}


; ---------------------------- 主流程 ---------------------------------------
DoAnnotate(*) {
    global G_QuotedText, G_TargetHwnd, G_Win, USE_STALE_CLIP, TERMINAL_CLASSES

    Dbg("DoAnnotate 触发（热键被按下 / HK_ANNOTATE=" . HK_ANNOTATE . "）")
    if IsObject(G_Win) {
        CloseAnnotator()
        Sleep(80)
    }

    CoordMode("Mouse", "Screen")
    MouseGetPos(&mx, &my)

    ; 找粘贴目标。优先级：
    ;   1) 当前前台，若是真窗口（终端）
    ;   2) 否则主动按类名找 Windows Terminal
    ; 绝不能把桌面/任务栏当目标（激活它们 = 显示桌面 = 全部最小化）。
    act := WinActive()
    if (IsRealWindow(act)) {
        G_TargetHwnd := act
        Dbg("目标：前台窗口 hwnd=" . act . " class=" . WinGetClass("ahk_id " . act))
    } else {
        G_TargetHwnd := FindTerminal()
        Dbg("前台非有效窗口，主动查找终端 → hwnd=" . G_TargetHwnd)
    }

    Dbg("DoAnnotate: 进 CaptureSelection")
    text := CaptureSelection()
    Dbg("DoAnnotate: CaptureSelection 返回 len=" . StrLen(text))

    ; 抓不到新内容时，退回"剪贴板里已有的文本"
    if (text = "" && USE_STALE_CLIP) {
        clip := ""
        Dbg("DoAnnotate: 读 A_Clipboard...")
        try clip := A_Clipboard
        Dbg("DoAnnotate: A_Clipboard len=" . StrLen(clip))
        if (Trim(clip, " `t`r`n") != "") {
            text := clip
            ShowHint("用剪贴板里已有的内容（没抓到新选区）", mx, my)
        }
    }
    Dbg("DoAnnotate: stale 块之后 text len=" . StrLen(text))

    ; 如果剪贴板里是我们自己上一次生成的格式（含"批注："），
    ; 剥掉引用前缀，避免 > > > 越滚越多
    text := StripOwnPrefixes(text)

    text := Trim(text, " `t`r`n")
    if (text = "") {
        ShowHint("没抓到内容：先在终端里选中文字（松手即复制），再按 " . PrettyHotkey(HK_ANNOTATE), mx, my)
        return
    }

    if (!G_TargetHwnd)
        ShowHint("没找到终端窗口，推送会失败 —— 请先把终端点到前台再按 " . PrettyHotkey(HK_ANNOTATE), mx, my)

    G_QuotedText := text
    ShowAnnotator(mx, my)
}

; 主动找 Windows Terminal / 控制台窗口
FindTerminal() {
    global TERMINAL_CLASSES
    for cls in TERMINAL_CLASSES {
        h := WinExist("ahk_class " . cls)
        if (h && IsRealWindow(h))
            return h
    }
    ; 退一步：按进程名找
    try {
        for p in ComObjGet("winmgmts:").ExecQuery("Select ProcessId from Win32_Process where Name='WindowsTerminal.exe'") {
            h := WinExist("ahk_pid " . p.ProcessId)
            if (h && IsRealWindow(h))
                return h
        }
    }
    return 0
}

; 剥掉我们自己生成过的 "> " 前缀和"批注："尾巴，避免层层叠加
StripOwnPrefixes(s) {
    global ANNOT_LABEL
    if (s = "")
        return s
    ; 只处理"看起来是我们生成的"内容
    if (!InStr(s, ANNOT_LABEL) && !InStr(s, "> "))
        return s

    out := ""
    for line in StrSplit(s, "`n", "`r") {
        l := RTrim(line, "`r")
        ; 循环剥掉开头的 "> "（可能有 "> > > " 多层）
        while (SubStr(l, 1, 2) = "> ")
            l := SubStr(l, 3)
        ; 丢掉"批注：xxx"那几行（那是用户写的，不该被当作原文引用）
        if (SubStr(l, 1, StrLen(ANNOT_LABEL)) = ANNOT_LABEL)
            continue
        out .= l . "`n"
    }
    return Trim(out, " `t`r`n")
}

ShowHint(msg, mx, my) {
    ; 提示不要贴着任务栏画（y 太靠下会被挡住）
    ty := (my > A_ScreenHeight - 80) ? my - 60 : my + 16
    tx := (mx > A_ScreenWidth - 420) ? mx - 420 : mx + 16
    Dbg("ShowHint: ToolTip 前 msg=" . SubStr(msg, 1, 20) . " tx=" . tx . " ty=" . ty)
    ToolTip(msg, tx, ty, 3)
    Dbg("ShowHint: ToolTip 后")
    SetTimer(() => ToolTip("", , , 3), -2600)
    Dbg("ShowHint: 完")
}

CaptureSelection() {
    global COPY_KEYS, COPY_WAIT_MS, G_ClipSerial, G_ClipText

    ; 第一版的方案：主动发复制键，等剪贴板真的变了再读。
    ; 关键：必须真的"变了"才算成功，不能读到上一次的残留。
    for key in COPY_KEYS {
        before := G_ClipSerial
        Dbg("  CaptureSelection: 即将 Send " . key)
        Send(key)
        Dbg("  CaptureSelection: Send 返回 " . key)
        waited := 0
        while (waited < COPY_WAIT_MS) {
            Sleep(20)
            waited += 20
            if (G_ClipSerial > before)
                break
        }
        if (G_ClipSerial > before && G_ClipText != "")
            return G_ClipText
    }
    return ""
}

; ---------------------------- 小窗 -----------------------------------------
; 所有控件（G_Drag / G_Hint / G_Gear / G_BtnOk / G_BtnCancel / G_BgPic）都存在全局，
; 方便窗口被用户拖大/拖小时 OnWinSize() 重排（不用重建窗口）。
ShowAnnotator(mx, my, keepSize := false) {
    global G_QuotedText, G_Editor, G_Win, G_DragHwnd, WIN_W, WIN_H, FONT_NAME, FONT_SIZE
    global GEAR_GLYPH, GEAR_FONT
    global G_BgPic, G_Drag, G_Hint, G_Gear, G_BtnOk, G_BtnCancel, G_WinX, G_WinY, G_WinW, G_WinH
    global G_BgImgW, G_BgImgH, G_Overlay, G_BgPath

    sw := A_ScreenWidth, sh := A_ScreenHeight
    if (keepSize) {
        w := G_WinW, h := G_WinH
        x := G_WinX, y := G_WinY
    } else {
        ws := GetWinSize()
        w := ws[1], h := ws[2]
        w := (w < sw - 40) ? w : sw - 40
        h := (h < sh - 80) ? h : sh - 80
        x := (mx - 40 < 10) ? 10 : (mx - 40 > sw - w - 10 ? sw - w - 10 : mx - 40)
        y := (my + 20 < 10) ? 10 : (my + 20 > sh - h - 10 ? sh - h - 10 : my + 20)
    }
    Dbg("ShowAnnotator keepSize=" . keepSize . " x=" . x . " y=" . y . " w=" . w . " h=" . h . " mx=" . mx . " my=" . my)

    G_Win := Gui("+AlwaysOnTop -Caption +Border +ToolWindow +Resize", "annotator")
    theme := ResolveTheme()
    C := ThemeColors(theme)
    bgImg := ReadConf("background", "")
    if (bgImg != "" && !FileExist(bgImg))
        bgImg := ""
    ; 整个窗口用主题的实色底（深灰 / 浅灰），再整窗半透明
    G_Win.BackColor := C.bg
    G_Win.SetFont("s" . FONT_SIZE, FONT_NAME)

    ; 背景图（背景层的 Picture 要在别的控件之前加）
    ; 用「cover 中心裁剪」：等比缩放让至少一边顶满窗口（长边抵住），另一边居中裁掉；
    ; 不改比例（不会像以前 AddPicture(w,h) 那样被压扁），也不会像 1:1 那样只看到很小一块。
    if (bgImg != "") {
        sz := GetImageSize(bgImg)
        G_BgImgW := sz[1], G_BgImgH := sz[2]
        G_BgPath := bgImg
        box := BgBox(G_BgImgW, G_BgImgH, w, h)
        try G_BgPic := G_Win.AddPicture("x" . box.ox . " y" . box.oy . " w" . box.sx . " h" . box.sy . " +0x4000000", bgImg)
    } else {
        G_BgPic := 0
        G_BgPath := ""
    }

    ; 【深色主题】在背景图上面盖一层半透明灰（整窗变暗）—— 浅色不加。
    ; 顺序要在这里：在背景图之后、其它控件之前 → 它在背景之上、文字控件之下，不会挡字。
    if (theme = "dark") {
        G_Overlay := G_Win.AddText("x0 y0 w" . w . " h" . h . " Background" . DARK_OVERLAY_COLOR, "")
        try WinSetTransparent(DARK_OVERLAY_ALPHA, "ahk_id " . G_Overlay.Hwnd)
    } else {
        G_Overlay := 0
    }

    ; 顶部拖动条（无边框窗口靠它移动）
    ; +0x100 = SS_NOTIFY：让 Static 控件上报鼠标点击，否则拖不动
    G_Drag := G_Win.AddText("x0 y0 w" . w . " h22 +0x100 Background" . C.dragBg . " c" . C.dragText, "  ⋮⋮  按住这里拖动窗口")
    G_DragHwnd := G_Drag.Hwnd

    ; Edit：主题底色 + 主题文字色（有背景图时用半透明感的深色底，保证字看得清）
    editOpt := "x10 y26 w" . (w - 20) . " h" . (h - 78)
        . " Multi +WantReturn +VScroll -Wrap Background" . C.editBg . " c" . C.text
    G_Editor := G_Win.AddEdit(editOpt, BuildBody(G_QuotedText))

    ; 提示小字：背景去掉（+BackgroundTrans → 透出背景图，不再是一条白底）
    G_Hint := G_Win.AddText("x12 y" . (h - 44) . " w360 h20 c" . C.hint . " +BackgroundTrans",
        "Enter 推送 · Ctrl+Enter 换行 · Esc 取消")

    ; 设置齿轮按钮：放在底部最左边（提示文字上方）
    ; 用 Segoe MDL2 Assets 的「设置」齿轮（U+E713）—— 原来的 ⚙ (U+2699) 在雅黑下
    ; 长得像莲花；MDL2 是 Windows 自带的图标字体，字正腔圆一个齿轮。
    G_Gear := G_Win.AddButton("x" . (w - 270) . " y" . (h - 48) . " w28 h28", GEAR_GLYPH)
    G_Gear.SetFont("s12", GEAR_FONT)
    G_Gear.OnEvent("Click", (*) => ShowSettings())

    G_BtnOk := G_Win.AddButton("x" . (w - 186) . " y" . (h - 48) . " w84 h28", "推送")
    G_BtnOk.OnEvent("Click", (*) => PushAnnotation())
    G_BtnCancel := G_Win.AddButton("x" . (w - 96) . " y" . (h - 48) . " w84 h28", "取消")
    G_BtnCancel.OnEvent("Click", (*) => CloseAnnotator())

    G_Win.OnEvent("Escape", (*) => CloseAnnotator())
    G_Win.OnEvent("Close",  (*) => CloseAnnotator())
    G_Win.OnEvent("Size", OnWinSize)   ; 用户拖窗口大小 → 重排 + 重新裁剪背景

    G_WinX := x, G_WinY := y, G_WinW := w, G_WinH := h
    G_Win.Show("x" . x . " y" . y . " w" . w . " h" . h)
    ; 整窗半透明（含文字）：alpha 0-255，值越小越透明
    try WinSetTransparent(WIN_ALPHA, "ahk_id " . G_Win.Hwnd)

    ; 【文字背景透明度】Edit 控件单独设 alpha（WS_EX_LAYERED 子窗，Win8+ 支持）：
    ;   整窗 235 的时候，Edit 的实色底把背景图挡得不透 ——
    ;   这里再把 Edit 自己设一层 alpha（config: edit_alpha，设置窗口里滑块可调）。
    try WinSetTransparent(GetEditAlpha(), "ahk_id " . G_Editor.Hwnd)
    ; 推送 / 取消 两个按钮保持不透明（用户说边角无所谓）
    try WinSetTransparent(255, "ahk_id " . G_BtnOk.Hwnd)
    try WinSetTransparent(255, "ahk_id " . G_BtnCancel.Hwnd)
    ; Windows 11 原生圆角（四角）
    RoundCorner(G_Win.Hwnd)
    ForceActivate()

    ; 修掉"按键响提示音 + 打空格"：
    ; 释放可能卡住的 Alt/Ctrl（热键是 Ctrl+Alt+A，处理函数里发键时 Alt 可能还按着）
    ReleaseModifiers()
    if (RESET_IME)
        SetEnglishIME(G_Win.Hwnd)

    ; 关键顺序：必须先 Focus()，再设光标位置。
    ; 反过来的话，Focus() 会把 Edit 内容全选，覆盖掉我们设的位置。
    try G_Editor.Focus()
    Sleep(60)
    SetCaretToEnd(G_Editor)

    ; 小窗激活期间：Enter 推送，Ctrl+Enter / Shift+Enter 换行
    HotIfWinActive("ahk_id " . G_Win.Hwnd)
    Hotkey("Enter",  (*) => PushAnnotation())
    Hotkey("^Enter", (*) => SendInput("{Enter}"))
    Hotkey("+Enter", (*) => SendInput("{Enter}"))
    HotIfWinActive()
}

; 背景图的摆放：**cover 中心裁剪** —— 等比缩放，至少有一边顶满窗口（长边抵住），
; 另一边居中裁掉多余。**不改原图比例**（以前 AddPicture(w,h) 会被压扁）。
; 返回 {sx, sy, ox, oy}：控件尺寸 + 左上角偏移（<=0）。
BgBox(iw, ih, w, h) {
    if (iw <= 0 || ih <= 0)
        return {sx: w, sy: h, ox: 0, oy: 0}
    return CoverBox(iw, ih, w, h)
}

; 窗口被拖大小 → **只记下新尺寸，等拖完（松手 ~150ms 后）再一次性重排 + 重裁背景**。
; 原因：拖的时候 Size 事件每秒来几十次；每次都重排 + 把 2559×1439 的大图 Move 一遍 →
; 画面一帧一个样 → 「撕裂」。去抖后（用户停手）才真正渲染，一次到位。
OnWinSize(g, minmax, w, h) {
    global G_PendingW, G_PendingH
    Dbg("OnWinSize minmax=" . minmax . " w=" . w . " h=" . h)
    if (minmax = -1 || w < 200 || h < 120)   ; 最小化 / 太小 → 不理
        return
    G_PendingW := w, G_PendingH := h
    SetTimer(ApplyWinLayout, -150)   ; 同函数名再 SetTimer = 重新计时（去抖）
}

; 去抖之后：按新的 w×h 重排所有控件 + 按新比例重新裁背景
ApplyWinLayout() {
    global G_WinW, G_WinH, G_PendingW, G_PendingH, G_Editor, G_Drag, G_Hint, G_Gear
    global G_BtnOk, G_BtnCancel, G_BgPic, G_BgImgW, G_BgImgH, G_Overlay, G_BgPath
    w := G_PendingW, h := G_PendingH
    G_WinW := w, G_WinH := h
    try G_Editor.Move(10, 26, w - 20, h - 78)
    try G_Drag.Move(0, 0, w, 22)
    try G_Hint.Move(12, h - 44, 360, 20)
    try G_Gear.Move(w - 270, h - 48, 28, 28)
    try G_BtnOk.Move(w - 186, h - 48, 84, 28)
    try G_BtnCancel.Move(w - 96, h - 48, 84, 28)
    if IsObject(G_Overlay)
        try G_Overlay.Move(0, 0, w, h)
    ; 重新裁剪背景（新的窗口比例）
    ; ⚠️ 只 Move 不够：AHK 的 Picture 控件是把图片按「创建时的 w/h」缩放好存着的，
    ;    之后只改控件尺寸 **不会重新缩放那张图** → 旧的（小）图还在，新的叠在上面 →
    ;    「撕裂/旧没去掉」。要重新设 Value（带 *w/*h 选项）让 AHK 按新尺寸重新加载。
    if (IsObject(G_BgPic)) {
        box := BgBox(G_BgImgW, G_BgImgH, w, h)
        try G_BgPic.Move(box.ox, box.oy, box.sx, box.sy)
        try G_BgPic.Value := "*w" . box.sx . " *h" . box.sy . " " . G_BgPath
    }
    ; 尺寸记到 config（去抖后再写）
    SetTimer(SaveWinSize, -400)
    Dbg("ApplyWinLayout " . w . "x" . h)
}

SaveWinSize() {
    global G_WinW, G_WinH
    try WriteConf("win_w", String(G_WinW))
    try WriteConf("win_h", String(G_WinH))
}

; 保存设置后 → 把已经开着的小窗立刻按新配置重画（不用退出重开）
RefreshAnnotator() {
    global G_Win, G_WinX, G_WinY, G_WinW, G_WinH, G_Editor
    if !IsObject(G_Win)
        return
    Dbg("RefreshAnnotator 重画小窗 @ " . G_WinX . "," . G_WinY . " " . G_WinW . "x" . G_WinH)
    ; 重画会把 Edit 重建，先把用户已经打的字存下来（否则白打）。
    txt := ""
    try txt := G_Editor.Value
    CloseAnnotator()
    ShowAnnotator(0, 0, true)   ; 位置/尺寸沿用当前窗口的
    if (txt != "") {
        try G_Editor.Value := txt
        try SetCaretToEnd(G_Editor)
    }
}

; 把光标放到文本末尾，并且保证不留下任何选区。
; 注意：
;   1) 必须在 Edit 已经获得焦点之后调用，否则会被 Focus() 的全选覆盖
;   2) AHK v2 的 SendMessage 签名是 SendMessage(Msg, wParam, lParam, Control, WinTitle)
;      Control 要放在第 4 个参数位！（之前写成 SendMessage(msg, w, l, , ctrl)
;      把控件塞到了 WinTitle 位 → 消息没发到 Edit 控件上，光标才原地不动。）
;   3) 位置必须用 Edit 控件自己的长度（WM_GETTEXTLENGTH），不能用 StrLen(ctrl.Value)。
;      AHK 的 Value 把换行存成 "`n"（1 个字符），而 Edit 控件内部是 "\r\n"（2 个）
;      → StrLen 少了"换行个数"那么多，光标就落在倒数第 N 行附近（每次固定位置）。
SetCaretToEnd(ctrl) {
    ; WM_GETTEXTLENGTH = 0x000E：返回控件内部文本的长度（CRLF 计）
    realLen := SendMessage(0x000E, 0, 0, ctrl)
    SendMessage(0x00B1, realLen, realLen, ctrl)   ; EM_SETSEL(末尾,末尾) → 光标在末尾、无选区
}

; 释放卡住的修饰键：先物理松开，再补发 key-up
ReleaseModifiers() {
    global RELEASE_MODIFIERS
    if (!RELEASE_MODIFIERS)
        return
    for k in ["LAlt", "RAlt", "LCtrl", "RCtrl", "LShift", "RShift"] {
        if GetKeyState(k, "P")
            Send("{" . k . " up}")
    }
    ; 清掉系统层面的粘滞状态
    try DllCall("keybd_event", "UChar", 0x12, "UChar", 0, "UInt", 2, "UPtr", 0)   ; Alt up
    try DllCall("keybd_event", "UChar", 0x11, "UChar", 0, "UInt", 2, "UPtr", 0)   ; Ctrl up
    Sleep(40)
}

; 把目标窗口的输入法切到英文（0409），避免中文/符号模式吃键
SetEnglishIME(hwnd) {
    try {
        hklEn := DllCall("LoadKeyboardLayout", "Str", "00000409", "UInt", 1, "Ptr")
        if (hklEn)
            PostMessage(0x0050, 0, hklEn, , "ahk_id " . hwnd)   ; WM_INPUTLANGCHANGEREQUEST
        ; 关掉"符号模式"，切回原生/字母模式
        himc := DllCall("imm32\ImmGetContext", "Ptr", hwnd, "Ptr")
        if (himc) {
            conv := 0, sent := 0
            DllCall("imm32\ImmGetConversionStatus", "Ptr", himc, "UInt*", &conv, "UInt*", &sent)
            conv := conv & ~0x400 & ~0x1      ; 清掉 SYMBOL 和 NATIVE
            DllCall("imm32\ImmSetConversionStatus", "Ptr", himc, "UInt", conv, "UInt", sent)
            DllCall("imm32\ImmReleaseContext", "Ptr", hwnd, "Ptr", himc)
        }
        Sleep(60)
    }
}

; 抢焦点：WinActivate 可能被 Windows 前台锁拦住，多试几次再兜底
ForceActivate() {
    global G_Win, G_Editor
    if !IsObject(G_Win)
        return
    Loop 10 {
        try WinActivate("ahk_id " . G_Win.Hwnd)
        if WinActive("ahk_id " . G_Win.Hwnd)
            break
        Sleep(35)
    }
    if !WinActive("ahk_id " . G_Win.Hwnd) {
        try DllCall("SetForegroundWindow", "Ptr", G_Win.Hwnd)
        Sleep(50)
    }
    try G_Editor.Focus()
}

CloseAnnotator() {
    global G_Win, G_DragHwnd
    Dbg("CloseAnnotator 进入")
    if IsObject(G_Win) {
        try {
            HotIfWinActive("ahk_id " . G_Win.Hwnd)
            Hotkey("Enter", "Off")
            Hotkey("^Enter", "Off")
            Hotkey("+Enter", "Off")
            HotIfWinActive()
        }
        try G_Win.Destroy()
    }
    G_Win := ""
    G_DragHwnd := 0
    Dbg("CloseAnnotator 离开")
}

; ---------------------------- 推送 -----------------------------------------
PushAnnotation() {
    global G_Editor, G_TargetHwnd, PASTE_KEY, DEBUG_LOG

    content := RTrim(G_Editor.Value, "`r`n")
    if (Trim(content, " `t`r`n") = "") {
        Dbg("推送被跳过：内容为空")
        CloseAnnotator()
        return
    }

    target := G_TargetHwnd
    Dbg("=== 推送开始 ===")
    Dbg("内容长度=" . StrLen(content) . " 前30字=" . SubStr(content, 1, 30))
    Dbg("目标 hwnd=" . target . " IsReal=" . (IsRealWindow(target) ? "yes" : "no"))
    if (target && WinExist("ahk_id " . target))
        Dbg("目标类名=" . WinGetClass("ahk_id " . target) . " 标题=" . WinGetTitle("ahk_id " . target))

    CloseAnnotator()
    Sleep(90)

    ; 推送前重新确认目标：句柄可能已失效，重新找一次
    if (!IsRealWindow(target) || !WinExist("ahk_id " . target)) {
        Dbg("原目标失效，重新查找终端")
        target := FindTerminal()
        Dbg("重新找到 hwnd=" . target)
    }

    if (IsRealWindow(target) && WinExist("ahk_id " . target)) {
        ForceActivateHwnd(target)
        Dbg("激活后 是否等于目标=" . (WinActive("ahk_id " . target) ? "yes" : "no"))
    } else {
        Dbg("仍无有效目标，不激活")
    }

    ; 关键：换行符直接拼进粘贴内容里，不发任何按键。
    ; 因为 Claude Code 里 Enter = 发送消息（换行是 Ctrl+J），
    ; 之前用 Send("{Enter}") 等于替你按了发送键，所以批注一注入就直接发出去了。
    if (TRAILING_NEWLINE)
        content .= "`r`n"

    A_Clipboard := content
    ClipWait(0.6)
    Sleep(90)
    Dbg("剪贴板长度=" . StrLen(A_Clipboard))

    ; 只要目标是真窗口就尝试粘贴；不要求它此刻已激活（前台锁可能拦不住）
    if (IsRealWindow(target) && WinExist("ahk_id " . target)) {
        Send(PASTE_KEY)      ; 只粘贴，绝不发 Enter
        Dbg("已发送粘贴键 " . PASTE_KEY . "  当时前台=" . WinActive())
    } else {
        Dbg("跳过粘贴：没有任何可用终端窗口")
        ShowHint("没找到终端窗口，内容已复制到剪贴板，请手动 Ctrl+V", 40, 40)
    }
    Dbg("=== 推送结束 ===`n")
}

Dbg(msg) {
    global DEBUG_LOG
    if (!DEBUG_LOG)
        return
    try FileAppend(FormatTime(, "HH:mm:ss") . "  " . msg . "`n", A_Temp . "\annotator-debug.txt", "UTF-8")
    ; ↑ v2 的 FormatTime(Time?, Format?)：第一个参数是时间，第二个才是格式。
    ;   以前写成 FormatTime("HH:mm:ss") → 被当成"时间"→ 用了默认格式(没有秒)，
    ;   日志只有分钟精度、看不出先后。现在有秒了。
}

; Windows 11 原生圆角：DwmSetWindowAttribute(DWMWA_WINDOW_CORNER_PREFERENCE=33, DWMWCP_ROUND=2)
; 无边框窗口也有效（Win11 build >= 22000）。
RoundCorner(hwnd) {
    try {
        pref := 2   ; DWMWCP_ROUND
        buf := Buffer(4, 0)
        NumPut("Int", pref, buf, 0)
        DllCall("dwmapi\DwmSetWindowAttribute", "Ptr", hwnd, "UInt", 33, "Ptr", buf, "UInt", 4, "Int")
    }
}

; 更强的抢焦点：WinActivate 可能被前台锁拦，多试 + AttachThreadInput 兜底
ForceActivateHwnd(hwnd) {
    Loop 8 {
        try WinActivate("ahk_id " . hwnd)
        if WinActive("ahk_id " . hwnd)
            return true
        Sleep(40)
    }
    ; 兜底：把自己的线程输入挂到目标窗口线程上，绕过前台锁
    try {
        cur := DllCall("GetWindowThreadProcessId", "Ptr", WinActive(), "Ptr*", 0, "UInt")
        tgt := DllCall("GetWindowThreadProcessId", "Ptr", hwnd, "Ptr*", 0, "UInt")
        if (cur && tgt && cur != tgt) {
            DllCall("AttachThreadInput", "UInt", cur, "UInt", tgt, "Int", 1)
            DllCall("SetForegroundWindow", "Ptr", hwnd)
            DllCall("AttachThreadInput", "UInt", cur, "UInt", tgt, "Int", 0)
        } else {
            DllCall("SetForegroundWindow", "Ptr", hwnd)
        }
    }
    Sleep(80)
    return WinActive("ahk_id " . hwnd) ? true : false
}

; ============================ 设置窗口：自定义热键 =============================
; 交互参考你发的截图：显示当前热键 → 按下想用的组合 → 保存 / 重置默认 / 取消

ShowSettings() {
    global G_SetWin, G_NewHotkey, G_KeyDisp, G_Capturing, HK_ANNOTATE
    global G_ThemeSel, G_BgPathBox, G_AlphaSlider, G_AlphaVal

    if IsObject(G_SetWin)
        try G_SetWin.Destroy()

    G_NewHotkey := HK_ANNOTATE
    G_Capturing := false

    Cs := ThemeColors(ResolveTheme())
    G_SetWin := Gui("+AlwaysOnTop +Border", "terminal-annotator 设置")
    G_SetWin.BackColor := Cs.bg
    G_SetWin.SetFont("s10", "Microsoft YaHei UI")
    G_SetWin.MarginX := 20
    G_SetWin.MarginY := 16

    G_SetWin.AddText("x20 y16 w420 h22 c" . Cs.text, "当前批注热键")
    G_KeyDisp := G_SetWin.AddEdit("x20 y42 w420 h30 ReadOnly Center c" . Cs.text, PrettyHotkey(HK_ANNOTATE))
    G_KeyDisp.SetFont("s13", "Microsoft YaHei UI")

    G_SetWin.AddText("x20 y82 w420 h40 c" . Cs.hint,
        "点下面的按钮，然后按下你想用的组合（比如 Alt+Q）`n支持 Ctrl / Alt / Shift / Win 任意组合")

    btnCapture := G_SetWin.AddButton("x20 y126 w140 h32", "更改批注快捷键")
    btnCapture.OnEvent("Click", (*) => BeginCapture())
    btnReset := G_SetWin.AddButton("x170 y126 w110 h32", "重置为默认值")
    btnReset.OnEvent("Click", (*) => ResetHotkey())

    ; ---------- 外观 ----------
    G_SetWin.AddText("x20 y170 w420 h22 c" . Cs.text, "主题（浅色 / 深色）")
    G_ThemeSel := G_SetWin.AddDropDownList("x20 y196 w150", ["深色", "浅色", "跟随系统"])
    cur := ResolveTheme()
    curCfg := ReadConf("theme", "dark")
    if (curCfg = "auto")
        G_ThemeSel.Choose(3)
    else if (cur = "light")
        G_ThemeSel.Choose(2)
    else
        G_ThemeSel.Choose(1)

    G_SetWin.AddText("x190 y196 w280 h22 c" . Cs.hint, "小窗背景图（选图片；可留空）")
    G_BgPathBox := G_SetWin.AddEdit("x190 y220 w250 h24 ReadOnly", ReadConf("background", ""))
    btnPick := G_SetWin.AddButton("x20 y222 w80 h26", "选图片…")
    btnPick.OnEvent("Click", (*) => PickBackground())
    btnClr := G_SetWin.AddButton("x450 y222 w40 h26", "清")
    btnClr.OnEvent("Click", (*) => ClearBackground())

    ; ---------- 文字背景透明度（Edit 控件的 alpha，0=全透，255=不透明） ----------
    G_SetWin.AddText("x20 y252 w460 h20 c" . Cs.text, "文字背景透明度（0 全透 → 255 不透明）")
    G_AlphaSlider := G_SetWin.AddSlider("x20 y276 w300 Range0-255 ToolTip", GetEditAlpha())
    G_AlphaVal := G_SetWin.AddText("x330 y278 w60 h22 c" . Cs.text, String(GetEditAlpha()))
    G_AlphaSlider.OnEvent("Change", (*) => (G_AlphaVal.Value := G_AlphaSlider.Value))

    G_SetWin.AddText("x20 y310 w460 h20 c" . Cs.hint, "改完点『保存』生效。想恢复出厂：点『重置为默认值』再保存。")

    btnSave := G_SetWin.AddButton("x220 y340 w100 h32 Default", "保存")
    btnSave.OnEvent("Click", (*) => SaveSettings())
    btnCancel := G_SetWin.AddButton("x330 y340 w100 h32", "取消")
    btnCancel.OnEvent("Click", (*) => CloseSettings())

    G_SetWin.OnEvent("Escape", (*) => CloseSettings())
    G_SetWin.OnEvent("Close", (*) => CloseSettings())

    G_SetWin.Show("w460 h392 Center")
    WinActivate("ahk_id " . G_SetWin.Hwnd)
}

; 选背景图
PickBackground() {
    global G_SetWin, G_BgPathBox
    sel := FileSelect(1, "", "选一张图片当小窗背景", "图片 (*.png; *.jpg; *.jpeg; *.bmp; *.gif)")
    if (sel != "")
        G_BgPathBox.Value := sel
}

; 清空背景图
ClearBackground() {
    global G_BgPathBox
    G_BgPathBox.Value := ""
}

; 进入"按键捕获"模式：用 InputHook 听下一个组合键
BeginCapture() {
    global G_Capturing, G_IH, G_KeyDisp

    if (G_Capturing)
        return
    G_Capturing := true
    try G_KeyDisp.Value := "请按下你想用的组合键…"

    ; InputHook: 捕获按键但"不"让它继续往下传（选项 L），不显示打字
    ih := InputHook("L0 I")
    ih.KeyOpt("{All}", "N")       ; 所有键都不显示
    ih.OnKeyDown := OnCaptureKey
    ih.OnEnd := OnCaptureEnd
    G_IH := ih
    ih.Start()
}

OnCaptureKey(ih, vk, sc) {
    global G_Capturing, G_NewHotkey, G_KeyDisp

    ; 忽略单独按下的修饰键
    modVks := [0xA0,0xA1,0xA2,0xA3,0xA4,0xA5,0x5B,0x5C]   ; LShift RShift LCtrl RCtrl LAlt RAlt LWin RWin
    for m in modVks {
        if (vk = m)
            return
    }

    ; 读当前修饰键状态
    mods := ""
    if GetKeyState("Ctrl", "P")
        mods .= "^"
    if GetKeyState("Alt", "P")
        mods .= "!"
    if GetKeyState("Shift", "P")
        mods .= "+"
    if (GetKeyState("LWin", "P") || GetKeyState("RWin", "P"))
        mods .= "#"

    if (mods = "") {
        ; 没有修饰符 → 提示再说
        try G_KeyDisp.Value := "要带修饰键（Ctrl/Alt/Shift/Win）…"
        return
    }

    ; 把 vk 转成 AHK 热键字符串
    keyName := VkToKeyName(vk)
    if (keyName = "") {
        try G_KeyDisp.Value := "这个键不支持，换一个"
        return
    }

    hk := mods . keyName
    G_NewHotkey := hk
    try G_KeyDisp.Value := PrettyHotkey(hk)
    G_Capturing := false
    ih.Stop()
}

OnCaptureEnd(ih) {
    global G_Capturing
    G_Capturing := false
}

; vk → AHK 键名（够用就行）
; 注意：AHK v2 里 {a:1} 是普通对象（没有 .Has()），要用 Map()。
VkToKeyName(vk) {
    ; A-Z
    if (vk >= 0x41 && vk <= 0x5A)
        return StrLower(Chr(vk))  ; 返回小写字母
    ; 0-9
    if (vk >= 0x30 && vk <= 0x39)
        return Chr(vk)
    ; F1-F12
    static fkeys := Map(
        0x70, "F1", 0x71, "F2", 0x72, "F3", 0x73, "F4",
        0x74, "F5", 0x75, "F6", 0x76, "F7", 0x77, "F8",
        0x78, "F9", 0x79, "F10", 0x7A, "F11", 0x7B, "F12")
    if fkeys.Has(vk)
        return fkeys[vk]
    ; 常见符号
    static sym := Map(
        0x20, "Space", 0x0D, "Enter", 0x09, "Tab", 0x2C, "PrintScreen",
        0x2D, "Insert", 0x2E, "Delete", 0x24, "Home", 0x23, "End",
        0x21, "PgUp", 0x22, "PgDn", 0xDB, "[", 0xDD, "]", 0xDC, "\",
        0xBA, ";", 0xDE, "'", 0xBC, ",", 0xBE, ".", 0xBF, "/",
        0xBD, "-", 0xBB, "=")
    if sym.Has(vk)
        return sym[vk]
    ; 小键盘 0-9
    if (vk >= 0x60 && vk <= 0x69)
        return "Numpad" . (vk - 0x60)
    return ""
}

ResetHotkey() {
    global G_NewHotkey, G_KeyDisp, DEFAULT_HOTKEY
    G_NewHotkey := DEFAULT_HOTKEY
    try G_KeyDisp.Value := PrettyHotkey(DEFAULT_HOTKEY)
}

SaveSettings() {
    global G_NewHotkey, G_ThemeSel, G_BgPathBox, G_AlphaSlider

    if (G_NewHotkey = "") {
        MsgBox("还没设置热键。", "terminal-annotator", "Icon!")
        return
    }
    if !IsValidHotkey(G_NewHotkey) {
        MsgBox("热键格式不对：需要至少一个修饰键 + 一个键。", "terminal-annotator", "Icon!")
        return
    }

    r := ApplyHotkey(G_NewHotkey)
    if (!r.ok) {
        MsgBox("这个热键用不了（可能被别的软件占用）：`n" . r.msg, "terminal-annotator", "Icon!")
        return
    }
    SaveConfig(G_NewHotkey)

    ; 主题：1=深色 2=浅色 3=跟随系统
    t := "dark"
    try {
        switch G_ThemeSel.Text {
            case "浅色": t := "light"
            case "跟随系统": t := "auto"
            default: t := "dark"
        }
    }
    WriteConf("theme", t)

    ; 背景图
    try WriteConf("background", G_BgPathBox.Value)

    ; 文字背景透明度（0-255；滑块的值）
    ea := 200
    try ea := ClampAlpha(G_AlphaSlider.Value, 200)
    WriteConf("edit_alpha", String(ea))

    CloseSettings()
    ; TrayTip 签名是 (Text, Title, Options) —— 文本在前。
    TrayTip("已保存：批注热键 = " . PrettyHotkey(G_NewHotkey) . "  主题=" . t, "terminal-annotator", 1)
    ; 保存后【立刻生效】：如果此时小窗还开着，就按新配置把它重画（不用退出重开）。
    RefreshAnnotator()
}

CloseSettings() {
    global G_SetWin, G_Capturing, G_IH
    G_Capturing := false
    if IsObject(G_IH) {
        try G_IH.Stop()
        G_IH := 0
    }
    if IsObject(G_SetWin) {
        try G_SetWin.Destroy()
    }
    G_SetWin := 0
}
