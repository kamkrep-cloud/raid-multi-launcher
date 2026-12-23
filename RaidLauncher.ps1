param(
    [ValidateSet('gui','capture','cycle')]
    [string]$Mode = 'gui',
    [string]$Config = ''
)

$ErrorActionPreference = 'Continue'

$Root      = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Config) { $Config = Join-Path $Root 'config.json' }
$AccDir    = Join-Path $Root 'accounts'
$MasterDir = Join-Path $Root 'master'
$LogPath   = Join-Path $Root 'launcher.log'
$SysLog    = Join-Path $Root 'system.log'
$StopPath  = Join-Path $Root 'stop.flag'
$MasterFile = Join-Path $MasterDir 'storage.txt'

$DefaultCfg = @{
    PPPath             = 'D:\Games\PlariumPlay'
    Accounts           = 2
    StartFrom          = 1
    PauseSec           = 15
    WaitGameSec        = 25
    WaitPlaySec        = 120
    MaxRaidSec         = 1800
    CaptureWaitSec     = 5
    CloseGameOnCapture = $true
}

function Ensure-Dirs {
    New-Item -ItemType Directory -Path $AccDir -Force -ErrorAction SilentlyContinue | Out-Null
    New-Item -ItemType Directory -Path $MasterDir -Force -ErrorAction SilentlyContinue | Out-Null
}

function Load-Cfg {
    if (Test-Path $Config) {
        try {
            $j = Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json
            $c = @{}
            foreach ($k in $DefaultCfg.Keys) {
                $p = $j.PSObject.Properties[$k]
                if ($null -ne $p) { $c[$k] = $p.Value } else { $c[$k] = $DefaultCfg[$k] }
            }
            # разовая миграция со старых значений по умолчанию (7 аккаунтов, 60/30 сек)
            if ($c['Accounts'] -eq 7 -and $c['WaitGameSec'] -eq 60 -and $c['CaptureWaitSec'] -eq 30) {
                $c['Accounts']    = $DefaultCfg['Accounts']
                $c['WaitGameSec'] = $DefaultCfg['WaitGameSec']
            }
            # настройки, убранные из интерфейса — всегда фиксированные значения
            $c['WaitPlaySec']    = $DefaultCfg['WaitPlaySec']
            $c['MaxRaidSec']     = $DefaultCfg['MaxRaidSec']
            $c['CaptureWaitSec'] = $DefaultCfg['CaptureWaitSec']
            return $c
        } catch {}
    }
    $d = @{}
    foreach ($k in $DefaultCfg.Keys) { $d[$k] = $DefaultCfg[$k] }
    return $d
}

function Save-Cfg($c) {
    try { $c | ConvertTo-Json | Set-Content -LiteralPath $Config -Encoding UTF8 } catch { WLog ('[ERR] не сохранил config: ' + $_.Exception.Message) }
}

function WLog($m) {
    Add-Content -LiteralPath $LogPath -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $m) -Encoding UTF8 -ErrorAction SilentlyContinue
}

# технический лог (дампы UIA и прочий шум) — отдельный файл, регулярно подрезается
function SLog($m) {
    Add-Content -LiteralPath $SysLog -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $m) -Encoding UTF8 -ErrorAction SilentlyContinue
}

# если файл лога больше 200 КБ — оставляем только последние 300 строк
function Trim-Logs {
    foreach ($p in @($LogPath, $SysLog)) {
        try {
            if ((Test-Path $p) -and ((Get-Item -LiteralPath $p).Length -gt 200KB)) {
                $lines = @(Get-Content -LiteralPath $p -Encoding UTF8 -ErrorAction SilentlyContinue)
                if ($lines.Count -gt 300) { $lines = $lines | Select-Object -Last 300 }
                Set-Content -LiteralPath $p -Value $lines -Encoding UTF8
            }
        } catch {}
    }
}

