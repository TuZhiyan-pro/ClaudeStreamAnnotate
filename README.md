# terminal-annotator

在 Claude Code 终端里**划词批注**：选中 Claude 说的某段话 → 按热键 → 弹个小窗打批注 → 会以引用块的形式粘进 Claude Code 输入框（**不会自动发送**）。

> 解决「在终端里看到 Claude 说的某段话，来回滚屏没法引用它」的痛点。

**平台**：Windows（AutoHotkey v2）。**不用装 exe**，一个 `.ahk` 脚本 + 配置 + 安装脚本。

---

## 怎么用

1. 在 Claude Code（或任意终端）里**选中**一段文字（松开鼠标/键盘时会自动复制）
2. 按 **Alt+Q**（可以在设置里改）
3. 弹出的小窗里光标停在 `批注：` 后面 → 打字
4. 按 **Enter** → 内容粘进 Claude Code 输入框，**不自动发送**

粘贴的格式：

```
> 选中的原文
批注：你打的字

```

- 可以连续批注多段，最后自己按一次 Enter 发出
- 小窗里按键：**Enter 推送** · **Ctrl+Enter 换行** · **Esc 取消**
- 小窗**可以拖大小**（拖窗口边缘），背景图会跟着重新裁剪

---

## 功能

- **全局热键**（默认 Alt+Q，可改；在设置窗口里按组合键就能换，立即生效）
- **小窗**：深色 / 浅色 / 跟随系统主题；可设背景图（自动 cover 居中裁剪、不拉伸变形）；
  文字背景半透明（可调）；窗口可拖大小；Win11 圆角
- **设置窗口**（小窗底部的齿轮按钮）：
  - 更改批注热键
  - 主题（深色 / 浅色 / 跟随系统）
  - 小窗背景图（选图片 / 清空）
  - 文字背景透明度滑块（`edit_alpha`，0-255）
- **自动启动**：Claude Code 启动时由 `SessionStart` hook 拉起（在 `settings.json` 的 `hooks` 里加一条，
  加之前先备份那个文件），以及开机自启快捷方式
- **托盘菜单**：设置热键… / 重新加载脚本 / 退出
- **不自动发送**：粘贴的内容是 `> 原文\n批注：xxx\n`，绝不替用户按 Enter（Claude Code 里 Enter = 发送）

---

## 安装

### 前提

