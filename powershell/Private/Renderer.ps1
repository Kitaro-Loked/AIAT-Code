# ============================================================================
# AIAT PowerShell CLI — 流式思考/正文渲染器 + 实时 HUD（M Token / 输出速度 / 上下文占有率）
# ============================================================================

function Format-AIATMToken([int64]$Count) {
    $m = $Count / 1000000.0
    return ('{0:0.0000}M' -f $m)
}

function Format-AIATContextSpan([int64]$Tok) {
    if ($Tok -ge 1000000) { return ('{0:0.00}M' -f ($Tok / 1000000.0)) }
    if ($Tok -ge 10000) { return ('{0:0.0}K' -f ($Tok / 1000.0)) }
    if ($Tok -ge 1000) { return ('{0:0.00}K' -f ($Tok / 1000.0)) }
    return ([string]$Tok)
}

function Test-AIATInteractiveOut {
    if ($env:AIAT_NO_VT -eq '1') { return $false }
    try { return (-not [Console]::IsOutputRedirected) } catch { return $true }
}

function Enable-AIATTopHudScrollRegion {
    param($AppState)
    if (-not $AppState -or -not $AppState.HudEnabled) { return $false }
    if (-not (Test-AIATInteractiveOut)) { return $false }
    if (-not $AppState['TopHudPinned'] -or -not $AppState.TopHudPinned) {
        try {
            $rows = 24
            try { $rows = [Console]::WindowHeight } catch { }
            if ($rows -lt 8) { return $false }
            # 顶部第 1 行留给固定 HUD；对话滚动区设为第 3 行到窗口底部
            Write-Raw ($script:Esc + "[2J" + $script:Esc + "[1;1H" + $script:Esc + "[r")
            Write-Raw ($script:Esc + "[3;" + $rows + "r" + $script:Esc + "[3;1H")
            $AppState['TopHudPinned'] = $true
            $AppState['TopHudRows'] = $rows
            $AppState['LastHudLineText'] = ''
        } catch { return $false }
    }
    return $true
}

function Disable-AIATTopHudScrollRegion($AppState) {
    if ($AppState -and $AppState['TopHudPinned']) {
        try {
            Write-Raw ($script:Esc + "[r" + $script:Esc + "[" + $AppState.TopHudRows + ";1H`r`n")
        } catch { }
        $AppState.TopHudPinned = $false
    }
}

function Render-AIATTopHudBar {
    param($AppState, [string]$StatusLabel, [int64]$CtxUsed, [int64]$PromptTok, [int64]$HitTok, [int64]$CumTok, [double]$Tps)
    if (-not $AppState) { return }
    if (-not (Enable-AIATTopHudScrollRegion $AppState)) { return }
    $win = [int64]$AppState.ContextWindow
    if ($win -le 0) { $win = 1000000 }
    $occ = '{0:0.00}' -f ($CtxUsed * 100.0 / $win)
    $hit = if ($PromptTok -gt 0) { ('{0:0.0}%' -f ($HitTok * 100.0 / $PromptTok)) } else { '—' }
    $w = 120
    try { $w = [Console]::WindowWidth } catch { }
    $mode = $AppState.PermMode
    $model = Format-TruncateWidth ([string]$AppState.Model) 26
    $text = ''
    if ($w -ge 110) {
        $text = " $mode │ effort:$($AppState.Effort) │ $model │ $StatusLabel │ ctx $occ% ($(Format-AIATContextSpan $CtxUsed)/$(Format-AIATContextSpan $win)) │ M $('{0:0.0000}' -f ($CumTok/1000000.0))M │ $([Math]::Round($Tps,1)) tok/s │ cache $hit "
    } else {
        $text = " effort:$($AppState.Effort) │ $StatusLabel │ ctx $occ% │ M $('{0:0.000}' -f ($CumTok/1000000.0))M │ $([Math]::Round($Tps,0))t/s │ $hit "
    }
    $text = Format-TruncateWidth $text ($w - 1)
    $prevText = ''
    if ($AppState.ContainsKey('LastHudLineText')) { $prevText = [string]$AppState.LastHudLineText }
    if ($text -eq $prevText) { return }
    $AppState.LastHudLineText = $text

    # 保存光标 -> 移到绝对左上角覆盖固定状态条 -> 恢复光标与滚动区
    $bg = $script:Esc + '[48;5;236m'
    $fg = $script:Esc + '[97m'
    $acc = $script:Esc + '[92m'
    $e = $script:Esc
    $line = $e + '[s' + $e + '[?7l' + $e + '[1;1H' + $bg + $fg + $text + $e + '[0m' + $e + '[?7h' + $e + '[u'
    try {
        [Console]::Out.Write($line)
        [Console]::Out.Flush()
    } catch { Write-Raw $line }
}

