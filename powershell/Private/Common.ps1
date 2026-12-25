# ============================================================================
# AIAT PowerShell CLI — 基础工具层（ANSI 颜色、字符宽度、JSON、格式化）
# 全部为原生 PowerShell 实现，不依赖任何外部 Python 包或第三方模块
# ============================================================================

function Initialize-AIATTerminal {
    # 开启 Windows 控制台虚拟终端序列(VT/ANSI)，使 5.1 在 conhost/Windows Terminal 下都能渲染彩色块
    try {
        if ($env:AIAT_NO_VT -eq '1') { return $false }
        if (-not ('AIAT.WinCon' -as [type])) {
            Add-Type -Namespace 'AIAT' -Name 'WinCon' -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)]
public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll", SetLastError = true)]
public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
'@ -ErrorAction Stop
        }
        $h = [AIAT.WinCon]::GetStdHandle(-11)
        $mode = 0
        if ([AIAT.WinCon]::GetConsoleMode($h, [ref]$mode)) {
            # ENABLE_PROCESSED_OUTPUT(1) | ENABLE_VIRTUAL_TERMINAL_PROCESSING(4)
            [void][AIAT.WinCon]::SetConsoleMode($h, ($mode -bor 1 -bor 4))
            return $true
        }
    } catch { }
    return $false
}

$script:E = [char]27
$script:Esc = "$([char]27)"
$script:Colors = @{
    Reset    = "$($script:Esc)[0m"
    Bold     = "$($script:Esc)[1m"
    Dim      = "$($script:Esc)[2m"
    Italic   = "$($script:Esc)[3m"
    Under    = "$($script:Esc)[4m"
    Red      = "$($script:Esc)[31m"
    Green    = "$($script:Esc)[32m"
    Yellow   = "$($script:Esc)[33m"
    Blue     = "$($script:Esc)[34m"
    Magenta  = "$($script:Esc)[35m"
    Cyan     = "$($script:Esc)[36m"
    White    = "$($script:Esc)[37m"
    Gray     = "$($script:Esc)[90m"
    BrightCyan   = "$($script:Esc)[96m"
    BrightGreen  = "$($script:Esc)[92m"
    BrightYellow = "$($script:Esc)[93m"
    BrightBlue   = "$($script:Esc)[94m"
    BgDark       = "$($script:Esc)[48;5;236m"
    BgThink      = "$($script:Esc)[48;5;234m"
}

function Test-ANSIEnabled {
    return ($env:AIAT_NO_COLOR -ne '1')
}

function C([string]$Text, [string]$Color) {
    if (-not (Test-ANSIEnabled) -or -not $Text) { return $Text }
    $prefix = $script:Colors[$Color]
    if (-not $prefix) { return $Text }
    return "$prefix$Text$($script:Colors.Reset)"
}

function Write-Raw([string]$Text) {
    [Console]::Write($Text)
}

function Write-Line([string]$Text = '') {
    [Console]::WriteLine($Text)
}

function ConvertTo-PlainObject {
    # 递归把 PSCustomObject 转成 Hashtable，便于构造 OpenAI messages / tools 字典
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-PlainObject $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-PlainObject $p.Value }
        return $h
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and -not ($InputObject -is [string])) {
        $arr = @()
        foreach ($item in $InputObject) { $arr += ,(ConvertTo-PlainObject $item) }
        return $arr
    }
    return $InputObject
}

function Get-JsonStr($Obj, [int]$Depth = 30) {
    return ($Obj | ConvertTo-Json -Depth $Depth -Compress)
}

function Get-DisplayWidth([string]$Text) {
    if (-not $Text) { return 0 }
    $clean = [regex]::Replace($Text, ([char]27).ToString() + '\[[0-9;]*m', '')
    $w = 0
    foreach ($ch in $clean.ToCharArray()) {
        $code = [int]$ch
        if (($code -ge 0x2E80 -and $code -le 0x9FFF) -or
            ($code -ge 0x3000 -and $code -le 0x303F) -or
            ($code -ge 0xFF00 -and $code -le 0xFF60) -or
            ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
            ($code -ge 0xF900 -and $code -le 0xFAFF) -or
            ($code -ge 0xD83C -and $code -le 0xD83E) -or
            $code -eq 0x26A1 -or $code -eq 0x2699 -or $code -eq 0x2714 -or $code -eq 0x2718) {
            $w += 2
        } else {
            $w += 1
        }
    }
    return $w
}

function Format-TruncateWidth([string]$Text, [int]$MaxWidth) {
    if ($MaxWidth -le 1) { return '' }
    if ((Get-DisplayWidth $Text) -le $MaxWidth) { return $Text }
    $sb = New-Object System.Text.StringBuilder
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $cw = Get-DisplayWidth ([string]$ch)
        if (($w + $cw) -gt ($MaxWidth - 1)) { break }
        [void]$sb.Append($ch)
        $w += $cw
    }
    [void]$sb.Append('…')
    return $sb.ToString()
}

function Wrap-PlainText([string]$Text, [int]$Width) {
    # 按显示宽度折行，保留显式换行，返回字符串数组
    if ($Width -lt 8) { $Width = 8 }
    $out = New-Object System.Collections.Generic.List[string]
    $lines = ($Text -split "`r?`n")
    foreach ($ln in $lines) {
        if ((Get-DisplayWidth $ln) -le $Width) {
            $out.Add($ln)
            continue
        }
        $cur = New-Object System.Text.StringBuilder
        $cw = 0
        foreach ($ch in $ln.ToCharArray()) {
            $wch = Get-DisplayWidth ([string]$ch)
            if (($cw + $wch) -gt $Width -and $cw -gt 0) {
                $out.Add($cur.ToString())
                [void]$cur.Clear()
                $cw = 0
            }
            [void]$cur.Append($ch)
            $cw += $wch
        }
        $out.Add($cur.ToString())
    }
    return $out
}

