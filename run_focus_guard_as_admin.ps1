$scriptPath = Join-Path $PSScriptRoot "FocusGuard.ps1"
Start-Process -FilePath "powershell.exe" -ArgumentList @("-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$scriptPath`"") -Verb RunAs
