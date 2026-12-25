# ============================================================================
# AIAT PowerShell CLI — 上下文管理、前缀缓存友好拼接与压缩归档（本地存储）
# ============================================================================

function New-AIATContext {
    param(
        [string]$SessionId = '',
        [string]$SystemPrompt = '你是一个运行在 Windows PowerShell 中的专业 AI 编程与编程助手。回答直接、准确、简洁，需要操作文件或命令时优先使用工具。',
        [int64]$BudgetTokens = 0,
        [int]$KeepTurns = 4,
        [string]$StorageDir = '',
        [bool]$SaveSession = $true,
        [bool]$SaveWireLog = $true
    )
    $root = $StorageDir
    if (-not $root) { $root = Join-Path $script:RepoRoot '.aiat' }
    $dir = Join-Path $root 'sessions'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not $SessionId) { $SessionId = (Get-Date -Format 'yyyyMMdd_HHmmss') }
    $ctx = @{
        Id            = $SessionId
        Dir           = $dir
        StorageRoot   = $root
        SummaryPath   = (Join-Path $dir "$SessionId.json")
        WirePath      = (Join-Path $dir "$SessionId.wire.jsonl")
        LastSummaryPath = (Join-Path $dir "$SessionId.json")
        SystemPrompt  = $SystemPrompt
        BudgetTokens  = $(if ($BudgetTokens -gt 0) { [int64]$BudgetTokens } else { [int64]131072 })
        KeepTurns     = $KeepTurns
        MaxMessages   = 0
        Messages      = New-Object System.Collections.ArrayList
        Summary       = ''
        Compactions   = 0
        Turns         = 0
        TotalCalls    = 0
        TotalPrompt   = [int64]0
        TotalHit      = [int64]0
        TotalOut      = [int64]0
        TotalReasoning= [int64]0
        LastCtxTok    = 0
        LastPromptTok = 0
        LastHitTok    = 0
        SaveSession   = $SaveSession
        SaveWireLog   = $SaveWireLog
    }
    Save-AIATContext $ctx
    return $ctx
}

function Save-AIATContext($Ctx) {
    if (-not $Ctx -or -not $Ctx.SaveSession) { return }
    $state = @{
        id              = $Ctx.Id
        updated_at      = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        system_prompt   = $Ctx.SystemPrompt
        summary         = $Ctx.Summary
        budget_tokens   = $Ctx.BudgetTokens
        keep_turns      = $Ctx.KeepTurns
        compactions     = $Ctx.Compactions
        turns           = $Ctx.Turns
        total_calls     = $Ctx.TotalCalls
        total_prompt_tokens = $Ctx.TotalPrompt
        total_cache_hit_tokens = $Ctx.TotalHit
        total_out_tokens = $Ctx.TotalOut
        total_reasoning_tokens = $Ctx.TotalReasoning
        last_ctx_tokens = $Ctx.LastCtxTok
        messages        = $Ctx.Messages
    }
    $json = Get-JsonStr $state 50
    $tmp = "$($Ctx.SummaryPath).tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force $tmp $Ctx.SummaryPath
}