function Draw-Box {
    param(
        [string]$Title = '',
        [string[]]$Lines = @(),
        [string]$BorderColor = 'Cyan',
        [int]$MinWidth = 64
    )
    $cols = 110
    try {
        $rawCols = [int]$Host.UI.RawUI.WindowSize.Width
        if ($rawCols -gt 30) { $cols = $rawCols - 2 } elseif ([Console]::WindowWidth -gt 30) { $cols = [Console]::WindowWidth - 2 }
    } catch {
        try { if ([Console]::WindowWidth -gt 30) { $cols = [Console]::WindowWidth - 2 } } catch { }
    }
    $cols = [Math]::Max(40, $cols)
    $innerW = [Math]::Min($cols - 4, [Math]::Max($MinWidth, 0))
    foreach ($l in $Lines) {
        $plain = [regex]::Replace($l, ([char]27).ToString() + '\[[0-9;]*m', '')
        $lw = Get-DisplayWidth $plain
        if ($lw + 2 -gt $innerW -and $lw + 2 -le $cols - 2) { $innerW = $lw + 2 }
    }
    if ($innerW -gt ($cols - 2)) { $innerW = $cols - 2 }
    $top = '╭─' + $Title
    if ($Title) {
        $pad = [Math]::Max(1, $innerW - (Get-DisplayWidth $Title) - 1)
        $top += ('─' * $pad) + '╮'
    } else {
        $top = '╭' + ('─' * $innerW) + '╮'
    }
    Write-Line (C $top $BorderColor)
    foreach ($l in $Lines) {
        # 先纯文本折行再上色不可靠（会破坏 ANSI），因此只对不含颜色的字符串折行；含颜色的行按显示宽度逐字处理并保留 ANSI 序列
        $wraps = Wrap-AnsiLine $l ($innerW - 2)
        foreach ($wl in $wraps) {
            $padLen = [Math]::Max(0, $innerW - 2 - (Get-DisplayWidth $wl))
            Write-Line ((C '│' $BorderColor) + ' ' + $wl + "$($script:Colors.Reset)" + (' ' * $padLen) + ' ' + (C '│' $BorderColor))
        }
    }
    Write-Line (C ('╰' + ('─' * $innerW) + '╯') $BorderColor)
}

function Wrap-AnsiLine([string]$Text, [int]$Width) {
    if ($Width -lt 8) { $Width = 8 }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($para in ($Text -split "`r?`n")) {
        $sb = New-Object System.Text.StringBuilder
        $w = 0
        $openColors = New-Object System.Collections.Generic.List[string]
        $i = 0
        while ($i -lt $para.Length) {
            if ($para[$i] -eq [char]27 -and $i + 1 -lt $para.Length -and $para[$i+1] -eq '[') {
                $j = $i + 2
                while ($j -lt $para.Length -and $para[$j] -ne 'm') { $j++ }
                if ($j -lt $para.Length) {
                    $seq = $para.Substring($i, $j - $i + 1)
                    [void]$sb.Append($seq)
                    if ($seq -eq "$($script:Esc)[0m") { $openColors.Clear() } else { $openColors.Add($seq) }
                    $i = $j + 1
                    continue
                }
            }
            $ch = [string]$para[$i]
            $cw = Get-DisplayWidth $ch
            if (($w + $cw) -gt $Width -and $w -gt 0) {
                [void]$sb.Append("$($script:Esc)[0m")
                $out.Add($sb.ToString())
                [void]$sb.Clear()
                foreach ($oc in $openColors) { [void]$sb.Append($oc) }
                $w = 0
            }
            [void]$sb.Append($ch)
            $w += $cw
            $i++
        }
        $out.Add($sb.ToString())
    }
    return $out
}

function Format-Tokens([int64]$N) {
    if ($N -ge 1000000) { return ('{0:0.#}M' -f ($N / 1000000.0)).Replace('.0', '') }
    if ($N -ge 1000)    { return ('{0:0.0}K' -f ($N / 1000.0)).Replace('.0', '') }
    return [string]$N
}

function Format-Seconds([double]$Ms) {
    if ($Ms -le 0) { return '—' }
    return ('{0:0.00}s' -f ($Ms / 1000.0))
}

function Get-ConsoleSafeWidth {
    try {
        $w = [int]$Host.UI.RawUI.WindowSize.Width
        if ($w -gt 30) { return $w }
    } catch { }
    try { if ([Console]::WindowWidth -gt 30) { return [Console]::WindowWidth } } catch { }
    return 100
}

function Resolve-RepoRoot {
    # 向上寻找包含 powershell\AIAT.psm1 的目录（兼容 Import-Module 与 dot-source 两种加载方式）
    $candidates = @($PSScriptRoot, (Get-Location).Path) | Where-Object { $_ }
    foreach ($start in $candidates) {
        $cur = $start
        for ($i = 0; $i -lt 5 -and $cur; $i++) {
            if (Test-Path (Join-Path $cur 'powershell\AIAT.psm1')) { return $cur }
            $parent = Split-Path -Parent $cur
            if ($parent -eq $cur) { break }
            $cur = $parent
        }
    }
    return (Get-Location).Path
}

$script:RepoRoot = Resolve-RepoRoot
$script:WorkDir  = (Get-Location).Path
$script:EffortLevels = @('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')
