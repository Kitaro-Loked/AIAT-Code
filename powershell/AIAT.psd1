@{
    RootModule        = 'AIAT.psm1'
    ModuleVersion     = '1.1.0'
    GUID              = 'f3b8c2d1-9e4a-4f6b-8c7d-a1e2f3b4c5d6'
    Author            = 'AIAT Project'
    CompanyName       = 'AIAT'
    Copyright         = '(c) AIAT. All rights reserved.'
    Description       = 'AIAT Code — Multi-protocol native PowerShell AI CLI (OpenAI/Anthropic/Gemini/Ollama/Responses), MCP, custom port/key, auto max context & output, custom storage, live HUD.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @('Start-AIAT', 'Invoke-AIAT')
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
