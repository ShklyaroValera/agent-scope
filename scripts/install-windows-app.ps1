# Adds AgentScope to the Start menu and starts it with Windows (in the tray), for the current user.
# The program stays where it is. -Uninstall removes both entries, not the program or its hooks.
param([string]$App = "$PSScriptRoot\..\build\windows\AgentScope.exe", [switch]$NoStartup, [switch]$Uninstall)
$ErrorActionPreference = "Stop"
$link = Join-Path ([Environment]::GetFolderPath("Programs")) "AgentScope.lnk"
$run = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"

if ($Uninstall) {
    if (Test-Path $link) { Remove-Item $link }
    Remove-ItemProperty $run -Name AgentScope -ErrorAction SilentlyContinue
    "Removed AgentScope from the Start menu and from startup."
    return
}

$App = (Resolve-Path $App).Path
$shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($link)
$shortcut.TargetPath = $App
$shortcut.WorkingDirectory = Split-Path $App
$shortcut.Description = "See every AI coding agent running on this PC"
$shortcut.Save()
"Start menu: $link"
if (-not $NoStartup) {
    New-ItemProperty $run -Name AgentScope -Value "`"$App`" --tray" -PropertyType String -Force | Out-Null
    "Starts with Windows: $((Get-ItemProperty $run).AgentScope)"
}