# разовая починка: старый launcher.log писался в ANSI, а GUI читает UTF-8 —
# из-за этого в окне были вопросы вместо русских букв. Переписываем файл в UTF-8.
function Repair-LogEncoding {
    try {
        if (-not (Test-Path $LogPath)) { return }
        $bytes = Get-Content -LiteralPath $LogPath -Encoding Byte -TotalCount 3
        if ($bytes.Count -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { return }
        $old = @(Get-Content -LiteralPath $LogPath -ErrorAction SilentlyContinue)
        Set-Content -LiteralPath $LogPath -Value $old -Encoding UTF8
    } catch {}
}

function PPexe($c) { Join-Path $c['PPPath'] 'PlariumPlay.exe' }
function CurStorage($c) { Join-Path $c['PPPath'] 'storage.txt' }

function RaidCount { @(Get-Process -Name 'Raid' -ErrorAction SilentlyContinue).Count }
function PPCount { @(Get-Process -Name 'PlariumPlay' -ErrorAction SilentlyContinue).Count }

function KillPP {
    Get-Process -Name 'PlariumPlay' -ErrorAction SilentlyContinue | Stop-Process -Force
    $w = 0
    while ((PPCount) -gt 0 -and $w -lt 8) {
        Start-Sleep 1; $w++
        if ($w -eq 4) { Get-Process -Name 'PlariumPlay' -ErrorAction SilentlyContinue | Stop-Process -Force }
    }
}

# graceful close so that PlariumPlay writes storage.txt on exit; returns $true if graceful
function ClosePPGrace {
    $ps = @(Get-Process -Name 'PlariumPlay' -ErrorAction SilentlyContinue)
    if ($ps.Count -eq 0) { return $true }
    $ps | ForEach-Object { try { $_.CloseMainWindow() | Out-Null } catch {} }
    $w = 0
    while ((PPCount) -gt 0 -and $w -lt 10) { Start-Sleep 1; $w++ }
    if (PPCount -gt 0) { KillPP; return $false }
    return $true
}

function Init-UIA {
    if ($script:uiaReady) { return }
    try {
        Add-Type -AssemblyName UIAutomationClient
        Add-Type -AssemblyName UIAutomationTypes
        $u32def = "[DllImport(""user32.dll"")] public static extern bool SetCursorPos(int x, int y);`n" +
                   "[DllImport(""user32.dll"")] public static extern void mouse_event(uint f, uint x, uint y, uint d, int e);"
        Add-Type -MemberDefinition $u32def -Name 'U32' -Namespace 'Win'
        $script:uiaReady = $true
    } catch { WLog ('[WARN] UIA недоступен: ' + $_.Exception.Message) }
}

function Find-UIA {
    try {
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($w in $wins) {
            $n = $w.Current.Name
            if ($n -notlike '*Plarium Play*') { continue }
            $condEn = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'Play')
            $condRu = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'Играть')
            $cond = New-Object System.Windows.Automation.OrCondition($condEn, $condRu)
            $btns = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
            if ($btns.Count -gt 0) { return $btns[0] }
            $names = @()
            foreach ($el in $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)) {
                if ($el.Current.Name) { $names += $el.Current.Name }
            }
            $dump = ($names -join ', ')
            if ($dump.Length -gt 300) { $dump = $dump.Substring(0, 300) + '…' }
            if ($dump -ne $script:lastPpDump) { $script:lastPpDump = $dump; SLog ('  элементы PP: ' + $dump) }
        }
    } catch { SLog ('[ERR] UIA-поиск: ' + $_.Exception.Message) }
    return $null
}

function UIA-Invoke($el) {
    try {
        $p = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $p.Invoke(); return $true
    } catch {}
    try {
        $p = $el.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        $p.Select(); return $true
    } catch {}
    return $false
}

function UIA-ClickPoint($el) {
    try {
        $r = $el.Current.BoundingRectangle
        if ($r.Width -le 0 -or $r.Height -le 0) { return $false }
        $x = [int]($r.X + $r.Width / 2); $y = [int]($r.Y + $r.Height / 2)
        [Win.U32]::SetCursorPos($x, $y) | Out-Null
        Start-Sleep -Milliseconds 250
        [Win.U32]::mouse_event(0x0002, 0, 0, 0, 0)
        Start-Sleep -Milliseconds 60
        [Win.U32]::mouse_event(0x0004, 0, 0, 0, 0)
        return $true
    } catch { return $false }
}

# ---------- core actions ----------

