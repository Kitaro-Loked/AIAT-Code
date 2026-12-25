# ============================================================================
# AIAT PowerShell CLI — 交互式设置中心 / 模型选择 / 接口档案 / 存储路径配置
# ============================================================================

function Read-AIATUserChoice {
    param([string]$PromptText)
    if ([Console]::IsInputRedirected) { return '' }
    Write-Raw (C ("  " + $PromptText) 'Yellow')
    try { return [Console]::ReadLine() } catch { return '' }
}

function Format-AIATKeyMask([string]$Key) {
    if (-not $Key) { return '(未设置 — 本地接口如 Ollama 可留空)' }
    $k = $Key.Trim()
    if ($k.Length -le 10) { return $k.Substring(0, 2) + '****' }
    return $k.Substring(0, 5) + '****' + $k.Substring($k.Length - 4)
}

function Sync-AIATProfileToState {
    param($AppState, $Profile, [switch]$ApplyAutoMax)
    if ($Profile) { $AppState.Profile = $Profile }
    $p = Get-AIATEffectiveProfile $AppState
    $proto = ConvertTo-AIATProtocolName ([string]$p['Protocol'])
    $AppState.Protocol = $proto
    $AppState.Profile['Protocol'] = $proto
    $AppState.BaseUrl = [string]$p['BaseUrl']
    $AppState.Port = [int]$p['Port']
    $AppState.Model = [string]$p['Model']
    $AppState.ApiKey = [string]$p['ApiKey']
    if ($p['ReasoningEffort']) { $AppState.Effort = [string]$p['ReasoningEffort'] }
    if ($ApplyAutoMax -or [int64]$p['ContextWindow'] -le 0) {
        $lim = Get-AIATKnownModelLimits $AppState.Model
        if ([int64]$p['ContextWindow'] -le 0) { $p['ContextWindow'] = $lim.ContextWindow }
        if ([int]$p['MaxOutputTokens'] -le 0) { $p['MaxOutputTokens'] = $lim.MaxOutputTokens }
    }
    if ($AppState.FixedLimits) {
        $AppState.Profile['AutoMaxLimits'] = $false
    } else {
        $AppState.ContextWindow = [int64]$p['ContextWindow']
        $AppState.MaxOutputTokens = [int]$p['MaxOutputTokens']
    }
    if ($AppState.Context) {
        if (-not $AppState.FixedLimits -and $AppState.ContextWindow -gt 0) {
            $AppState.Context.BudgetTokens = [int64]$AppState.ContextWindow
        }
    }
    Save-AIATCurrentProfileToSettings $AppState
}

function Apply-AIATSelectedModel {
    param($AppState, [string]$ModelName, [switch]$NoFetch, [switch]$NoSave)
    if (-not $ModelName) { return $false }
    $p = Get-AIATEffectiveProfile $AppState
    $p['Model'] = $ModelName
    $AppState.Model = $ModelName
    $p['Model'] = $ModelName
    $autoMax = ($p['AutoMaxLimits'] -ne $false) -and (-not $AppState.FixedLimits)
    $src = ''
    if ($autoMax) {
        $res = Resolve-AIATModelLimits -ModelName $ModelName -Profile $p -FetchRemote:(-not $NoFetch)
        $p['ContextWindow'] = [int64]$res.ContextWindow
        $p['MaxOutputTokens'] = [int]$res.MaxOutputTokens
        $AppState.ContextWindow = [int64]$res.ContextWindow
        $AppState.MaxOutputTokens = [int]$res.MaxOutputTokens
        if ($AppState.Context) { $AppState.Context.BudgetTokens = [int64]$AppState.ContextWindow }
        $src = $res.Source
        if ($res.RemoteError) { $src += ("  (远端/models未取到，已按内置目录兜底: " + (Format-TruncateWidth $res.RemoteError 60) + ")") }
    } else {
        if ($p['ContextWindow'] -le 0) { $p['ContextWindow'] = [int64]131072 }
        if ($p['MaxOutputTokens'] -le 0) { $p['MaxOutputTokens'] = 8192 }
        $AppState.ContextWindow = [int64]$p['ContextWindow']
        $AppState.MaxOutputTokens = [int]$p['MaxOutputTokens']
    }
    $AppState.Profile = $p
    if (-not $NoSave) { Save-AIATCurrentProfileToSettings $AppState }
    Write-Line ('  ✓ 已切换模型: ' + (C $ModelName 'BrightCyan') + (C "   协议=$($AppState.Protocol)   思考等级=$($AppState.Effort)" 'Gray'))
    $ctxN = ('{0:N0}' -f [int64]$AppState.ContextWindow)
    $outN = ('{0:N0}' -f [int]$AppState.MaxOutputTokens)
    Write-Line (C ("  最大上下文: $ctxN tokens    最大输出: $outN tokens    [$src]") 'Green')
    return $true
}

