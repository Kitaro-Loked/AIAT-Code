# ============================================================================
# AIAT PowerShell CLI — PSReadLine 交互输入与斜杠命令补全
# ============================================================================

function Initialize-AIATReadLine {
    if ([Console]::IsInputRedirected) { return $false }
    if (-not (Get-Module -Name PSReadLine -ErrorAction SilentlyContinue)) {
        try { Import-Module PSReadLine -ErrorAction Stop } catch { return $false }
    }
    try {
        Set-PSReadLineOption -EditMode Windows
        Set-PSReadLineOption -BellStyle None
        Set-PSReadLineOption -MaximumHistoryCount 500
        $histDir = Join-Path $script:RepoRoot '.aiat'
        if (-not (Test-Path $histDir)) { New-Item -ItemType Directory -Path $histDir -Force | Out-Null }
        try { Set-PSReadLineOption -HistorySavePath (Join-Path $histDir 'psreadline_history.txt') } catch { }
        try {
            Set-PSReadLineOption -Colors @{
                Command = 'Cyan'; Parameter = 'Yellow'; String = 'Green'; Comment = 'DarkGray'; Operator = 'Gray'
            }
        } catch { }
        try { Set-PSReadLineKeyHandler -Key 'Shift+Enter' -Function AddLine } catch { }
        try { Set-PSReadLineKeyHandler -Key 'Alt+Enter'   -Function AddLine } catch { }

        $global:AIATSlashCommandList = @(
            '/help', '/settings', '/config', '/models', '/model', '/profile', '/profiles',
            '/steps', '/limits', '/steps', '/limits', '/effort', '/storage', '/compact', '/context', '/think', '/mode',
            '/tools', '/mcp', '/stats',
            '/clear', '/save', '/sessions', '/exit'
        )
        Set-PSReadLineKeyHandler -Key Tab -ScriptBlock {
            param($key, $arg)
            $line = $null; $cursor = $null
            [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
            if ($line.StartsWith('/')) {
                $token = ($line -split '\s')[0]
                $match = @($global:AIATSlashCommandList | Where-Object { $_ -like "$token*" })
                if ($match.Count -eq 1) {
                    [Microsoft.PowerShell.PSConsoleReadLine]::Delete(0, $cursor)
                    [Microsoft.PowerShell.PSConsoleReadLine]::Insert($match[0] + ' ')
                    return
                } elseif ($match.Count -gt 1) {
                    $common = $match[0]
                    foreach ($m in $match) {
                        $i = 0
                        while ($i -lt $common.Length -and $i -lt $m.Length -and $common[$i] -eq $m[$i]) { $i++ }
                        $common = $common.Substring(0, $i)
                    }
                    [Microsoft.PowerShell.PSConsoleReadLine]::Delete(0, $cursor)
                    [Microsoft.PowerShell.PSConsoleReadLine]::Insert($common)
                    Write-Line ''
                    Write-Line ($match -join '   ')
                    return
                }
            }
            [Microsoft.PowerShell.PSConsoleReadLine]::Complete($key, $arg)
        }
        return $true
    } catch {
        return $false
    }
}

function Show-AIATWelcomeBanner {
    param($AppState, [bool]$ReadLineReady, [string]$McpSummary = '')
    Write-Line ''
    $p = $AppState.Profile
    $proto = [string]$p['Protocol']
    $baseShow = Resolve-AIATBaseWithPort ([string]$p['BaseUrl']) ([int]$p['Port'])
    $safeKey = Format-AIATKeyMask ([string]$p['ApiKey'])
    $engineLabel = if ($ReadLineReady) { 'PSReadLine 已启用(历史/多行/Tab补全)' } else { '兼容行输入模式' }
    $winFmt = ('{0:N0}' -f [int64]$AppState.ContextWindow)
    $outFmt = ('{0:N0}' -f [int]$AppState.MaxOutputTokens)
    Draw-Box -Title ' ⚡ AIAT Code · 多协议原生 PowerShell AI CLI  v1.1 ' -Lines @(
        '',
        ('  ' + (C '协议 / 档案  ' 'Gray') + (C $proto 'BrightYellow') + (C ("   (" + $AppState.ActiveProfileName + ")") 'Gray') + (C ("   思考等级 " + $AppState.Effort) 'Magenta')),
        ('  ' + (C '当前模型    ' 'Gray') + (C $AppState.Model 'BrightCyan')),
        ('  ' + (C '接口地址    ' 'Gray') + (C $baseShow 'White') + $(if ([int]$p['Port'] -gt 0) { (C ("  (自定义端口 $($p['Port']))") 'Yellow') } else { '' })),
        ('  ' + (C 'API 密钥    ' 'Gray') + (C $safeKey 'White')),
        ('  ' + (C '上下文/输出 ' 'Gray') + (C "最大上下文 $winFmt tok" 'BrightGreen') + '  ·  ' + (C "最大输出 $outFmt tok" 'BrightGreen') + (C '  (选择模型后默认取最大)' 'DarkGray')),
        ('  ' + (C '存储目录    ' 'Gray') + (C $AppState.StorageDir 'Blue') + (C '  (思考流/指标/会话本地保存，可用 /storage 修改)' 'DarkGray')),
        ('  ' + (C '实时 HUD    ' 'Gray') + '流式显示累计 M Token、输出 tok/s、上下文占有率%、缓存命中率'),
        ('  ' + (C '快速上手    ' 'Gray') + '设置接口/端口/Key 用 ' + (C '/settings' 'Yellow') + '  ·  拉取选模型 ' + (C '/models' 'Yellow') + '  ·  帮助 ' + (C '/help' 'Yellow')),
        $(if ($McpSummary) { ('  ' + (C 'MCP 工具    ' 'Gray') + (C $McpSummary 'Green')) } else { ('  ' + (C 'MCP 工具    ' 'Gray') + (C '未连接 (输入 /mcp 查看或连接，或使用 -ConnectMcp 启动参数)' 'DarkGray')) }),
        ('  ' + (C ("输入引擎    " + $engineLabel) 'DarkGray'))
    ) -BorderColor 'BrightCyan'
}
