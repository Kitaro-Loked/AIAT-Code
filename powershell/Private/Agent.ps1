# ============================================================================
# AIAT PowerShell CLI — Agent 主循环、工具闭环与斜杠命令系统
# ============================================================================

function Invoke-AIATSummarizerCall {
    param($AppState, $PromptText, [string]$ExtraInstruction = '')
    # 兼容保留旧接口，但改为“回放当前会话完整前缀 + 末尾追加摘要指令”以命中 KV cache
    if (-not $AppState -or -not $AppState.Context) { return '' }
    $ctx = $AppState.Context
    $replayMsgs = Get-AIATMessages $ctx
    $toolsForSum = if ($AppState.ToolsEnabled) { @(Get-AIATBuiltinTools -Mode $AppState.PermMode) } else { $null }
    $instr = if ($PromptText -and -not $ExtraInstruction) { [string]$PromptText } else { Get-AIATCompactionInstruction $ExtraInstruction }
    $msgs = @($replayMsgs) + @(@{ role = 'user'; content = $instr })
    try {
        $Ctx.LastEstAtCall = Estimate-AIATContextTokens $Ctx
        $res = Invoke-AIATStream -AppState $AppState -Messages $msgs -Tools $toolsForSum -Effort $AppState.Effort -MaxTokens 8192 -Renderer $null
        if ($res.PromptTokens -gt 0) { $Ctx.LastRealPromptTok = [int64]$res.PromptTokens }
        if ($res.ToolCalls -and $res.ToolCalls.Count -gt 0) { return '' }
        return [string]$res.Content
    } catch { return '' }
}
function Show-AIATLastThinking {
    param($AppState)
    if (-not $AppState.LastThinking -or -not $AppState.LastThinking.Trim()) {
        Write-Line (C '  本轮还没有思考内容（可能思考等级为 none，或模型未返回 reasoning_content）。' 'Yellow')
        return
    }
    $lines = @("完整思考字符数: " + $AppState.LastThinking.Length, '─' * 50)
    foreach ($l in ($AppState.LastThinking -split "`r?`n")) { $lines += $l }
    Draw-Box -Title ' 上一轮完整思考过程 (Thinking) ' -Lines $lines -BorderColor 'Magenta'
}