function Get-AIATStreamLogDir($AppState) {
    $root = $AppState.StorageDir
    if (-not $root) { $root = Join-Path $script:RepoRoot '.aiat' }
    $d = Join-Path $root 'streams'
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    return $d
}

function Write-AIATLiveStreamFile {
    param($AppState, [string]$Text, [string]$StreamKind = 'thinking')
    if (-not $AppState -or -not $Text) { return }
    if ($StreamKind -eq 'thinking' -and -not $AppState.StorageSaveThinking) { return }
    if ($StreamKind -eq 'output' -and -not $AppState.StorageSaveOutput) { return }
    if (-not $AppState['LiveWriters']) { $AppState['LiveWriters'] = @{} }
    $dir = Get-AIATStreamLogDir $AppState
    $sid = if ($AppState.Context) { $AppState.Context.Id } else { 'session' }
    $path = Join-Path $dir ("{0}_{1}.log" -f $sid, $StreamKind)
    $w = $null
    if ($AppState.LiveWriters.ContainsKey($path)) {
        $w = $AppState.LiveWriters[$path]
    } else {
        try {
            $w = New-Object System.IO.StreamWriter($path, $true, (New-Object System.Text.UTF8Encoding($false)), 4096)
            $w.AutoFlush = $true
            $AppState.LiveWriters[$path] = $w
        } catch { return }
    }
    try { $w.Write($Text) } catch { }
}

function Complete-AIATLiveStreamFile($AppState) {
    if (-not $AppState -or -not $AppState['LiveWriters']) { return }
    foreach ($k in @($AppState.LiveWriters.Keys)) {
        try { $AppState.LiveWriters[$k].Flush(); $AppState.LiveWriters[$k].Dispose() } catch { }
        $AppState.LiveWriters.Remove($k)
    }
}

function New-AIATStreamRenderer {
    param(
        [ValidateSet('full', 'compact', 'none')]
        [string]$Mode = 'full',
        $AppState = $null
    )
    $ctxWin = 1000000
    $hudOn = $true
    $promptEst = 0
    if ($AppState) {
        if ($AppState.ContextWindow -gt 0) { $ctxWin = [int64]$AppState.ContextWindow }
        if ($AppState.ContainsKey('HudEnabled')) { $hudOn = [bool]$AppState.HudEnabled }
        if ($AppState['Context'] -and $AppState.Context['LastCtxTok']) { $promptEst = [int64]$AppState.Context.LastCtxTok }
    }
    return @{
        Mode          = $Mode
        AppState      = $AppState
        ThinkLines    = (New-Object System.Collections.ArrayList)
        ThinkPending  = ''
        ThinkTotalLen = 0
        ThinkPreview  = (New-Object System.Text.StringBuilder)
        ThinkClosed   = $false
        AnswerStarted = $false
        AnswerClosed  = $false
        AnsPending    = ''
        HudEnabled    = $hudOn
        HudOnScreen   = $false
        TurnBaseTotal = 0
        CtxWindow     = $ctxWin
        PromptTokEst  = $promptEst
        LastCtxUsed   = [int64]0
        LastInTok     = [int64]0
        LastCumTok    = [int64]0
    }
}

function Clear-AIATHudLine($R) {
    if (-not $R) { return }
    if ($R.HudOnScreen) {
        if (Test-AIATInteractiveOut) { Write-Raw ("`r" + $script:Esc + "[K") }
        $R.HudOnScreen = $false
    }
}

