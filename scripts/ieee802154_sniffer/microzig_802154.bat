@echo off
py -3 "%~dpn0.py" %*
exit /b %errorlevel%
