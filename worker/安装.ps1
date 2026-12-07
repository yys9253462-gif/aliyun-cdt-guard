# ===========================================================================
#  Windows 启动器（请通过同目录的「启动.bat」双击运行）
# ===========================================================================
#  为什么用 PowerShell 而不是纯 .bat：
#    cmd.exe 读 .bat 默认按 GBK 解码，而文件是 UTF-8 —— 中文全部变乱码，
#    乱码还会被当成命令去执行（实测：一堆「不是内部或外部命令」）。
#    PowerShell 原生支持 UTF-8，中文不会出问题。
#
#  这个脚本只做一件事：找到 Git Bash → 打开菜单。
#  找不到 Git Bash 就给出安装指引。
# ===========================================================================

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
try { [Console]::InputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$scriptDirEarly = Split-Path -Parent $MyInvocation.MyCommand.Path

# ---------------------------------------------------------------------------
# 解阻塞（去「来自互联网」标记）
# ---------------------------------------------------------------------------
function Clear-DownloadTag {
    param([string]$Dir)
    $removed = 0
    $failed  = 0
    try {
        $files = Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue
    } catch { return @{ Removed = 0; Failed = 0 } }
    foreach ($f in $files) {
        # 只处理确实带标记的，避免对每个文件都做一次无用的流查询
        $tagged = $null
        try {
            $tagged = Get-Item -LiteralPath $f.FullName -Stream * -ErrorAction SilentlyContinue |
                      Where-Object { $_.Stream -eq 'Zone.Identifier' }
        } catch { }
        if (-not $tagged) { continue }
        try {
            Unblock-File -LiteralPath $f.FullName -ErrorAction Stop
            $removed++
        } catch {
            # 被占用 / 只读 / 特殊文件系统 —— 忽略，不影响主流程
            $failed++
        }
    }
    return @{ Removed = $removed; Failed = $failed }
}

if ($args -contains '-UnblockOnly') {
    $r = Clear-DownloadTag -Dir $scriptDirEarly
    Write-Host "已解除「来自网络」标记：$($r.Removed) 个文件"
    exit 0
}

function Show-Banner {
    Write-Host ""
    Write-Host "  ============================================================" -ForegroundColor Cyan
    Write-Host "    CDT 流量守护机器人 - 安装向导" -ForegroundColor Cyan
    Write-Host "  ============================================================" -ForegroundColor Cyan
    Write-Host ""
}

function Pause-Exit($code) {
    Write-Host ""
    Write-Host "  按任意键关闭这个窗口..." -ForegroundColor DarkGray

    # 在 cmd -> powershell -File 链路下 Read-Host 会因 stdin 重定向直接返回，
    # 因此优先交给 cmd.exe /c pause 阻塞等待按键。
    try {
        & cmd.exe /c pause 2>$null | Out-Null
    } catch {
        try { [void](Read-Host) } catch {}
    }
    exit $code
}

Show-Banner

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$menuSh    = Join-Path $scriptDir 'menu.sh'

# ---- 1. 脚本文件在不在（必须使用 -LiteralPath，避免目录含 [1] 方括号时被当通配符） ----
if (-not (Test-Path -LiteralPath $menuSh)) {
    Write-Host "  [错误] 没找到 menu.sh" -ForegroundColor Red
    Write-Host ""
    Write-Host "  请确认「安装.ps1」和 menu.sh 在同一个文件夹里。"
    Write-Host "  如果你是解压后直接双击的，先看看是不是多套了一层目录。"
    Write-Host ""
    Write-Host "  当前目录：$scriptDir" -ForegroundColor DarkGray
    Pause-Exit 1
}

# ---- 2. 找 Git Bash ----
$candidates = @(
    "$env:ProgramFiles\Git\bin\bash.exe",
    "${env:ProgramFiles(x86)}\Git\bin\bash.exe",
    "$env:LOCALAPPDATA\Programs\Git\bin\bash.exe",
    "$env:ProgramFiles\Git\usr\bin\bash.exe"
)

$gitBash = $null
foreach ($c in $candidates) {
    if ($c -and (Test-Path -LiteralPath $c)) { $gitBash = $c; break }
}

# 再从 PATH 里的 git 反推
if (-not $gitBash) {
    $gitExe = Get-Command git -ErrorAction SilentlyContinue
    if ($gitExe -and $gitExe.Source) {
        # git.exe 一般在 Git\cmd\ 下，bash.exe 在 Git\bin\ 或 Git\usr\bin\ 下
        $gitRoot = Split-Path (Split-Path $gitExe.Source -Parent) -Parent
        foreach ($sub in @('bin\bash.exe', 'usr\bin\bash.exe')) {
            $p = Join-Path $gitRoot $sub
            if (Test-Path -LiteralPath $p) { $gitBash = $p; break }
        }
    }
}

# 兜底查注册表（兼容自定义安装目录且未写入 PATH 的场景）
if (-not $gitBash) {
    foreach ($regPath in @('HKLM:\SOFTWARE\GitForWindows', 'HKCU:\SOFTWARE\GitForWindows')) {
        try {
            $installPath = (Get-ItemProperty -LiteralPath $regPath -ErrorAction Stop).InstallPath
            if ($installPath) {
                foreach ($sub in @('bin\bash.exe', 'usr\bin\bash.exe')) {
                    $p = Join-Path $installPath $sub
                    if (Test-Path -LiteralPath $p) { $gitBash = $p; break }
                }
            }
        } catch {}
        if ($gitBash) { break }
    }
}

# ---- 3. 找到了：启动菜单 ----
if ($gitBash) {
    Write-Host "  [就绪] 找到运行环境" -ForegroundColor Green
    Write-Host "         $gitBash" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  正在打开安装菜单..." -ForegroundColor Yellow
    Write-Host ""

    # 直接以脚本路径参数启动 bash，避免把路径拼进 -c 命令串导致单引号注入或括号语法错误；
    # 同时设 CHERE_INVOKING=1 防止用户 .bash_profile 自动切回主目录。
    $env:CHERE_INVOKING = '1'
    $menuShBash = $menuSh -replace '\\', '/'
    & $gitBash --login -i $menuShBash
    $menuExit = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }

    Write-Host ""
    Write-Host "  菜单已关闭。" -ForegroundColor DarkGray
    Write-Host "  如果刚才有报错，把上面的内容截图发给作者。" -ForegroundColor DarkGray
    Pause-Exit $menuExit
}

