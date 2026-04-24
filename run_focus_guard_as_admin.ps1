$scriptPath = Join-Path $PSScriptRoot "focus_guard.py"
$env:PYTHONDONTWRITEBYTECODE = "1"

function Test-PythonTk {
    param(
        [string]$Exe,
        [string[]]$PrefixArgs = @()
    )
    & $Exe @PrefixArgs -c "import tkinter" *> $null
    return $LASTEXITCODE -eq 0
}

$pyLauncher = Get-Command py -ErrorAction SilentlyContinue
if ($pyLauncher -and (Test-PythonTk -Exe $pyLauncher.Source -PrefixArgs @("-3"))) {
    Start-Process -FilePath $pyLauncher.Source -ArgumentList @("-3", "`"$scriptPath`"") -Verb RunAs
    exit
}

$python = Get-Command python -ErrorAction SilentlyContinue
if ($python -and (Test-PythonTk -Exe $python.Source)) {
    Start-Process -FilePath $python.Source -ArgumentList "`"$scriptPath`"" -Verb RunAs
    exit
}

$bundledPython = Join-Path $env:USERPROFILE ".cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe"
if ((Test-Path $bundledPython) -and (Test-PythonTk -Exe $bundledPython)) {
    Start-Process -FilePath $bundledPython -ArgumentList "`"$scriptPath`"" -Verb RunAs
    exit
}

Write-Host "Python 3 com Tkinter nao foi encontrado neste computador."
Write-Host "Instale o Python 3 pelo site python.org e marque Add python.exe to PATH."
Read-Host "Pressione Enter para sair"