function Flush-AIATThinkPending($R, [bool]$Force = $false) {
    if (-not $R -or $R.Mode -ne 'full') { $R.ThinkPending = ''; return }
    while ($true) {
        $idx = $R.ThinkPending.IndexOf("`n")
        if ($idx -lt 0) { break }
        $rawLine = $R.ThinkPending.Substring(0, $idx).TrimEnd("`r")
        $R.ThinkPending = $R.ThinkPending.Substring($idx + 1)
        if (-not $rawLine.Trim()) { continue }
        $R.ThinkTotalLen += $rawLine.Length
        [void]$R.ThinkLines.Add($rawLine)
        foreach ($seg in (Wrap-PlainText $rawLine ([Math]::Max(30, (Get-ConsoleSafeWidth) - 8)))) {
            Clear-AIATHudLine $R
            Write-Line ('  ' + (C '│ ' 'DarkMagenta') + (C $seg 'DarkGray'))
        }
    }
    if ($Force -and $R.ThinkPending.Trim()) {
        $rest = $R.ThinkPending
        $R.ThinkPending = ''
        $R.ThinkTotalLen += $rest.Length
        [void]$R.ThinkLines.Add($rest)
        foreach ($seg in (Wrap-PlainText $rest ([Math]::Max(30, (Get-ConsoleSafeWidth) - 8)))) {
            Clear-AIATHudLine $R
            Write-Line ('  ' + (C '│ ' 'DarkMagenta') + (C $seg 'DarkGray'))
        }
    }
}

function Write-AIATThinkingDelta {
    param($R, [string]$Delta)
    if (-not $R -or $R.Mode -eq 'none' -or -not $Delta) { return }
    $R.ThinkPending += $Delta
    $R.ThinkTotalLen += $Delta.Length
    if ($R.ThinkPreview.Length -lt 220) { [void]$R.ThinkPreview.Append($Delta) }
    if ($R.Mode -eq 'compact') { return }
    Flush-AIATThinkPending $R $false
    if (-not $R.ThinkHeaderShown) {
        $R.ThinkHeaderShown = $true
    }
}

function Complete-AIATThinkBlock {
    param($R)
    if (-not $R -or $R.ThinkClosed) { return }
    $R.ThinkClosed = $true
    if ($R.Mode -eq 'none') { return }
    Flush-AIATThinkPending $R $true
    if ($R.Mode -eq 'compact' -and $R.ThinkTotalLen -gt 0) {
        $pv = Format-TruncateWidth (($R.ThinkPreview.ToString() -replace '\s+', ' ').Trim()) 100
        Write-Line ('  ' + (C '💭 思考摘要 ' 'DarkMagenta') + (C ("($($R.ThinkTotalLen) 字): " + $pv) 'DarkGray') + (C '  [输入 /think 查看全文]' 'DarkGray'))
    }
    Clear-AIATHudLine $R
}

function Write-AIATAnswerDelta {
    param($R, [string]$Delta)
    if (-not $R -or -not $Delta) { return }
    if (-not $R.AnswerStarted) {
        Complete-AIATThinkBlock $R
        Clear-AIATHudLine $R
        Write-Line ('  ' + (C '● 回答 ' 'BrightGreen') + (C '─' * 46 'DarkGreen'))
        $R.AnswerStarted = $true
    }
    $R.AnsPending += $Delta
    # 按完整行落盘，半行在交互终端原位刷新
    while ($true) {
        $idx = $R.AnsPending.IndexOf("`n")
        if ($idx -lt 0) { break }
        $fullLine = $R.AnsPending.Substring(0, $idx).TrimEnd("`r")
        $R.AnsPending = $R.AnsPending.Substring($idx + 1)
        Clear-AIATHudLine $R
        foreach ($seg in (Wrap-PlainText $fullLine ([Math]::Max(30, (Get-ConsoleSafeWidth) - 6)))) {
            Write-Line ('  ' + $seg)
        }
    }
    if ($R.AnsPending.Length -gt 0 -and (Test-AIATInteractiveOut)) {
        Clear-AIATHudLine $R
        $show = Format-TruncateWidth ($R.AnsPending -replace "`n", ' ') ([Math]::Max(20, (Get-ConsoleSafeWidth) - 8))
        Write-Raw ('  ' + $show)
        $R.HudOnScreen = $true
    }
}

function Complete-AIATAnswerBlock {
    param($R)
    if (-not $R -or $R.AnswerClosed) { return }
    if (-not $R.AnswerStarted) {
        Complete-AIATThinkBlock $R
        Clear-AIATHudLine $R
        $R.AnswerClosed = $true
        return
    }
    Clear-AIATHudLine $R
    if ($R.AnsPending.Length -gt 0) {
        foreach ($seg in (Wrap-PlainText $R.AnsPending ([Math]::Max(30, (Get-ConsoleSafeWidth) - 6)))) {
            Write-Line ('  ' + $seg)
        }
        $R.AnsPending = ''
    }
    Write-Line (C ('  ' + '─' * 50) 'DarkGreen')
    $R.AnswerClosed = $true
}