function Show-AIATModelsAndPick {
    param($AppState, [string]$SubArg = '')
    $p = Get-AIATEffectiveProfile $AppState
    if ($SubArg -like 'pick *') {
        $token = $SubArg.Substring(5).Trim()
        if ($token -match '^\d+$') {
            $n = [int]$token
            try {
                $all = Get-AIATRemoteModels -Profile $p -TimeoutSec 10
                if ($n -ge 1 -and $n -le $all.Count) {
                    [void](Apply-AIATSelectedModel $AppState $all[$n - 1].Id)
                    return $true
                }
            } catch { }
            Write-Line (C "  序号 $n 超出模型列表范围，请先用 /models 查看列表。" 'Red')
            return $false
        }
        if ($token) { return (Apply-AIATSelectedModel $AppState $token) }
    }

    $filter = $SubArg.Trim()
    Write-Line (C ("  正在从接口拉取模型列表: " + (Resolve-AIATModelsListUrl $p)) 'Cyan')
    try {
        $models = @(Get-AIATRemoteModels -Profile $p -TimeoutSec 12)
    } catch {
        Write-Line (C ("  拉取失败: " + $_.Exception.Message) 'Red')
        Write-Line (C '  仍可手动输入 /model <模型名> 直接切换模型。' 'Yellow')
        return $false
    }
    if ($filter) {
        $models = @($models | Where-Object { $_.Id -like "*$filter*" -or $_.Id -like "*$($filter.ToLower())*" })
    }
    if ($models.Count -eq 0) {
        Write-Line (C '  接口返回模型列表为空（或全部被筛选条件过滤）。' 'Yellow')
        return $false
    }
    Write-Line ''
    for ($i = 0; $i -lt $models.Count; $i++) {
        $m = $models[$i]
        $mark = if ($m.Id -eq $AppState.Model) { (C ' [当前]' 'Green') } else { '' }
        $ctxTxt = if ([int64]$m.ContextWindow -gt 0) { ('{0:N0}' -f $m.ContextWindow) } else { '未知' }
        $outTxt = if ([int]$m.MaxOutputTokens -gt 0) { ('{0:N0}' -f $m.MaxOutputTokens) } else { '默认' }
        Write-Line ('  ' + (C ('  [{0,2}] ' -f ($i + 1)) 'Yellow') + (C $m.Id 'BrightCyan') + (C ("   上下文 $ctxTxt  ·  最大输出 $outTxt") 'Gray') + $mark)
    }
    Write-Line ''
    if ([Console]::IsInputRedirected) {
        Write-Line (C '  非交互输出模式：请使用 /model <模型名> 或 /models pick <序号|名称> 进行选择。' 'Gray')
        return $true
    }
    $sel = Read-AIATUserChoice '输入序号选择模型（或直接输入模型名，回车取消）> '
    if (-not $sel -or -not $sel.Trim()) { Write-Line '  已取消选择。'; return $false }
    $sel = $sel.Trim()
    if ($sel -match '^\d+$') {
        $n = [int]$sel
        if ($n -ge 1 -and $n -le $models.Count) { return (Apply-AIATSelectedModel $AppState $models[$n - 1].Id) }
        Write-Line (C '  序号无效。' 'Red')
        return $false
    }
    return (Apply-AIATSelectedModel $AppState $sel)
}