function Invoke-AIATSlashCommand {
    param(
        [string]$InputLine,
        $AppState
    )
    $trim = $InputLine.Trim()
    $sp = $trim.IndexOf(' ')
    if ($sp -lt 0) { $cmd = $trim.ToLowerInvariant(); $arg = '' }
    else { $cmd = $trim.Substring(0, $sp).ToLowerInvariant(); $arg = $trim.Substring($sp + 1).Trim() }
    $Ctx = $AppState.Context

    switch ($cmd) {
        { $_ -in '/help', '/?' } {
            Draw-Box -Title ' AIAT 命令速查 (原生 PowerShell · 多协议版) ' -Lines @(
                ('模型 / 接口 / 参数设置:'),
                ('  /settings  (或 /config)       打开交互式设置中心；也支持 /settings port 8300 等快捷参数'),
                ('  /models [关键词|pick 序号]     拉取接口模型列表并选择（自动套用最大上下文与最大输出）'),
                ('  /model [模型名]               切换模型；选择后默认使用模型最大上下文窗口与最大输出 tokens'),
                ('  /profile [new|switch|save|del] 多套接口配置档案管理（各自保存协议/端口/Key/模型）'),
                ('  /effort [none|minimal|low|medium|high|xhigh|max]  查看或切换思考等级'),
                ('  /storage [目录路径]           查看或更改思考流/会话/日志的存储根目录'),
                (''),
                ('上下文 / 指标 / 思考查看:'),
                ('  /context               查看上下文窗口、预算、实时占有率(%)、最大输出与 M Token'),
                ('  /stats                 查看会话累计 M Token、输出速度、缓存命中率与压缩次数'),
                ('  /compact [补充要求]     立即手动压缩（默认占用 50% 提前自动压缩；/compact auto 0.5 或 off 持久化设置）'),
                ('  /think [full|compact|none]  切换思考过程显示方式；不带参数时展开上一轮完整思考'),
                (''),
                ('工具 / MCP:'),
                ('  /mode [auto|manual|read-only]  工具权限模式 (自动执行 / 每次确认 / 只读)'),
                ('  /tools                 列出当前内置与 MCP 工具'),
                ('  /mcp [connect]         连接/查看 MCP 服务器'),
                ('  /clear | /save | /sessions  清空当前会话(新开) / 保存 / 列出历史会话'),
                ('  /exit  (或 /q)         退出 CLI'),
                (''),
                ('快捷操作:'),
                ('  /steps [N]              工具调用轮次上限（默认 0 = 完全不限次数）'),
                ('  /limits [tool_timeout 秒 | result_chars 字符]  查看/设置工具超时与返回截断(默认全不限)'),
                ('  !<命令>                直接执行 PowerShell 命令')
                ('  Shift+Enter / Alt+Enter 换行多行输入；Enter 发送；Ctrl+D 退出')
            ) -BorderColor 'Cyan'
            return $true
        }
        { $_ -in '/settings', '/config' } {
            [void](Invoke-AIATSettingsMenu -AppState $AppState -ArgText $arg)
            return $true
        }
        '/models' { [void](Show-AIATModelsAndPick -AppState $AppState -SubArg $arg); return $true }
        '/model' {
            if (-not $arg) {
                Write-Line ('  当前模型: ' + (C $AppState.Model 'BrightCyan') + '    用法: /model <模型名> 或 /models 从列表选择')
                return $true
            }
            [void](Apply-AIATSelectedModel $AppState $arg)
            return $true
        }
        { $_ -in '/profile', '/profiles' } { [void](Set-AIATProfileFromCommand -AppState $AppState -InputText $arg); return $true }
        '/storage' {
            if ($arg) { [void](Set-AIATStorageDirectory $AppState $arg) }
            else {
                $sDir = Join-Path $AppState.StorageDir 'streams'
                $lines = @(
                    ("存储根目录    : " + $AppState.StorageDir),
                    ("会话/指标目录 : " + (Join-Path $AppState.StorageDir 'sessions')),
                    ("实时流日志目录: " + $sDir),
                    ("保存思考流    : " + $AppState.StorageSaveThinking + "    保存输出流: " + $AppState.StorageSaveOutput + "    保存 wire 指标: " + $Ctx.SaveWireLog + "    保存会话 JSON: " + $Ctx.SaveSession),
                    ("使用 /storage <新路径> 或 /settings 菜单第 8 项随时修改存储位置")
                )
                Draw-Box -Title ' 本地存储设置 ' -Lines $lines -BorderColor 'Green'
                if (Test-Path $sDir) {
                    Get-ChildItem $sDir -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 5 | ForEach-Object {
                        Write-Line ('    最近流文件: ' + $_.FullName + '  (' + [Math]::Round($_.Length/1KB, 1) + ' KB)')
                    }
                }
            }
            return $true
        }
        '/effort' {
            if (-not $arg) {
                Write-Line ('  当前思考等级: ' + (C $AppState.Effort 'Magenta') + '    可选: ' + ($script:EffortLevels -join ' / '))
            } elseif ($script:EffortLevels -contains $arg.ToLower()) {
                $AppState.Effort = $arg.ToLower()
                $AppState.Profile['ReasoningEffort'] = $AppState.Effort
                Save-AIATCurrentProfileToSettings $AppState | Out-Null
                Write-Line ('  ✓ 思考等级已设为: ' + (C $AppState.Effort 'Magenta') + $(if ($AppState.Effort -eq 'none') { '  (已关闭思考，速度最快、首包最低)' } else { '' }))
            } else {
                Write-Line (C ("  无效等级。可选: " + ($script:EffortLevels -join ' / ')) 'Yellow')
            }
            return $true
        }
        '/think' {
            if (-not $arg) { Show-AIATLastThinking $AppState }
            elseif (@('full', 'compact', 'none') -contains $arg) {
                $AppState.ThinkDisplay = $arg
                Write-Line ('  ✓ 思考显示模式已切换为: ' + $arg)
            } else { Write-Line (C '  可选: full (完整流式) / compact (摘要) / none (隐藏)' 'Yellow') }
            return $true
        }
        '/mode' {
            if (-not $arg) {
                Write-Line ('  当前工具权限模式: ' + (C $AppState.PermMode 'BrightYellow') + '  (auto 自动执行 | manual 每次确认 | read-only 只读)')
            } elseif (@('auto', 'manual', 'read-only') -contains $arg) {
                $AppState.PermMode = $arg
                Write-Line ('  ✓ 工具权限模式已切换为: ' + $arg)
            } else { Write-Line (C '  可选: auto / manual / read-only' 'Yellow') }
            return $true
        }
        '/context' {
            $est = Estimate-AIATContextTokens $Ctx
            $win = [int64]$AppState.ContextWindow
            if ($win -le 0) { $win = 1000000 }
            $pctWin = '{0:0.00}' -f ($est * 100.0 / $win)
            $bud = [int64]$Ctx.BudgetTokens
            $pctBud = if ($bud -gt 0) { '{0:0.0}' -f ($est * 100.0 / $bud) } else { '0' }
            $cumM = Format-AIATMToken ([int64]($Ctx.TotalPrompt + $Ctx.TotalOut))
            $lines = @(
                ("会话 ID       : " + $Ctx.Id + "    协议: " + $AppState.Protocol),
                ("模型          : " + $AppState.Model + "    思考等级: " + $AppState.Effort),
                ("模型上下文窗口: " + ('{0:N0}' -f $win) + " tokens    最大输出 tokens: " + ('{0:N0}' -f [int64]$AppState.MaxOutputTokens) + "    自动最大: " + $AppState.Profile['AutoMaxLimits']),
                ("当前消息条数  : " + $Ctx.Messages.Count + "   对话轮次: " + $Ctx.Turns + "   已压缩次数: " + $Ctx.Compactions),
                ("估算上下文    : " + $est + " tok  占最大上下文 " + $pctWin + "%  占压缩预算(" + $bud + ") " + $pctBud + "%"),
                ("上次真实 prompt: " + $Ctx.LastPromptTok + " tok，缓存命中: " + $Ctx.LastHitTok + " tok"),
                ("累计 M Token  : " + $cumM + " (" + ('{0:N0}' -f ($Ctx.TotalPrompt + $Ctx.TotalOut)) + " tokens)"),
                ("存储根目录    : " + $AppState.StorageDir),
                ("会话存档文件  : " + $Ctx.LastSummaryPath + $(if ($Ctx.SaveSession) { '' } else { ' (未启用JSON保存)' })),
                ("摘要预览      : " + $(if ($Ctx.Summary) { (Format-TruncateWidth ($Ctx.Summary -replace '\s+', ' ') 120) } else { '(暂无摘要，上下文默认直接使用最大窗口)' })),
                ("主动压缩策略   : " + $(if ($AppState.AutoCompact -ne $false) { '开启（占用 ' + [int]($AppState.CompactAtRatio * 100) + '% 提前触发，压缩保留约 ' + [int]($AppState.CompactRetainRatio * 100) + '% 原文尾窗；先精简旧工具输出再摘要）' } else { '关闭（仅溢出重试兜底）' }))
            )
            Draw-Box -Title ' 当前上下文与最大窗口状态 ' -Lines $lines -BorderColor 'Blue'
            return $true
        }
        '/compact' {
            if ($arg -match '^(auto|on|off)\s*') {
                if ($arg -match '^(auto\s+)?off$') { $AppState.AutoCompact = $false }
                elseif ($arg -match '^(auto\s+)?on$') { $AppState.AutoCompact = $true }
                elseif ($arg -match 'auto\s+([0-9.]+)') {
                    $rv = [double]$Matches[1]
                    if ($rv -gt 1) { $rv = $rv / 100.0 }
                    if ($rv -ge 0.1 -and $rv -le 0.95) { $AppState.CompactAtRatio = $rv }
                }
                Save-AIATCurrentProfileToSettings $AppState | Out-Null
                Write-Line (C ("  自动压缩已持久化: " + $(if ($AppState.AutoCompact) { "开启，窗口预算占比 $([int]($AppState.CompactAtRatio*100))% 提前触发，保留尾窗 $([int]($AppState.CompactRetainRatio*100))%" } else { '关闭' })) 'Green')
                return $true
            }
            Write-Line (C '  正在使用缓存复用模式压缩上下文...' 'Cyan')
            [void](Invoke-AIATCompaction -Ctx $Ctx -AppState $AppState -Reason 'manual' -ExtraInstruction $arg)
            return $true
        }
        '/tools' {
            $ts = @(Get-AIATBuiltinTools -Mode $AppState.PermMode)
            Write-Line (C ("  当前可用工具 " + $ts.Count + " 个 (权限模式: " + $AppState.PermMode + "):") 'BrightCyan')
            foreach ($t in $ts) {
                Write-Line ('    • ' + (C $t.function.name 'Yellow') + (C ("  " + (Format-TruncateWidth $t.function.description 70)) 'Gray'))
            }
            return $true
        }
        '/mcp' {
            if ($arg -eq 'connect') {
                Load-AIATMCPServers -Connect
                $cnt = 0
                foreach ($k in $script:MCPServers.Keys) { $cnt += @($script:MCPServers[$k].Tools).Count }
                Write-Line (C ("  MCP 连接完成，共加载 " + $script:MCPServers.Count + " 个服务器、$cnt 个工具。") 'Green')
            } elseif ($arg.StartsWith('close ')) {
                $nm = $arg.Substring(6).Trim()
                if ($script:MCPServers.ContainsKey($nm)) {
                    $s = $script:MCPServers[$nm]
                    try { if ($s.Proc -and -not $s.Proc.HasExited) { $s.Proc.Kill() } } catch { }
                    $script:MCPServers.Remove($nm)
                    Write-Line (C "  已断开并关闭 MCP [$nm]。" 'Yellow')
                }
            } else {
                if ($script:MCPServers.Count -eq 0) {
                    Write-Line (C '  尚未连接 MCP。配置文件路径:' 'Yellow')
                    Write-Line ('    项目级: ' + (Join-Path $script:RepoRoot '.aiat\mcp.json'))
                    Write-Line ('    用户级: ' + $script:MCPConfigPath)
                    Write-Line (C '  格式: {"mcpServers":{"名字":{"command":"python","args":["server.py"]} 或 {"url":"http://127.0.0.1:18891/mcp"}}}' 'DarkGray')
                    Write-Line (C '  运行 /mcp connect 立即连接并加载工具。' 'Cyan')
                } else {
                    foreach ($k in $script:MCPServers.Keys) {
                        $s = $script:MCPServers[$k]
                        Write-Line ('  • ' + (C $k 'BrightCyan') + "  [$($s.Type)]  工具数: " + @($s.Tools).Count)
                    }
                }
            }
            return $true
        }
        '/steps' {
            if ($arg -match '^\d+$') {
                $AppState.MaxAgentSteps = [int]$arg
            } else {
                Write-Line ('  当前工具调用轮次上限: ' + (C $(if ([int]$AppState.MaxAgentSteps -le 0) { '不限次数 (∞)' } else { [string]$AppState.MaxAgentSteps }) 'BrightGreen') + '   设置: /steps 0 (不限) 或 /steps 50')
            }
            return $true
        }
        '/limits' {
            if ($arg -match '^(tool_timeout|timeout)\s+(\d+)$') { $AppState.ToolTimeoutSec = [int]$Matches[2]; $script:AIATToolTimeoutSec = [int]$Matches[2] }
            elseif ($arg -match '^(result_chars|chars)\s+(\d+)$') { $AppState.ToolResultMaxChars = [int]$Matches[2]; $script:AIATToolMaxChars = [int]$Matches[2] }
            elseif ($arg -match '^(compact|auto_compact)\s+(on|off|true|false)$') { $AppState.AutoCompact = ($Matches[2] -in 'on','true'); Save-AIATCurrentProfileToSettings $AppState | Out-Null }
            elseif ($arg -match '^(ratio|compact_ratio)\s+([0-9.]+)$') { $AppState.CompactAtRatio = [double]$Matches[2]; Save-AIATCurrentProfileToSettings $AppState | Out-Null }
            elseif ($arg -match '^(retain|retain_ratio)\s+([0-9.]+)$') { $AppState.CompactRetainRatio = [double]$Matches[2]; Save-AIATCurrentProfileToSettings $AppState | Out-Null }
            $ttxt = if ($AppState.ToolTimeoutSec -gt 0) { "$($AppState.ToolTimeoutSec)s" } else { '不限时(直到命令结束)' }
            $ct = if ($null -ne $AppState.ToolResultMaxChars -and [int]$AppState.ToolResultMaxChars -gt 0) { "$($AppState.ToolResultMaxChars) chars" } else { '不截断(完整返回)' }
            $cstate = if ($AppState.AutoCompact -eq $false) { '关闭(仅在窗口物理写满时报错后重试压缩)' } else { 'DSH式主动压缩: ' + [int]($AppState.CompactAtRatio*100) + '% 提前触发 → 压缩保留 ' + [int]($AppState.CompactRetainRatio*100) + '% 尾窗' }
            Draw-Box -Title ' AIAT 自由度 / 限制设置（默认全部不限） ' -Lines @(
                ("工具调用轮次上限 : " + $(if ([int]$AppState.MaxAgentSteps -le 0) { '不限次数 (∞)   /steps <数字> 可设上限' } else { "$($AppState.MaxAgentSteps)   (/steps 0 解除)" })),
                ("Shell 命令超时   : " + $ttxt + "   (/limits timeout <秒> 修改，0=不限)"),
                ("工具返回截断     : " + $ct + "   (/limits chars <字符数> 修改，0=不截断)"),
                ("上下文自动保护   : " + $cstate + "   (/limits ratio 0.5 或 retain 0.16 调整并保存)")
                ("权限模式         : " + $AppState.PermMode + "   (/mode auto 自动执行全部工具)")
            ) -BorderColor 'Green'
            return $true
        }
        '/clear' {
            $oldStorage = $AppState.StorageDir
            $AppState.Context = New-AIATContext -SystemPrompt $Ctx.SystemPrompt -BudgetTokens $Ctx.BudgetTokens -KeepTurns $Ctx.KeepTurns `
                -StorageDir $oldStorage -SaveSession $Ctx.SaveSession -SaveWireLog $Ctx.SaveWireLog
            $AppState.Context.MaxMessages = 0
            $AppState.LastThinking = ''
            Write-Line (C '  已开启新会话（保留当前模型/上下文窗口/存储目录设置，旧文件仍保留在存储目录中）。' 'Green')
            return $true
        }
        '/save' {
            Save-AIATContext $Ctx
            Write-Line (C ('  ✓ 会话已保存: ' + $Ctx.SummaryPath) 'Green')
            return $true
        }
        '/sessions' {
            $files = @(Get-ChildItem $Ctx.Dir -Filter '*.json' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 12)
            if ($files.Count -eq 0) { Write-Line (C '  暂无历史会话存档。' 'Yellow'); return $true }
            Write-Line (C ('  历史会话存档 (' + $Ctx.Dir + '):') 'Cyan')
            foreach ($f in $files) { Write-Line ('    ' + $f.Name + '   ' + [Math]::Round($f.Length/1KB,1) + ' KB   ' + $f.LastWriteTime.ToString('MM-dd HH:mm')) }
            return $true
        }
        { $_ -in '/exit', '/q' } { return $false }
        default {
            Write-Line (C ("  未知命令: " + $cmd + "  （输入 /help 查看全部命令）") 'Yellow')
            return $true
        }
    }
}

function Invoke-AIATAgentTurn {
    param(
        $AppState,
        [string]$UserText
    )
    $Ctx = $AppState.Context

    # 1) 用户轮次边界的主动压力检查（DSH 默认 50% 触发，先裁剪工具输出，需要时再走缓存复用摘要）
    if ($AppState.AutoCompact -ne $false) {
        [void](Invoke-AIATAutoCompactCheck -AppState $AppState -Reason 'pre-turn')
    }

    [void]$Ctx.Messages.Add(@{ role = 'user'; content = $UserText })
    $Ctx.Turns = [int]$Ctx.Turns + 1
    Save-AIATContext $Ctx

    # MaxAgentSteps: 0 或负数 = 不限工具调用轮次（AIAT 高自由度默认）
    $maxSteps = [int]$AppState.MaxAgentSteps
    $tools = if ($AppState.ToolsEnabled) { @(Get-AIATBuiltinTools -Mode $AppState.PermMode) } else { @() }

    $script:AIATToolTimeoutSec = if ($AppState.ToolTimeoutSec) { [int]$AppState.ToolTimeoutSec } else { 0 }
    $script:AIATToolMaxChars = if ($null -ne $AppState.ToolResultMaxChars) { [int]$AppState.ToolResultMaxChars } else { 0 }

    for ($step = 1; ($maxSteps -le 0 -or $step -le $maxSteps); $step++) {
        $R = New-AIATStreamRenderer -Mode $AppState.ThinkDisplay -AppState $AppState
        $R.TurnBaseTotal = [int64]$Ctx.TotalPrompt + [int64]$Ctx.TotalOut
        $R.PromptTokEst = Estimate-AIATContextTokens $Ctx
        $script:ActiveRenderer = $R

        Write-Line ''
        $protoLabel = $AppState.Protocol
        $urlShow = Resolve-AIATChatUrl $AppState.Profile
        $outMaxTxt = ('{0:N0}' -f [int64]$AppState.MaxOutputTokens)
        Write-Line ('  ' + (C '● AIAT' 'BrightCyan') + (C (" · $protoLabel · effort=$($AppState.Effort) · 最大输出 $outMaxTxt") 'Gray') + $(if ($step -gt 1) { $roundTxt = if ($maxSteps -le 0) { "  [工具轮次 $step · 不限]" } else { "  [工具轮次 $step/$maxSteps]" }; (C $roundTxt 'DarkGray') } else { '' }))

        try {
            # 每个 step 发送前测量上下文压力（DSH agent/pre-step）：达到阈值提前压缩，绝不等窗口写满
            if ($AppState.AutoCompact -ne $false) {
                [void](Invoke-AIATAutoCompactCheck -AppState $AppState -Reason $(if ($step -eq 1) { 'step-pressure' } else { 'tool-loop-pressure' }))
            }
            $msgs = Get-AIATMessages $Ctx
            $res = Invoke-AIATStream -AppState $AppState -Messages $msgs -Tools $tools -Effort $AppState.Effort -MaxTokens $AppState.MaxOutputTokens -Renderer $R
        } catch {
            $errMsg = $_.Exception.Message
            $eml = $errMsg.ToLowerInvariant()
            # 上游报上下文超限：自动压缩历史并重试，不打断连续工作流
            if (($eml.Contains('context_length') -or $eml.Contains('maximum context') -or $eml.Contains('context window') -or $eml.Contains('too many tokens') -or $eml.Contains('max context')) -and $Ctx.Messages.Count -gt 2 -and -not $Ctx['__ctxRetried']) {
                $Ctx['__ctxRetried'] = $true
                Write-Line (C '  ↻ 上游返回上下文超限，自动压缩早期历史并立即重试本轮请求...' 'Yellow')
                try {
                    [void](Invoke-AIATCompaction -Ctx $Ctx -AppState $AppState -Reason 'overflow-retry' -KeepTurnsOverride 2)
                } catch {
                    # 兜底硬截断最早的一半非系统消息（按完整 user 轮次组切，避免拆散 tool_calls）
                    $groupsAll = @(Group-AIATMessagesByUserTurn $Ctx.Messages)
                    if ($groupsAll.Count -gt 1) {
                        $dropN = [Math]::Max(1, [int][Math]::Ceiling($groupsAll.Count / 2.0))
                        $keepMsgs = New-Object System.Collections.ArrayList
                        for ($gi = $dropN; $gi -lt $groupsAll.Count; $gi++) { foreach ($gm in $groupsAll[$gi]) { [void]$keepMsgs.Add($gm) } }
                        $Ctx.Messages = $keepMsgs
                    }
                }
                Save-AIATContext $Ctx
                $step--  # 重试不占工具轮次计数
                continue
            }
            # 工具长循环中的瞬时网络/上游错误自动退避重试（默认最多重试 5 次，不消耗工具轮次）
            $isTransient = ($eml.Contains('429') -or $eml.Contains('500') -or $eml.Contains('502') -or $eml.Contains('503') -or $eml.Contains('504') -or $eml.Contains('overload') -or $eml.Contains('rate limit') -or $eml.Contains('timeout') -or $eml.Contains('connection') -or $eml.Contains('timed out'))
            $tryCount = [int]$Ctx['__transientRetried']
            if ($isTransient -and $tryCount -lt 5) {
                $tryCount++
                $Ctx['__transientRetried'] = $tryCount
                $waitSec = [Math]::Min(15, 2 * $tryCount)
                if ($R) { Clear-AIATHudLine $R }
                Write-Line (C ("  ↻ 上游临时繁忙/网络波动，$waitSec 秒后自动重试第 $tryCount/5 次（不影响当前进度）...") 'Yellow')
                Start-Sleep -Seconds $waitSec
                $step--
                continue
            }
            if ($R) { Clear-AIATHudLine $R }
            Complete-AIATLiveStreamFile $AppState
            Write-Line ''
            Write-Line (C ("  请求失败: " + $errMsg) 'Red')
            if ($step -eq 1) {
                [void]$Ctx.Messages.RemoveAt($Ctx.Messages.Count - 1)
                Save-AIATContext $Ctx
            }
            return $false
        }
        if ($Ctx.ContainsKey('__ctxRetried')) { $Ctx.Remove('__ctxRetried') }
        if ($Ctx.ContainsKey('__transientRetried')) { $Ctx.Remove('__transientRetried') }

        Complete-AIATAnswerBlock $R
        Clear-AIATHudLine $R
        $AppState.LastThinking = $res.Reasoning

        $Ctx.TotalCalls = [int]$Ctx.TotalCalls + 1
        $Ctx.TotalPrompt = [int64]$Ctx.TotalPrompt + [int64]$res.PromptTokens
        $Ctx.TotalHit = [int64]$Ctx.TotalHit + [int64]$res.CacheHit
        $Ctx.TotalOut = [int64]$Ctx.TotalOut + [int64]$res.OutTokens
        $Ctx.TotalReasoning = [int64]$Ctx.TotalReasoning + [int64]$res.ThinkTokens
        Show-AIATTurnMetrics -Res $res -Ctx $Ctx -StepIndex $step -AppState $AppState

        $asstMsg = @{ role = 'assistant'; content = $res.Content }
        if ($res.ToolCalls.Count -gt 0) {
            $asstMsg['tool_calls'] = $res.ToolCalls
            if (-not $res.Content -or -not $res.Content.Trim()) { $asstMsg['content'] = $null }
        }
        [void]$Ctx.Messages.Add($asstMsg)

        $cumTok = [int64]$Ctx.TotalPrompt + [int64]$Ctx.TotalOut
        $ctxWin = [int64]$AppState.ContextWindow
        if ($ctxWin -le 0) { $ctxWin = 1000000 }
        $ctxOcc = $Ctx.LastCtxTok * 100.0 / $ctxWin

        if ($res.ToolCalls.Count -eq 0) {
            Save-AIATContext $Ctx
            Add-AIATWireLog $Ctx @{
                event = 'turn'; ts = (Get-Date -Format 'o'); effort = $AppState.Effort
                model = $res.Model; protocol = $res.Protocol
                prompt_tokens = $res.PromptTokens; cache_hit = $res.CacheHit
                out_tokens = $res.OutTokens; think_tokens = $res.ThinkTokens
                cumulative_m_token = [Math]::Round($cumTok / 1000000.0, 6)
                context_occupancy_pct = [Math]::Round($ctxOcc, 3)
                context_window = $ctxWin
                max_output_tokens = [int]$AppState.MaxOutputTokens
                output_tps = $res.TokensPerSec
                ttft_ms = $res.TTFTMs; total_ms = $res.TotalMs; tool_calls = 0
            }
            Write-Line ''
            return $true
        }

        # 2) 执行工具调用闭环
        $nextTools = @()
        foreach ($tc in $res.ToolCalls) {
            $tName = [string]$tc.function.name
            $argRaw = [string]$tc.function.arguments
            $argObj = @{}
            try { $argObj = ConvertTo-PlainObject ($argRaw | ConvertFrom-Json) } catch { $argObj = @{} }
            Show-AIATToolCallCard -ToolName $tName -Args $argObj -Status 'run'

            $isSafe = ($tName -in @('read_file', 'list_dir', 'grep_search'))
            if ($AppState.PermMode -eq 'read-only' -and -not $isSafe) {
                $outText = "工具已被当前 read-only 权限模式拒绝。"
                Show-AIATToolResult -ToolName $tName -ResultText $outText -IsError $true
            } else {
                $approved = $true
                if ($AppState.PermMode -eq 'manual' -and -not $isSafe -and -not [Console]::IsInputRedirected) {
                    $yn = Read-AIATUserChoice "  是否执行工具 [$tName] ? (y=允许 / N=拒绝)> "
                    $approved = ($yn -and $yn.Trim().ToLower() -eq 'y')
                }
                if (-not $approved) {
                    $outText = '用户拒绝了本次工具执行。'
                    Show-AIATToolResult -ToolName $tName -ResultText $outText -IsError $true
                } else {
                    $tsw = [System.Diagnostics.Stopwatch]::StartNew()
                    try {
                        $outText = [string](Invoke-AIATBuiltinTool -Name $tName -ToolArgs $argObj)
                        $isErr = $outText.StartsWith('ERROR:')
                        Show-AIATToolResult -ToolName $tName -ResultText $outText -IsError $isErr -ElapsedMs $tsw.ElapsedMilliseconds
                    } catch {
                        $outText = ('ERROR: ' + $_.Exception.Message)
                        Show-AIATToolResult -ToolName $tName -ResultText $outText -IsError $true -ElapsedMs $tsw.ElapsedMilliseconds
                    }
                }
            }
            [void]$Ctx.Messages.Add(@{ role = 'tool'; tool_call_id = [string]$tc.id; name = $tName; content = $outText })
        }
        Save-AIATContext $Ctx
        $tools = if ($AppState.ToolsEnabled) { @(Get-AIATBuiltinTools -Mode $AppState.PermMode) } else { @() }
    }
    if ($maxSteps -gt 0) { Write-Line (C ("  已执行到用户设定的工具轮次上限 $maxSteps（默认 0 为不限）。可用 /steps 0 解除限制。") 'Yellow') }
    Save-AIATContext $Ctx
    return $true
}
