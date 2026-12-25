# ============================================================================
# AIAT PowerShell CLI — 多协议流式请求核心 (OpenAI / Responses / Anthropic / Gemini / Ollama)
# 使用 .NET Framework HttpClient 流式读取 SSE/NDJSON，支持思考流、正文流、工具调用与实时 HUD
# ============================================================================

Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
$script:HttpClientCache = @{}

function Initialize-AIATHttp([bool]$UseProxy = $false) {
    $key = if ($UseProxy) { 'proxy' } else { 'direct' }
    if ($script:HttpClientCache.ContainsKey($key)) { return $script:HttpClientCache[$key] }
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $UseProxy
    try { $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate } catch { }
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(10)
    $script:HttpClientCache[$key] = $client
    return $client
}

function Get-AIATProfileEffortBudget([string]$Effort) {
    switch ($Effort) {
        'minimal' { return 512 }
        'low'     { return 2048 }
        'medium'  { return 4096 }
        'high'    { return 8192 }
        'xhigh'   { return 12288 }
        'max'     { return 16384 }
        default   { return 2048 }
    }
}

function ConvertTo-AIATTextContent($Content) {
    if ($null -eq $Content) { return '' }
    if ($Content -is [string]) { return $Content }
    $sb = New-Object System.Text.StringBuilder
    foreach ($p in @($Content)) {
        if ($p.text) { [void]$sb.Append([string]$p.text) }
        elseif ($p -is [string]) { [void]$sb.Append($p) }
    }
    return $sb.ToString()
}

