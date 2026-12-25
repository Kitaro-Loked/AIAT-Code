# ============================================================================
# AIAT Code PowerShell CLI 一键启动入口
# 用法示例:
#   .\aiat.ps1                                                    # 交互式终端
#   .\aiat.ps1 -Protocol anthropic -BaseUrl https://api.example.com -Port 8080 -ApiKey YOUR_API_KEY -Model model-name
#   .\aiat.ps1 -Once -Prompt "解释 RSI 背离" -Effort low           # 单轮执行后退出
#   .\aiat.ps1 -StorageDir "D:\AIAT_Logs"                          # 自定义思考流/日志存储目录
# ============================================================================
[CmdletBinding()]
param(
    [string]$Prompt = '',
    [switch]$Once,
    [string]$Protocol = '',
    [string]$Effort = '',
    [string]$Model = '',
    [string]$BaseUrl = '',
    [int]$Port = -1,
    [string]$ApiKey = '',
    [string]$Profile = '',
    [int64]$ContextWindow = 0,
    [int64]$ContextBudgetTokens = 0,
    [int]$MaxOutputTokens = 0,
    [switch]$FixedLimits,
    [string]$StorageDir = '',
    [string]$SettingsFile = '',
    [ValidateSet('auto', 'manual', 'read-only')]
    [string]$Mode = 'auto',
    [ValidateSet('full', 'compact', 'none')]
    [string]$ThinkDisplay = 'full',
    [switch]$ConnectMcp,
    [switch]$NoTools,
    [switch]$NoBanner,
    [switch]$NoHud,
    [int]$MaxAgentSteps = 0,
    [int]$ToolTimeoutSec = 0
)

$ErrorActionPreference = 'Stop'
$modPath = Join-Path $PSScriptRoot 'powershell\AIAT.psd1'
Import-Module $modPath -Force

Start-AIAT -Prompt $Prompt -Once:$Once -Protocol $Protocol -Effort $Effort -Model $Model -BaseUrl $BaseUrl -Port $Port `
    -ApiKey $ApiKey -Profile $Profile -ContextWindow $ContextWindow -ContextBudgetTokens $ContextBudgetTokens `
    -MaxOutputTokens $MaxOutputTokens -FixedLimits:$FixedLimits -StorageDir $StorageDir -SettingsFile $SettingsFile `
    -Mode $Mode -ThinkDisplay $ThinkDisplay -ConnectMcp:$ConnectMcp -NoTools:$NoTools -NoBanner:$NoBanner -NoHud:$NoHud -MaxAgentSteps $MaxAgentSteps -ToolTimeoutSec $ToolTimeoutSec