function Set-AIATProfileFromCommand {
    param($AppState, [string]$InputText)
    $parts = @($InputText -split '\s+' | Where-Object { $_ })
    $sub = if ($parts.Count -gt 0) { $parts[0].ToLower() } else { '' }
    $name = if ($parts.Count -gt 1) { $parts[1] } else { '' }

    switch ($sub) {
        'new' {
            if (-not $name) { $name = 'custom_' + (Get-Date -Format 'HHmmss') }
            $p = Get-AIATEffectiveProfile $AppState
            $p['Name'] = $name
            Sync-AIATProfileToState $AppState $p
            $s = Read-AIATSettings
            $s.Profiles[$name] = Copy-AIATTable $p
            $s.ActiveProfile = $name
            [void](Write-AIATSettings $s)
            $AppState.ActiveProfileName = $name
            $AppState.Settings = $s
            Write-Line (C ("  ✓ 已新建并切换到档案 [$name]（已复制当前协议/URL/Key设置）") 'Green')
            return $true
        }
        { $_ -in 'switch', 'use', 's' } {
            if (-not $name) { Write-Line (C '  用法: /profile switch <档案名>' 'Yellow'); return $false }
            $s = Read-AIATSettings
            if (-not $s.Profiles.ContainsKey($name)) { Write-Line (C "  档案 [$name] 不存在。" 'Red'); return $false }
            $s.ActiveProfile = $name
            [void](Write-AIATSettings $s)
            $p = Get-AIATActiveProfile $s $name
            $AppState.ActiveProfileName = $name
            Sync-AIATProfileToState $AppState $p -ApplyAutoMax
            Write-Line (C ("  ✓ 已切换到档案 [$name]: " + $AppState.Protocol + "  " + $AppState.Model + "  端口=" + $AppState.Port) 'Green')
            return $true
        }
        'save' {
            if ($name) { $AppState.ActiveProfileName = $name }
            Save-AIATCurrentProfileToSettings $AppState | Out-Null
            Write-Line (C ("  ✓ 当前接口配置已保存到档案 [$($AppState.ActiveProfileName)]") 'Green')
            return $true
        }
        { $_ -in 'del', 'delete' } {
            if (-not $name) { Write-Line (C '  用法: /profile del <档案名>' 'Yellow'); return $false }
            $s = Read-AIATSettings
            if ($s.Profiles.ContainsKey($name)) {
                $s.Profiles.Remove($name)
                if (-not $s.Profiles.ContainsKey($s.ActiveProfile)) {
                    $s.ActiveProfile = @($s.Profiles.Keys)[0]
                    if (-not $s.ActiveProfile) { $s.ActiveProfile = 'default'; $s.Profiles['default'] = New-AIATDefaultProfile 'default' }
                }
                [void](Write-AIATSettings $s)
                Write-Line (C "  ✓ 已删除档案 [$name]。" 'Yellow')
            } else { Write-Line (C "  档案 [$name] 不存在。" 'Red') }
            return $true
        }
        default {
            $s = Read-AIATSettings
            $lines = @("存储文件: " + (Get-AIATUserSettingsPath), '')
            foreach ($k in ($s.Profiles.Keys | Sort-Object)) {
                $p = $s.Profiles[$k]
                $mark = if ($k -eq $AppState.ActiveProfileName) { ' <当前使用>' } else { '' }
                $portInfo = if ([int]$p.Port -gt 0) { "  自定义端口:$($p.Port)" } else { '' }
                $lines += ("  $k$mark : [$($p.Protocol)] " + $p.BaseUrl + $portInfo + "  模型=" + $p.Model + "  Key=" + (Format-AIATKeyMask ([string]$p.ApiKey)))
            }
            $lines += ''
            $lines += '用法: /profile new <名>  |  /profile switch <名>  |  /profile save [名]  |  /profile del <名>'
            Draw-Box -Title ' 接口档案管理（每个档案独立保存协议/端口/Key/模型） ' -Lines $lines -BorderColor 'Cyan'
            return $true
        }
    }
}

