@echo off
title Cloudflare sign-in
cd /d "%~dp0"
echo Opening Cloudflare in your browser...
echo Sign in (or sign up), then click ALLOW within 2 minutes.
echo.
call npx wrangler login --callback-host 127.0.0.1
echo.
call npx wrangler whoami
echo.
echo If it says "You are logged in", you can close this window and tell Claude.
pause