- Windows 10 / 11（Win11 才有原生圆角）
- [AutoHotkey v2](https://www.autohotkey.com/)（40 位 / 64 位都行）
- Claude Code（终端里跑的那种）

### 手动安装（目前最稳的方式）

1. 装 AutoHotkey v2：<https://www.autohotkey.com/download/ahk-v2.exe>
2. 把这个仓库（`annotator.ahk`、`start-annotator.ahk`、`start-annotator-hook.ps1`）拷到一个固定目录，比如
   `%USERPROFILE%\terminal-annotator\`
3. 双击 `annotator.ahk`（或 `start-annotator.ahk`）启动。会弹一条 toast「已启动：选中文字后按 Alt+q」
4. （可选）**开机自启**：`Win+R` → `shell:startup` → 新建快捷方式 → 指向 `start-annotator.ahk`
5. （可选）**Claude Code 启动时自动拉起**：在 `%USERPROFILE%\.claude\settings.json` 的 `hooks` 里加：

   ```json
   {
     "hooks": {
       "SessionStart": [
         {
           "hooks": [
             {
               "type": "command",
               "command": "powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"C:\\你的路径\\terminal-annotator\\start-annotator-hook.ps1\""
             }
           ]
         }
       ]
     }
   }
   ```

   **改 settings.json 之前先备份**（复制一份 `settings.json.bak`）。
   `start-annotator-hook.ps1` 会检查 annotator 是否已经在跑，没跑才启动（`#SingleInstance Ignore`，重复调用无害）。

> ⚠️ `install.ps1` 一键安装脚本还没做（计划中：检测 AHK → 拷文件 → 合并 settings.json hooks → 加自启）。

---

## 配置

配置文件在**脚本同目录**：`annotator-config.ini`

一行一个 `key=value`（UTF-8，**不是** INI 的标准语法；脚本用读文本的方式解析）。
第一次跑自动生成，也可以在设置窗口里改（改完点保存，**立即生效**）。

| key | 说明 | 默认 |
|---|---|---|
| `hotkey` | 热键，AHK 语法（`!q`=Alt+Q，`^!a`=Ctrl+Alt+A） | `!q` |
| `theme` | `dark` / `light` / `auto`（跟 Windows 应用主题） | `dark` |
| `background` | 背景图绝对路径（png/jpg/bmp/gif）；空=无背景图 | 空 |
| `edit_alpha` | **文字背景透明度** 0-255（0 全透，255 不透明） | `200` |
| `win_w` / `win_h` | 小窗大小（client 像素，拖大小时自动保存） | `620` × `300` |

---

## 工作原理（想改代码看这里）

```
选中文字 → Alt+Q  →  DoAnnotate()
                      ├─ 找目标：当前前台窗口，否则按类名找 Windows Terminal
                      ├─ CaptureSelection()：发 ^+c / ^c，等剪贴板真的变了再读
                      └─ ShowAnnotator()：建小窗 → 光标在末尾
Enter → PushAnnotation()：把「> 原文\n批注：…」写剪贴板 → 激活终端 → ^v
```

几个关键点（都是踩过的坑，改之前建议先看 `annotator.ahk` 的注释）：

- **不要用 `Send("{Enter}")` 换行**：Claude Code 里 Enter = 发送。换行符是**拼进剪贴板内容**的
  （`TRAILING_NEWLINE`），`^v` 粘进去，绝不替用户发送。
- **光标位置**：Edit 控件里换行是 `\r\n`（2 字符），`ctrl.Value` 里是 `` `n ``（1 字符）→
  必须 `SendMessage(0x000E)`（WM_GETTEXTLENGTH）取真实长度，再 `EM_SETSEL`。
- **热键切换**：先 `HotIf()` 清上下文，再 `Hotkey(hk, DoAnnotate, "On")` ——
  AHK v2 里一个被 `Hotkey(..., "Off")` 禁用过的热键，只给回调**不会**重新启用，必须带 `"On"`。
- **整窗透明**用 `WinSetTransparent(235)`；**文字背景**单独给 Edit 控件 `WinSetTransparent(edit_alpha)`
  （Win8+ 支持 WS_EX_LAYERED 的子窗口）。
- **背景图**用「cover 中心裁剪」：等比缩放让至少一边顶满，居中裁掉多余（不改比例、不拉伸）；
  拖大小后要 `pic.Value := "*w.. *h.. " path` 重新加载，只 `Move` 不会重新缩放。
- **拖大小**用 150ms 去抖：`OnWinSize` 只记尺寸，`SetTimer(ApplyWinLayout, -150)` 停手后才重排+重裁（防撕裂）。

### 文件

| 文件 | 作用 |
|---|---|
| `annotator.ahk` | 主脚本（热键、弹窗、设置、主题、推送、自检） |
| `start-annotator-hook.ps1` | Claude Code `SessionStart` hook 调的小脚本：没在跑就启动 |
| `start-annotator.ahk` | 开机自启用的启动器（找到 AHK 并拉起主脚本） |
| `annotator-config.ini` | 配置（首次运行生成，**不要提交**） |

### 开发 / 自检

```powershell
# 语法校验（exit 0 = 通过）
& "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe" /ErrorStdOut /validate .\annotator.ahk

# 纯函数自检（不弹窗、不发按键）：先停掉正在跑的 annotator，再
Stop-Process -Name AutoHotkey64 -Force -ErrorAction SilentlyContinue
& "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe" .\annotator.ahk --selftest
Get-Content .\_selftest.txt   # PASS=44  FAIL=0
```

调试日志：`%TEMP%\annotator-debug.txt`（`DEBUG_LOG := true` 时写）。

---

## 常见问题

**按了 Alt+Q 没反应？**
1. 看看 annotator 是不是在跑：托盘里有没有 Hotkey 图标
2. 重新加载脚本：托盘图标右键 →「重新加载脚本」
3. 热键是不是被别的软件占了：设置里换一个组合键（比如 Ctrl+Alt+Q）

**粘进去的内容不对/是上一次的？**
先在终端里选中文字（松手即复制）。没抓到新选区时脚本会退回用剪贴板里已有的文本（会弹提示）。

**热键在 Claude Code 里也有用？**
Alt+Q 不是 Claude Code 的默认键位；如果撞了，在设置窗口里改。

**小窗挡住内容 / 想把它挪走？**
按住小窗顶上的拖动条拖。

**为什么背景图跟原图不一样？**
是 cover 中心裁剪（等比缩放到至少一边顶满，居中裁掉多余），不会拉伸变形。
要换图：设置窗口 → 选图片…

---

## 许可

MIT License（见仓库根目录的 [LICENSE](LICENSE)）。

---

## 致谢

- [AutoHotkey](https://www.autohotkey.com/) — 这个项目的基础
- Claude Code
