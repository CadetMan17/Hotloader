@echo off
setlocal EnableDelayedExpansion
title Hotloader Installer

rem ------------------------------------------------------------
rem  Hotloader installer (Windows)
rem  Run this from the Hotloader repo folder (next to addon.json),
rem  or standalone (missing files/DLLs are fetched from GitHub).
rem  Usage:  installer.bat
rem          installer.bat "D:\SteamLibrary\steamapps\common\GarrysMod"
rem ------------------------------------------------------------

set "REPO_GIT=https://github.com/CadetMan17/Hotloader.git"
set "REPO_ZIP=https://github.com/CadetMan17/Hotloader/archive/refs/heads/main.zip"

set "SRC=%~dp0"
if "%SRC:~-1%"=="\" set "SRC=%SRC:~0,-1%"

set "TMP_DIR=%TEMP%\hotloader_fetch_%RANDOM%%RANDOM%"
set "REPO_ROOT="

rem ---- Find Garry's Mod --------------------------------------
set "GMOD="

if not "%~1"=="" set "GMOD=%~1"

if not defined GMOD (
    for /f "tokens=2,*" %%A in ('reg query "HKCU\Software\Valve\Steam" /v SteamPath 2^>nul ^| find "SteamPath"') do (
        set "STEAM=%%B"
    )
    if defined STEAM (
        set "STEAM=!STEAM:/=\!"
        if exist "!STEAM!\steamapps\common\GarrysMod\garrysmod" set "GMOD=!STEAM!\steamapps\common\GarrysMod"
    )
)

if not defined GMOD if exist "%ProgramFiles(x86)%\Steam\steamapps\common\GarrysMod\garrysmod" set "GMOD=%ProgramFiles(x86)%\Steam\steamapps\common\GarrysMod"
if not defined GMOD if exist "%ProgramFiles%\Steam\steamapps\common\GarrysMod\garrysmod" set "GMOD=%ProgramFiles%\Steam\steamapps\common\GarrysMod"

if not defined GMOD (
    echo Could not find Garry's Mod automatically.
    set /p "GMOD=Enter the full path to your GarrysMod folder: "
)

if not defined GMOD (
    echo [ERROR] No Garry's Mod folder path entered.
    goto :fail
)

set "GMOD=%GMOD:"=%"
if "%GMOD:~-1%"=="\" set "GMOD=%GMOD:~0,-1%"

if not exist "%GMOD%\garrysmod" (
    echo [ERROR] "%GMOD%\garrysmod" does not exist. Check the path.
    goto :fail
)

echo.
echo Source : %SRC%
echo Target : %GMOD%\garrysmod
echo.

rem ---- Install binary modules --------------------------------
set "BIN=%GMOD%\garrysmod\lua\bin"
if not exist "%BIN%" (
    mkdir "%BIN%"
    if errorlevel 1 (
        echo [ERROR] Failed to create "%BIN%".
        goto :fail
    )
)

set /a COUNT=0
set "GOT_WS_WIN64=0"
set "GOT_WS_LINUX64=0"

call :install_modules "%SRC%"
if errorlevel 1 goto :fail

if exist "%SRC%\lua\bin" (
    call :install_modules "%SRC%\lua\bin"
    if errorlevel 1 goto :fail
)

set "NEED_FETCH=0"
if !COUNT! EQU 0 set "NEED_FETCH=1"
if "!GOT_WS_WIN64!"=="0" set "NEED_FETCH=1"
if "!GOT_WS_LINUX64!"=="0" set "NEED_FETCH=1"
if not exist "%SRC%\addon.json" set "NEED_FETCH=1"

if "!NEED_FETCH!"=="1" (
    echo [INFO] Missing local DLLs or addon files next to installer.bat.
    echo [INFO] Fetching gmsv_workshop_win64.dll, gmsv_workshop_linux64.dll, and repo files from GitHub...
    call :fetch_repo
    if errorlevel 1 goto :fail
)

if defined REPO_ROOT if exist "!REPO_ROOT!" (
    call :install_modules "!REPO_ROOT!"
    if errorlevel 1 goto :fail
)

if !COUNT! EQU 0 (
    echo [ERROR] No module DLLs could be found locally or from GitHub.
    goto :fail
)

if "!GOT_WS_WIN64!"=="0" echo [WARN] gmsv_workshop_win64.dll was not found - skipped.
if "!GOT_WS_LINUX64!"=="0" echo [WARN] gmsv_workshop_linux64.dll was not found - skipped.

rem ---- Install addon files (lua + addon.json) ----------------
set "ADDON_SRC="
if exist "%SRC%\addon.json" set "ADDON_SRC=%SRC%"
if not defined ADDON_SRC if defined REPO_ROOT if exist "!REPO_ROOT!\addon.json" set "ADDON_SRC=!REPO_ROOT!"

if not defined ADDON_SRC (
    echo [ERROR] addon.json not found locally or in downloaded repo.
    goto :fail
)

set "ADDON=%GMOD%\garrysmod\addons\Hotloader"
if not exist "%ADDON%" mkdir "%ADDON%"

