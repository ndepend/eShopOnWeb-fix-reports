@echo off
rem eShopOnWeb PR queue: submits the next NDepend PR to NimblePros/eShopOnWeb when the previous one is merged.
rem Copy this file to the desktop and double-click it after each login.
set Q=%USERPROFILE%\eShopOnWebQueue
if not exist "%Q%\eShopOnWeb-fix-reports\.git" git clone https://github.com/ndepend/eShopOnWeb-fix-reports.git "%Q%\eShopOnWeb-fix-reports"
git -C "%Q%\eShopOnWeb-fix-reports" pull --ff-only
powershell -NoProfile -ExecutionPolicy Bypass -File "%Q%\eShopOnWeb-fix-reports\tools\submit_next.ps1" %*
pause