function Update-AIATLiveHud {
    param(
        $R,
        [int64]$CtxUsed,
        [int64]$PromptTok,
        [int64]$OutTok,
        [int64]$HitTok,
        [double]$Tps,
        [int64]$ElapsedMs,
        [int64]$TtftMs,
        [bool]$Live,
        [int64]$CumTok
    )
    if (-not $R) { return }
    $R.LastCtxUsed = $CtxUsed; $R.LastInTok = $PromptTok; $R.LastCumTok = $CumTok
    if ($R.AppState) {
        $lbl = if (-not $Live) { '完成' } elseif ($R.AnswerStarted) { '输出中' } else { '思考中' }
        Render-AIATTopHudBar $R.AppState $lbl $CtxUsed $PromptTok $HitTok $CumTok $Tps
    }
    if (-not $R.HudEnabled -or -not (Test-AIATInteractiveOut)) { return }
    $win = [int64]$R.CtxWindow
    if ($win -le 0) { $win = 1000000 }
    $occPct = [Math]::Min(999.99, ($CtxUsed * 100.0 / $win))
    $hitPct = if ($PromptTok -gt 0) { ('{0:0}%' -f ($HitTok * 100.0 / $PromptTok)) } else { '—' }
    $stateTag = if (-not $Live) { '完成' } elseif ($R.AnswerStarted) { '输出中' } else { '思考中' }
    $w = Get-ConsoleSafeWidth
    $seg = ''
    if ($w -ge 120) {
        $seg = "⚡ $stateTag │ M Token: $(Format-AIATMToken $CumTok) ($('{0:N0}' -f $CumTok)) │ 输出速度: $([Math]::Round($Tps,1)) tok/s │ 上下文占有率: $('{0:0.00}' -f $occPct)% ($(Format-AIATContextSpan $CtxUsed)/$(Format-AIATContextSpan $win)) │ 缓存命中: $hitPct"
    } else {
        $seg = "⚡ $stateTag │ $(Format-AIATMToken $CumTok) │ $([Math]::Round($Tps,0)) tok/s │ ctx $('{0:0.0}' -f $occPct)% │ 缓存 $hitPct"
    }
    $seg = Format-TruncateWidth $seg ($w - 2)
    Write-Raw ("`r" + $script:Esc + "[K" + (C $seg 'DarkCyan'))
    $R.HudOnScreen = $true
}

function Show-AIATToolCallCard {
    param([string]$ToolName, $Args, [string]$Status = 'run')
    $argStr = $Args
    if ($Args -isnot [string]) { $argStr = Get-JsonStr $Args 12 }
    $argStr = [string](@($argStr) -join ' ')
    $preview = Format-TruncateWidth (($argStr -replace '\s+', ' ').Trim()) 110
    $icon = if ($Status -eq 'ok') { '✓' } elseif ($Status -eq 'err') { '✗' } else { '→' }
    $col = if ($Status -eq 'ok') { 'Green' } elseif ($Status -eq 'err') { 'Red' } else { 'Yellow' }
    Write-Line ('  ' + (C ("  $icon 工具调用 ") $col) + (C $ToolName 'Cyan') + (C ("  $preview") 'Gray'))
}

function Show-AIATToolResult {
    param([string]$ToolName, $ResultText, [bool]$IsError = $false, [double]$ElapsedMs = 0)
    $rt = [string](@($ResultText) -join "`n")
    $preview = Format-TruncateWidth (($rt -replace '\s+', ' ').Trim()) 150
    $col = if ($IsError) { 'Red' } else { 'DarkGray' }
    Write-Line ('  ' + (C ("    └─ ") $col) + (C $preview $col) + (C ("  [$([Math]::Round($ElapsedMs))ms]") 'DarkGray'))
}

