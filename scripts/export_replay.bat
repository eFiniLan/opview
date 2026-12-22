@echo off
REM opview replay: drag any segment folder of a route (e.g. 00000000--9074e5f675--0) onto this file
if "%~1"=="" (
  echo 請把路線任何一段的資料夾拖到這個檔案上
  pause
  exit /b 1
)
echo 檢查需要的套件 pycapnp zstandard av ...
python -m pip install --quiet --disable-pip-version-check pycapnp zstandard av
if errorlevel 1 (
  echo 套件安裝失敗：請確認已安裝 Python 3.10 以上，安裝時有勾選 Add python.exe to PATH
  pause
  exit /b 1
)
python "%~dp0export_opview_replay.py" --all %*
pause
