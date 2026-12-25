# ============================================================================
# AIAT.psm1 — AIAT Code 多协议原生 PowerShell CLI 主模块
# 支持: OpenAI Chat / OpenAI Responses / Anthropic Messages / Google Gemini / Ollama
# ============================================================================

$ErrorActionPreference = 'Stop'
$script:UserSettingsFileOverride = ''
$script:ActiveRenderer = $null

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$files = @(
    'Private\Common.ps1',
    'Private\Settings.ps1',
    'Private\Context.ps1',
    'Private\LLM.ps1',
    'Private\Tools.ps1',
    'Private\Renderer.ps1',
    'Private\SettingsUI.ps1',
    'Private\Input.ps1',
    'Private\Agent.ps1'
)
foreach ($f in $files) {
    $p = Join-Path $here $f
    . $p
}

function Start-AIAT {
    [CmdletBinding()]
    param(
        [string]$Prompt = '',
        [switch]$Once,
        [string]$Effort = '',
        [string]$Model = '',
        [string]$BaseUrl = '',
        [int]$Port = -1,
        [string]$Protocol = '',
        [string]$ApiKey = '',
        [string]$Profile = '',
        [int64]$ContextWindow = 0,
        [int64]$ContextBudgetTokens = 0,
        [int]$MaxOutputTokens = 0,
        [switch]$FixedLimits,
        [string]$StorageDir = '',
        [string]$SettingsFile = '',
        [string]$SystemPrompt = '',
        [ValidateSet('auto', 'manual', 'read-only')]
        [string]$Mode = 'auto',
        [ValidateSet('full', 'compact', 'none')]
        [string]$ThinkDisplay = 'full',
        [int]$KeepTurns = 4,
        [int]$MaxAgentSteps = 0,
        [int]$ToolTimeoutSec = 0,
        [switch]$NoTools,
        [switch]$ConnectMcp,
        [switch]$NoBanner,
        [switch]$NoHud,
        [switch]$PassThru,
        [string]$SessionId = ''
    )
    $prevOverride = $script:UserSettingsFileOverride
    if ($SettingsFile) { $script:UserSettingsFileOverride = $SettingsFile }

    try {
        [void](Initialize-AIATTerminal)
        $settings = Read-AIATSettings
        $profName = if ($Profile) { $Profile } else { [string]$settings.ActiveProfile }
        if (-not $profName) { $profName = 'default' }
        $p = Get-AIATActiveProfile $settings $profName

        # 命令行显式参数覆盖档案
        if ($Protocol) { $p['Protocol'] = ConvertTo-AIATProtocolName $Protocol }
        if ($BaseUrl)  { $p['BaseUrl'] = $BaseUrl; if ($BaseUrl -match ':(\d{2,5})(/|$)' -and $Port -lt 0) { $p['Port'] = [int]$Matches[1] } }
        if ($Port -ge 0) { $p['Port'] = $Port }
        if ($Model)    { $p['Model'] = $Model }
        if ($ApiKey)   { $p['ApiKey'] = $ApiKey }
        if ($Effort)   { $p['ReasoningEffort'] = $Effort }

        if ($FixedLimits) { $p['AutoMaxLimits'] = $false }
        elseif ($Model -and ($Model -ne $settings.Profiles[$profName]['Model'] -or $Protocol -or $BaseUrl) -and ($p['AutoMaxLimits'] -ne $false)) {
            # 用户指定了新模型或新接口，自动拉取该模型的最大上下文与最大输出
            $lim = Resolve-AIATModelLimits -ModelName $p['Model'] -Profile $p -FetchRemote
            $p['ContextWindow'] = [int64]$lim.ContextWindow
            $p['MaxOutputTokens'] = [int]$lim.MaxOutputTokens
        }
        if ($p['ContextWindow'] -le 0 -or $p['MaxOutputTokens'] -le 0) {
            $lim = Get-AIATKnownModelLimits ([string]$p['Model'])
            if ($p['ContextWindow'] -le 0) { $p['ContextWindow'] = $lim.ContextWindow }
            if ($p['MaxOutputTokens'] -le 0) { $p['MaxOutputTokens'] = $lim.MaxOutputTokens }
        }
        if ($p['MaxOutputTokens'] -gt $p['ContextWindow']) { $p['MaxOutputTokens'] = [int][Math]::Min($p['ContextWindow'], 131072) }
        if ($ContextWindow -gt 0) { $p['ContextWindow'] = $ContextWindow }
        if ($MaxOutputTokens -gt 0) { $p['MaxOutputTokens'] = $MaxOutputTokens }

        $proto = ConvertTo-AIATProtocolName ([string]$p['Protocol'])
        $p['Protocol'] = $proto
        $ctxWin = [int64]$p['ContextWindow']
        $budgetUse = if ($ContextBudgetTokens -gt 0) { $ContextBudgetTokens } else { $ctxWin }

        # 存储根目录优先级: 命令行 -StorageDir > settings.json Storage.Dir > 项目 .aiat
        $rootStore = $StorageDir
        if (-not $rootStore -and $settings.Storage['Dir']) { $rootStore = [string]$settings.Storage['Dir'] }
        if (-not $rootStore) { $rootStore = Join-Path $script:RepoRoot '.aiat' }

        $sysText = if ($SystemPrompt) { $SystemPrompt } else {
            '你是 AIAT Code —— 运行在 Windows PowerShell 中的多协议 AI 编程助手。风格直接、准确、专业。你可以使用内置工具读写文件、搜索代码、执行命令，以及已连接的 MCP 工具。'
        }

        $ctxObj = New-AIATContext -SystemPrompt $sysText -BudgetTokens $budgetUse -KeepTurns $KeepTurns `
            -StorageDir $rootStore -SaveSession ([bool]$settings.Storage['SaveSession']) -SaveWireLog ([bool]$settings.Storage['SaveWireLog'])

        $state = @{
            Settings          = $settings
            ActiveProfileName = $profName
            Profile           = $p
            Protocol          = $proto
            ContextWindow     = $ctxWin
            MaxOutputTokens   = [int]$p['MaxOutputTokens']
            FixedLimits       = [bool]$FixedLimits
            BaseUrl           = [string]$p['BaseUrl']
            Port              = [int]$p['Port']
            Model             = [string]$p['Model']
            ApiKey            = [string]$p['ApiKey']
            Effort            = [string]$p['ReasoningEffort']
            PermMode          = $Mode
            ThinkDisplay      = $ThinkDisplay
            ToolsEnabled      = (-not $NoTools)
            MaxAgentSteps     = $MaxAgentSteps
            ToolTimeoutSec    = $ToolTimeoutSec
            AutoCompact       = ([bool]$settings.Compact['Enabled'])
            CompactAtRatio    = [double]$settings.Compact['ThresholdRatio']
            CompactRetainRatio = [double]$settings.Compact['RetainRatio']
            ToolResultMaxChars = 0
            Context           = $ctxObj
            LastThinking      = ''
            StorageDir        = $rootStore
            StorageSaveThinking = [bool]$settings.Storage['SaveThinking']
            StorageSaveOutput   = [bool]$settings.Storage['SaveOutput']
            StorageSaveWire     = [bool]$settings.Storage['SaveWireLog']
            HudEnabled        = ((-not $NoHud) -and [bool]$settings.Ui['HudEnabled'])
            HudRefreshMs      = [int]$settings.Ui['HudRefreshMs']
            CancelFlag        = $null
            LiveWriters       = @{}
        }
        Save-AIATCurrentProfileToSettings $state | Out-Null

        if ($ConnectMcp -and $state.ToolsEnabled) {
            Write-Line (C '  正在连接 MCP 服务器...' 'Cyan')
            Load-AIATMCPServers -Connect
        }

        if ($PassThru) { return $state }

        $mcpSummary = ''
        if ($script:MCPServers.Count -gt 0) {
            $tc = 0
            foreach ($k in $script:MCPServers.Keys) { $tc += @($script:MCPServers[$k].Tools).Count }
            $mcpSummary = "$($script:MCPServers.Count) 个服务器在线 · $tc 个外部工具可用"
        }

        $readLineOk = Initialize-AIATReadLine
        if (-not $NoBanner) { Show-AIATWelcomeBanner -AppState $state -ReadLineReady $readLineOk -McpSummary $mcpSummary }

        # 一次性执行模式 (脚本/管道友好)
        if ($Once -or $Prompt) {
            if ($Prompt) {
                $ok = Invoke-AIATAgentTurn -AppState $state -UserText $Prompt
                Complete-AIATLiveStreamFile $state
                Save-AIATCurrentProfileToSettings $state | Out-Null
                if ($Once -or [Console]::IsInputRedirected) { return }
            }
            if ([Console]::IsInputRedirected -and -not $Prompt) {
                while ($true) {
                    $ln = [Console]::In.ReadLine()
                    if ($null -eq $ln) { break }
                    $ln = $ln.Trim()
                    if (-not $ln) { continue }
                    if ($ln.StartsWith('/')) {
                        $keep = Invoke-AIATSlashCommand -InputLine $ln -AppState $state
                        if (-not $keep) { break }
                    } else {
                        [void](Invoke-AIATAgentTurn -AppState $state -UserText $ln)
                    }
                }
                Complete-AIATLiveStreamFile $state
                return
            }
        }

        if ($Once) { Complete-AIATLiveStreamFile $state; return }

        # 交互式 REPL
        while ($true) {
            try {
                Show-AIATFooterStatusBar -Ctx $state.Context -AppState $state
                $line = $null
                if ($readLineOk) {
                    $line = Read-Host (C '❯ 你' 'BrightCyan')
                } else {
                    Write-Raw (C "`n❯ 你 > " 'BrightCyan')
                    $line = [Console]::ReadLine()
                }
                if ($null -eq $line) { break }
                $line = $line.Trim()
                if (-not $line) { continue }
                if ($line.StartsWith('!')) {
                    $shCmd = $line.Substring(1)
                    try { $out = Invoke-Expression $shCmd 2>&1 | Out-String; Write-Line $out } catch { Write-Line (C $_.Exception.Message 'Red') }
                    continue
                }
                if ($line.StartsWith('/')) {
                    $keepGoing = Invoke-AIATSlashCommand -InputLine $line -AppState $state
                    if (-not $keepGoing) { break }
                    continue
                }
                [void](Invoke-AIATAgentTurn -AppState $state -UserText $line)
            } catch {
                if ($_.Exception -is [System.Management.Automation.PipelineStoppedException]) { break }
                Write-Line (C ("  异常: " + $_.Exception.Message) 'Red')
            }
        }
        Complete-AIATLiveStreamFile $state
        Disable-AIATTopHudScrollRegion $state
        Save-AIATContext $state.Context
        Save-AIATCurrentProfileToSettings $state | Out-Null
        Write-Line (C '  再见！上下文与思考流已保存在本地目录。' 'Cyan')
    } finally {
        if ($SettingsFile) { $script:UserSettingsFileOverride = $prevOverride }
    }
}

function Invoke-AIAT {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = $true)]
        [string]$Text,
        [string]$Model = '',
        [string]$Effort = '',
        [string]$Protocol = '',
        [string]$BaseUrl = '',
        [int]$Port = -1,
        [string]$Profile = ''
    )
    process {
        Start-AIAT -Prompt $Text -Once -Model $Model -Effort $Effort -Protocol $Protocol -BaseUrl $BaseUrl -Port $Port -Profile $Profile -NoTools
    }
}

Export-ModuleMember -Function Start-AIAT, Invoke-AIAT
