# ============================================================================
# AIAT PowerShell CLI — 内置 Agent 工具集 + MCP 客户端 (stdio / HTTP)
# 参考编码类 Agent 的工具闭环思路，代码完全独立实现：
#   读文件、目录搜索、正则内容检索、写文件、执行命令、MCP 外部工具
#   支持 auto / manual / read-only 三档权限模式
# ============================================================================

$script:MCPServers = @{}   # name -> @{ Client=...; Tools=@(); Description='' }
$script:MCPConfigPath = Join-Path $env:USERPROFILE '.aiat\mcp.json'
$script:MCPProjectConfigPath = Join-Path $script:RepoRoot '.aiat\mcp.json'

# 常驻 stdio MCP 客户端（每个 server 只启动一次进程，复用 JSON-RPC 会话）
function ConvertTo-AIATToolSchema {
    param($RawSchema)
    $s = ConvertTo-PlainObject $RawSchema
    if (-not $s -or -not ($s -is [hashtable])) { $s = @{ type = 'object'; properties = @{} } }
    if (-not $s.ContainsKey('type')) { $s['type'] = 'object' }
    if (-not $s.ContainsKey('properties') -or $null -eq $s['properties']) { $s['properties'] = @{} }
    # 修正 PowerShell 单元素数组被展开成字符串的问题（OpenAI 要求 required 必须是数组）
    if ($s.ContainsKey('required') -and $null -ne $s['required']) {
        $reqArr = @($s['required'] | ForEach-Object { [string]$_ })
        $s['required'] = [string[]]$reqArr
    }
    return $s
}

function Get-CleanChildEnvironment($EnvTable = $null) {
    # 清除宿主(Electron/DSH 等)注入的 ELECTRON_RUN_AS_NODE 等环境变量，防止污染子进程解释器
    $merged = @{}
    foreach ($k in $EnvTable.Keys) { if ($EnvTable[$k]) { $merged[$k] = [string]$EnvTable[$k] } }
    return $merged
}

function Connect-AIATStdioMCP {
    param([string]$Name, [string]$CommandLine, [hashtable]$Env = $null)
    if ($script:MCPServers.ContainsKey($Name)) {
        $old = $script:MCPServers[$Name]
        try { if ($old.Proc -and -not $old.Proc.HasExited) { return $old } } catch { }
        $script:MCPServers.Remove($Name)
    }
    $trim = $CommandLine.Trim()
    # 解析首个 token 作为 exe（支持双引号）
    if ($trim.StartsWith('"')) {
        $end = $trim.IndexOf('"', 1)
        $exe = $trim.Substring(1, $end - 1)
        $args = $trim.Substring($end + 1).Trim()
    } else {
        $idx = $trim.IndexOf(' ')
        if ($idx -lt 0) { $exe = $trim; $args = '' } else { $exe = $trim.Substring(0, $idx); $args = $trim.Substring($idx + 1) }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = $args
    $psi.WorkingDirectory = $script:RepoRoot
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    $psi.EnvironmentVariables['PYTHONUTF8'] = '1'
    $psi.EnvironmentVariables.Remove('ELECTRON_RUN_AS_NODE') | Out-Null
    if ($Env) { foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = [string]$Env[$k] } }
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    # 纯 .NET 后台排干 stderr（不使用 Register-ObjectEvent，避免重定向 stdin 下的事件泵干扰）
    $errTask = $proc.StandardError.ReadToEndAsync()

    $writer = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, (New-Object System.Text.UTF8Encoding($false)), 4096, $false)
    $writer.AutoFlush = $true
    $entry = @{
        Name = $Name; Type = 'stdio'; Proc = $proc; NextId = 0; Tools = @()
        ErrTask = $errTask; StdinWriter = $writer
    }
    try {
        $init = Invoke-AIATStdioRpc $entry 'initialize' @{ protocolVersion = '2024-11-05'; capabilities = @{}; clientInfo = @{ name = 'aiat-cli'; version = '1.0' } } 20
    } catch {
        try { $proc.Kill() } catch { }
        $errTxt = ''
        if ($errTask.IsCompleted) { try { $errTxt = $errTask.GetAwaiter().GetResult() } catch { } }
        throw ($_.Exception.Message + $(if ($errTxt) { " | stderr: " + $errTxt.Substring(0, [Math]::Min(300, $errTxt.Length)) } else { '' }))
    }
    Send-AIATStdioLine $entry @{ jsonrpc = '2.0'; method = 'notifications/initialized'; params = @{} }
    $toolsRes = Invoke-AIATStdioRpc $entry 'tools/list' @{} 20
    $toolList = @()
    if ($toolsRes -and $toolsRes.tools) {
        foreach ($t in $toolsRes.tools) {
            $schema = ConvertTo-AIATToolSchema $t.inputSchema
            $toolList += ,@{
                type = 'function'
                function = @{ name = "mcp_${Name}__$(($t.name))"; description = "[MCP:$Name] $($t.description)"; parameters = $schema }
            }
            if (-not $entry.CallMap) { $entry.CallMap = @{} }
            $entry.CallMap["mcp_${Name}__$(($t.name))"] = $t.name
        }
    }
    $entry.Tools = $toolList
    $script:MCPServers[$Name] = $entry
    return $entry
}

