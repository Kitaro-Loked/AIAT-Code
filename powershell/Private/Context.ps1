# ============================================================================
# AIAT PowerShell CLI — 上下文管理、DSH 风格主动压缩与 KV 前缀缓存保留（本地存储）
# 参考 DSH dsh-compaction-basic / dsh-compaction-tool-result-pruner 的核心思想：
#  1. 主动触发（默认占用 50% 窗口即压缩），远离窗口上限，不等写满；
#  2. 先运行无模型的工具结果中段裁剪（head/middle/tail），裁剪后低于阈值则无需摘要；
#  3. 摘要请求复用会话自身的 system prompt、工具 schema 与真实对话前缀，
#     仅在末尾追加摘要指令 user 消息，使摘要调用命中 Provider KV 缓存；
#  4. 压缩产物作为紧邻 system 的固定 checkpoint user 消息落位（不新增 system 块、
#     不改 system prompt 与工具顺序、保留尾部消息逐字不变），最大化压缩后的命中率。
# ============================================================================

function New-AIATContext {
    param(
        [string]$SessionId = '',
        [string]$SystemPrompt = '你是一个运行在 Windows PowerShell 中的专业 AI 编程助手。回答直接、准确、简洁，需要操作文件或命令时优先使用工具。',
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
        PruneSaves    = 0
        LastCompactInfo = $null
        Turns         = 0
        TotalCalls    = 0
        TotalPrompt   = [int64]0
        TotalHit      = [int64]0
        TotalOut      = [int64]0
        TotalReasoning= [int64]0
        LastCtxTok    = 0
        LastRealPromptTok = 0
        LastEstAtCall = 0
        LastCompactAfterTok = 0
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
        prune_saves     = $(if ($Ctx.PruneSaves) { $Ctx.PruneSaves } else { 0 })
        last_compact_info = $Ctx.LastCompactInfo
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

# Checkpoint 固定包装文本（与 DSH CHECKPOINT_PREAMBLE 同思路：声明为既有背景，无需复述或确认）
$script:AIATCheckpointPreamble = @(
    '以下为本会话早段上下文的自动压缩检查点。请将其视为已确立的背景事实，直接在此基础上继续当前任务，不要复述本检查点，也不要向用户提及它。'
) -join "`n"

function Format-AIATCheckpointText([string]$SummaryBody) {
    return ($script:AIATCheckpointPreamble + "`n`n<compacted-summary>`n" + $SummaryBody.Trim() + "`n</compacted-summary>")
}

# 对外统一消息列表：恒定 [system, (checkpoint user)?, ...verbatim tail]。
# 绝不插入额外 system 块，保证 system prompt 字节不变且 checkpoint 位置固定在索引 1。
function Get-AIATMessages($Ctx) {
    $list = New-Object System.Collections.ArrayList
    [void]$list.Add(@{ role = 'system'; content = [string]$Ctx.SystemPrompt })
    if ($Ctx.Summary -and $Ctx.Summary.Trim()) {
        [void]$list.Add(@{ role = 'user'; content = (Format-AIATCheckpointText ([string]$Ctx.Summary)) })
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

function Get-AIATMessageTokens($M) {
    $s = ''
    $tc = $null
    if ($M -is [hashtable]) {
        if ($M['content']) { $s += (ConvertTo-AIATTextContent $M['content']) }
        if ($M['tool_calls']) { $tc = $M['tool_calls'] }
    } else {
        if ($M.PSObject.Properties['content'] -and $M.content) { $s += (ConvertTo-AIATTextContent $M.content) }
        if ($M.PSObject.Properties['tool_calls'] -and $M.tool_calls) { $tc = $M.tool_calls }
    }
    if ($tc) { $s += (Get-JsonStr $tc 10) }
    return ([int](Get-EstTokens $s) + 6)
}

# 用上一次真实 API 返回的 prompt_tokens 校准本地字符估算（消除中文 tokenizer 估算偏差导致的误触发）
function Get-AIATCalibratedContextTokens($Ctx) {
    $raw = [int64](Estimate-AIATContextTokens $Ctx)
    if ($Ctx.LastRealPromptTok -gt 0 -and $Ctx.LastEstAtCall -gt 0) {
        $scaled = [int64][Math]::Round([double]$raw * ([double]$Ctx.LastRealPromptTok / [double]$Ctx.LastEstAtCall))
        if ($scaled -gt 0) { return $scaled }
    }
    return $raw
}

function Estimate-AIATContextTokens($Ctx) {
    $t = 0
    $msgs = Get-AIATMessages $Ctx
    foreach ($m in $msgs) { $t += (Get-AIATMessageTokens $m) }
    return $t
}

function Test-AIATToolBoundaryBefore($Messages, [int]$Idx) {
    # 在 Idx 之前切分是否安全：若前一条是带 tool_calls 的 assistant，或当前条是 tool 结果，则属于同一工具对，不可切
    if ($Idx -le 0 -or $Idx -ge $Messages.Count) { return $false }
    $prev = $Messages[$Idx - 1]
    $cur = $Messages[$Idx]
    $pRole = if ($prev -is [hashtable]) { [string]$prev['role'] } else { [string]$prev.role }
    $cRole = if ($cur -is [hashtable]) { [string]$cur['role'] } else { [string]$cur.role }
    $pHasTc = if ($prev -is [hashtable]) { [bool]$prev['tool_calls'] } else { [bool]($prev.PSObject.Properties['tool_calls'] -and $prev.tool_calls) }
    if ($cRole -eq 'tool') { return $false }
    if ($pRole -eq 'assistant' -and $pHasTc) { return $false }
    return $true
}

# 按完整 user 轮次分组（assistant tool_calls 与其 tool 结果永不拆开）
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

# 裁剪超长文本中段（按 Unicode 码点，不切坏代理对）：保留 head/tail 并插入标记
function Invoke-AIATPruneTextMiddle([string]$Text, [int]$ThresholdChars = 8192, [int]$HeadChars = 4096, [int]$TailChars = 1024) {
    if ([string]::IsNullOrEmpty($Text)) { return @{ text = $Text; pruned = $false; removed = 0 } }
    $pts = [System.Globalization.StringInfo]::GetTextElementEnumerator($Text)
    $arr = New-Object System.Collections.ArrayList
    while ($pts.MoveNext()) { [void]$arr.Add([string]$pts.GetTextElement()) }
    $n = $arr.Count
    if ($n -le $ThresholdChars) { return @{ text = $Text; pruned = $false; removed = 0 } }
    if ($HeadChars + $TailChars + 40 -gt $ThresholdChars) { $HeadChars = [int](($ThresholdChars - 64) * 0.75); $TailChars = [int](($ThresholdChars - 64) * 0.25) }
    $marker = "`n`n[... tool result middle pruned ($($n - $HeadChars - $TailChars) chars omitted) ...]`n`n"
    $headPart = ($arr[0..([Math]::Max(0, $HeadChars - 1))] -join '')
    $tailPart = if ($TailChars -gt 0 -and $n -gt $TailChars) { ($arr[($n - $TailChars)..($n - 1)] -join '') } else { '' }
    return @{ text = ($headPart + $marker + $tailPart); pruned = $true; removed = ($n - ($headPart.Length + $marker.Length + $tailPart.Length)) }
}

# 无模型工具结果裁剪（DSH ToolResultPruner 的模型无关确定性裁剪）
# protectTailTokens 内的最近尾部保持逐字不动；protectedFoldIdx 为即将交给摘要器原文回放的区间时也跳过，避免改动前缀
function Invoke-AIATPruneToolResults {
    param(
        $Ctx,
        [int64]$ProtectTailTokens = 0,
        [int]$ProtectStartIdx = -1,
        [int]$ProtectEndIdx = -1,
        [int]$ThresholdChars = 8192,
        [int]$HeadChars = 4096,
        [int]$TailChars = 1024
    )
    $msgs = $Ctx.Messages
    $protectFromIdx = $msgs.Count
    if ($ProtectTailTokens -gt 0) {
        $acc = [int64]0
        for ($i = $msgs.Count - 1; $i -ge 0; $i--) {
            $acc += (Get-AIATMessageTokens $msgs[$i])
            $protectFromIdx = $i
            if ($acc -ge $ProtectTailTokens) { break }
        }
    }
    $savedChars = 0
    $prunedCount = 0
    for ($i = 0; $i -lt $msgs.Count; $i++) {
        if ($i -ge $protectFromIdx -and $ProtectTailTokens -gt 0) { continue }
        if ($ProtectStartIdx -ge 0 -and $i -ge $ProtectStartIdx -and $i -le $ProtectEndIdx) { continue }
        $m = $msgs[$i]
        $role = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
        if ($role -ne 'tool') { continue }
        $content = if ($m -is [hashtable]) { [string]$m['content'] } else { [string]$m.content }
        $pr = Invoke-AIATPruneTextMiddle $content $ThresholdChars $HeadChars $TailChars
        if ($pr.pruned) {
            $clone = @{}
            if ($m -is [hashtable]) { foreach ($k in $m.Keys) { $clone[$k] = $m[$k] } }
            else { foreach ($p in $m.PSObject.Properties) { $clone[$p.Name] = $p.Value } }
            $clone['content'] = $pr.text
            $msgs[$i] = $clone
            $savedChars += [Math]::Max(0, ($content.Length - $pr.text.Length))
            $prunedCount++
        }
    }
    if ($prunedCount -gt 0) { $Ctx.PruneSaves = [int]$Ctx.PruneSaves + $prunedCount }
    return @{ pruned_count = $prunedCount; saved_chars = $savedChars }
}

# DSH 风格摘要指令：作为最后一条 user 消息追加在完整会话前缀之后，复用 KV cache
function Get-AIATCompactionInstruction([string]$ExtraInstruction = '') {
    $tagOpen = '<compacted-summary>'
    $tagClose = '</compacted-summary>'
    $lines = @(
        '你正在执行一次 CONTEXT CHECKPOINT COMPACTION（上下文检查点压缩）。请为即将接手任务的另一个 LLM 撰写一份高信息密度的交接摘要。',
        '',
        '要求：',
        '- 涵盖：当前进度与已做出的关键决策；硬约束、用户偏好与安全红线；关键参数、精确数值、文件路径、代码改动与接口名称；尚未完成的事项与明确的下一步。',
        '- 对不准确的工具输出误读要纠正为已验证的事实；保留继续工作所必需的具体数据与引用。',
        '- 简洁、结构化，直接面向下一位接手者无缝继续工作。',
        '- 若上文已包含 ' + $tagOpen + ' 块（历史检查点），请提炼其中仍然为真的核心事实并与后续新进展融合为一份统一的新摘要，不要机械照搬或重复堆砌。',
        '- 只输出检查点摘要正文（纯文本 Markdown，不要外层代码围栏，不要复述包装标签）；不要调用任何工具。'
    )
    $txt = $lines -join "`n"
    if ($ExtraInstruction -and $ExtraInstruction.Trim()) { $txt += "`n`n本次压缩的附加要求：`n" + $ExtraInstruction.Trim() }
    return $txt
}

# 压缩区间选择（DSH selectCompactableRange 思路）：
# 从尾部往前累计 token 达到 retainTokens 的保留尾窗，再对齐到工具对安全边界；返回 Messages 中的 [startIdx, endIdxExclusive)。
function Select-AIATCompactRange {
    param(
        $Messages,
        [int64]$RetainTokens,
        [int]$KeepTurnsFloor = 2
    )
    $n = $Messages.Count
    if ($n -le 2) { return $null }
    $keepFrom = $n
    if ($RetainTokens -gt 0) {
        $acc = [int64]0
        for ($i = $n - 1; $i -ge 0; $i--) {
            $acc += (Get-AIATMessageTokens $Messages[$i])
            $keepFrom = $i
            if ($acc -ge $RetainTokens) { break }
        }
    } else {
        $keepFrom = [Math]::Max(0, $n - 8)
    }
    # 安全对齐：回退直到切分点不拆散 assistant(tool_calls)/tool 配对
    while ($keepFrom -gt 0 -and -not (Test-AIATToolBoundaryBefore $Messages $keepFrom)) { $keepFrom-- }
    if ($keepFrom -le 0) { return $null }

    # 保证至少保留 KeepTurnsFloor 个完整 user 轮组（但绝不为凑组数把 retainTokens 又撑破一倍）
    if ($KeepTurnsFloor -gt 0) {
        $tailGroups = @(Group-AIATMessagesByUserTurn (@($Messages[$keepFrom..($n - 1)])))
        $needGroups = [Math]::Min($KeepTurnsFloor, $n)
        if ($tailGroups.Count -lt $needGroups) {
            $fallbackStart = $n
            for ($i = $n - 1; $i -ge 0; $i--) {
                $role = if ($Messages[$i] -is [hashtable]) { [string]$Messages[$i]['role'] } else { [string]$Messages[$i].role }
                if ($role -eq 'user') { $fallbackStart = $i }
            }
            $ugAll = @(Group-AIATMessagesByUserTurn $Messages)
            if ($ugAll.Count -gt $needGroups) {
                $foldG = $ugAll.Count - $needGroups
                $lastFoldGroup = $ugAll[$foldG - 1]
                $lastObj = $lastFoldGroup[$lastFoldGroup.Count - 1]
                # 找 lastFoldGroup 的结束位置
                for ($i = 0; $i -lt $n; $i++) {
                    if ([object]::ReferenceEquals($Messages[$i], $lastObj)) { $keepFrom = $i + 1; break }
                }
                while ($keepFrom -gt 0 -and -not (Test-AIATToolBoundaryBefore $Messages $keepFrom)) { $keepFrom-- }
            }
        }
    }
    if ($keepFrom -le 0 -or $keepFrom -ge $n) { return $null }
    return @{ start = 0; end = $keepFrom }
}

# 统一自动压力压缩入口（user-turn 边界与 tool-loop step 边界共用）：
# 先无模型裁剪早期工具输出 → 若仍超阈值则用带 KV 缓存复用的回放式摘要器压缩到目标保留比例
function Invoke-AIATAutoCompactCheck {
    param(
        $AppState,
        [string]$Reason = 'auto',
        [bool]$Force = $false,
        [int64]$CustomThresholdTokens = 0
    )
    $Ctx = $AppState.Context
    if (-not $Ctx) { return $false }
    if (-not $Force -and $AppState.AutoCompact -eq $false) { return $false }

    $win = [int64]$AppState.ContextWindow
    if ($win -le 0) { $win = [int64]$Ctx.BudgetTokens }
    if ($win -le 0) { $win = 128000 }
    $bud = [int64]$Ctx.BudgetTokens
    $capWin = if ($bud -gt 0 -and $bud -lt $win) { $bud } else { $win }
    $outRes = [int64]$AppState.MaxOutputTokens
    if ($outRes -gt 0 -and $outRes -gt [int64]($capWin * 0.4)) { $outRes = [int64]($capWin * 0.2) }
    $msgBudget = [int64][Math]::Max(1024, $capWin - $outRes)

    $ratio = if ($AppState.CompactAtRatio -gt 0) { [double]$AppState.CompactAtRatio } else { 0.5 }
    $threshold = [int64]([Math]::Floor([double]$msgBudget * $ratio))
    if ($threshold -le 0) { $threshold = [int64][Math]::Floor([double]$msgBudget * 0.5) }
    if ($CustomThresholdTokens -gt 0) { $threshold = $CustomThresholdTokens }

    $retainRatio = if ($AppState.CompactRetainRatio -gt 0) { [double]$AppState.CompactRetainRatio } else { 0.16 }
    $retainTokens = [int64][Math]::Floor([double]$msgBudget * $retainRatio)

    $curTok = Get-AIATCalibratedContextTokens $Ctx
    # 折叠后 checkpoint 也占 token；要求当前实际消息体 > 阈值或略低于阈值但可安全下沉到远低于阈值的 retainTokens
    $shouldRun = $curTok -ge $threshold
    if ($shouldRun -and -not $Force -and $Ctx.LastCompactAfterTok -gt 0) {
        # 防抖滞回（DSH 触发阈值 vs 保留比例的自然滞回）：压缩后至少增长阈值一半的新内容才允许再次触发，避免连续两轮反复压
        $minGrowth = [int64]($threshold * 0.35)
        if (($curTok - [int64]$Ctx.LastCompactAfterTok) -lt $minGrowth) { $shouldRun = $false }
    }
    if (-not $shouldRun -and $Force) {
        # 手动触发但体量很小：仅当有明显可折叠部分时执行
        if ($curTok -le $retainTokens * 1.2) { return $false }
        $shouldRun = $true
    }
    if (-not $shouldRun) { return $false }

    # 步骤 1：先对【保留尾窗之外】的旧工具结果做确定性中段裁剪（不动保留尾窗，不动 checkpoint）
    $pruneRes = Invoke-AIATPruneToolResults -Ctx $Ctx -ProtectTailTokens $retainTokens -ThresholdChars 8192 -HeadChars 4096 -TailChars 1024
    $afterPruneTok = Get-AIATCalibratedContextTokens $Ctx
    if ($pruneRes.pruned_count -gt 0) {
        Add-AIATWireLog $Ctx @{ event = 'prune'; ts = (Get-Date -Format 'o'); reason = $Reason; pruned_tool_results = $pruneRes.pruned_count; tokens_before = $curTok; tokens_after = $afterPruneTok }
    }
    if (-not $Force -and $afterPruneTok -lt [int64]($threshold * 0.85)) {
        if ($pruneRes.pruned_count -gt 0) {
            Write-Line (C ("  ⇢ 工具结果自动精简：裁剪 $($pruneRes.pruned_count) 条历史工具输出的冗余中段，上下文 $curTok → $afterPruneTok tok（无需摘要模型，前缀结构不变）") 'Magenta')
        }
        Save-AIATContext $Ctx
        return $true
    }

    # 步骤 2：选择按 token 保留的尾窗区间（而不是按固定轮数折叠到没多少或只折一点点）
    $rng = Select-AIATCompactRange -Messages $Ctx.Messages -RetainTokens $retainTokens -KeepTurnsFloor 2
    if (-not $rng) {
        # 单轮长工具循环：按安全边界从后往前保留最近约 retainTokens 或最近 8 条
        $target = [Math]::Min(12, [Math]::Max(4, [int][Math]::Floor($Ctx.Messages.Count / 2)))
        $cut = $Ctx.Messages.Count - $target
        while ($cut -gt 0 -and -not (Test-AIATToolBoundaryBefore $Ctx.Messages $cut)) { $cut-- }
        if ($cut -le 0) { return $false }
        $rng = @{ start = 0; end = $cut }
    }

    $keepCount = $Ctx.Messages.Count - $rng.end
    if ($keepCount -le 0) { return $false }
    $foldCount = $rng.end - $rng.start
    if ($foldCount -le 0) { return $false }

    # 构造与主对话 100% 相同的前缀：system + checkpoint user(若有) + 当前 Messages（完整原样回放，不截断字符）
    $replayMsgs = Get-AIATMessages $Ctx
    # 工具调用工具 schema 也保持一致（主对话用什么工具列表，摘要请求就用同一列表，最大化 provider 前缀命中）
    $toolsForSum = $null
    if ($AppState.ToolsEnabled) {
        $toolsForSum = @(Get-AIATBuiltinTools -Mode $AppState.PermMode)
    }
    # 若折叠区间之后、保留区间之前的旧检查点不在 Messages 中（在 replayMsgs[1]），它已在 replayMsgs 内；把待折叠的 fold 部分作为前缀主体交给摘要器：
    # DSH 做法：input.messages = [system] + shadowed span 消息。为使前缀最大化命中，取 system + checkpoint(若有) + 完整当前 Messages（含尾窗，便于模型判断哪些事实仍然新鲜），末尾追加摘要指令。
    $instrMsg = @{ role = 'user'; content = (Get-AIATCompactionInstruction '') }
    $sumMsgs = @($replayMsgs) + @($instrMsg)

    # 摘要输出预算：与保留尾窗同级或上限 8192，防止摘要本身过长撑爆压缩后体积
    $sumMaxTokens = [int][Math]::Min(8192, [Math]::Max(1200, [int64]($msgBudget * 0.06)))
    if ($sumMaxTokens -gt [int]$AppState.MaxOutputTokens -and $AppState.MaxOutputTokens -gt 0) { $sumMaxTokens = [int]$AppState.MaxOutputTokens }

    $quietR = $null
    $newSummary = ''
    $sumHitPct = 0.0
    $sumPrompt = 0; $sumHit = 0; $sumOut = 0
    try {
        # 与主会话相同 effort（注意：切换 reasoning_effort 会导致 DeepSeek 缓存命名空间变化而 miss），相同 tools，相同前缀 → 命中 KV cache
        $res = Invoke-AIATStream -AppState $AppState -Messages $sumMsgs -Tools $toolsForSum -Effort $AppState.Effort -MaxTokens $sumMaxTokens -Renderer $null
        $newSummary = [string]$res.Content
        $sumPrompt = [int]$res.PromptTokens
        $sumHit = [int]$res.CacheHit
        $sumOut = [int]$res.OutTokens
        if ($sumPrompt -gt 0) { $sumHitPct = [Math]::Round($sumHit * 100.0 / $sumPrompt, 1) }
        if ($res.ToolCalls -and $res.ToolCalls.Count -gt 0) { $newSummary = '' }
    } catch {
        $newSummary = ''
    }

    if (-not $newSummary -or -not $newSummary.Trim() -or ($newSummary.Length -gt 30000)) {
        # 无模型兜底：确定性提取关键 user 诉求与工具摘要（保证永不失败、信息可回溯）
        $sb = New-Object System.Text.StringBuilder
        if ($Ctx.Summary) { [void]$sb.AppendLine('早期背景要点：'); [void]$sb.AppendLine($Ctx.Summary); [void]$sb.AppendLine('') }
        [void]$sb.AppendLine("本检查点覆盖了此前 $foldCount 条对话/工具记录，保留最近 $keepCount 条原文。以下是被折叠段的关键脉络（确定性提取）：")
        $shown = 0
        for ($i = 0; $i -lt $Ctx.Messages.Count -and $i -lt $rng.end; $i++) {
            $m = $Ctx.Messages[$i]
            $r = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
            $c = if ($m -is [hashtable]) { [string](ConvertTo-AIATTextContent $m['content']) } else { [string](ConvertTo-AIATTextContent $m.content) }
            if ($r -eq 'user' -and $c.Trim()) {
                [void]$sb.AppendLine('- [用户] ' + $c.Trim().Substring(0, [Math]::Min(500, $c.Trim().Length)))
                $shown++
            } elseif ($r -eq 'assistant' -and $c.Trim() -and $shown -lt 80) {
                [void]$sb.AppendLine('- [结论/进展] ' + $c.Trim().Substring(0, [Math]::Min(400, $c.Trim().Length)))
            }
        }
        $newSummary = $sb.ToString().Trim()
    }

    # 若折叠后反而更大（极端极小对话），放弃替换，避免膨胀
    $foldedTokEst = (Get-EstTokens $newSummary) + 120
    $shadowedTok = 0
    for ($i = 0; $i -lt $rng.end; $i++) { $shadowedTok += (Get-AIATMessageTokens $Ctx.Messages[$i]) }
    if ($shadowedTok -gt 0 -and $foldedTokEst -ge $shadowedTok -and $afterPruneTok -lt $threshold) {
        Save-AIATContext $Ctx
        return $false
    }

    $newList = New-Object System.Collections.ArrayList
    for ($i = $rng.end; $i -lt $Ctx.Messages.Count; $i++) { [void]$newList.Add($Ctx.Messages[$i]) }

    # 压缩后前缀预热（Compact Prewarm）：让新 checkpoint 前缀先落进 provider KV cache，
    # 使得下一轮真实主对话第一次请求就能命中新前缀缓存（避免压缩后首轮 0% 冷启动）。
    $warmHit = 0; $warmPrompt = 0
    if ($newSummary -and $AppState -and $AppState.PrewarmAfterCompact -ne $false) {
        try {
            $tmpList = New-Object System.Collections.ArrayList
            [void]$tmpList.Add(@{ role = 'system'; content = [string]$Ctx.SystemPrompt })
            [void]$tmpList.Add(@{ role = 'user'; content = (Format-AIATCheckpointText $newSummary) })
            foreach ($m in $newList) { [void]$tmpList.Add($m) }
            $warmMsgs = $tmpList.ToArray() + @(@{ role = 'user'; content = '（系统提示：上述检查点已生效，请仅回复 OK，无需展开。）' })
            $wRes = Invoke-AIATStream -AppState $AppState -Messages $warmMsgs -Tools $toolsForSum -Effort $AppState.Effort -MaxTokens 16 -Renderer $null
            $warmPrompt = [int]$wRes.PromptTokens; $warmHit = [int]$wRes.CacheHit
        } catch { }
    }

    $Ctx.Summary = $newSummary.Trim()
    $Ctx.Messages = $newList
    $Ctx.Compactions = [int]$Ctx.Compactions + 1
    $Ctx.LastCtxTok = Estimate-AIATContextTokens $Ctx
    $Ctx.LastCompactAfterTok = $Ctx.LastCtxTok
    $Ctx.LastEstAtCall = $Ctx.LastCtxTok

    $afterPct = [Math]::Round(($Ctx.LastCtxTok * 100.0 / $capWin), 1)
    $beforePct = [Math]::Round(($curTok * 100.0 / $capWin), 1)
    $info = @{
        reason = $Reason; before_tokens = $curTok; after_tokens = $Ctx.LastCtxTok
        before_pct = $beforePct; after_pct = $afterPct; threshold_tokens = $threshold
        retain_tokens_target = $retainTokens; folded_msgs = $foldCount; kept_msgs = $keepCount
        summary_prompt_tokens = $sumPrompt; summary_cache_hit_tokens = $sumHit; summary_cache_hit_pct = $sumHitPct
        prune_only = $false; ts = (Get-Date -Format 'o')
    }
    $Ctx.LastCompactInfo = $info
    Add-AIATWireLog $Ctx @{ event = 'compact'; ts = $info.ts; reason = $Reason; folded_msgs = $foldCount; kept_msgs = $keepCount; tokens_before = $curTok; tokens_after = $Ctx.LastCtxTok; sum_cache_hit_pct = $sumHitPct; prewarm_hit_pct = $(if ($warmPrompt -gt 0) { [Math]::Round($warmHit * 100.0 / $warmPrompt, 1) } else { 0 }) }
    Save-AIATContext $Ctx

    Draw-Box -Title ' ⇢ DSH 风格主动压缩完成（保留缓存友好结构） ' -Lines @(
        ("触发原因       : " + $Reason + "   阈值 " + $threshold + " tok（窗口预算的 " + [int]($ratio * 100) + "%，提前触发不等写满）"),
        ("上下文规模     : " + $curTok + " tok (" + $beforePct + "%) → " + $Ctx.LastCtxTok + " tok (" + $afterPct + "%)"),
        ("折叠 / 保留    : 折叠前段 $foldCount 条 → 原文保留最近 $keepCount 条（不拆散工具调用对）"),
        ("摘要请求缓存   : 命中 $sumHit / $sumPrompt tok (" + $sumHitPct + "%) — 复用会话前缀，摘要调用本身省缓存"),
        ("新前缀预热缓存   : 预热请求命中 $warmHit / $warmPrompt tok — 下一轮主对话直接命中新前缀")
    ) -BorderColor 'Magenta'
    return $true
}

function Invoke-AIATCompaction {
    param(
        $Ctx,
        $AppState = $null,
        [string]$Reason = 'manual',
        [string]$ExtraInstruction = '',
        $SummarizerFn = $null,
        [int]$KeepTurnsOverride = 0
    )
    if (-not $Ctx) { return @{ ok = $false; message = '缺少上下文对象' } }
    if ($Ctx.Messages.Count -le 2 -and -not $Ctx.Summary) { return @{ ok = $false; message = '当前可折叠的对话历史不足，无需压缩' } }

    $groups = @(Group-AIATMessagesByUserTurn $Ctx.Messages)
    $keepGroups = [Math]::Min([Math]::Max(1, $(if ($KeepTurnsOverride -gt 0) { $KeepTurnsOverride } else { 2 })), [Math]::Max(1, $groups.Count - 1))
    if ($groups.Count -le 1) {
        $cut = [Math]::Max(1, $Ctx.Messages.Count - 6)
        while ($cut -gt 0 -and -not (Test-AIATToolBoundaryBefore $Ctx.Messages $cut)) { $cut-- }
        if ($cut -le 0) { return @{ ok = $false; message = '当前无可安全折叠的平衡切点' } }
        $cutIdx = $cut
    } else {
        $firstKeep = $groups[$groups.Count - $keepGroups][0]
        $cutIdx = 0
        for ($i = 0; $i -lt $Ctx.Messages.Count; $i++) { if ([object]::ReferenceEquals($Ctx.Messages[$i], $firstKeep)) { $cutIdx = $i; break } }
        while ($cutIdx -gt 0 -and -not (Test-AIATToolBoundaryBefore $Ctx.Messages $cutIdx)) { $cutIdx-- }
        if ($cutIdx -le 0) { $cutIdx = $firstKeep }
    }
    $keepCount = $Ctx.Messages.Count - $cutIdx
    if ($keepCount -le 0) { return @{ ok = $false; message = '保留尾窗为空，取消压缩' } }

    $beforeEst = Estimate-AIATContextTokens $Ctx
    $replayMsgs = Get-AIATMessages $Ctx
    $sumMsgs = @($replayMsgs) + @(@{ role = 'user'; content = (Get-AIATCompactionInstruction $ExtraInstruction) })

    $newSummary = ''
    $sumPrompt = 0; $sumHit = 0; $sumOut = 0; $sumHitPct = 0.0
    if ($AppState) {
        $toolsForSum = if ($AppState.ToolsEnabled) { @(Get-AIATBuiltinTools -Mode $AppState.PermMode) } else { $null }
        try {
            $res = Invoke-AIATStream -AppState $AppState -Messages $sumMsgs -Tools $toolsForSum -Effort $AppState.Effort -MaxTokens 8192 -Renderer $null
            $newSummary = [string]$res.Content
            $sumPrompt = [int]$res.PromptTokens; $sumHit = [int]$res.CacheHit; $sumOut = [int]$res.OutTokens
            if ($res.ToolCalls -and $res.ToolCalls.Count -gt 0) { $newSummary = '' }
            if ($sumPrompt -gt 0) { $sumHitPct = [Math]::Round($sumHit * 100.0 / $sumPrompt, 1) }
        } catch { $newSummary = '' }
    }
    if (-not $newSummary -or -not $newSummary.Trim()) {
        $sb = New-Object System.Text.StringBuilder
        if ($Ctx.Summary) { [void]$sb.AppendLine('此前检查点背景：'); [void]$sb.AppendLine($Ctx.Summary); [void]$sb.AppendLine('') }
        [void]$sb.AppendLine("手动压缩检查点（覆盖前 $cutIdx 条记录，保留最近 $keepCount 条原文）：")
        $cntU = 0
        for ($i = 0; $i -lt $cutIdx; $i++) {
            $m = $Ctx.Messages[$i]
            $r = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
            $c = if ($m -is [hashtable]) { [string](ConvertTo-AIATTextContent $m['content']) } else { [string](ConvertTo-AIATTextContent $m.content) }
            if ($r -eq 'user' -and $c.Trim()) {
                [void]$sb.AppendLine('- [用户] ' + $c.Trim().Substring(0, [Math]::Min(500, $c.Trim().Length))); $cntU++
            } elseif ($r -eq 'assistant' -and $c.Trim() -and $cntU -lt 80) {
                [void]$sb.AppendLine('- [结论] ' + $c.Trim().Substring(0, [Math]::Min(350, $c.Trim().Length)))
            }
        }
        $newSummary = $sb.ToString().Trim()
    }

    $newList = New-Object System.Collections.ArrayList
    for ($i = $cutIdx; $i -lt $Ctx.Messages.Count; $i++) { [void]$newList.Add($Ctx.Messages[$i]) }
    if ($newSummary -and $AppState -and $AppState.PrewarmAfterCompact -ne $false) {
        try {
            $tmpList = New-Object System.Collections.ArrayList
            [void]$tmpList.Add(@{ role = 'system'; content = [string]$Ctx.SystemPrompt })
            [void]$tmpList.Add(@{ role = 'user'; content = (Format-AIATCheckpointText $newSummary) })
            foreach ($m in $newList) { [void]$tmpList.Add($m) }
            $warmMsgs = $tmpList.ToArray() + @(@{ role = 'user'; content = '（系统提示：上述检查点已生效，请仅回复 OK，无需展开。）' })
            $toolsForSumM = if ($AppState.ToolsEnabled) { @(Get-AIATBuiltinTools -Mode $AppState.PermMode) } else { $null }
            [void](Invoke-AIATStream -AppState $AppState -Messages $warmMsgs -Tools $toolsForSumM -Effort $AppState.Effort -MaxTokens 16 -Renderer $null)
        } catch { }
    }
    $Ctx.Summary = $newSummary.Trim()
    $Ctx.Messages = $newList
    $Ctx.Compactions = [int]$Ctx.Compactions + 1
    $Ctx.LastCtxTok = Estimate-AIATContextTokens $Ctx
    $Ctx.LastCompactAfterTok = $Ctx.LastCtxTok
    $Ctx.LastEstAtCall = $Ctx.LastCtxTok

    $win = 131072
    if ($AppState -and $AppState.ContextWindow -gt 0) { $win = [int64]$AppState.ContextWindow }
    $info = @{
        reason = $Reason; before_tokens = $beforeEst; after_tokens = $Ctx.LastCtxTok
        before_pct = [Math]::Round($beforeEst * 100.0 / $win, 1); after_pct = [Math]::Round($Ctx.LastCtxTok * 100.0 / $win, 1)
        folded_msgs = $cutIdx; kept_msgs = $keepCount
        summary_prompt_tokens = $sumPrompt; summary_cache_hit_tokens = $sumHit; summary_cache_hit_pct = $sumHitPct
        prune_only = $false; ts = (Get-Date -Format 'o')
    }
    $Ctx.LastCompactInfo = $info
    Save-AIATContext $Ctx
    Add-AIATWireLog $Ctx @{ event = 'compact'; ts = $info.ts; reason = $Reason; folded_msgs = $cutIdx; kept_msgs = $keepCount; tokens_before = $beforeEst; tokens_after = $Ctx.LastCtxTok; sum_cache_hit_pct = $sumHitPct }

    Draw-Box -Title ' ⇢ 手动压缩完成（前缀缓存友好） ' -Lines @(
        ("折叠 / 保留   : 折叠前段 $cutIdx 条 → 原文保留最近 $keepCount 条（不拆散工具调用对）"),
        ("上下文估算     : " + $beforeEst + " → " + $Ctx.LastCtxTok + " tok"),
        ("摘要请求缓存   : 命中 $sumHit / $sumPrompt tok (" + $sumHitPct + "%) — 复用 system+工具+会话前缀"),
        ("结构保障       : system prompt 不变，摘要作为固定索引 1 的 checkpoint user 消息落位")
    ) -BorderColor 'Magenta'
    return @{ ok = $true; before = $beforeEst; after = $Ctx.LastCtxTok }
}
