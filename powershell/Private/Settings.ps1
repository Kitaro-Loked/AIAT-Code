# ============================================================================
# AIAT PowerShell CLI — 多协议接口配置、端口/密钥管理、模型目录与上下文上限解析
# 支持协议:
#   openai     OpenAI Chat Completions (/v1/chat/completions, 兼容 DeepSeek/通义/Kimi/硅基等)
#   responses  OpenAI Responses API (/v1/responses)
#   anthropic  Anthropic Messages (/v1/messages)
#   gemini     Google Gemini generateContent (streamGenerateContent?alt=sse)
#   ollama     Ollama 原生 (/api/chat, /api/tags)
# ============================================================================

function Get-AIATUserSettingsPath {
    if ($script:UserSettingsFileOverride) { return $script:UserSettingsFileOverride }
    return (Join-Path $env:USERPROFILE '.aiat\settings.json')
}

function Get-AIATKnownModelLimits {
    param([string]$ModelName)
    $m = ($ModelName -as [string]); if (-not $m) { $m = '' }
    $ml = $m.ToLowerInvariant()
    $pairs = @(
        @{ pat = '*gpt-4o-mini*'; ctx = 1000000;  out = 131072; tag = '内置目录: GPT-4o mini' },
        @{ pat = '*deepseek*';           ctx = 131072;   out = 65536;  tag = '内置目录: DeepSeek 兼容模型' },
        @{ pat = '*gpt-5*';              ctx = 400000;   out = 128000; tag = '内置目录: OpenAI GPT-5 系列' },
        @{ pat = '*o3*';                 ctx = 200000;   out = 100000; tag = '内置目录: OpenAI o3 系列' },
        @{ pat = '*gpt-4.1*';            ctx = 1047576;  out = 32768;  tag = '内置目录: OpenAI GPT-4.1' },
        @{ pat = '*gpt-4o*';             ctx = 128000;   out = 16384;  tag = '内置目录: OpenAI GPT-4o' },
        @{ pat = '*claude-opus-4*';      ctx = 200000;   out = 32000;  tag = '内置目录: Claude Opus 4' },
        @{ pat = '*claude-sonnet-4*';    ctx = 200000;   out = 64000;  tag = '内置目录: Claude Sonnet 4' },
        @{ pat = '*claude-3-5*';         ctx = 200000;   out = 8192;   tag = '内置目录: Claude 3.5' },
        @{ pat = '*claude*';             ctx = 200000;   out = 8192;   tag = '内置目录: Claude 兼容默认' },
        @{ pat = '*gemini*2.5*';         ctx = 1048576;  out = 65536;  tag = '内置目录: Gemini 2.5' },
        @{ pat = '*gemini*';             ctx = 1048576;  out = 8192;   tag = '内置目录: Gemini 默认' },
        @{ pat = '*qwen*';               ctx = 131072;   out = 32768;  tag = '内置目录: Qwen 通义' },
        @{ pat = '*glm-4*';              ctx = 131072;   out = 16384;  tag = '内置目录: GLM-4' },
        @{ pat = '*kimi*';               ctx = 262144;   out = 32768;  tag = '内置目录: Kimi' },
        @{ pat = '*moonshot*';           ctx = 131072;   out = 16384;  tag = '内置目录: Moonshot' }
    )
    foreach ($p in $pairs) {
        if ($ml -like $p.pat) { return @{ ContextWindow = [int64]$p.ctx; MaxOutputTokens = [int]$p.out; Source = $p.tag } }
    }
    return @{ ContextWindow = [int64]131072; MaxOutputTokens = [int]8192; Source = '通用保守默认 (131072 / 8192)' }
}

function ConvertTo-AIATProtocolName {
    param([string]$Name)
    if (-not $Name) { return 'openai' }
    switch ($Name.Trim().ToLowerInvariant()) {
        'anthropic' { return 'anthropic' }
        'claude'    { return 'anthropic' }
        'a'         { return 'anthropic' }
        'messages'  { return 'anthropic' }
        'gemini'    { return 'gemini' }
        'google'    { return 'gemini' }
        'ollama'    { return 'ollama' }
        'responses' { return 'responses' }
        'resp'      { return 'responses' }
        default     { return 'openai' }
    }
}