function Send-AIATStdioLine($Entry, $Obj) {
    $line = (Get-JsonStr $Obj 25) + "`r`n"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($line)
    $Entry.Proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $Entry.Proc.StandardInput.BaseStream.Flush()
}

function Invoke-AIATStdioRpc($Entry, [string]$Method, $Params, [int]$TimeoutSec = 30) {
    $Entry.NextId = [int]$Entry.NextId + 1
    $id = [int]$Entry.NextId
    Send-AIATStdioLine $Entry @{ jsonrpc = '2.0'; id = $id; method = $Method; params = $Params }

    $deadline = if ($TimeoutSec -gt 0) { [DateTime]::UtcNow.AddSeconds($TimeoutSec) } else { [DateTime]::MaxValue }
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($Entry.Proc.HasExited) { throw "MCP [$($Entry.Name)] process exited (code $($Entry.Proc.ExitCode))" }
        # 每次循环只调用一次 ReadLineAsync；若超时未完成则不再重复调用导致流状态错乱
        $task = $Entry.Proc.StandardOutput.ReadLineAsync()
        while (-not $task.IsCompleted -and [DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 20
        }
        if (-not $task.IsCompleted) {
            throw "MCP [$($Entry.Name)] $Method timed out after ${TimeoutSec}s"
        }
        $line = $task.GetAwaiter().GetResult()
        if ($null -eq $line) { throw "MCP [$($Entry.Name)] stdout closed (EOF)" }
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $j = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($j.PSObject.Properties['id'] -and $j.id -and [int]$j.id -eq $id) {
            if ($j.error) { throw "MCP [$($Entry.Name)] error: $($j.error.message)" }
            return $j.result
        }
    }
    throw "MCP [$($Entry.Name)] $Method timeout"
}

function Invoke-AIATHttpMCP {
    param([string]$Name, [string]$Url, [hashtable]$Headers = $null, [string]$Tool = '', $Arguments = $null, [switch]$ListOnly)
    $hdr = @{ Accept = 'application/json, text/event-stream' }
    if ($Headers) { foreach ($k in $Headers.Keys) { $hdr[$k] = [string]$Headers[$k] } }
    $method = if ($ListOnly) { 'tools/list' } else { 'tools/call' }
    $params = if ($ListOnly) { @{} } else { @{ name = $Tool; arguments = $Arguments } }
    $payload = @{ jsonrpc = '2.0'; id = [int]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() % 1000000); method = $method; params = $params }
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes((Get-JsonStr $payload 20))
    $resp = Invoke-WebRequest -Uri $Url -Method Post -ContentType 'application/json; charset=utf-8' -Headers $hdr -Body $bodyBytes -UseBasicParsing -TimeoutSec 60
    $txt = $resp.Content
    if ($resp.Headers['Content-Type'] -match 'text/event-stream') {
        $dataLines = ($txt -split "`n") | Where-Object { $_ -like 'data:*' } | ForEach-Object { $_.Substring(5).Trim() }
        $txt = $dataLines -join "`n"
    }
    $j = $txt | ConvertFrom-Json
    if ($j.error) { throw "MCP HTTP error: $($j.error.message)" }
    return $j.result
}

