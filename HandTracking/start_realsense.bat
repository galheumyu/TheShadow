@echo off
setlocal
set "tracker_python=%~dp0.venv\Scripts\python.exe"
if not exist "%tracker_python%" (
    echo No HandTracking Python environment. Run start_camera.bat once to set it up.
    pause
    exit /b 1
)
"%tracker_python%" "%~dp0tracker\hand_distance.py" --realsense %*
if errorlevel 1 (
    pause
    exit /b 1
)