function Copy-AIATTable($Obj) {
    if ($null -eq $Obj) { return @{} }
    if ($Obj -is [hashtable]) {
        $h = @{}
        foreach ($k in $Obj.Keys) { $h[$k] = Copy-AIATTable $Obj[$k] }
        return $h
    }
    if ($Obj -is [System.Collections.IList] -and -not ($Obj -is [string])) {
        $arr = @()
        foreach ($x in $Obj) { $arr += ,(Copy-AIATTable $x) }
        return ,$arr
    }
    return $Obj
}

function ConvertTo-AIATTable($Obj) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($pr in $Obj.PSObject.Properties) { $h[$pr.Name] = ConvertTo-AIATTable $pr.Value }
        return $h
    }
    if ($Obj -is [hashtable]) {
        $h = @{}
        foreach ($k in $Obj.Keys) { $h[$k] = ConvertTo-AIATTable $Obj[$k] }
        return $h
    }
    if ($Obj -is [System.Collections.IEnumerable] -and -not ($Obj -is [string])) {
        $arr = @()
        foreach ($x in $Obj) { $arr += ,(ConvertTo-AIATTable $x) }
        return ,$arr
    }
    return $Obj
}

function New-AIATDefaultProfile {
    param([string]$Name = 'default')
    $base = 'https://api.openai.com/v1'
    $model = 'gpt-4o-mini'
    $key = ''
    $lim = Get-AIATKnownModelLimits $model
    return @{
        Name            = $Name
        Protocol        = 'openai'
        BaseUrl         = $base
        Port            = 0
        ApiKey          = $key
        Model           = $model
        ReasoningEffort = 'low'
        ContextWindow   = [int64]$lim.ContextWindow
        MaxOutputTokens = [int]$lim.MaxOutputTokens
        AutoMaxLimits   = $true
        AuthMode        = 'auto'
        AuthHeader      = ''
        AuthPrefix      = ''
        Headers         = @{}
        ExtraBody       = @{}
        Temperature     = -1
    }
}

function Read-AIATSettings {
    $path = Get-AIATUserSettingsPath
    $s = $null
    if (Test-Path $path) {
        try {
            $raw = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json
            $s = ConvertTo-AIATTable $raw
        } catch { $s = $null }
    }
    if (-not $s -or -not ($s -is [hashtable])) {
        $s = @{ Version = 1; ActiveProfile = 'default'; Profiles = @{} }
    }
    if (-not $s.ContainsKey('Version')) { $s['Version'] = 1 }
    if (-not $s.ContainsKey('Profiles') -or -not ($s.Profiles -is [hashtable])) { $s['Profiles'] = @{} }
    if (-not $s.ContainsKey('ActiveProfile') -or -not $s.ActiveProfile) { $s['ActiveProfile'] = 'default' }
    if (-not $s.ContainsKey('Storage') -or -not ($s.Storage -is [hashtable])) {
        $s['Storage'] = @{ Dir = ''; SaveThinking = $true; SaveWireLog = $true; SaveSession = $true; SaveOutput = $true }
    } else {
        foreach ($pair in @(@('SaveThinking', $true), @('SaveWireLog', $true), @('SaveSession', $true), @('SaveOutput', $true))) {
            if (-not $s.Storage.ContainsKey($pair[0])) { $s.Storage[$pair[0]] = $pair[1] }
        }
    }
    if (-not $s.ContainsKey('Ui') -or -not ($s.Ui -is [hashtable])) {
        $s['Ui'] = @{ HudEnabled = $true; HudRefreshMs = 120; ShowFooterBar = $true }
    } else {
        if (-not $s.Ui.ContainsKey('HudEnabled')) { $s.Ui['HudEnabled'] = $true }
        if (-not $s.Ui.ContainsKey('HudRefreshMs')) { $s.Ui['HudRefreshMs'] = 120 }
        if (-not $s.Ui.ContainsKey('ShowFooterBar')) { $s.Ui['ShowFooterBar'] = $true }
    }
    if (-not $s.ContainsKey('Compact') -or -not ($s.Compact -is [hashtable])) {
        $s['Compact'] = @{ Enabled = $true; ThresholdRatio = 0.5; RetainRatio = 0.16 }
    } else {
        if (-not $s.Compact.ContainsKey('Enabled')) { $s.Compact['Enabled'] = $true }
        if (-not $s.Compact.ContainsKey('ThresholdRatio')) { $s.Compact['ThresholdRatio'] = 0.5 }
        if (-not $s.Compact.ContainsKey('RetainRatio')) { $s.Compact['RetainRatio'] = 0.16 }
    }
    foreach ($k in @($s.Profiles.Keys)) {
        $p = $s.Profiles[$k]
        if (-not ($p -is [hashtable])) { $s.Profiles[$k] = New-AIATDefaultProfile $k; continue }
        $def = New-AIATDefaultProfile $k
        foreach ($dk in $def.Keys) {
            if (-not $p.ContainsKey($dk) -or $null -eq $p[$dk]) {
                if ($dk -eq 'ApiKey' -and $s.Profiles.Count -gt 0) { $p[$dk] = '' } else { $p[$dk] = $def[$dk] }
            }
        }
        $p['Protocol'] = ConvertTo-AIATProtocolName ([string]$p.Protocol)
        $p['ContextWindow'] = [int64]$p.ContextWindow
        $p['MaxOutputTokens'] = [int]$p.MaxOutputTokens
        $p['Port'] = [int]$p.Port
        if (-not ($p.Headers -is [hashtable])) { $p.Headers = @{} }
        if (-not ($p.ExtraBody -is [hashtable])) { $p.ExtraBody = @{} }
        $p['Name'] = $k
    }
    return $s
}