function Set-AIATStorageDirectory {
    param($AppState, [string]$NewDir)
    if (-not $NewDir -or -not $NewDir.Trim()) { Write-Line (C '  路径不能为空。' 'Red'); return $false }
    $p = $NewDir.Trim().Trim('"')
    try {
        if (-not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path (Get-Location).Path $p }
        $full = [System.IO.Path]::GetFullPath($p)
        if (-not (Test-Path $full)) { New-Item -ItemType Directory -Path $full -Force | Out-Null }
        foreach ($sub in @('sessions', 'streams')) {
            $sp = Join-Path $full $sub
            if (-not (Test-Path $sp)) { New-Item -ItemType Directory -Path $sp -Force | Out-Null }
        }
        $probe = Join-Path $full ('.write_probe_' + [Guid]::NewGuid().ToString('N') + '.tmp')
        [System.IO.File]::WriteAllText($probe, 'ok')
        Remove-Item $probe -Force -ErrorAction SilentlyContinue
    } catch {
        Write-Line (C ("  目录不可用或没有写入权限: " + $_.Exception.Message) 'Red')
        return $false
    }

    Complete-AIATLiveStreamFile $AppState
    $AppState.StorageDir = $full
    if ($AppState.Context) {
        $ctx = $AppState.Context
        $oldSum = $ctx.SummaryPath
        $ctx.StorageRoot = $full
        $ctx.Dir = Join-Path $full 'sessions'
        $ctx.SummaryPath = Join-Path $ctx.Dir ((Split-Path -Leaf $oldSum))
        $ctx.LastSummaryPath = $ctx.SummaryPath
        $ctx.WirePath = Join-Path $ctx.Dir ($ctx.Id + '.wire.jsonl')
        Save-AIATContext $ctx
    }
    Save-AIATCurrentProfileToSettings $AppState | Out-Null
    Write-Line (C ("  ✓ 存储目录已修改并生效: $full") 'Green')
    Write-Line (C "    思考流/输出流日志目录: $(Join-Path $full 'streams')" 'Gray')
    Write-Line (C "    会话与压缩摘要目录  : $(Join-Path $full 'sessions')" 'Gray')
    return $true
}