# ---- 4. 没找到：给安装指引 ----
Write-Host "  ============================================================" -ForegroundColor Yellow
Write-Host "   还差一个运行环境：Git for Windows" -ForegroundColor Yellow
Write-Host "  ============================================================" -ForegroundColor Yellow
Write-Host ""
Write-Host "  这套程序需要在 Git Bash 里运行，你电脑上还没装。"
Write-Host "  装一次就好，以后都不用再管。大约 60 兆，一分钟能装完。"
Write-Host ""
Write-Host "  ------------------------------------------------------------" -ForegroundColor DarkGray
Write-Host "   怎么装（二选一）" -ForegroundColor White
Write-Host "  ------------------------------------------------------------" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  【方案一】自动安装（推荐）" -ForegroundColor Green
Write-Host ""
Write-Host "      按 Win+R 打开「运行」框，粘贴下面这条，回车："
Write-Host ""
Write-Host "          winget install --id Git.Git -e" -ForegroundColor Cyan
Write-Host ""
$hasWinget = Get-Command winget -ErrorAction SilentlyContinue
if (-not $hasWinget) {
    Write-Host "      （你这台电脑好像没有 winget，那就用方案二）" -ForegroundColor DarkGray
}
Write-Host "      跑完之后，关掉窗口，重新双击「启动.bat」。"
Write-Host ""
Write-Host "  ------------------------------------------------------------" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  【方案二】手动下载" -ForegroundColor Green
Write-Host ""
Write-Host "      1. 浏览器打开：https://git-scm.com/download/win" -ForegroundColor Cyan
Write-Host "      2. 网页会自动开始下载，等它下完"
Write-Host "      3. 双击安装包，一路点「Next / 下一步」"
Write-Host "         （所有选项用默认的，不用改）"
Write-Host "      4. 装完关掉窗口，重新双击「启动.bat」"
Write-Host ""

$ans = ""
try {
    $ans = Read-Host "  要现在打开下载页面吗？(y=打开 / 直接回车=关闭)"
} catch {}
if ($ans -eq 'y' -or $ans -eq 'Y') {
    Start-Process "https://git-scm.com/download/win"
    Write-Host ""
    Write-Host "  浏览器已打开。装完重新双击「启动.bat」即可。" -ForegroundColor Green
}
Pause-Exit 0