function Write-AIATSettings {
    param($Settings)
    $path = Get-AIATUserSettingsPath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = Get-JsonStr $Settings 40
    $tmp = "$path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force $tmp $path
    return $path
}

function Get-AIATActiveProfile {
    param($Settings, [string]$ProfileName = '')
    $name = if ($ProfileName) { $ProfileName } else { [string]$Settings.ActiveProfile }
    if (-not $name) { $name = 'default' }
    if (-not $Settings.Profiles.ContainsKey($name)) {
        $Settings.Profiles[$name] = New-AIATDefaultProfile $name
    }
    $p = Copy-AIATTable $Settings.Profiles[$name]
    $p['Name'] = $name
    $p['Protocol'] = ConvertTo-AIATProtocolName ([string]$p['Protocol'])
    return $p
}

function Get-AIATEffectiveProfile($AppState) {
    $p = $null
    if ($AppState -and $AppState['Profile'] -and ($AppState.Profile -is [hashtable])) {
        $p = Copy-AIATTable $AppState.Profile
    } else {
        $p = New-AIATDefaultProfile 'default'
    }
    if ($AppState) {
        if ($AppState['Model'] -and $AppState.Model) { $p['Model'] = [string]$AppState.Model }
        if ($AppState['BaseUrl'] -and $AppState.BaseUrl) { $p['BaseUrl'] = [string]$AppState.BaseUrl }
        if ($AppState.ContainsKey('Port') -and $AppState.Port -ge 0) { $p['Port'] = [int]$AppState.Port }
        if ($AppState['ApiKey']) { $p['ApiKey'] = [string]$AppState.ApiKey }
        if ($AppState['Protocol']) { $p['Protocol'] = ConvertTo-AIATProtocolName ([string]$AppState.Protocol) }
        if ($AppState['MaxOutputTokens'] -and [int]$AppState.MaxOutputTokens -gt 0) { $p['MaxOutputTokens'] = [int]$AppState.MaxOutputTokens }
        if ($AppState['ContextWindow'] -and [int64]$AppState.ContextWindow -gt 0) { $p['ContextWindow'] = [int64]$AppState.ContextWindow }
    }
    if (-not ($p['Headers'] -is [hashtable])) { $p['Headers'] = @{} }
    if (-not ($p['ExtraBody'] -is [hashtable])) { $p['ExtraBody'] = @{} }
    $p['Protocol'] = ConvertTo-AIATProtocolName ([string]$p['Protocol'])
    return $p
}

function Resolve-AIATBaseWithPort {
    param([string]$BaseUrl, [int]$Port = 0)
    $b = ($BaseUrl -as [string]); if (-not $b) { $b = 'https://api.openai.com/v1' }
    $b = $b.Trim()
    if ($Port -gt 0) {
        try {
            $ub = New-Object System.UriBuilder($b)
            $ub.Port = $Port
            $b = $ub.Uri.AbsoluteUri.TrimEnd('/')
        } catch { }
    }
    return $b.TrimEnd('/')
}