function Show-AIATSettingsOverview($AppState) {
    $p = Get-AIATEffectiveProfile $AppState
    $baseShow = Resolve-AIATBaseWithPort ([string]$p['BaseUrl']) ([int]$p['Port'])
    $winFmt = ('{0:N0}' -f [int64]$AppState.ContextWindow)
    $outFmt = ('{0:N0}' -f [int]$AppState.MaxOutputTokens)
    $bT = if ($AppState.Context) { ('{0:N0}' -f $AppState.Context.BudgetTokens) } else { '—' }
    $budPct = if ($AppState.Context -and $AppState.Context.BudgetTokens -gt 0 -and $AppState.ContextWindow -gt 0) {
        '{0:0.0}%' -f ($AppState.Context.BudgetTokens * 100.0 / $AppState.ContextWindow)
    } else { '—' }
    Draw-Box -Title (" ⚙ AIAT 设置中心  [档案: $($AppState.ActiveProfileName)] ") -Lines @(
        ('[1]  接口协议 Protocol      : ' + (C $p['Protocol'] 'BrightCyan') + '  (openai / anthropic / responses / gemini / ollama)'),
        ('[2]  接口地址 Base URL      : ' + (C $baseShow 'White')),
        ('[3]  自定义端口 Port        : ' + $(if ([int]$p['Port'] -gt 0) { (C ([string]$p['Port']) 'BrightYellow') } else { (C '自动(按URL默认 443/80)' 'Gray') }) + '   例: /settings port 8080'),
        ('[4]  API Key 密钥           : ' + (C (Format-AIATKeyMask ([string]$p['ApiKey'])) 'Green') + '  (仅本地明文保存于 %USERPROFILE%\.aiat\settings.json，不上传)'),
        ('[5]  模型选择 Model         : ' + (C $AppState.Model 'BrightCyan') + '   (输入 list 拉取列表选择，或输入模型名直接切换)'),
        ('[6]  思考等级 Effort        : ' + (C $AppState.Effort 'Magenta') + '  (none/minimal/low/medium/high/xhigh/max)'),
        ('[7]  上下文与最大输出上限   : 最大上下文 ' + (C $winFmt 'BrightGreen') + '  ·  最大输出 ' + (C $outFmt 'BrightGreen')),
        ('     自动最大上限 AutoMax    : ' + $p['AutoMaxLimits'] + '   压缩预算: ' + $bT + ' tok (' + $budPct + ' of 窗口)'),
        ('[8]  日志/思考流/会话存储   : ' + (C $AppState.StorageDir 'Blue')),
        ('     保存开关                : 思考流=' + $AppState.StorageSaveThinking + ' 输出流=' + $AppState.StorageSaveOutput + ' Wire指标=' + $AppState.StorageSaveWire + ' 会话JSON=' + $AppState.Context.SaveSession),
        ('[9]  鉴权头与附加参数       : AuthHeader="' + $p['AuthHeader'] + '"  ExtraBody=' + (Format-TruncateWidth (Get-JsonStr $p['ExtraBody'] 6) 70)),
        ('[10] 接口档案 Profiles      : 多档案切换 (输入 switch <档案名> 或列表回车查看)'),
        ('[11] 连通性测试             : 拉取 /models 并发一条极小测试消息')
    ) -BorderColor 'BrightYellow'
}

function Invoke-AIATConnectivityCheck($AppState) {
    $p = Get-AIATEffectiveProfile $AppState
    Write-Line (C ("  测试端点: " + (Resolve-AIATChatUrl $p) + "   协议: " + $p['Protocol']) 'Cyan')
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $models = @(Get-AIATRemoteModels -Profile $p -TimeoutSec 8)
        $sw.Stop()
        Write-Line (C ("  ✓ /models 拉取成功: " + $models.Count + " 个模型，耗时 " + $sw.ElapsedMilliseconds + "ms") 'Green')
    } catch {
        $sw.Stop()
        Write-Line (C ("  ! /models 拉取未成功（不影响直接对话）: " + (Format-TruncateWidth $_.Exception.Message 150)) 'Yellow')
    }
    try {
        $res = Invoke-AIATStream -AppState $AppState -Messages @(@{ role = 'user'; content = '只回复两个字: 正常' }) -Effort 'none' -MaxTokens 32
        Write-Line (C ("  ✓ 模型对话成功: " + (Format-TruncateWidth $res.Content 80) + "   延迟=" + $res.TotalMs + "ms   缓存命中=" + $res.CacheHit) 'Green')
    } catch {
        Write-Line (C ("  ✗ 对话测试失败: " + $_.Exception.Message) 'Red')
    }
}

