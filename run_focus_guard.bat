@echo off
cd /d "%~dp0"
set "PYTHONDONTWRITEBYTECODE=1"
set "BUNDLED_PY=%USERPROFILE%\.cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe"

where py >nul 2>nul
if not errorlevel 1 (
  py -3 -c "import tkinter" >nul 2>nul
  if not errorlevel 1 (
    py -3 focus_guard.py
    goto done
  )
)

where python >nul 2>nul
if not errorlevel 1 (
  python -c "import tkinter" >nul 2>nul
  if not errorlevel 1 (
    python focus_guard.py
    goto done
  )
)

if exist "%BUNDLED_PY%" (
  "%BUNDLED_PY%" -c "import tkinter" >nul 2>nul
  if not errorlevel 1 (
    "%BUNDLED_PY%" focus_guard.py
    goto done
  )
)

echo.
echo Python 3 com Tkinter nao foi encontrado neste computador.
echo.
echo Para abrir o Focus Guard, instale o Python 3 pelo site python.org.
echo Durante a instalacao, marque a opcao "Add python.exe to PATH".
echo Depois feche esta janela e clique neste arquivo de novo.
echo.
goto done
:done
pause