function Resolve-AIATChatUrl($Profile) {
    $proto = ConvertTo-AIATProtocolName ([string]$Profile['Protocol'])
    $base = Resolve-AIATBaseWithPort ([string]$Profile['BaseUrl']) ([int]($Profile['Port']))
    $model = [string]$Profile['Model']
    switch ($proto) {
        'anthropic' {
            if ($base.EndsWith('/v1')) { return "$base/messages" }
            if ($base.EndsWith('/v1/messages')) { return $base }
            return "$base/v1/messages"
        }
        'gemini' {
            $b = $base
            if ($b -match 'models/.+:(streamGenerateContent|generateContent)') { return $b }
            if ($b.EndsWith('/v1beta')) { return "$b/models/${model}:streamGenerateContent?alt=sse" }
            return "$b/v1beta/models/${model}:streamGenerateContent?alt=sse"
        }
        'ollama' {
            if ($base.EndsWith('/api/chat')) { return $base }
            return "$base/api/chat"
        }
        'responses' {
            if ($base.EndsWith('/responses')) { return $base }
            if ($base.EndsWith('/v1')) { return "$base/responses" }
            return "$base/v1/responses"
        }
        default {
            if ($base.EndsWith('/chat/completions')) { return $base }
            if ($base.EndsWith('/v1')) { return "$base/chat/completions" }
            return "$base/v1/chat/completions"
        }
    }
}

function Resolve-AIATModelsListUrl($Profile) {
    $proto = ConvertTo-AIATProtocolName ([string]$Profile['Protocol'])
    $base = Resolve-AIATBaseWithPort ([string]$Profile['BaseUrl']) ([int]($Profile['Port']))
    switch ($proto) {
        'gemini' { return $(if ($base.EndsWith('/v1beta')) { "$base/models" } else { "$base/v1beta/models" }) }
        'ollama' { return $(if ($base.EndsWith('/api')) { "$base/tags" } else { "$base/api/tags" }) }
        default  {
            if ($base.EndsWith('/models')) { return $base }
            if ($base.EndsWith('/v1')) { return "$base/models" }
            return "$base/v1/models"
        }
    }
}

function Add-AIATHttpHeader($Request, [string]$Name, [string]$Value) {
    if (-not $Value) { return }
    try { [void]$Request.Headers.TryAddWithoutValidation($Name, $Value) } catch { }
}

function Add-AIATAuthHeaders {
    param($Request, $Profile, [switch]$ForModelsList)
    $proto = ConvertTo-AIATProtocolName ([string]$Profile['Protocol'])
    $key = [string]$Profile['ApiKey']
    Add-AIATHttpHeader $Request 'User-Agent' 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AIAT-CLI/1.1'
    Add-AIATHttpHeader $Request 'Accept' 'application/json'
    $customHdr = [string]$Profile['AuthHeader']
    $prefix = [string]$Profile['AuthPrefix']
    if ($customHdr) {
        $val = if ($prefix) { "$prefix $key" } else { $key }
        if ($key) { Add-AIATHttpHeader $Request $customHdr $val }
    } else {
        switch ($proto) {
            'anthropic' {
                if ($key) { Add-AIATHttpHeader $Request 'x-api-key' $key }
                Add-AIATHttpHeader $Request 'anthropic-version' '2023-06-01'
                Add-AIATHttpHeader $Request 'anthropic-dangerous-direct-browser-access' 'true'
            }
            'gemini' {
                if ($key) { Add-AIATHttpHeader $Request 'x-goog-api-key' $key }
            }
            default {
                if ($key) {
                    $p = if ($prefix) { $prefix } else { 'Bearer' }
                    Add-AIATHttpHeader $Request 'Authorization' "$p $key"
                }
            }
        }
    }
    if ($Profile['Headers']) {
        foreach ($hk in $Profile['Headers'].Keys) { Add-AIATHttpHeader $Request ([string]$hk) ([string]$Profile['Headers'][$hk]) }
    }
}

