# Builds the one-file launcher: share\Under the Sand Online.exe (mod files and server address are inside it).
#   powershell -ExecutionPolicy Bypass -File launcher\build-launcher.ps1
# A new main.lua does not need a new launcher (it is fetched from the server); a new UE4SS or address does.
param([string]$Address = 'https://sand.eubi-manifesto.com')
$ErrorActionPreference = 'Stop'; $here = $PSScriptRoot; $out = Join-Path (Split-Path $here) 'share'; $tmp = Join-Path $env:TEMP ('utsl' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $tmp, $out | Out-Null
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$z = [IO.Compression.ZipFile]::Open("$tmp\mod.zip", 'Create'); $mod = Join-Path $here 'mod'
Get-ChildItem $mod -Recurse -File | ForEach-Object { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $_.FullName, $_.FullName.Substring($mod.Length + 1).Replace('\', '/')) }; $z.Dispose()
[IO.File]::WriteAllText("$tmp\start.json", (@{ name = ''; servers = @(@{ name = 'Under the Sand Online'; address = $Address }); friends = @() } | ConvertTo-Json -Depth 4))
$fw = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319"
& "$fw\csc.exe" /nologo /optimize /define:IN_LAUNCHER /platform:x64 /target:winexe "/out:$tmp\out.exe" "/resource:$tmp\mod.zip,mod.zip" "/resource:$tmp\start.json,start.json" "/resource:$here\newworld.sav,newworld.sav" /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll /r:System.IO.Compression.dll "$here\Launcher.cs" "$here\Host.cs" "$here\StartGuard.cs"
if ($LASTEXITCODE) { throw 'the launcher did not build' }
Copy-Item "$tmp\out.exe" (Join-Path $out 'Under the Sand Online.exe') -Force; Remove-Item $tmp -Recurse -Force
Get-Item (Join-Path $out 'Under the Sand Online.exe') | Select-Object FullName, Length
