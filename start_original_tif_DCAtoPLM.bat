@echo off
setlocal

title DCAtoPLM - Desenhos Originais TIF

if not exist "%~dp0.env" (
  if exist "%~dp0DCAtoPLM.local.bat" (
    call "%~dp0DCAtoPLM.local.bat"
  )
)

powershell.exe ^
-NoProfile ^
-ExecutionPolicy Bypass ^
-File "%~dp0import_dcaPdfToTeamcenter.ps1" ^
-OriginalTifOnly

set "EXIT_CODE=%ERRORLEVEL%"

echo.

if not "%EXIT_CODE%"=="0" (
  echo O processo terminou com erro.
  ) else (
  echo O processo foi concluido.
)

echo.
pause

endlocal
exit /b %EXIT_CODE%
