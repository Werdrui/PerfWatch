@echo off
rem A lancer juste apres un freeze : la surveillance analysera la minute precedente
if not exist "%~dp0Donnees" mkdir "%~dp0Donnees"
echo %date% %time%>>"%~dp0Donnees\marqueurs.txt"
echo Freeze signale a %time%. Il apparaitra dans le prochain rapport.
timeout /t 3 >nul