function Do-Capture {
    Ensure-Dirs
    Trim-Logs
    $c = Load-Cfg
    WLog '=== capture start ==='
    $n = [int]$c['Accounts']
    for ($i = 1; $i -le $n; $i++) {
        if (Test-Path $StopPath) { WLog 'остановка пользователем'; break }
        WLog ('=== захват аккаунта №' + $i + ' ===')
        KillPP
        Start-Sleep 2
        if ($c['CloseGameOnCapture']) { Get-Process -Name 'Raid' -ErrorAction SilentlyContinue | Stop-Process -Force }
        Start-Process -FilePath (PPexe $c) -WorkingDirectory $c['PPPath']
        Start-Sleep 8
        WLog ('ACTION: войди в Plarium Play в аккаунт №' + $i + ' и нажми «Играть»')
        $ok = $false
        $deadline = (Get-Date).AddSeconds([int]$c['MaxRaidSec'])
        while ((Get-Date) -lt $deadline) {
            if (Test-Path $StopPath) { break }
            if ((RaidCount) -gt 0) { $ok = $true; break }
            Start-Sleep 2
        }
        if (-not $ok) { WLog '[WARN] игра так и не появилась, сохраняю как есть'; break }
        Start-Sleep ([int]$c['CaptureWaitSec'])
        if ($c['CloseGameOnCapture']) { Get-Process -Name 'Raid' -ErrorAction SilentlyContinue | Stop-Process -Force }
        $grace = ClosePPGrace
        Start-Sleep 2
        $src = CurStorage $c
        $dst = Join-Path $AccDir ('acc' + $i + '.txt')
        if (Test-Path $src) {
            Copy-Item -LiteralPath $src -Destination $dst -Force
            $len = (Get-Item -LiteralPath $dst).Length
            WLog ('сохранён ' + $dst + ' (' + $len + ' байт)')
            if (-not $grace) { WLog '[WARN] PP пришлось убить жёстко, снимок может быть старым' }
        } else {
            WLog '[ERR] storage.txt не найден, снимок не сохранён'
        }
        # следующий аккаунт — сразу, без паузы
        if ($i -lt $n) { Start-Sleep 2 }
    }
    WLog '=== capture finish ==='
}

function Do-Cycle {
    Trim-Logs
    $c = Load-Cfg
    WLog '=== cycle start ==='
    $snaps = @(Get-ChildItem -LiteralPath $AccDir -Filter '*.txt' -ErrorAction SilentlyContinue | Sort-Object Name)
    $n = $snaps.Count
    if ($n -eq 0) { WLog '[ERR] нет снимков в accounts — сначала сделай захват'; return }
    if ($n -ne [int]$c['Accounts']) { WLog ('[WARN] снимков ' + $n + ', ожидалось ' + $c['Accounts']) }
    $start = [int]$c['StartFrom']
    if ($start -lt 1) { $start = 1 }
    Ensure-Dirs
    $ppExe = PPexe $c
    $cur = CurStorage $c
    Init-UIA
    for ($idx = $start - 1; $idx -lt $n; $idx++) {
        if (Test-Path $StopPath) { WLog 'остановка пользователем'; break }
        $snap = $snaps[$idx]
        WLog ('=== ' + $snap.Name + ' ===')
        ClosePPGrace | Out-Null
        Start-Sleep 2
        Copy-Item -LiteralPath $snap.FullName -Destination $cur -Force
        $len = (Get-Item -LiteralPath $cur).Length
        WLog ($snap.Name + ' -> storage.txt (' + $len + ' байт)')
        Start-Process -FilePath $ppExe -WorkingDirectory $c['PPPath']
        $deadline = (Get-Date).AddSeconds([int]$c['WaitPlaySec'])
        $clicked = $false
        while ((Get-Date) -lt $deadline) {
            if (Test-Path $StopPath) { break }
            $el = Find-UIA
            if ($null -ne $el) {
                if ((UIA-Invoke $el) -or (UIA-ClickPoint $el)) {
                    $clicked = $true
                    WLog 'кнопка «Играть» нажата (UIAutomation)'
                    break
                }
            }
            Start-Sleep 2
        }
        if (-not $clicked) { WLog '[WARN] не удалось нажать Play автоматически' }
        # ждём появления процесса игры (не более MaxRaidSec)
        $deadline = (Get-Date).AddSeconds([int]$c['MaxRaidSec'])
        $gameSeen = $false
        while ((Get-Date) -lt $deadline) {
            if (Test-Path $StopPath) { break }
            if ((RaidCount) -gt 0) { $gameSeen = $true; break }
            Start-Sleep 2
        }
        if (-not $gameSeen) { WLog '[WARN] игра не появилась за отведённое время' }
        else {
            WLog ('[OK] игра появилась. Жду ' + $c['WaitGameSec'] + ' сек и закрываю PP')
            Start-Sleep ([int]$c['WaitGameSec'])
        }
        $grace = ClosePPGrace
        if (-not $grace) { WLog '[WARN] PP закрыт жёстко — storage.txt мог не сохраниться' }
        Start-Sleep 2
        WLog ('launched via ' + $snap.Name)
    }
    # restore master
    if (Test-Path $MasterFile) {
        ClosePPGrace | Out-Null
        Start-Sleep 1
        Copy-Item -LiteralPath $MasterFile -Destination $cur -Force
        WLog 'восстановлен мастер -> storage.txt'
    } else {
        WLog '[WARN] мастер-копия не найдена — storage.txt не восстановлен'
    }
    WLog ('=== cycle finish: ' + $snaps.Count + ' ===')
}