function Load-AIATMCPServers {
    param([switch]$Connect)
    $script:MCPProjectConfigPath = Join-Path $script:RepoRoot '.aiat\mcp.json'
    $files = @($script:MCPProjectConfigPath, $script:MCPConfigPath)
    foreach ($f in $files) {
        if (-not (Test-Path $f)) { continue }
        try {
            $cfg = ConvertTo-PlainObject (Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json)
            $servers = $cfg['mcpServers']
            if (-not $servers) { continue }
            foreach ($name in $servers.Keys) {
                $s = $servers[$name]
                if ($s.ContainsKey('disabled') -and $s['disabled']) { continue }
                if ($s.ContainsKey('url')) {
                    $script:MCPServers[$name] = @{ Name = $name; Type = 'http'; Url = $s['url']; Headers = $s['headers']; Tools = @() }
                    if ($Connect) {
                        try {
                            $res = Invoke-AIATHttpMCP -Name $name -Url $s['url'] -Headers $s['headers'] -ListOnly
                            $toolList = @()
                            foreach ($t in $res.tools) {
                                $sname = "mcp_${name}__$(($t.name))"
                                $schema = ConvertTo-AIATToolSchema $t.inputSchema
                                $toolList += ,@{ type = 'function'; function = @{ name = $sname; description = "[MCP:$name] $($t.description)"; parameters = $schema } }
                                if (-not $script:MCPServers[$name].CallMap) { $script:MCPServers[$name].CallMap = @{} }
                                $script:MCPServers[$name].CallMap[$sname] = $t.name
                            }
                            $script:MCPServers[$name].Tools = $toolList
                        } catch {
                            Write-Line (C "  MCP [$name] 连接失败: $($_.Exception.Message)" 'Yellow')
                        }
                    }
                } elseif ($s.ContainsKey('command')) {
                    $cmd = [string]$s['command']
                    if ($s.ContainsKey('args') -and $s['args']) {
                        foreach ($a in $s['args']) {
                            $sa = [string]$a
                            if ($sa -match '\s') { $cmd += ' "' + $sa + '"' } else { $cmd += ' ' + $sa }
                        }
                    }
                    try { [void](Connect-AIATStdioMCP -Name $name -CommandLine $cmd -Env $s['env']) }
                    catch { Write-Line (C "  MCP [$name] 启动失败: $($_.Exception.Message)" 'Yellow') }
                }
            }
        } catch {
            Write-Line (C "  读取 MCP 配置失败 ($f): $($_.Exception.Message)" 'Yellow')
        }
    }
}

function Get-AIATBuiltinTools {
    param([string]$Mode = 'auto')
    $defs = @(
        @{ name = 'read_file'; desc = '读取指定文本文件内容(支持行号范围)。只读安全。'
           props = @{ path = @{ type = 'string'; description = '绝对或相对路径' }; start_line = @{ type = 'integer'; default = 1 }; limit = @{ type = 'integer'; default = 200 } }
           req = @('path'); safe = $true },
        @{ name = 'list_dir'; desc = '列出目录下的文件与子目录。只读安全。'
           props = @{ path = @{ type = 'string'; default = '.' }; pattern = @{ type = 'string'; default = '*' } }
           req = @(); safe = $true },
        @{ name = 'grep_search'; desc = '在文件内容中用正则搜索关键词，返回匹配行号与内容。只读安全。'
           props = @{ pattern = @{ type = 'string' }; path = @{ type = 'string'; default = '.' }; include = @{ type = 'string'; default = '*'; description = '如 *.ps1 或 *.ps1' } }
           req = @('pattern'); safe = $true },
        @{ name = 'write_file'; desc = '写入或覆盖文本文件(UTF-8)。写入型操作。'
           props = @{ path = @{ type = 'string' }; content = @{ type = 'string' } }
           req = @('path', 'content'); safe = $false },
        @{ name = 'run_shell'; desc = '执行 PowerShell 命令并返回标准输出与退出码。命令型操作，受权限模式约束。'
           props = @{ command = @{ type = 'string' }; timeout_sec = @{ type = 'integer'; default = 0; description = '超时秒数；0=不限时长直到命令跑完' } }
           req = @('command'); safe = $false }
    )
    $out = @()
    foreach ($d in $defs) {
        if ($Mode -eq 'read-only' -and -not $d.safe) { continue }
        $out += ,@{
            type = 'function'
            function = @{
                name = $d.name
                description = $d.desc
                parameters = @{ type = 'object'; properties = $d.props; required = $d.req }
            }
        }
    }
    foreach ($srvName in @($script:MCPServers.Keys)) {
        $srv = $script:MCPServers[$srvName]
        if ($srv -and $srv.Tools) { $out += $srv.Tools }
    }
    return $out
}