function Invoke-AIATHttpGetJson {
    param([string]$Url, $Profile, [int]$TimeoutSec = 12, [switch]$SkipAuth)
    $client = Initialize-AIATHttp ([bool]($Profile -and $Profile['UseProxy']))
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)
    if (-not $SkipAuth) { Add-AIATAuthHeaders $req $Profile -ForModelsList }
    $req.Headers.TryAddWithoutValidation('Accept', 'application/json') | Out-Null
    $cts = New-Object System.Threading.CancellationTokenSource([TimeSpan]::FromSeconds($TimeoutSec))
    try {
        $resp = $client.SendAsync($req, $cts.Token).GetAwaiter().GetResult()
        $txt = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if (-not $resp.IsSuccessStatusCode) {
            throw "HTTP $([int]$resp.StatusCode) $($resp.ReasonPhrase): $($txt.Substring(0, [Math]::Min(200, $txt.Length)))"
        }
        return (ConvertTo-AIATTable ($txt | ConvertFrom-Json))
    } finally {
        $req.Dispose(); $cts.Dispose()
    }
}

function Get-AIATRemoteModels {
    param($Profile, [int]$TimeoutSec = 12)
    $proto = ConvertTo-AIATProtocolName ([string]$Profile['Protocol'])
    $url = Resolve-AIATModelsListUrl $Profile
    if ($proto -eq 'gemini' -and $Profile['ApiKey']) {
        $url = $url + "?key=$($Profile['ApiKey'])"
    }
    $res = Invoke-AIATHttpGetJson -Url $url -Profile $Profile -TimeoutSec $TimeoutSec
    $out = @()
    if ($proto -eq 'ollama') {
        $items = if ($res.models) { @($res.models) } else { @() }
        foreach ($it in $items) {
            $id = if ($it.name) { [string]$it.name } else { [string]$it.model }
            $ctx = 131072
            if ($it.details -and $it.details.context_length) { $ctx = [int64]$it.details.context_length }
            $out += ,@{ Id = $id; ContextWindow = $ctx; MaxOutputTokens = 0; Detail = 'ollama' }
        }
        return ,$out
    }
    $items = if ($res.data) { @($res.data) } else { $(if ($res.models) { @($res.models) } else { @() }) }
    foreach ($it in $items) {
        $id = if ($it.id) { [string]$it.id } elseif ($it.name) { ([string]$it.name -replace '^models/', '') } else { '' }
        if (-not $id) { continue }
        $ctx = 0; $mo = 0
        if ($it.context_length) { $ctx = [int64]$it.context_length }
        elseif ($it.context_window) { $ctx = [int64]$it.context_window }
        elseif ($it.max_input_tokens) { $ctx = [int64]$it.max_input_tokens }
        elseif ($it.inputTokenLimit) { $ctx = [int64]$it.inputTokenLimit }
        if ($it.max_output_tokens) { $mo = [int]$it.max_output_tokens }
        elseif ($it.max_completion_tokens) { $mo = [int]$it.max_completion_tokens }
        elseif ($it.outputTokenLimit) { $mo = [int]$it.outputTokenLimit }
        $knownLim = Get-AIATKnownModelLimits $id
        if ($ctx -le 0) {
            $ctx = $knownLim.ContextWindow
        }
        # 中转站常把 max_output_tokens 标成调度配额(如 393216)，已知模型以官方真实最大输出收敛
        if ($mo -le 0 -or ($knownLim.Source -like '*官方规格*' -and $mo -gt $knownLim.MaxOutputTokens) -or ($mo -gt 131072)) {
            $mo = [int]$knownLim.MaxOutputTokens
        }
        $out += ,@{ Id = $id; ContextWindow = $ctx; MaxOutputTokens = $mo; Detail = $it }
    }
    return ,$out
}