function Invoke-AIATSettingsMenu {
    param($AppState, [string]$ArgText = '')

    # 支持非交互一次性命令: /settings port 8080、/settings protocol anthropic、/settings key xxx 等
    $trim = $ArgText.Trim()
    if ($trim) {
        $kv = $trim -split '\s+', 2
        $k = $kv[0].ToLower()
        $v = if ($kv.Count -gt 1) { $kv[1].Trim() } else { '' }
        $p = Get-AIATEffectiveProfile $AppState
        switch ($k) {
            'protocol' { $p['Protocol'] = ConvertTo-AIATProtocolName $v; $AppState.Protocol = $p['Protocol']; break }
            { $_ -in 'url', 'baseurl', 'base' } { $p['BaseUrl'] = $v; $AppState.BaseUrl = $v; break }
            'port' {
                $pv = 0
                if ($v -and -not [int]::TryParse($v, [ref]$pv)) { Write-Line (C '端口需为 0-65535 整数。' 'Red'); return $false }
                $p['Port'] = $pv; $AppState.Port = $pv; break
            }
            { $_ -in 'key', 'apikey' } { $p['ApiKey'] = $v; $AppState.ApiKey = $v; break }
            'model' { [void](Apply-AIATSelectedModel $AppState $v); return $true }
            'effort' {
                if ($script:EffortLevels -notcontains $v) { Write-Line (C ("思考等级须为: " + ($script:EffortLevels -join '/')) 'Red'); return $false }
                $p['ReasoningEffort'] = $v; $AppState.Effort = $v; break
            }
            'ctx' { $p['ContextWindow'] = [int64]$v; $AppState.ContextWindow = [int64]$v; $AppState.FixedLimits = $true; $p['AutoMaxLimits'] = $false; break }
            'out' { $p['MaxOutputTokens'] = [int]$v; $AppState.MaxOutputTokens = [int]$v; $AppState.FixedLimits = $true; $p['AutoMaxLimits'] = $false; break }
            'context' {
                $cv = $v -split '\s+'
                if ($cv.Count -ge 1 -and $cv[0]) { $p['ContextWindow'] = [int64]$cv[0]; $AppState.ContextWindow = [int64]$cv[0] }
                if ($cv.Count -ge 2 -and $cv[1]) { $p['MaxOutputTokens'] = [int]$cv[1]; $AppState.MaxOutputTokens = [int]$cv[1] }
                $AppState.FixedLimits = $true; $p['AutoMaxLimits'] = $false
                break
            }
            'storage' { [void](Set-AIATStorageDirectory $AppState $v); return $true }
            'steps' { $AppState.MaxAgentSteps = [int]$v; break }
            'tooltimeout' { $AppState.ToolTimeoutSec = [int]$v; $script:AIATToolTimeoutSec = [int]$v; break }
            default {
                Write-Line (C '可快捷设置的项: protocol | url | port | key | model | effort | ctx | out | context <ctx> <out> | storage' 'Yellow')
                Show-AIATSettingsOverview $AppState
                return $false
            }
        }
        Sync-AIATProfileToState $AppState $p
        Show-AIATSettingsOverview $AppState
        return $true
    }

    if ([Console]::IsInputRedirected) {
        Show-AIATSettingsOverview $AppState
        Write-Line (C '  非交互模式可输入 /settings port 8080、/settings key sk-xxx、/models 等直接修改。' 'Gray')
        return $true
    }

    while ($true) {
        Show-AIATSettingsOverview $AppState
        $sel = Read-AIATUserChoice '输入序号修改对应项（也可直接输入 port 8080 / key xxx，输入 q 返回）> '
        if (-not $sel -or -not $sel.Trim() -or $sel.Trim() -eq 'q') { break }
        $sel = $sel.Trim()
        if ($sel -match '\s') {
            [void](Invoke-AIATSettingsMenu -AppState $AppState -ArgText $sel)
            continue
        }
        switch ($sel) {
            '1' {
                $v = Read-AIATUserChoice '新协议 (openai / anthropic / responses / gemini / ollama)> '
                if ($v) {
                    $p = Get-AIATEffectiveProfile $AppState
                    $p['Protocol'] = ConvertTo-AIATProtocolName $v
                    $AppState.Protocol = $p['Protocol']
                    if ($p['Protocol'] -eq 'anthropic' -and $p['BaseUrl'] -like '*openai*') { }
                    Sync-AIATProfileToState $AppState $p
                    Write-Line (C "  ✓ 协议已设为 $($AppState.Protocol)" 'Green')
                }
            }
            '2' {
                $v = Read-AIATUserChoice ("当前接口地址: " + $AppState.BaseUrl + "`n输入新 Base URL (如 https://api.anthropic.com 或 http://192.168.1.50)> ")
                if ($v -and $v.Trim()) {
                    $p = Get-AIATEffectiveProfile $AppState
                    $u = $v.Trim()
                    if ($u -match ':(\d{2,5})(/|$)') { $p['Port'] = [int]$Matches[1]; $AppState.Port = [int]$Matches[1] }
                    $p['BaseUrl'] = $u.TrimEnd('/'); $AppState.BaseUrl = $p['BaseUrl']
                    Sync-AIATProfileToState $AppState $p
                    Write-Line (C "  ✓ Base URL 已更新。" 'Green')
                }
            }
            '3' {
                $v = Read-AIATUserChoice '输入自定义端口 (0 表示自动使用 URL 端口，如 443/80；自定义如 11434 / 8317 / 3000)> '
                if ($null -ne $v) { [void](Invoke-AIATSettingsMenu -AppState $AppState -ArgText ("port " + $v.Trim())) }
            }
            '4' {
                $v = Read-AIATUserChoice '输入 API Key (直接粘贴，只保存在 %USERPROFILE%\.aiat\settings.json，不进入项目目录)> '
                if ($null -ne $v) {
                    $p = Get-AIATEffectiveProfile $AppState
                    $p['ApiKey'] = $v.Trim()
                    $AppState.ApiKey = $p['ApiKey']
                    Save-AIATCurrentProfileToSettings $AppState | Out-Null
                    Write-Line (C ("  ✓ API Key 已更新: " + (Format-AIATKeyMask $p['ApiKey'])) 'Green')
                }
            }
            '5' {
                $v = Read-AIATUserChoice '直接输入模型名，或输入 list 从接口拉取列表选择 (回车取消)> '
                if ($v -and $v.Trim()) {
                    if ($v.Trim() -eq 'list') { [void](Show-AIATModelsAndPick $AppState) }
                    else { [void](Apply-AIATSelectedModel $AppState $v.Trim()) }
                }
            }
            '6' {
                $v = Read-AIATUserChoice ("思考等级 (" + ($script:EffortLevels -join ' / ') + ")> ")
                if ($v) { [void](Invoke-AIATSettingsMenu -AppState $AppState -ArgText ("effort " + $v.Trim())) }
            }
            '7' {
                $p = Get-AIATEffectiveProfile $AppState
                $sub = Read-AIATUserChoice '输入 a=自动取模型最大上限, c=手动改最大上下文, o=手动改最大输出 tokens, b=改压缩预算> '
                if ($sub -eq 'a') {
                    $p['AutoMaxLimits'] = $true; $AppState.FixedLimits = $false
                    [void](Apply-AIATSelectedModel $AppState $p['Model'])
                } elseif ($sub -eq 'c') {
                    $cv = Read-AIATUserChoice '最大上下文 tokens (如 200000 或 1000000)> '
                    if ($cv -match '^\d+$') {
                        $p['ContextWindow'] = [int64]$cv; $AppState.ContextWindow = [int64]$cv
                        $p['AutoMaxLimits'] = $false; $AppState.FixedLimits = $true
                        if ($AppState.Context) { $AppState.Context.BudgetTokens = [int64]$cv }
                        Sync-AIATProfileToState $AppState $p
                        Write-Line (C ("  ✓ 最大上下文已设为 " + $cv + " (已关闭 AutoMax，避免切模型时覆盖)") 'Green')
                    }
                } elseif ($sub -eq 'o') {
                    $ov = Read-AIATUserChoice '最大输出 tokens (如 8192 / 32768 / 65536)> '
                    if ($ov -match '^\d+$') {
                        $p['MaxOutputTokens'] = [int]$ov; $AppState.MaxOutputTokens = [int]$ov
                        $p['AutoMaxLimits'] = $false; $AppState.FixedLimits = $true
                        Sync-AIATProfileToState $AppState $p
                        Write-Line (C ("  ✓ 最大输出 tokens 已设为 " + $ov) 'Green')
                    }
                } elseif ($sub -eq 'b') {
                    $bv = Read-AIATUserChoice ("自动压缩预算 tokens (当前 " + $AppState.Context.BudgetTokens + ")> ")
                    if ($bv -match '^\d+$' -and [int64]$bv -gt 0) {
                        $AppState.Context.BudgetTokens = [int64]$bv
                        Write-Line (C ("  ✓ 压缩预算已设为 " + $bv) 'Green')
                    }
                }
            }
            '8' {
                $v = Read-AIATUserChoice '输入新的存储根目录绝对路径（回车取消），或输入 toggles 切换保存开关> '
                if ($v -and $v.Trim()) {
                    if ($v.Trim() -eq 'toggles') {
                        $AppState.StorageSaveThinking = -not $AppState.StorageSaveThinking
                        $AppState.StorageSaveOutput = -not $AppState.StorageSaveOutput
                        $AppState.StorageSaveWire = -not $AppState.StorageSaveWire
                        $AppState.Context.SaveSession = -not $AppState.Context.SaveSession
                        Save-AIATCurrentProfileToSettings $AppState | Out-Null
                        Write-Line (C ("  已切换保存开关（4 项同步翻转，可在 settings.json 中单独微调）。") 'Yellow')
                    } else { [void](Set-AIATStorageDirectory $AppState $v) }
                }
            }
            '9' {
                $p = Get-AIATEffectiveProfile $AppState
                $sub = Read-AIATUserChoice '输入 h=自定义鉴权头(如 Authorization / x-api-key), x=设置ExtraBody JSON(如 {"reasoning_effort":"low"})> '
                if ($sub -eq 'h') {
                    $h = Read-AIATUserChoice '鉴权请求头名 (回车恢复协议默认)> '
                    $p['AuthHeader'] = ($h -as [string]).Trim()
                    $pre = Read-AIATUserChoice '鉴权前缀 (回车留空=直接放Key；OpenAI 用 Bearer)> '
                    $p['AuthPrefix'] = ($pre -as [string]).Trim()
                    Sync-AIATProfileToState $AppState $p
                } elseif ($sub -eq 'x') {
                    $j = Read-AIATUserChoice '输入 JSON 对象 (回车清空 ExtraBody)> '
                    try {
                        $obj = if ($j -and $j.Trim()) { (ConvertTo-AIATTable ($j | ConvertFrom-Json)) } else { @{} }
                        $p['ExtraBody'] = $obj
                        Sync-AIATProfileToState $AppState $p
                        Write-Line (C '  ✓ ExtraBody 已更新。' 'Green')
                    } catch { Write-Line (C ("  JSON 格式错误: " + $_.Exception.Message) 'Red') }
                }
            }
            '10' {
                $s = Read-AIATSettings
                Set-AIATProfileFromCommand $AppState '' | Out-Null
                $v = Read-AIATUserChoice '输入档案名切换，或输入 new:名字 新建档案 (回车取消)> '
                if ($v -and $v.Trim()) {
                    $vv = $v.Trim()
                    if ($vv.StartsWith('new:')) { [void](Set-AIATProfileFromCommand $AppState ('new ' + $vv.Substring(4))) }
                    else { [void](Set-AIATProfileFromCommand $AppState ('switch ' + $vv)) }
                }
            }
            '11' { Invoke-AIATConnectivityCheck $AppState; [void](Read-AIATUserChoice '按回车继续...') }
            default { Write-Line (C '  无效选项，请输入 1-11 或 q。' 'Yellow') }
        }
    }
    return $true
}