if exist "!ADDON_SRC!\lua" (
    xcopy "!ADDON_SRC!\lua" "%ADDON%\lua\" /E /I /Y /Q >nul
    if errorlevel 1 (
        echo [ERROR] Failed to copy the lua folder.
        goto :fail
    )
    echo Installed addon files: %ADDON%\lua
)

copy /Y "!ADDON_SRC!\addon.json" "%ADDON%\" >nul
if errorlevel 1 (
    echo [ERROR] Failed to copy addon.json.
    goto :fail
)
echo Installed addon.json

call :cleanup_temp

echo.
echo Done. Installed !COUNT! binary module(s) into "%BIN%".
echo Restart Garry's Mod (or your server) to load Hotloader.
echo Note: win64 modules load on Windows x86-64; linux64 modules load on Linux 64-bit servers.
call :wait_before_exit
exit /b 0

:install_modules
set "MOD_DIR=%~1"
for %%F in ("%MOD_DIR%\gmcl_*_win64.dll" "%MOD_DIR%\gmsv_*_win64.dll" "%MOD_DIR%\gmcl_*_win32.dll" "%MOD_DIR%\gmsv_*_win32.dll" "%MOD_DIR%\gmcl_*_linux64.dll" "%MOD_DIR%\gmsv_*_linux64.dll" "%MOD_DIR%\gmcl_*_linux.dll" "%MOD_DIR%\gmsv_*_linux.dll") do (
    if exist "%%~F" (
        if not defined COPIED_%%~nxF (
            copy /Y "%%~F" "%BIN%\" >nul
            if errorlevel 1 (
                echo [ERROR] Failed to copy %%~nxF
                exit /b 1
            )
            set "COPIED_%%~nxF=1"
            if /I "%%~nxF"=="gmsv_workshop_win64.dll" set "GOT_WS_WIN64=1"
            if /I "%%~nxF"=="gmsv_workshop_linux64.dll" set "GOT_WS_LINUX64=1"
            echo Installed module: %%~nxF
            set /a COUNT+=1
        )
    )
)
exit /b 0

:fetch_repo
if not exist "%TMP_DIR%" mkdir "%TMP_DIR%"

where git >nul 2>nul
if not errorlevel 1 (
    echo [INFO] Cloning %REPO_GIT%...
    git clone --depth 1 "%REPO_GIT%" "%TMP_DIR%\repo" >nul 2>nul
    if not errorlevel 1 if exist "%TMP_DIR%\repo\addon.json" (
        set "REPO_ROOT=%TMP_DIR%\repo"
        exit /b 0
    )
    echo [WARN] git clone failed, falling back to main.zip download...
)

set "ZIP_FILE=%TMP_DIR%\main.zip"
echo [INFO] Downloading %REPO_ZIP%...

where curl.exe >nul 2>nul
if not errorlevel 1 (
    curl.exe -fsSL -o "%ZIP_FILE%" "%REPO_ZIP%"
    if errorlevel 1 (
        if exist "%ZIP_FILE%" del /f /q "%ZIP_FILE%" >nul 2>nul
    )
)

if not exist "%ZIP_FILE%" (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; Invoke-WebRequest -UseBasicParsing -Uri '%REPO_ZIP%' -OutFile '%ZIP_FILE%'"
    if errorlevel 1 (
        echo [ERROR] Failed to download main.zip from GitHub.
        exit /b 1
    )
)

echo [INFO] Extracting main.zip...
where tar.exe >nul 2>nul
if not errorlevel 1 (
    tar.exe -xf "%ZIP_FILE%" -C "%TMP_DIR%" >nul 2>nul
)

if not exist "%TMP_DIR%\Hotloader-main\addon.json" (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Expand-Archive -LiteralPath '%ZIP_FILE%' -DestinationPath '%TMP_DIR%' -Force"
    if errorlevel 1 (
        echo [ERROR] Failed to extract main.zip.
        exit /b 1
    )
)

if exist "%ZIP_FILE%" (
    del /f /q "%ZIP_FILE%" >nul 2>nul
    echo [INFO] Deleted temporary main.zip.
)

if not exist "%TMP_DIR%\Hotloader-main\addon.json" (
    echo [ERROR] Extracted archive did not contain Hotloader-main.
    exit /b 1
)

set "REPO_ROOT=%TMP_DIR%\Hotloader-main"
exit /b 0

:cleanup_temp
if exist "%TMP_DIR%\main.zip" del /f /q "%TMP_DIR%\main.zip" >nul 2>nul
if exist "%TMP_DIR%" rmdir /s /q "%TMP_DIR%" >nul 2>nul
exit /b 0

:wait_before_exit
echo.
powershell -NoProfile -Command "try { $Host.UI.RawUI.FlushInputBuffer() } catch {}; Read-Host 'Press ENTER to close this window'" 2>nul
if errorlevel 1 pause
exit /b 0

:fail
call :cleanup_temp
echo.
echo Installation did not finish.
call :wait_before_exit
exit /b 1