function Resolve-AIATModelLimits {
    param(
        [string]$ModelName,
        $Profile,
        [switch]$FetchRemote
    )
    $lim = Get-AIATKnownModelLimits $ModelName
    $ctx = [int64]$lim.ContextWindow
    $mo = [int]$lim.MaxOutputTokens
    $src = $lim.Source
    $remoteErr = ''
    $p = Copy-AIATTable $Profile
    $p['Model'] = $ModelName
    if ($FetchRemote) {
        try {
            if ((ConvertTo-AIATProtocolName ([string]$p['Protocol'])) -eq 'ollama') {
                $base = Resolve-AIATBaseWithPort ([string]$p['BaseUrl']) ([int]$p['Port'])
                $showUrl = $(if ($base.EndsWith('/api')) { "$base/show" } else { "$base/api/show" })
                $client = Initialize-AIATHttp $false
                $content = New-Object System.Net.Http.StringContent((Get-JsonStr @{ model = $ModelName } 10), [System.Text.Encoding]::UTF8, 'application/json')
                $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, $showUrl)
                $req.Content = $content
                Add-AIATAuthHeaders $req $p -ForModelsList
                $cts = New-Object System.Threading.CancellationTokenSource([TimeSpan]::FromSeconds(6))
                $resp = $client.SendAsync($req, $cts.Token).GetAwaiter().GetResult()
                $txt = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if ($resp.IsSuccessStatusCode) {
                    $j = ConvertTo-AIATTable ($txt | ConvertFrom-Json)
                    if ($j.model_info) {
                        foreach ($mk in $j.model_info.Keys) {
                            if ($mk -like '*context_length' -and $j.model_info[$mk]) {
                                $ctx = [int64]$j.model_info[$mk]; $src = "Ollama /api/show ($mk)"; break
                            }
                        }
                    }
                }
                $req.Dispose(); $cts.Dispose()
            } else {
                $models = Get-AIATRemoteModels -Profile $p -TimeoutSec 8
                foreach ($m in $models) {
                    if ([string]$m.Id -eq $ModelName) {
                        $ctx = [int64]$m.ContextWindow
                        if ([int]$m.MaxOutputTokens -gt 0) { $mo = [int]$m.MaxOutputTokens }
                        $knownLim = Get-AIATKnownModelLimits $ModelName
                        if ($mo -gt 131072) { $mo = [int]$knownLim.MaxOutputTokens }
                        $src = "接口 /models 实时返回; 最大输出 $mo tokens"
                        break
                    }
                }
            }
        } catch {
            $remoteErr = $_.Exception.Message
        }
    }
    if ($mo -gt $ctx) { $mo = [int][Math]::Min($ctx, 393216) }
    return @{ ContextWindow = $ctx; MaxOutputTokens = $mo; Source = $src; RemoteError = $remoteErr }
}

function Save-AIATCurrentProfileToSettings($AppState) {
    $s = Read-AIATSettings
    $name = if ($AppState.ActiveProfileName) { [string]$AppState.ActiveProfileName } else { [string]$s.ActiveProfile }
    $prof = Copy-AIATTable $AppState.Profile
    if (-not ($prof -is [hashtable])) { $prof = ConvertTo-AIATTable $prof }
    $prof['Name'] = $name
    $prof['Model'] = [string]$AppState.Model
    $prof['BaseUrl'] = [string]$AppState.BaseUrl
    $prof['ApiKey'] = [string]$AppState.ApiKey
    $prof['Protocol'] = ConvertTo-AIATProtocolName ([string]$AppState.Protocol)
    if ($AppState.ContainsKey('Port')) { $prof['Port'] = [int]$AppState.Port }
    $prof['ReasoningEffort'] = [string]$AppState.Effort
    if ($AppState.ContextWindow -gt 0) { $prof['ContextWindow'] = [int64]$AppState.ContextWindow }
    if ($AppState.MaxOutputTokens -gt 0) { $prof['MaxOutputTokens'] = [int]$AppState.MaxOutputTokens }
    $s.Profiles[$name] = $prof
    $s.ActiveProfile = $name
    if (-not $s.ContainsKey('Storage')) { $s['Storage'] = @{} }
    $s.Storage['Dir'] = [string]$AppState.StorageDir
    $s.Storage['SaveThinking'] = [bool]$AppState.StorageSaveThinking
    $s.Storage['SaveOutput'] = [bool]$AppState.StorageSaveOutput
    $s.Storage['SaveWireLog'] = [bool]$AppState.StorageSaveWire
    if ($AppState.Context) { $s.Storage['SaveSession'] = [bool]$AppState.Context.SaveSession }
    if (-not $s.ContainsKey('Compact') -or -not ($s.Compact -is [hashtable])) { $s['Compact'] = @{} }
    if ($null -ne $AppState.AutoCompact) { $s.Compact['Enabled'] = [bool]$AppState.AutoCompact }
    if ($AppState.CompactAtRatio -gt 0) { $s.Compact['ThresholdRatio'] = [double]$AppState.CompactAtRatio }
    if ($AppState.CompactRetainRatio -gt 0) { $s.Compact['RetainRatio'] = [double]$AppState.CompactRetainRatio }
    [void](Write-AIATSettings $s)
    $AppState.Settings = $s
    return $true
}