function Build-AIATProtocolPayload {
    param(
        [object[]]$Messages,
        [object[]]$Tools,
        [string]$Effort,
        [int]$MaxTokens,
        [double]$Temperature,
        $Profile
    )
    $proto = ConvertTo-AIATProtocolName ([string]$Profile['Protocol'])
    $model = [string]$Profile['Model']
    if ($MaxTokens -le 0) { $MaxTokens = [int]$Profile['MaxOutputTokens'] }
    if ($MaxTokens -le 0) { $MaxTokens = 8192 }

    if ($proto -eq 'anthropic') {
        $sysSb = New-Object System.Text.StringBuilder
        $msgs = New-Object System.Collections.ArrayList
        foreach ($m in $Messages) {
            $role = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
            $content = if ($m -is [hashtable]) { $m['content'] } else { $m.content }
            $toolCalls = $null
            if ($m -is [hashtable]) { $toolCalls = $m['tool_calls'] } else { $toolCalls = $m.tool_calls }
            if ($role -eq 'system') {
                [void]$sysSb.AppendLine((ConvertTo-AIATTextContent $content))
                continue
            }
            if ($role -eq 'tool') {
                $tcId = if ($m -is [hashtable]) { [string]$m['tool_call_id'] } else { [string]$m.tool_call_id }
                $blk = @{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = $tcId; content = (ConvertTo-AIATTextContent $content) }) }
                $prev = if ($msgs.Count -gt 0) { $msgs[$msgs.Count - 1] } else { $null }
                if ($prev -and $prev.role -eq 'user' -and ($prev.content[0].type -eq 'tool_result')) {
                    $prev.content += $blk.content[0]
                } else {
                    [void]$msgs.Add($blk)
                }
                continue
            }
            $blocks = New-Object System.Collections.ArrayList
            $txt = ConvertTo-AIATTextContent $content
            if ($txt.Trim()) { [void]$blocks.Add(@{ type = 'text'; text = $txt }) }
            if ($toolCalls) {
                foreach ($tc in $toolCalls) {
                    $fnName = ''; $argsJson = '{}'; $tcId = ''
                    if ($tc.function) { $fnName = [string]$tc.function.name; $argsJson = [string]$tc.function.arguments }
                    if ($tc.id) { $tcId = [string]$tc.id }
                    $inputObj = @{}
                    try { $inputObj = ($argsJson | ConvertFrom-Json) } catch { $inputObj = @{ raw = $argsJson } }
                    [void]$blocks.Add(@{ type = 'tool_use'; id = $tcId; name = $fnName; input = $inputObj })
                }
            }
            if ($blocks.Count -eq 0) { [void]$blocks.Add(@{ type = 'text'; text = '(空)' }) }
            [void]$msgs.Add(@{ role = $role; content = $blocks })
        }
        $body = @{
            model = $model
            messages = $msgs
            max_tokens = $MaxTokens
            stream = $true
        }
        if ($sysSb.ToString().Trim()) { $body['system'] = $sysSb.ToString().Trim() }
        if ($Temperature -ge 0) { $body['temperature'] = $Temperature }
        if ($Effort -and $Effort -ne 'none' -and $Effort -ne 'auto' -and $Effort -ne 'default') {
            $budget = [Math]::Min((Get-AIATProfileEffortBudget $Effort), [Math]::Max(1024, $MaxTokens - 1024))
            $body['thinking'] = @{ type = 'enabled'; budget_tokens = $budget }
        }
        if ($Tools -and $Tools.Count -gt 0) {
            $tlist = @()
            foreach ($t in $Tools) {
                $fn = if ($t.function) { $t.function } else { $t }
                $tlist += ,@{ name = [string]$fn.name; description = [string]$fn.description; input_schema = $fn.parameters }
            }
            $body['tools'] = $tlist
        }
    }
    elseif ($proto -eq 'gemini') {
        $sysSb = New-Object System.Text.StringBuilder
        $contents = New-Object System.Collections.ArrayList
        $callIdToName = @{}
        foreach ($m in $Messages) {
            $role = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
            $content = if ($m -is [hashtable]) { $m['content'] } else { $m.content }
            if ($role -eq 'system') { [void]$sysSb.AppendLine((ConvertTo-AIATTextContent $content)); continue }
            if ($role -eq 'tool') {
                $tcId = if ($m -is [hashtable]) { [string]$m['tool_call_id'] } else { [string]$m.tool_call_id }
                $fnName = if ($callIdToName.ContainsKey($tcId)) { $callIdToName[$tcId] } else { $tcId }
                $resObj = @{ output = (ConvertTo-AIATTextContent $content) }
                $part = @{ functionResponse = @{ name = $fnName; response = $resObj } }
                if ($contents.Count -gt 0 -and $contents[$contents.Count - 1].role -eq 'user' -and $contents[$contents.Count - 1].parts[0].functionResponse) {
                    $contents[$contents.Count - 1].parts += $part
                } else {
                    [void]$contents.Add(@{ role = 'user'; parts = @($part) })
                }
                continue
            }
            $gRole = if ($role -eq 'assistant') { 'model' } else { 'user' }
            $parts = New-Object System.Collections.ArrayList
            $txt = ConvertTo-AIATTextContent $content
            if ($txt.Trim()) { [void]$parts.Add(@{ text = $txt }) }
            $toolCalls = if ($m -is [hashtable]) { $m['tool_calls'] } else { $m.tool_calls }
            if ($toolCalls) {
                foreach ($tc in $toolCalls) {
                    $fnName = [string]$tc.function.name
                    if ($tc.id) { $callIdToName[[string]$tc.id] = $fnName }
                    $argObj = @{}
                    try { $argObj = ([string]$tc.function.arguments | ConvertFrom-Json) } catch { }
                    [void]$parts.Add(@{ functionCall = @{ name = $fnName; args = $argObj } })
                }
            }
            if ($parts.Count -eq 0) { [void]$parts.Add(@{ text = '' }) }
            [void]$contents.Add(@{ role = $gRole; parts = $parts })
        }
        $gcfg = @{ maxOutputTokens = $MaxTokens }
        if ($Temperature -ge 0) { $gcfg['temperature'] = $Temperature }
        $body = @{ model = $model; contents = $contents; generationConfig = $gcfg }
        if ($sysSb.ToString().Trim()) { $body['systemInstruction'] = @{ parts = @(@{ text = $sysSb.ToString().Trim() }) } }
        if ($Tools -and $Tools.Count -gt 0) {
            $decls = @()
            foreach ($t in $Tools) {
                $fn = if ($t.function) { $t.function } else { $t }
                $decls += ,@{ name = [string]$fn.name; description = [string]$fn.description; parameters = $fn.parameters }
            }
            $body['tools'] = @(@{ functionDeclarations = $decls })
        }
    }
    elseif ($proto -eq 'responses') {
        $inp = New-Object System.Collections.ArrayList
        foreach ($m in $Messages) {
            $role = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
            $content = if ($m -is [hashtable]) { $m['content'] } else { $m.content }
            if ($role -eq 'tool') {
                $tcId = if ($m -is [hashtable]) { [string]$m['tool_call_id'] } else { [string]$m.tool_call_id }
                [void]$inp.Add(@{ type = 'function_call_output'; call_id = $tcId; output = (ConvertTo-AIATTextContent $content) })
                continue
            }
            $txt = ConvertTo-AIATTextContent $content
            if ($txt -or $role -eq 'user' -or $role -eq 'system' -or $role -eq 'developer') {
                $rMap = if ($role -eq 'system') { 'developer' } else { $role }
                [void]$inp.Add(@{ role = $rMap; content = $txt })
            }
            $toolCalls = if ($m -is [hashtable]) { $m['tool_calls'] } else { $m.tool_calls }
            if ($toolCalls) {
                foreach ($tc in $toolCalls) {
                    [void]$inp.Add(@{ type = 'function_call'; call_id = [string]$tc.id; name = [string]$tc.function.name; arguments = [string]$tc.function.arguments })
                }
            }
        }
        $body = @{ model = $model; input = $inp; stream = $true; max_output_tokens = $MaxTokens }
        if ($Temperature -ge 0) { $body['temperature'] = $Temperature }
        if ($Effort -and $Effort -ne 'none' -and $Effort -ne 'default') { $body['reasoning'] = @{ effort = $Effort } }
        if ($Tools -and $Tools.Count -gt 0) {
            $tlist = @()
            foreach ($t in $Tools) {
                $fn = if ($t.function) { $t.function } else { $t }
                $tlist += ,@{ type = 'function'; name = [string]$fn.name; description = [string]$fn.description; parameters = $fn.parameters }
            }
            $body['tools'] = $tlist
        }
    }
    elseif ($proto -eq 'ollama') {
        $ms = New-Object System.Collections.ArrayList
        foreach ($m in $Messages) {
            $role = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
            $content = if ($m -is [hashtable]) { $m['content'] } else { $m.content }
            $item = @{ role = $role; content = (ConvertTo-AIATTextContent $content) }
            $toolCalls = if ($m -is [hashtable]) { $m['tool_calls'] } else { $m.tool_calls }
            if ($role -eq 'tool') { $item['role'] = 'tool' }
            if ($toolCalls) {
                $tls = @()
                foreach ($tc in $toolCalls) {
                    $argsObj = @{}
                    try { $argsObj = ([string]$tc.function.arguments | ConvertFrom-Json) } catch { }
                    $tls += ,@{ function = @{ name = [string]$tc.function.name; arguments = $argsObj } }
                }
                $item['tool_calls'] = $tls
            }
            [void]$ms.Add($item)
        }
        $opts = @{ num_predict = $MaxTokens }
        if ($Temperature -ge 0) { $opts['temperature'] = $Temperature }
        $body = @{ model = $model; messages = $ms; stream = $true; options = $opts }
        if ($Effort -and $Effort -ne 'default') { $body['think'] = ($Effort -ne 'none') }
        if ($Tools -and $Tools.Count -gt 0) {
            $tlist = @()
            foreach ($t in $Tools) { $tlist += ,$t }
            $body['tools'] = $tlist
        }
    }
    else {
        $cleanMsgs = @()
        foreach ($m in $Messages) {
            $role = if ($m -is [hashtable]) { [string]$m['role'] } else { [string]$m.role }
            $contentVal = if ($m -is [hashtable]) { $m['content'] } else { $m.content }
            $contentTxt = ConvertTo-AIATTextContent $contentVal
            $tcsIn = if ($m -is [hashtable]) { $m['tool_calls'] } else { $m.tool_calls }
            $msgH = @{ role = $role; content = $contentTxt }
            if ($role -eq 'tool') {
                $tcid = if ($m -is [hashtable]) { [string]$m['tool_call_id'] } else { [string]$m.tool_call_id }
                $msgH['tool_call_id'] = $tcid
            }
            if ($tcsIn) {
                $tcClean = @()
                foreach ($tc in $tcsIn) {
                    $fnObj = if ($tc.function) { $tc.function } else { $tc['function'] }
                    $tcId = if ($tc.id) { [string]$tc.id } elseif ($tc['id']) { [string]$tc['id'] } else { 'call_' + [guid]::NewGuid().ToString('N').Substring(0,8) }
                    $fName = if ($fnObj.name) { [string]$fnObj.name } elseif ($fnObj['name']) { [string]$fnObj['name'] } else { '' }
                    $fArgs = if ($null -ne $fnObj.arguments) { $fnObj.arguments } else { $fnObj['arguments'] }
                    if ($null -eq $fArgs) { $fArgs = '{}' }
                    elseif ($fArgs -isnot [string]) { $fArgs = (Get-JsonStr $fArgs 20) }
                    $tcClean += ,@{ id = $tcId; type = 'function'; function = @{ name = $fName; arguments = [string]$fArgs } }
                }
                $msgH['tool_calls'] = $tcClean
            }
            $cleanMsgs += ,$msgH
        }
        $body = @{
            model = $model
            messages = $cleanMsgs
            stream = $true
            stream_options = @{ include_usage = $true }
            max_tokens = $MaxTokens
        }
        if ($Temperature -ge 0) { $body['temperature'] = $Temperature }
        if ($Effort -and $Effort -ne 'auto' -and $Effort -ne 'default' -and $Effort -ne '') { $body['reasoning_effort'] = $Effort }
        if ($Tools -and $Tools.Count -gt 0) {
            $tlist = @()
            foreach ($t in $Tools) { $tlist += ,$t }
            $body['tools'] = $tlist
        }
    }
    if ($Profile['ExtraBody']) {
        foreach ($k in $Profile['ExtraBody'].Keys) {
            if (-not ([string]$k).StartsWith('_omit_')) { $body[$k] = $Profile['ExtraBody'][$k] }
        }
        if ($Profile['ExtraBody']['_omit_reasoning']) {
            foreach ($rk in @('reasoning_effort', 'reasoning', 'thinking', 'think')) { [void]$body.Remove($rk) }
        }
        if ($Profile['ExtraBody']['_omit_max_tokens']) { [void]$body.Remove('max_tokens'); [void]$body.Remove('max_output_tokens') }
        if ($Profile['ExtraBody']['_omit_stream_options']) { [void]$body.Remove('stream_options') }
    }
    return $body
}