function Show-AIATTurnMetrics {
    param(
        $Res,
        $Ctx,
        [int]$StepIndex = 1,
        $AppState = $null
    )
    if ($Ctx) {
        if ([int64]$Res.PromptTokens -gt 0) { $Ctx.LastPromptTok = [int64]$Res.PromptTokens; $Ctx.LastHitTok = [int64]$Res.CacheHit }
        $ctxNow = [int64]$Res.PromptTokens + [int64]$Res.OutTokens
        if ($Ctx.LastCtxTok -lt $ctxNow -or [int64]$Res.PromptTokens -gt 0) { $Ctx.LastCtxTok = $ctxNow }
    }
    $win = [int64]1000000
    if ($AppState -and $AppState.ContextWindow -gt 0) { $win = [int64]$AppState.ContextWindow }
    $estCtx = [int64]$Res.PromptTokens + [int64]$Res.OutTokens
    if ($Ctx -and $Ctx.LastCtxTok -gt $estCtx) { $estCtx = $Ctx.LastCtxTok }
    $occPct = $estCtx * 100.0 / $win

    $cumTok = if ($Ctx) { [int64]($Ctx.TotalPrompt + $Ctx.TotalOut) } else { [int64]($Res.PromptTokens + $Res.OutTokens) }
    $hitPct = if ($Res.PromptTokens -gt 0) { ('{0:0.0}%' -f ([double]$Res.CacheHit * 100.0 / [double]$Res.PromptTokens)) } else { '—' }
    $ttftS = '{0:0.00}s' -f ($Res.TTFTMs / 1000.0)
    $totS = '{0:0.00}s' -f ($Res.TotalMs / 1000.0)

    $occStr = '{0:0.00}' -f $occPct
    Write-Line ('  ' + (C '┌ 本轮指标' 'Cyan') + (C ("  思考等级: " + $(if ($AppState) { $AppState.Effort } else { '-' })) 'DarkGray'))
    Write-Line ('  ' + (C '│ ' 'Cyan') + (C '累计 M Token : ' 'Gray') + (C (Format-AIATMToken $cumTok) 'BrightCyan') + (C ("  (精确 " + ('{0:N0}' -f $cumTok) + " tok)") 'DarkGray'))
    Write-Line ('  ' + (C '│ ' 'Cyan') + (C "输入/缓存命中: " 'Gray') + ("$($Res.PromptTokens) / $($Res.CacheHit) tok") + (C ("  (缓存命中率 $hitPct)") 'Green'))
    Write-Line ('  ' + (C '│ ' 'Cyan') + (C "输出速度     : " 'Gray') + (C ("$($Res.TokensPerSec) tok/s") 'BrightYellow') + (C ("  输出 tokens: $($Res.OutTokens)   思考 tokens: $($Res.ThinkTokens)") 'DarkGray'))
    Write-Line ('  ' + (C '│ ' 'Cyan') + (C "上下文占有率 : " 'Gray') + (C ("$occStr%  ($estCtx / $win tokens)") 'BrightGreen'))
    Write-Line ('  ' + (C '└ ' 'Cyan') + (C "延迟         : " 'Gray') + ("首 token $ttftS · 总耗时 $totS  · 协议: " + $Res.Protocol + "  · 模型: " + $Res.Model))
}

function Show-AIATFooterStatusBar {
    param($Ctx, $AppState)
    $win = 1000000
    if ($AppState -and $AppState.ContextWindow -gt 0) { $win = [int64]$AppState.ContextWindow }
    $est = Estimate-AIATContextTokens $Ctx
    if ($Ctx.LastCtxTok -gt $est) { $est = $Ctx.LastCtxTok }
    $pct = '{0:0.0}' -f ($est * 100.0 / $win)
    $cum = Format-AIATMToken ([int64]($Ctx.TotalPrompt + $Ctx.TotalOut))
    $hit = if ($Ctx.TotalPrompt -gt 0) { ('{0:0.0}%' -f ($Ctx.TotalHit * 100.0 / $Ctx.TotalPrompt)) } else { '—' }
    $modeCol = if ($AppState.PermMode -eq 'auto') { 'Green' } elseif ($AppState.PermMode -eq 'manual') { 'Yellow' } else { 'Blue' }
    Write-Line ((C " [$($AppState.PermMode)]" $modeCol) + (C "  $(Format-TruncateWidth $AppState.Model 28)" 'Cyan') + (C " · effort=$($AppState.Effort)" 'Magenta') + (C " · ctx $pct% · 累计 $cum · 缓存 $hit" 'Gray'))
}
