# Kodama release build for Windows (early; not yet tested on a real Windows PC):
# build/dist/Kodama-Windows.zip (a Kodama folder: unzip anywhere, run Kodama.exe).
#   pwsh app/tool/build_release_windows.ps1              # needs flutter, uv
#   pwsh app/tool/build_release_windows.ps1 -Installer   # also Kodama-Setup-windows.exe (needs Inno Setup 6)
# Like the macOS build, the app bundles the engine's source (+ uv.lock) and uv.exe; on first run it installs Python,
# the engine's packages and ffmpeg into %APPDATA%\Kodama\runtime.
param([switch]$Installer)
$ErrorActionPreference = 'Stop'
$App = Split-Path $PSScriptRoot -Parent
$Repo = Split-Path $App -Parent
$Out = Join-Path $App 'build/dist'
$Version = (Select-String -Path (Join-Path $App 'pubspec.yaml') -Pattern '^version:\s*([0-9.]+)').Matches[0].Groups[1].Value
$UvVersion = if ($env:UV_VERSION) { $env:UV_VERSION } else { ((uv --version) -split ' ')[1] }
Write-Host "Kodama $Version (uv $UvVersion)"

# 1. The Flutter app.
Push-Location $App
flutter build windows --release
if ($LASTEXITCODE) { throw 'flutter build windows failed' }
Pop-Location
$Rel = Join-Path $App 'build/windows/x64/runner/Release'
if (-not (Test-Path (Join-Path $Rel 'Kodama.exe'))) { throw "build output not found: $Rel\Kodama.exe" }

# 2. The engine's source (no tests, no caches) + a build stamp.
$Eng = Join-Path $Rel 'engine'
if (Test-Path $Eng) { Remove-Item $Eng -Recurse -Force }
New-Item -ItemType Directory -Force (Join-Path $Eng 'engine') | Out-Null
Copy-Item (Join-Path $Repo 'pyproject.toml'), (Join-Path $Repo 'uv.lock') $Eng
Copy-Item (Join-Path $Repo 'engine/pyproject.toml'), (Join-Path $Repo 'engine/README.md') (Join-Path $Eng 'engine')
foreach ($d in 'src', 'colab') {
  robocopy (Join-Path $Repo "engine/$d") (Join-Path $Eng "engine/$d") /E /XD __pycache__ /XF *.pyc .DS_Store /NFL /NDL /NJH /NJS | Out-Null
  if ($LASTEXITCODE -ge 8) { throw "copying engine/$d failed" }
}
$sha = (git -C $Repo rev-parse --short HEAD 2>$null); if (-not $sha) { $sha = 'nogit' }
"$Version-$sha-$((Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss'))" | Set-Content -NoNewline (Join-Path $Eng 'BUILD')

# 3. uv.exe (checksum-checked).
$Bin = Join-Path $Rel 'bin'
New-Item -ItemType Directory -Force $Bin | Out-Null
$zipName = 'uv-x86_64-pc-windows-msvc.zip'
$tmp = Join-Path ([IO.Path]::GetTempPath()) "kodama-uv-$UvVersion"
New-Item -ItemType Directory -Force $tmp | Out-Null
$zip = Join-Path $tmp $zipName
Invoke-WebRequest "https://github.com/astral-sh/uv/releases/download/$UvVersion/$zipName" -OutFile $zip
# GitHub serves the .sha256 file as binary (octet-stream): .Content would be bytes, so read it from a file
Invoke-WebRequest "https://github.com/astral-sh/uv/releases/download/$UvVersion/$zipName.sha256" -OutFile "$zip.sha256"
$want = ((Get-Content -Raw "$zip.sha256").Trim() -split '\s+')[0]
$got = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
if ($want.ToLower() -ne $got) { throw "uv checksum mismatch ($zipName)" }
Expand-Archive $zip -DestinationPath (Join-Path $tmp 'x') -Force
Copy-Item (Get-ChildItem (Join-Path $tmp 'x') -Recurse -Filter uv.exe | Select-Object -First 1).FullName $Bin

# 4. The Visual C++ runtime DLLs Flutter's Windows runner needs, so the zip works without installing them.
foreach ($dll in 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') {
  $src = Join-Path $env:WINDIR "System32\$dll"
  if (Test-Path $src) { Copy-Item $src $Rel -Force } else { Write-Warning "$dll not found; users may need the VC++ runtime" }
}

# 5. The zip (stable name for releases/latest/download/Kodama-Windows.zip).
New-Item -ItemType Directory -Force $Out | Out-Null
$stage = Join-Path ([IO.Path]::GetTempPath()) 'kodama-zip'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force $stage | Out-Null
Copy-Item $Rel (Join-Path $stage 'Kodama') -Recurse
$zipOut = Join-Path $Out 'Kodama-Windows.zip'
if (Test-Path $zipOut) { Remove-Item $zipOut -Force }
Compress-Archive -Path (Join-Path $stage 'Kodama') -DestinationPath $zipOut
Remove-Item $stage -Recurse -Force
Write-Host "Built: $zipOut"
if (-not $Installer) { return }

# 6. Optional: the installer.
$iscc = @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $iscc) { throw 'Inno Setup 6 (ISCC.exe) not found: install it (choco install innosetup).' }
& $iscc "/DAppVersion=$Version" "/DSourceDir=$Rel" "/DOutputDir=$Out" (Join-Path $PSScriptRoot 'windows/kodama.iss')
if ($LASTEXITCODE) { throw 'ISCC failed' }
Write-Host "Built: $(Join-Path $Out 'Kodama-Setup-windows.exe')"