function Invoke-AIATStream {
    param(
        $AppState,
        [object[]]$Messages,
        [object[]]$Tools = $null,
        [string]$Effort = '',
        [int]$MaxTokens = 0,
        [double]$Temperature = -999,
        [hashtable]$ExtraParams = $null,
        $Renderer = $null
    )
    $cfg = Get-AIATEffectiveProfile $AppState
    if ($Effort) { $effUse = $Effort } else { $effUse = [string]$cfg['ReasoningEffort'] }
    if ($MaxTokens -le 0) { $MaxTokens = [int]$cfg['MaxOutputTokens'] }
    $tempUse = $Temperature
    if ($tempUse -eq -999) { $tempUse = if ($cfg.ContainsKey('Temperature') -and $null -ne $cfg['Temperature']) { [double]$cfg['Temperature'] } else { -1 } }

    $proto = ConvertTo-AIATProtocolName ([string]$cfg['Protocol'])
    $url = Resolve-AIATChatUrl $cfg
    if ($proto -eq 'gemini' -and $cfg['ApiKey'] -and ($cfg['AuthMode'] -eq 'query' -or -not $cfg['AuthHeader'])) {
        if ($url -notmatch '[?&]key=') { $url = $url + '&key=' + $cfg['ApiKey'] }
    }
    $useProxy = [bool]($cfg['UseProxy'])
    $client = Initialize-AIATHttp $useProxy

    $attempt = 0
    $extraBodyOverride = Copy-AIATTable $cfg['ExtraBody']
    $resp = $null
    while ($true) {
        $attempt++
        $cfgAttempt = Copy-AIATTable $cfg
        $cfgAttempt['ExtraBody'] = $extraBodyOverride
        $body = Build-AIATProtocolPayload -Messages $Messages -Tools $Tools -Effort $effUse -MaxTokens $MaxTokens -Temperature $tempUse -Profile $cfgAttempt
        if ($ExtraParams) { foreach ($k in $ExtraParams.Keys) { $body[$k] = $ExtraParams[$k] } }

        $json = Get-JsonStr $body 60
        $content = New-Object System.Net.Http.StringContent($json, [System.Text.Encoding]::UTF8, 'application/json')
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $url)
        $req.Content = $content
        $req.Headers.TryAddWithoutValidation('Accept', 'text/event-stream') | Out-Null
        Add-AIATAuthHeaders $req $cfgAttempt
        $req.Headers.Remove('Accept') | Out-Null
        $req.Headers.TryAddWithoutValidation('Accept', 'text/event-stream') | Out-Null

        $cts = $null
        $token = [System.Threading.CancellationToken]::None
        if ($AppState -and $AppState['CancelFlag']) {
            $cts = New-Object System.Threading.CancellationTokenSource
            $AppState.CancelFlag = $cts
            $token = $cts.Token
        }
        try {
            $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $token).GetAwaiter().GetResult()
        } catch {
            $req.Dispose(); $content.Dispose(); if ($cts) { $cts.Dispose() }
            throw
        }

        if ($resp.IsSuccessStatusCode) { break }

        $errBody = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $code = [int]$resp.StatusCode
        $resp.Dispose(); $req.Dispose(); $content.Dispose(); if ($cts) { $cts.Dispose() }

        # 智能兼容重试：部分上游不支持 reasoning_effort / thinking / stream_options / max_tokens
        if ($attempt -le 3 -and ($code -eq 400 -or $code -eq 404 -or $code -eq 422)) {
            $el = $errBody.ToLowerInvariant()
            if ($el.Contains('reasoning_effort') -or $el.Contains('reasoning') -or $el.Contains('thinking')) {
                $extraBodyOverride['_omit_reasoning'] = $true
                continue
            }
            if ($el.Contains('max_tokens')) {
                $extraBodyOverride['_omit_max_tokens'] = $true
                continue
            }
            if ($el.Contains('stream_options')) {
                $extraBodyOverride['_omit_stream_options'] = $true
                continue
            }
        }
        throw ("HTTP $code  端点=$url`n$errBody")
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $ttftMs = 0
    $firstOutMs = 0
    $reasoningSb = New-Object System.Text.StringBuilder
    $answerSb = New-Object System.Text.StringBuilder
    $usagePrompt = 0; $usageHit = 0; $usageMiss = 0; $usageOut = 0; $usageThink = 0; $usageFound = $false
    $evalDurNs = [int64]0
    $finish = ''
    $modelOut = [string]$cfg['Model']
    $toolMap = @{}
    $outChars = 0
    $lastHudMs = [int64]0
    $hudInterval = 150
    if ($AppState -and $AppState['HudRefreshMs'] -and [int]$AppState.HudRefreshMs -ge 30) { $hudInterval = [int]$AppState.HudRefreshMs }

    $stream = $null
    $sr = $null
    $cancelled = $false
    try {
        $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $sr = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        while (-not $sr.EndOfStream) {
            if ($AppState -and $AppState['CancelFlag'] -and $AppState.CancelFlag.IsCancellationRequested) {
                $cancelled = $true; break
            }
            $line = $sr.ReadLine()
            if ($null -eq $line) { break }
            $tline = $line.Trim()
            if (-not $tline) { continue }
            $data = $null
            if ($tline.StartsWith('data:')) { $data = $tline.Substring(5).Trim() }
            elseif ($tline.StartsWith('{')) { $data = $tline }
            if (-not $data -or $data -eq '[DONE]') {
                if ($data -eq '[DONE]') { break }
                continue
            }
            $j = $null
            try { $j = $data | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            $nowMs = $sw.ElapsedMilliseconds

            # ---- 按协议抽取增量文本与 usage ----
            $rTexts = New-Object System.Collections.ArrayList
            $cTexts = New-Object System.Collections.ArrayList
            $tcsThis = New-Object System.Collections.ArrayList

            if ($proto -eq 'anthropic') {
                $etype = [string]$j.type
                if ($etype -eq 'message_start' -and $j.message -and $j.message.usage) {
                    $u = $j.message.usage
                    if ($u.input_tokens) { $usagePrompt += [int64]$u.input_tokens; $usageFound = $true }
                    if ($u.cache_read_input_tokens) { $usageHit += [int64]$u.cache_read_input_tokens }
                    if ($u.cache_creation_input_tokens) { $usageMiss += [int64]$u.cache_creation_input_tokens }
                }
                elseif ($etype -eq 'content_block_start' -and $j.content_block) {
                    if ($j.content_block.type -eq 'tool_use') {
                        $tcsThis.Add(@{ index = [int]$j.index; id = [string]$j.content_block.id; name = [string]$j.content_block.name; args = '' })
                    }
                }
                elseif ($etype -eq 'content_block_delta' -and $j.delta) {
                    if ($j.delta.type -eq 'thinking_delta' -and $j.delta.thinking) { [void]$rTexts.Add([string]$j.delta.thinking) }
                    elseif ($j.delta.type -eq 'text_delta' -and $j.delta.text) { [void]$cTexts.Add([string]$j.delta.text) }
                    elseif ($j.delta.type -eq 'input_json_delta' -and $null -ne $j.delta.partial_json) {
                        $tcsThis.Add(@{ index = [int]$j.index; id = ''; name = ''; args = [string]$j.delta.partial_json })
                    }
                }
                elseif ($etype -eq 'message_delta') {
                    if ($j.delta -and $j.delta.stop_reason) { $finish = [string]$j.delta.stop_reason }
                    if ($j.usage -and $j.usage.output_tokens) { $usageOut = [int64]$j.usage.output_tokens; $usageFound = $true }
                }
            }
            elseif ($proto -eq 'gemini') {
                if ($j.modelVersion) { $modelOut = [string]$j.modelVersion }
                $cand = @($j.candidates) | Select-Object -First 1
                if ($cand) {
                    if ($cand.finishReason) { $finish = [string]$cand.finishReason }
                    if ($cand.content -and $cand.content.parts) {
                        foreach ($p in $cand.content.parts) {
                            if ($p.thought -eq $true -and $p.text) { [void]$rTexts.Add([string]$p.text) }
                            elseif ($p.text) { [void]$cTexts.Add([string]$p.text) }
                            if ($p.functionCall) {
                                $argsJ = Get-JsonStr $p.functionCall.args 30
                                $tcsThis.Add(@{ index = $toolMap.Count; id = "call_$($toolMap.Count)_$([Guid]::NewGuid().ToString('N').Substring(0,6))"; name = [string]$p.functionCall.name; args = $argsJ; replace = $true })
                            }
                        }
                    }
                }
                if ($j.usageMetadata) {
                    $um = $j.usageMetadata
                    $usageFound = $true
                    if ($um.promptTokenCount) { $usagePrompt = [int64]$um.promptTokenCount }
                    if ($um.cachedContentTokenCount) { $usageHit = [int64]$um.cachedContentTokenCount }
                    if ($um.candidatesTokenCount) { $usageOut = [int64]$um.candidatesTokenCount }
                    if ($um.thoughtsTokenCount) { $usageThink = [int64]$um.thoughtsTokenCount }
                }
            }
            elseif ($proto -eq 'ollama') {
                if ($j.model) { $modelOut = [string]$j.model }
                if ($j.message) {
                    if ($j.message.thinking) { [void]$rTexts.Add([string]$j.message.thinking) }
                    if ($j.message.content) { [void]$cTexts.Add([string]$j.message.content) }
                    if ($j.message.tool_calls) {
                        foreach ($tc in $j.message.tool_calls) {
                            $fnN = [string]$tc.function.name
                            $aJ = if ($tc.function.arguments -is [string]) { [string]$tc.function.arguments } else { (Get-JsonStr $tc.function.arguments 20) }
                            $tcsThis.Add(@{ index = $toolMap.Count; id = "ollama_$($toolMap.Count)"; name = $fnN; args = $aJ; replace = $true })
                        }
                    }
                }
                if ($j.done) {
                    if ($j.done_reason) { $finish = [string]$j.done_reason }
                    if ($j.prompt_eval_count) { $usagePrompt = [int64]$j.prompt_eval_count; $usageFound = $true }
                    if ($j.prompt_eval_cached_count) { $usageHit = [int64]$j.prompt_eval_cached_count }
                    if ($j.eval_count) { $usageOut = [int64]$j.eval_count }
                    if ($j.eval_duration) { $evalDurNs = [int64]$j.eval_duration }
                }
            }
            elseif ($proto -eq 'responses') {
                $etype = [string]$j.type
                if ($etype -eq 'response.reasoning_text.delta' -or $etype -eq 'response.reasoning_summary_text.delta') {
                    if ($j.delta) { [void]$rTexts.Add([string]$j.delta) }
                }
                elseif ($etype -eq 'response.output_text.delta') {
                    if ($j.delta) { [void]$cTexts.Add([string]$j.delta) }
                }
                elseif ($etype -eq 'response.output_item.added' -and $j.item -and $j.item.type -eq 'function_call') {
                    $tcsThis.Add(@{ index = [int]$j.output_index; id = [string]$j.item.call_id; name = [string]$j.item.name; args = ''; openResp = $true })
                }
                elseif ($etype -eq 'response.function_call_arguments.delta') {
                    $tcsThis.Add(@{ index = [int]$j.output_index; id = ''; name = ''; args = [string]$j.delta })
                }
                elseif ($etype -eq 'response.completed' -or $etype -eq 'response.done') {
                    if ($j.response -and $j.response.usage) {
                        $u = $j.response.usage; $usageFound = $true
                        if ($u.input_tokens) { $usagePrompt = [int64]$u.input_tokens }
                        if ($u.cached_tokens) { $usageHit = [int64]$u.cached_tokens }
                        elseif ($u.input_tokens_details -and $u.input_tokens_details.cached_tokens) { $usageHit = [int64]$u.input_tokens_details.cached_tokens }
                        if ($u.output_tokens) { $usageOut = [int64]$u.output_tokens }
                        if ($u.output_tokens_details -and $u.output_tokens_details.reasoning_tokens) { $usageThink = [int64]$u.output_tokens_details.reasoning_tokens }
                    }
                }
            }
            else {
                # OpenAI Chat Completions
                if ($j.model) { $modelOut = [string]$j.model }
                if ($j.usage) {
                    $u = $j.usage; $usageFound = $true
                    if ($u.prompt_tokens) { $usagePrompt = [int64]$u.prompt_tokens }
                    if ($u.prompt_cache_hit_tokens) { $usageHit = [int64]$u.prompt_cache_hit_tokens }
                    elseif ($u.prompt_tokens_details -and $u.prompt_tokens_details.cached_tokens) { $usageHit = [int64]$u.prompt_tokens_details.cached_tokens }
                    elseif ($u.cached_tokens) { $usageHit = [int64]$u.cached_tokens }
                    if ($u.prompt_cache_miss_tokens) { $usageMiss = [int64]$u.prompt_cache_miss_tokens }
                    if ($u.completion_tokens) { $usageOut = [int64]$u.completion_tokens }
                    if ($u.completion_thinking_tokens) { $usageThink = [int64]$u.completion_thinking_tokens }
                    elseif ($u.completion_tokens_details -and $u.completion_tokens_details.reasoning_tokens) { $usageThink = [int64]$u.completion_tokens_details.reasoning_tokens }
                }
                $choice = $null
                if ($j.choices) { $choice = @($j.choices) | Select-Object -First 1 }
                if ($choice) {
                    if ($choice.finish_reason) { $finish = [string]$choice.finish_reason }
                    $d = $choice.delta
                    if ($d) {
                        if ($d.PSObject.Properties['reasoning_content'] -and $d.reasoning_content) { [void]$rTexts.Add([string]$d.reasoning_content) }
                        elseif ($d.PSObject.Properties['reasoning'] -and $d.reasoning) { [void]$rTexts.Add([string]$d.reasoning) }
                        if ($d.PSObject.Properties['content'] -and $d.content) { [void]$cTexts.Add([string]$d.content) }
                        if ($d.PSObject.Properties['tool_calls'] -and $d.tool_calls) {
                            foreach ($tc in $d.tool_calls) {
                                $ti = 0
                                if ($tc.PSObject.Properties['index'] -and $null -ne $tc.index) { $ti = [int]$tc.index } else { $ti = $toolMap.Count }
                                $tid = if ($tc.id) { [string]$tc.id } else { '' }
                                $tn = if ($tc.function -and $tc.function.name) { [string]$tc.function.name } else { '' }
                                $ta = if ($tc.function -and $null -ne $tc.function.arguments) { [string]$tc.function.arguments } else { '' }
                                $tcsThis.Add(@{ index = $ti; id = $tid; name = $tn; args = $ta })
                            }
                        }
                    }
                }
            }

            # ---- 累计工具调用片段 ----
            foreach ($t in $tcsThis) {
                $idx = [int]$t.index
                if (-not $toolMap.ContainsKey($idx)) { $toolMap[$idx] = @{ id = ''; type = 'function'; fnName = ''; args = '' } }
                if ($t.id) { $toolMap[$idx].id = [string]$t.id }
                if ($t.name) { $toolMap[$idx].fnName += [string]$t.name }
                if ($t['openResp'] -and -not $t.args) { $toolMap[$idx].args = '' }
                if ($t.args) {
                    if ($t['replace']) { $toolMap[$idx].args = [string]$t.args }
                    else { $toolMap[$idx].args += [string]$t.args }
                }
            }

            $hasOut = ($rTexts.Count -gt 0 -or $cTexts.Count -gt 0 -or $tcsThis.Count -gt 0)
            if ($hasOut -and $ttftMs -eq 0) { $ttftMs = $nowMs }
            if (($rTexts.Count -gt 0 -or $cTexts.Count -gt 0) -and $firstOutMs -eq 0) { $firstOutMs = $nowMs }

            if ($rTexts.Count -gt 0) {
                $rt = ($rTexts -join '')
                [void]$reasoningSb.Append($rt)
                if ($Renderer) { Write-AIATThinkingDelta $Renderer $rt }
                if ($AppState -and $AppState.StorageSaveThinking -and $AppState.Context) { Write-AIATLiveStreamFile $AppState $rt 'thinking' }
            }
            if ($cTexts.Count -gt 0) {
                $ct = ($cTexts -join '')
                [void]$answerSb.Append($ct)
                $outChars += $ct.Length
                if ($Renderer) { Write-AIATAnswerDelta $Renderer $ct }
                if ($AppState -and $AppState.StorageSaveOutput -and $AppState.Context) { Write-AIATLiveStreamFile $AppState $ct 'output' }
            }

            # ---- 实时 HUD 刷新（思考流未出正文时也实时更新累计 token 估算与速率） ----
            $canRefreshHud = ($AppState -and -not $AppState.ContainsKey('HudEnabled')) -or ($AppState -and $AppState.HudEnabled)
            if ($canRefreshHud -and ($nowMs - $lastHudMs) -ge $hudInterval) {
                $lastHudMs = $nowMs
                $estOutSoFar = if ($usageOut -gt 0) { $usageOut } else { [Math]::Max(1, [int](($reasoningSb.Length + $answerSb.Length) * 0.3)) }
                $secSoFar = [Math]::Max(0.05, ($nowMs - [Math]::Max(0, $firstOutMs)) / 1000.0)
                $tpsSoFar = if ($evalDurNs -gt 0) { ($usageOut * 1000000000.0 / $evalDurNs) } elseif ($firstOutMs -gt 0) { ($estOutSoFar / $secSoFar) } else { 0 }
                $inTok = if ($usagePrompt -gt 0) { $usagePrompt } elseif ($Renderer -and $Renderer.PromptTokEst -gt 0) { $Renderer.PromptTokEst } else { 0 }
                $ctxUsed = [Math]::Max($inTok, ($AppState.Context.LastCtxTok)) + $estOutSoFar
                $baseTot = if ($Renderer -and $Renderer.TurnBaseTotal -gt 0) { $Renderer.TurnBaseTotal } else { 0 }
                $cumTok = $baseTot + $inTok + $estOutSoFar
                if ($Renderer) { Update-AIATLiveHud $Renderer $ctxUsed $inTok $estOutSoFar $usageHit $tpsSoFar $nowMs $ttftMs $true $cumTok }
            }
        }
    } finally {
        if ($sr) { $sr.Dispose() }
        if ($stream) { $stream.Dispose() }
        if ($resp) { $resp.Dispose() }
    }
    $sw.Stop()
    Complete-AIATLiveStreamFile $AppState

    $toolCalls = @()
    foreach ($k in ($toolMap.Keys | Sort-Object)) {
        $t = $toolMap[$k]
        $argsClean = $t.args
        if (-not $argsClean -or -not $argsClean.Trim()) { $argsClean = '{}' }
        $toolCalls += ,@{
            id       = $(if ($t.id) { $t.id } else { "call_$k" })
            type     = 'function'
            function = @{ name = $t.fnName; arguments = $argsClean }
        }
    }

    $outTok = $usageOut
    if ($outTok -le 0 -and $answerSb.Length -gt 0) { $outTok = [Math]::Max(1, [int]($answerSb.Length * 0.4)) }
    $genSec = [Math]::Max(0.05, ($sw.ElapsedMilliseconds - $ttftMs) / 1000.0)
    $tps = if ($evalDurNs -gt 0) { ($outTok * 1000000000.0 / $evalDurNs) } elseif ($outTok -gt 0) { $outTok / $genSec } else { 0 }
    if ($usageMiss -le 0 -and $usagePrompt -gt 0) { $usageMiss = [Math]::Max(0, $usagePrompt - $usageHit) }
    if ($usageMiss -le 0 -and $usagePrompt -gt 0 -and $usageHit -eq 0) { $usageMiss = $usagePrompt }

    return @{
        Content       = $answerSb.ToString()
        Reasoning     = $reasoningSb.ToString()
        ToolCalls     = $toolCalls
        FinishReason  = $(if ($cancelled) { 'cancelled' } else { $finish })
        Model         = $modelOut
        Protocol      = $proto
        TotalMs       = $sw.ElapsedMilliseconds
        TTFTMs        = $ttftMs
        PromptTokens  = $usagePrompt
        CacheHit      = $usageHit
        CacheMiss     = $usageMiss
        OutTokens     = $outTok
        ThinkTokens   = $usageThink
        TokensPerSec  = [Math]::Round($tps, 2)
        OutChars      = $outChars
        Cancelled     = $cancelled
    }
}
