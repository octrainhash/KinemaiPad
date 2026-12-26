@echo off
setlocal
title Kinema PC Server
set "DIR=%LOCALAPPDATA%\KinemaServer"
set "EXE=%DIR%\TorrServer.exe"
set "URL=https://github.com/YouROK/TorrServer/releases/download/MatriX.153/TorrServer-windows-amd64.exe"
set "SUM=3a20750b92ba0018fa49fac86a05e9dd06d15dd7dbe183c84664f919479eca2f"
if not exist "%DIR%\data" mkdir "%DIR%\data"

if exist "%EXE%" goto check
echo Downloading TorrServer from its official GitHub page (about 65 MB)...
curl -fL --retry 3 -o "%EXE%" "%URL%"
if errorlevel 1 goto nodownload

:check
certutil -hashfile "%EXE%" SHA256 | findstr /i "%SUM%" >nul
if errorlevel 1 goto badfile

set "TS=tailscale"
where tailscale >nul 2>nul
if errorlevel 1 set "TS=%ProgramFiles%\Tailscale\tailscale.exe"
"%TS%" version >nul 2>nul
if errorlevel 1 goto notailscale

rem Port 8443 is used so your other "tailscale serve" addresses keep working.
"%TS%" serve --bg --https=8443 http://127.0.0.1:8095
if errorlevel 1 goto noserve

echo.
echo ============================================================
echo  Paste the address below that ends in :8443 into Kinema:
echo  Settings, PC streaming
echo ============================================================
"%TS%" serve status
echo.
echo Keep this window open while you watch. Close it to stop.
echo.
"%EXE%" -p 8095 --ip 127.0.0.1 -d "%DIR%\data"
echo.
echo The server stopped. If it says the port is in use, it's already running.
pause
exit /b

:nodownload
del "%EXE%" 2>nul
echo The download didn't work. Check your internet and run this again.
pause
exit /b 1

:badfile
del "%EXE%" 2>nul
echo The downloaded file wasn't the expected one, so it was deleted. Run this again.
pause
exit /b 1

:notailscale
echo Tailscale wasn't found. Install it, sign in, then run this again.
pause
exit /b 1

:noserve
echo Tailscale couldn't share the server. Read the message above, then run this again.
pause
exit /b 1