function Invoke-AIATBuiltinTool {
    param([string]$Name, $ToolArgs)
    $a = ConvertTo-PlainObject $ToolArgs
    if ($null -eq $a) { $a = @{} }
    $resolvePath = {
        param($p)
        if (-not $p) { return $script:WorkDir }
        if ([System.IO.Path]::IsPathRooted($p)) { return [System.IO.Path]::GetFullPath($p) }
        return [System.IO.Path]::GetFullPath((Join-Path $script:WorkDir $p))
    }

    switch ($Name) {
        'read_file' {
            $fp = & $resolvePath $a['path']
            if (-not (Test-Path $fp)) { return "ERROR: file not found: $fp" }
            $start = 1; $limit = 200
            if ($a.ContainsKey('start_line') -and $a['start_line']) { $start = [int]$a['start_line'] }
            if ($a.ContainsKey('limit') -and $a['limit']) { $limit = [int]$a['limit'] }
            $lines = Get-Content $fp -Encoding UTF8
            $total = $lines.Count
            $end = [Math]::Min($total, $start + $limit - 1)
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.AppendLine("# $fp (lines $start-$end of $total)")
            for ($i = $start; $i -le $end; $i++) {
                $t = $lines[$i - 1]
                if ($script:AIATToolLineMax -gt 0 -and $t.Length -gt $script:AIATToolLineMax) { $t = $t.Substring(0, $script:AIATToolLineMax) + '...' }
                [void]$sb.AppendLine(("{0,5}| {1}" -f $i, $t))
            }
            $res = $sb.ToString()
            if ($script:AIATToolMaxChars -gt 0 -and $res.Length -gt $script:AIATToolMaxChars) { $res = $res.Substring(0, $script:AIATToolMaxChars) + "`n...[已按用户设置截断，/limits 可调整]" }
            return $res
        }
        'list_dir' {
            $dir = & $resolvePath $a['path']
            if (-not (Test-Path $dir)) { return "ERROR: dir not found: $dir" }
            $pat = if ($a['pattern']) { [string]$a['pattern'] } else { '*' }
            $items = Get-ChildItem $dir -Filter $pat -Force -ErrorAction SilentlyContinue 
            $rows = @("# dir: $dir")
            foreach ($it in $items) {
                if ($it.PSIsContainer) { $rows += "[DIR]  $($it.Name)" }
                else { $rows += ("[FILE] {0} ({1} KB, {2})" -f $it.Name, [Math]::Round($it.Length / 1KB, 1), $it.LastWriteTime.ToString('MM-dd HH:mm')) }
            }
            return ($rows -join "`n")
        }
        'grep_search' {
            $dir = & $resolvePath $a['path']
            $inc = if ($a['include']) { [string]$a['include'] } else { '*' }
            $pat = [string]$a['pattern']
            $hits = @()
            $files = Get-ChildItem $dir -Filter $inc -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -notmatch '\\\.git\\|\\node_modules\\|__pycache__' } | Select-Object -First 500
            foreach ($f in $files) {
                try {
                    $m = Select-String -Path $f.FullName -Pattern $pat -Encoding UTF8 -ErrorAction Stop
                    foreach ($x in ($m | Select-Object -First 20)) {
                        $ln = $x.Line.Trim()
                        if ($ln.Length -gt 180) { $ln = $ln.Substring(0, 180) }
                        $hits += "$($f.FullName):$($x.LineNumber): $ln"
                        if ($script:AIATGrepMaxHits -gt 0 -and $hits.Count -ge $script:AIATGrepMaxHits) { break }
                    }
                } catch { }
                if ($script:AIATGrepMaxHits -gt 0 -and $hits.Count -ge $script:AIATGrepMaxHits) { break }
            }
            if (-not $hits.Count) { return "No matches for /$pat/ in $dir ($inc)" }
            return ($hits -join "`n")
        }
        'write_file' {
            $fp = & $resolvePath $a['path']
            $parent = Split-Path -Parent $fp
            if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
            $text = [string]$a['content']
            [System.IO.File]::WriteAllText($fp, $text, (New-Object System.Text.UTF8Encoding($false)))
            return "OK: wrote $($text.Length) chars to $fp"
        }
        'run_shell' {
            $cmd = [string]$a['command']
            $to = 0
            if ($a.ContainsKey('timeout_sec') -and $null -ne $a['timeout_sec'] -and "$($a['timeout_sec'])" -ne '') { $to = [int]$a['timeout_sec'] }
            elseif ($script:AIATToolTimeoutSec -gt 0) { $to = [int]$script:AIATToolTimeoutSec }
            # 写入临时脚本文件执行，彻底避免多层引号转义破坏命令；带超时强杀
            $tmp = Join-Path $env:TEMP ("aiat_cmd_" + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
            $wrap = "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8`r`n`$OutputEncoding=[System.Text.Encoding]::UTF8`r`n`$env:PYTHONIOENCODING='utf-8'`r`nSet-Location -LiteralPath '$($script:WorkDir -replace "'", "''")'`r`n" + $cmd + "`r`nexit `$LASTEXITCODE"
            [System.IO.File]::WriteAllText($tmp, $wrap, (New-Object System.Text.UTF8Encoding($true)))
            try {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.EnvironmentVariables.Remove('ELECTRON_RUN_AS_NODE') | Out-Null
                $psi.FileName = 'powershell.exe'
                $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$tmp`""
                $psi.WorkingDirectory = $script:WorkDir
                $psi.UseShellExecute = $false
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
                $psi.CreateNoWindow = $true
                $p = [System.Diagnostics.Process]::Start($psi)
                $outT = $p.StandardOutput.ReadToEndAsync()
                $errT = $p.StandardError.ReadToEndAsync()
                if ($to -gt 0) {
                    if (-not $p.WaitForExit($to * 1000)) {
                        try { $p.Kill() } catch { }
                        return "ERROR: command timed out after ${to}s (模型可自行设置更大的 timeout_sec 或设 0 表示不限时)`n$($outT.Result)"
                    }
                } else {
                    $p.WaitForExit()
                }
                $out = $outT.Result + $errT.Result
            } catch { $out = $_.Exception.Message }
            finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
            if ($script:AIATToolMaxChars -gt 0 -and $out.Length -gt $script:AIATToolMaxChars) { $out = $out.Substring(0, $script:AIATToolMaxChars) + "`n...[已按用户设置截断]" }
            return "command: $cmd`n$($out.Trim())"
        }
        default {
            if ($Name.StartsWith('mcp_')) {
                # 查找所属 MCP server
                foreach ($srvName in @($script:MCPServers.Keys)) {
                    $srv = $script:MCPServers[$srvName]
                    if (-not $srv.CallMap) { continue }
                    if (-not $srv.CallMap.ContainsKey($Name)) { continue }
                    $realName = $srv.CallMap[$Name]
                    if ($srv.Type -eq 'stdio') {
                        $mcpTo = 0; if ($script:AIATMcpTimeoutSec) { $mcpTo = [int]$script:AIATMcpTimeoutSec }
                        $res = Invoke-AIATStdioRpc $srv 'tools/call' @{ name = $realName; arguments = $a } $mcpTo
                        $parts = @()
                        foreach ($c in $res.content) { if ($c.text) { $parts += [string]$c.text } }
                        $txt = $parts -join "`n"
                        if ($txt.Length -gt 16000) { $txt = $txt.Substring(0, 16000) + "`n...[truncated]" }
                        return $txt
                    } else {
                        $res = Invoke-AIATHttpMCP -Name $srvName -Url $srv.Url -Headers $srv.Headers -Tool $realName -Arguments $a
                        $parts = @()
                        foreach ($c in $res.content) { if ($c.text) { $parts += [string]$c.text } }
                        return ($parts -join "`n")
                    }
                }
            }
            return "ERROR: unknown tool $Name"
        }
    }
}
