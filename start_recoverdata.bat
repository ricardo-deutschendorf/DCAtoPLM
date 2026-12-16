@echo off
setlocal

title DCAtoPLM - RecoverData

if not exist "%~dp0.env" (
    if exist "%~dp0DCAtoPLM.local.bat" (
        call "%~dp0DCAtoPLM.local.bat"
    )
)

echo.
echo ============================================================
echo DCAtoPLM - RECOVER DATA
echo ============================================================
echo Pesquisa de itens em desenhos originais ELEB/HAMILTON
echo Os resultados elegiveis serao selecionados automaticamente
echo Aprovador e data do PDM no Teamcenter
echo ============================================================
echo.

powershell.exe ^
 -NoProfile ^
 -ExecutionPolicy Bypass ^
 -File "%~dp0import_dcaPdfToTeamcenter.ps1" ^
 -RecoverData

set "EXIT_CODE=%ERRORLEVEL%"

echo.

if not "%EXIT_CODE%"=="0" (
    echo O RecoverData terminou com erro.
) else (
    echo O RecoverData foi finalizado com sucesso.
)

echo.
pause

endlocal & exit /b %EXIT_CODE%