# ---------- GUI ----------

function Show-Gui {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $script:cfg = Load-Cfg
    Save-Cfg $script:cfg
    Repair-LogEncoding
    Trim-Logs

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Raid Zero-Click Launcher'
    $icoPath = Join-Path $Root 'icon.ico'
    if (Test-Path $icoPath) { try { $form.Icon = New-Object System.Drawing.Icon($icoPath) } catch {} }
    $form.Size = New-Object System.Drawing.Size(620, 700)
    $form.MinimumSize = $form.Size
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false

    function Lbl($t, $x, $y) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $t; $l.AutoSize = $true
        $l.Location = New-Object System.Drawing.Point($x, $y)
        return $l
    }
    function Num($x, $y, $min, $max, $val) {
        $n = New-Object System.Windows.Forms.NumericUpDown
        $n.Location = New-Object System.Drawing.Point($x, $y)
        $n.Size = New-Object System.Drawing.Size(70, 24)
        $n.Minimum = $min; $n.Maximum = $max
        $n.Value = [decimal]([Math]::Max($min, [Math]::Min($max, [int]$val)))
        return $n
    }
    function Btn($t, $x, $y, $w) {
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $t
        $b.Location = New-Object System.Drawing.Point($x, $y)
        $b.Size = New-Object System.Drawing.Size($w, 28)
        return $b
    }

    $form.Controls.Add((Lbl 'Путь к Plarium Play:' 12 15))
    $script:txtPP = New-Object System.Windows.Forms.TextBox
    $script:txtPP.Location = New-Object System.Drawing.Point(140, 12)
    $script:txtPP.Size = New-Object System.Drawing.Size(390, 24)
    $script:txtPP.Anchor = 'Top,Left,Right'
    $form.Controls.Add($script:txtPP)
    $script:btnBrowse = Btn 'Обзор...' 540 11 65
    $form.Controls.Add($script:btnBrowse)

    $form.Controls.Add((Lbl 'Аккаунтов:' 12 51))
    $script:numAccounts = Num 150 48 1 99 $script:cfg['Accounts']
    $form.Controls.Add($script:numAccounts)
    $form.Controls.Add((Lbl 'Старт с №:' 250 51))
    $script:numStart = Num 340 48 1 99 $script:cfg['StartFrom']
    $form.Controls.Add($script:numStart)

    $form.Controls.Add((Lbl 'Цикл: ждать игру, сек:' 12 87))
    $script:numWaitGame = Num 170 84 10 3600 $script:cfg['WaitGameSec']
    $form.Controls.Add($script:numWaitGame)

    $script:chkClose = New-Object System.Windows.Forms.CheckBox
    $script:chkClose.Text = 'Закрывать игру при захвате'
    $script:chkClose.AutoSize = $true
    $script:chkClose.Location = New-Object System.Drawing.Point(12, 122)
    $script:chkClose.Checked = [bool]$script:cfg['CloseGameOnCapture']
    $form.Controls.Add($script:chkClose)

    $script:list = New-Object System.Windows.Forms.ListView
    $script:list.Location = New-Object System.Drawing.Point(12, 152)
    $script:list.Size = New-Object System.Drawing.Size(593, 220)
    $script:list.View = 'Details'
    $script:list.FullRowSelect = $true
    $script:list.GridLines = $true
    $script:list.HideSelection = $false
    $null = $script:list.Columns.Add('Файл', 200)
    $null = $script:list.Columns.Add('Размер, байт', 110)
    $null = $script:list.Columns.Add('Изменён', 150)
    $form.Controls.Add($script:list)

    $script:btnCap      = Btn 'Сохранить снимки (захват)' 12  380 200
    $script:btnMaster   = Btn 'Сохранить мастер'          222 380 140
    $script:btnRestore  = Btn 'Восстановить мастер'       372 380 150
    $script:btnReset    = Btn 'Сброс...'                  532 380 73
    $form.Controls.Add($script:btnCap)
    $form.Controls.Add($script:btnMaster)
    $form.Controls.Add($script:btnRestore)
    $form.Controls.Add($script:btnReset)

    $script:btnCycle = New-Object System.Windows.Forms.Button
    $script:btnCycle.Text = 'ЗАПУСТИТЬ ЦИКЛ'
    $script:btnCycle.Location = New-Object System.Drawing.Point(12, 420)
    $script:btnCycle.Size = New-Object System.Drawing.Size(440, 55)
    $script:btnCycle.BackColor = [System.Drawing.Color]::LightGreen
    $script:btnCycle.Font = New-Object System.Drawing.Font('Microsoft Sans Serif', 11, [System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($script:btnCycle)

    $script:btnStop = New-Object System.Windows.Forms.Button
    $script:btnStop.Text = 'СТОП'
    $script:btnStop.Location = New-Object System.Drawing.Point(465, 420)
    $script:btnStop.Size = New-Object System.Drawing.Size(140, 55)
    $script:btnStop.BackColor = [System.Drawing.Color]::LightCoral
    $script:btnStop.Font = New-Object System.Drawing.Font('Microsoft Sans Serif', 11, [System.Drawing.FontStyle]::Bold)
    $script:btnStop.Enabled = $false
    $form.Controls.Add($script:btnStop)

    $script:log = New-Object System.Windows.Forms.TextBox
    $script:log.Location = New-Object System.Drawing.Point(12, 488)
    $script:log.Size = New-Object System.Drawing.Size(593, 170)
    $script:log.Multiline = $true
    $script:log.ScrollBars = 'Vertical'
    $script:log.ReadOnly = $true
    $script:log.Anchor = 'Top,Bottom,Left,Right'
    $script:log.Font = New-Object System.Drawing.Font('Consolas', 8)
    $form.Controls.Add($script:log)

    $script:status = New-Object System.Windows.Forms.Label
    $script:status.AutoSize = $false
    $script:status.Location = New-Object System.Drawing.Point(12, 663)
    $script:status.Size = New-Object System.Drawing.Size(593, 20)
    $script:status.Anchor = 'Bottom,Left,Right'
    $form.Controls.Add($script:status)

    function Get-CfgFromUI {
        $c = @{
            PPPath             = $script:txtPP.Text.Trim()
            Accounts           = [int]$script:numAccounts.Value
            StartFrom          = [int]$script:numStart.Value
            PauseSec           = 15
            WaitGameSec        = [int]$script:numWaitGame.Value
            WaitPlaySec        = $DefaultCfg['WaitPlaySec']
            MaxRaidSec         = $DefaultCfg['MaxRaidSec']
            CaptureWaitSec     = $DefaultCfg['CaptureWaitSec']
            CloseGameOnCapture = $script:chkClose.Checked
        }
        return $c
    }

    function Apply-CfgToUI($c) {
        $script:cfgLoading = $true
        $script:txtPP.Text = [string]$c['PPPath']
        $script:numAccounts.Value = [int]$c['Accounts']
        $script:numStart.Value = [int]$c['StartFrom']
        $script:numWaitGame.Value = [int]$c['WaitGameSec']
        $script:chkClose.Checked = [bool]$c['CloseGameOnCapture']
        $script:cfgLoading = $false
    }

    # автосохранение настроек при любом изменении в окне
    $script:cfgLoading = $false
    function OnCfgChanged {
        if (-not $script:cfgLoading) { Save-Cfg (Get-CfgFromUI) }
    }

    function AddLog($line) {
        # цвет: ACTION — что должен сделать пользователь; остальное по статусу
        $color = [System.Drawing.Color]::Black
        if     ($line -match 'ACTION')          { $color = [System.Drawing.Color]::DarkOrange }
        elseif ($line -match '^\s*>>>' -or $line -match 'остановка запрошена') { $color = [System.Drawing.Color]::Blue }
        elseif ($line -match '\[OK\]')          { $color = [System.Drawing.Color]::Green }
        elseif ($line -match '\[WARN\]')        { $color = [System.Drawing.Color]::DarkGoldenrod }
        elseif ($line -match '\[ERR\]')         { $color = [System.Drawing.Color]::Red }
        elseif ($line -match '^=+ ')            { $color = [System.Drawing.Color]::DarkSlateGray }
        $start = $script:log.TextLength
        $script:log.AppendText($line + "`r`n")
        if ($line.Length -gt 0) {
            $script:log.Select($start, $line.Length)
            $script:log.SelectionColor = $color
        }
        if ($script:log.TextLines.Count -gt 1000) {
            $keep = $script:log.TextLines | Select-Object -Last 400
            $script:log.Text = ($keep -join "`r`n")
        }
        $script:log.SelectionStart = $script:log.Text.Length
        $script:log.SelectionLength = 0
        $script:log.ScrollToCaret()
    }

    function Start-Worker($mode) {
        if (Test-Path $StopPath) { Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue }
        $ps = (Get-Process -Id $PID).Path
        $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $PSCommandPath + '" -Mode ' + $mode + ' -Config "' + $Config + '"'
        WLog ('=== запуск фонового процесса: ' + $mode + ' ===')
        Start-Process -FilePath $ps -ArgumentList $argLine -WindowStyle Hidden
    }

    function OnBrowse {
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Выбери папку Plarium Play'
        if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
            $script:txtPP.Text = $dlg.SelectedPath
        }
        $dlg.Dispose()
    }

    function OnCapture {
        $c = Get-CfgFromUI; Save-Cfg $c
        if (-not (Test-Path (Join-Path $c['PPPath'] 'PlariumPlay.exe'))) {
            [void][System.Windows.Forms.MessageBox]::Show('Не найден PlariumPlay.exe по пути: ' + $c['PPPath'], 'Ошибка', 'OK', 'Error'); return
        }
        $script:btnCap.Enabled = $false
        $script:btnCycle.Enabled = $false
        $script:btnStop.Enabled = $true
        Start-Worker 'capture'
    }

    function OnCycle {
        $c = Get-CfgFromUI; Save-Cfg $c
        $snapCount = @(Get-ChildItem -LiteralPath $AccDir -Filter '*.txt' -ErrorAction SilentlyContinue).Count
        if ($snapCount -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('В папке accounts нет снимков. Сначала нажми «Сохранить снимки (захват)».', 'Нет снимков', 'OK', 'Information')
            return
        }
        $script:btnCap.Enabled = $false
        $script:btnCycle.Enabled = $false
        $script:btnStop.Enabled = $true
        Start-Worker 'cycle'
    }

    function OnStop {
        Set-Content -LiteralPath $StopPath -Value 'stop'
        AddLog '>>> остановка запрошена, завершаю текущий шаг...'
        $script:btnStop.Enabled = $false
    }

    function OnMaster {
        $c = Get-CfgFromUI; Save-Cfg $c
        Ensure-Dirs
        [void](ClosePPGrace)
        Start-Sleep 1
        $src = CurStorage $c
        if (Test-Path $src) {
            Copy-Item -LiteralPath $src -Destination $MasterFile -Force
            AddLog 'мастер-копия сохранена (PP закрыт, storage.txt записан на диск)'
        } else {
            [void][System.Windows.Forms.MessageBox]::Show('storage.txt не найден по пути: ' + $src, 'Ошибка', 'OK', 'Error')
        }
    }

    function OnRestore {
        if (-not (Test-Path $MasterFile)) { [void][System.Windows.Forms.MessageBox]::Show('Мастер-копия не найдена.', 'Ошибка', 'OK', 'Error'); return }
        $c = Get-CfgFromUI; Save-Cfg $c
        [void](ClosePPGrace)
        Start-Sleep 1
        Copy-Item -LiteralPath $MasterFile -Destination (CurStorage $c) -Force
        AddLog 'мастер-копия восстановлена в storage.txt'
    }

    function OnReset {
        $r = [System.Windows.Forms.MessageBox]::Show('Сбросить всё? Удалятся config.json, папки accounts и master (снимки и мастер-копия).', 'Подтверждение', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        if (Test-Path $Config) { Remove-Item -LiteralPath $Config -Force -ErrorAction SilentlyContinue }
        if (Test-Path $LogPath) { Remove-Item -LiteralPath $LogPath -Force -ErrorAction SilentlyContinue }
        if (Test-Path $SysLog) { Remove-Item -LiteralPath $SysLog -Force -ErrorAction SilentlyContinue }
        Get-Process -Name 'PlariumPlay','Raid' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $AccDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $MasterDir -Recurse -Force -ErrorAction SilentlyContinue
        $script:cfg = Load-Cfg
        Apply-CfgToUI $script:cfg
        Save-Cfg $script:cfg
        $script:list.Items.Clear()
        AddLog 'выполнен сброс — программа в состоянии первого запуска'
    }

    $script:scriptVer = '1.4'
    function Refresh-Snapshots {
        $script:list.Items.Clear()
        if (Test-Path $AccDir) {
            Get-ChildItem -LiteralPath $AccDir -Filter '*.txt' -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
                $it = New-Object System.Windows.Forms.ListViewItem($_.Name)
                [void]$it.SubItems.Add($_.Length.ToString())
                [void]$it.SubItems.Add($_.LastWriteTime.ToString('dd.MM.yyyy HH:mm'))
                $null = $script:list.Items.Add($it)
            }
        }
        $hasMaster = Test-Path $MasterFile
        $script:status.Text = 'Снимков: ' + $script:list.Items.Count + '  |  Мастер: ' + $(if ($hasMaster) { 'есть' } else { 'НЕТ' }) + '  |  версия ' + $script:scriptVer
    }

    $script:lastLogLen = 0
    function OnTick {
        if (Test-Path $LogPath) {
            $txt = Get-Content -LiteralPath $LogPath -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($txt) {
                if ($txt.Count -lt $script:lastLogLen -or $script:lastLogLen -eq 0) { $script:log.Clear(); $script:lastLogLen = 0 }
                if ($txt.Count -gt $script:lastLogLen) {
                    foreach ($line in ($txt | Select-Object -Skip $script:lastLogLen)) { AddLog $line }
                    $script:lastLogLen = $txt.Count
                }
            }
        }
        $busy = (PPCount -gt 0)
        if (-not $busy) {
            # проверяем, живы ли фоновые процессы по лог-активности нет — используем stop/cycle markers
        }
        # разблокируем кнопки, если нет запущенных worker-процессов capture/cycle
        $workers = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match '-Mode (capture|cycle)' })
        if ($workers.Count -eq 0) {
            if (-not $script:btnCycle.Enabled) {
                $script:btnCap.Enabled = $true
                $script:btnCycle.Enabled = $true
                $script:btnStop.Enabled = $false
                if (Test-Path $StopPath) { Remove-Item -LiteralPath $StopPath -Force -ErrorAction SilentlyContinue }
            }
        }
        Refresh-Snapshots
    }

    $script:txtPP.Add_TextChanged({ OnCfgChanged })
    foreach ($nn in @($script:numAccounts, $script:numStart, $script:numWaitGame)) {
        $nn.Add_ValueChanged({ OnCfgChanged })
    }
    $script:chkClose.Add_CheckedChanged({ OnCfgChanged })

    $script:btnBrowse.Add_Click({ OnBrowse })
    $script:btnCap.Add_Click({ OnCapture })
    $script:btnCycle.Add_Click({ OnCycle })
    $script:btnStop.Add_Click({ OnStop })
    $script:btnMaster.Add_Click({ OnMaster })
    $script:btnRestore.Add_Click({ OnRestore })
    $script:btnReset.Add_Click({ OnReset })

    $script:timer = New-Object System.Windows.Forms.Timer
    $script:timer.Interval = 1000
    $script:timer.Add_Tick({ OnTick })
    $script:timer.Start()

    Apply-CfgToUI $script:cfg
    Refresh-Snapshots
    [void]$form.ShowDialog()
    $script:timer.Stop()
}

switch ($Mode) {
    'capture' { Do-Capture }
    'cycle'   { Do-Cycle }
    default   { Show-Gui }
}