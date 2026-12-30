@echo off
title Under the Sand Online - kick or ban
cd /d "%~dp0"
:again
echo.
node launcher\ban.js list
echo.
set "what="
set "who="
set /p "what=Type kick, ban or unban (or just press Enter to close): "
if not defined what exit /b
set /p "who=Player name: "
node launcher\ban.js "%what%" "%who%"
goto again
