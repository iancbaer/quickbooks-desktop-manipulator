@{
    RootModule        = 'QbdBridge.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = '5c0f3c1e-7a44-4a0e-9d0b-2f6a8f1c9b17'
    Author            = 'Ian Baer'
    Description       = 'Agent-facing read and write access to QuickBooks Desktop company files through the QuickBooks SDK.'
    PowerShellVersion = '5.1'
    FunctionsToExport = '*-Qbd*'
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