function Add-AIATWireLog($Ctx, $Obj) {
    if (-not $Ctx -or -not $Ctx.SaveWireLog) { return }
    try {
        [System.IO.File]::AppendAllText($Ctx.WirePath, ((Get-JsonStr $Obj 40) + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Get-AIATMessages($Ctx) {
    $list = New-Object System.Collections.ArrayList
    $sys = $Ctx.SystemPrompt
    [void]$list.Add(@{ role = 'system'; content = $sys })
    if ($Ctx.Summary -and $Ctx.Summary.Trim()) {
        [void]$list.Add(@{ role = 'system'; content = ("【早期对话压缩摘要（供延续上下文参考）】`n" + $Ctx.Summary) })
    }
    foreach ($m in $Ctx.Messages) { [void]$list.Add($m) }
    return ,$list.ToArray()
}

function Get-EstTokens([string]$Text) {
    if (-not $Text) { return 0 }
    $cjk = 0; $other = 0
    foreach ($ch in $Text.ToCharArray()) {
        if ([int]$ch -gt 255) { $cjk++ } else { $other++ }
    }
    return [int][Math]::Ceiling($cjk * 0.85 + $other * 0.26)
}

function Estimate-AIATContextTokens($Ctx) {
    $t = 0
    $msgs = Get-AIATMessages $Ctx
    foreach ($m in $msgs) {
        $s = ''
        if ($m -is [hashtable]) {
            if ($m['content']) { $s += [string]$m['content'] }
            if ($m['tool_calls']) { $s += (Get-JsonStr $m['tool_calls'] 10) }
        } else {
            if ($m.content) { $s += [string]$m.content }
        }
        $t += (Get-EstTokens $s) + 4
    }
    return $t
}

function Group-AIATMessagesByUserTurn($Messages) {
    $groups = New-Object System.Collections.ArrayList
    $cur = New-Object System.Collections.ArrayList
    foreach ($m in $Messages) {
        $role = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
        if ($role -eq 'user' -and $cur.Count -gt 0) {
            [void]$groups.Add($cur)
            $cur = New-Object System.Collections.ArrayList
        }
        [void]$cur.Add($m)
    }
    if ($cur.Count -gt 0) { [void]$groups.Add($cur) }
    return ,$groups.ToArray()
}

function Invoke-AIATCompaction {
    param(
        $Ctx,
        [string]$Reason = 'auto',
        [string]$ExtraInstruction = '',
        $SummarizerFn = $null,
        [int]$KeepTurnsOverride = 0
    )
    $groups = Group-AIATMessagesByUserTurn $Ctx.Messages
    $effKeep = if ($KeepTurnsOverride -gt 0) { $KeepTurnsOverride } else { [Math]::Max(1, $Ctx.KeepTurns) }
    if ($groups.Count -le $effKeep) {
        # 单轮超长工具循环兜底：保留最近最多 10 条且从 user 消息起始，折叠更早部分
        $totalM = $Ctx.Messages.Count
        if ($totalM -le 8) { return @{ ok = $false; message = '当前可折叠的对话组不足，无需压缩' } }
        $startIdx = [Math]::Max(0, $totalM - 10)
        while ($startIdx -gt 0 -and $startIdx -lt $totalM -and $Ctx.Messages[$startIdx]['role'] -ne 'user') { $startIdx++ }
        if ($startIdx -le 0 -or $startIdx -ge $totalM - 1) {
            $startIdx = 0
            while ($startIdx -lt $totalM -and $Ctx.Messages[$startIdx]['role'] -ne 'user') { $startIdx++ }
            if ($startIdx -le 0) { return @{ ok = $false; message = '当前无可安全折叠的历史段' } }
        }
        $headMsgs = @($Ctx.Messages[0..($startIdx - 1)])
        $tailMsgs = @($Ctx.Messages[$startIdx..($totalM - 1)])
        $newSummary = if ($SummarizerFn) { try { & $SummarizerFn $headMsgs } catch { '' } } else { '' }
        if (-not $newSummary) { $newSummary = "已折叠早前 " + $headMsgs.Count + " 条工具/对话记录（保留最近上下文原文）。" }
        $mergedSum = if ($Ctx.Summary) { $Ctx.Summary + "`n`n" + $newSummary } else { $newSummary }
        $Ctx.Summary = $mergedSum
        $Ctx.Messages = New-Object System.Collections.ArrayList
        foreach ($tm in $tailMsgs) { [void]$Ctx.Messages.Add($tm) }
        $Ctx.Compactions = [int]$Ctx.Compactions + 1
        Save-AIATContext $Ctx
        Write-Line (C ("  ↻ 单轮长任务上下文保护：折叠早前 $($headMsgs.Count) 条记录，保留最近 $($tailMsgs.Count) 条原文继续执行") 'Magenta')
        return @{ ok = $true; folded = 1; before = 0; after = 0 }
    }
    $keepN = if ($KeepTurnsOverride -gt 0) { $KeepTurnsOverride } else { [Math]::Max(1, $Ctx.KeepTurns) }
    $foldCount = $groups.Count - $keepN
    $foldMsgs = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $foldCount; $i++) {
        foreach ($m in $groups[$i]) { [void]$foldMsgs.Add($m) }
    }
    $beforeEst = Estimate-AIATContextTokens $Ctx

    $digestSb = New-Object System.Text.StringBuilder
    if ($Ctx.Summary) { [void]$digestSb.AppendLine("此前摘要:`n$($Ctx.Summary)`n") }
    foreach ($m in $foldMsgs) {
        $r = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
        $c = if ($m -is [hashtable]) { [string]$m['content'] } else { [string]$m.content }
        if ($r -eq 'tool') { $c = '[工具结果] ' + (Format-TruncateWidth ($c -as [string]) 400) }
        $cl = Format-TruncateWidth ($c -as [string]) 1200
        [void]$digestSb.AppendLine("$r : $cl")
    }
    $srcText = $digestSb.ToString()
    if ($srcText.Length -gt 28000) { $srcText = $srcText.Substring(0, 28000) }

    $newSummary = ''
    if ($SummarizerFn) {
        try {
            $prompt = "请将以下 AI 助手对话历史压缩成高密度中文摘要（保留关键决策、数值、代码修改、文件路径、未完成事项与约束）。"
            if ($ExtraInstruction) { $prompt += "`n用户附加压缩要求: $ExtraInstruction" }
            $prompt += "`n`n对话原文:`n$srcText"
            $newSummary = [string](& $SummarizerFn $prompt)
        } catch { $newSummary = '' }
    }
    if (-not $newSummary -or -not $newSummary.Trim()) {
        $newSummary = (Format-TruncateWidth ($srcText -replace '\s+', ' ') 1800)
    }

    $keepList = New-Object System.Collections.ArrayList
    for ($i = $foldCount; $i -lt $groups.Count; $i++) {
        foreach ($m in $groups[$i]) { [void]$keepList.Add($m) }
    }
    $Ctx.Messages = $keepList
    $Ctx.Summary = $newSummary.Trim()
    $Ctx.Compactions = [int]$Ctx.Compactions + 1
    $Ctx.LastCtxTok = Estimate-AIATContextTokens $Ctx
    $Ctx.LastSummaryPath = Join-Path $Ctx.Dir ("$($Ctx.Id)_summary_$($Ctx.Compactions).json")
    Save-AIATContext $Ctx

    Add-AIATWireLog $Ctx @{
        event = 'compact'; ts = (Get-Date -Format 'o'); reason = $Reason
        folded_groups = $foldCount; kept_groups = $keepN
        tokens_before = $beforeEst; tokens_after = $Ctx.LastCtxTok
    }

    $lines = @(
        ("模式           : " + $Reason + "    折叠组数: " + $foldCount + " → 保留最近 " + $keepN + " 组"),
        ("估算 token     : " + $beforeEst + " → " + $Ctx.LastCtxTok + "  (下降 " + $(if ($beforeEst -gt 0) { [Math]::Round((1.0 - $Ctx.LastCtxTok / $beforeEst) * 100, 0) } else { 0 }) + "%)"),
        ("摘要存档       : " + $Ctx.LastSummaryPath)
    )
    Draw-Box -Title ' ⇢ 上下文压缩完成 ' -Lines $lines -BorderColor 'Magenta'
    return @{ ok = $true; before = $beforeEst; after = $Ctx.LastCtxTok }
}
