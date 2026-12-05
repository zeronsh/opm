@echo off
rem Build opm on Windows. Usage: build.bat [extra odin flags]
pushd "%~dp0"
odin build src -out:opm.exe -o:speed -vet-unused %*
if errorlevel 1 (popd & exit /b 1)
echo built opm.exe
popd
