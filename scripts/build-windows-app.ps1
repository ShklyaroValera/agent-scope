# Builds AgentScope for Windows into build\windows: AgentScope.exe (tray app), agentscope.exe (CLI and
# hooks) and the Swift runtime. Needs Swift and the Visual Studio Build Tools; run it in a "x64 Native
# Tools" prompt. Downloads Microsoft's WebView2 SDK from nuget.org once.
param([string]$ScratchPath = ".build", [string]$Output = "build\windows")
$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot)

$version = "1.0.4402.50"
$sha256 = "ce932a5fc2e49a050839434eec3d31f8ff0b7cb8e2ffcc79cb541b256f4b1f2b"
New-Item -ItemType Directory -Force $ScratchPath | Out-Null
$scratch = (Resolve-Path $ScratchPath).Path
$sdk = "$scratch\webview2-$version"
if (-not (Test-Path "$sdk\build\native\include\WebView2.h")) {
    $package = "$scratch\webview2.zip"
    Invoke-WebRequest -UseBasicParsing "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/$version/microsoft.web.webview2.$version.nupkg" -OutFile $package
    if ((Get-FileHash $package).Hash -ne $sha256) { throw "The WebView2 SDK does not have the expected checksum." }
    Expand-Archive -Force $package $sdk
    Remove-Item $package
}

$resources = "$scratch\AgentScope.res"
rc.exe /nologo /fo $resources Support\Windows\AgentScope.rc
if ($LASTEXITCODE) { throw "rc.exe failed" }

$env:WEBVIEW2_SDK = $sdk -replace '\\', '/'
$env:AGENTSCOPE_RESOURCES = $resources -replace '\\', '/'
foreach ($product in "agentscope", "AgentScopeWindows") {
    swift build -c release --product $product --scratch-path $scratch
    if ($LASTEXITCODE) { throw "swift build failed" }
}
$bin = swift build -c release --scratch-path $scratch --show-bin-path

# Not next to each other under their final names: "AgentScope.exe" and "agentscope.exe" are one file on Windows.
New-Item -ItemType Directory -Force "$Output\bin" | Out-Null
Copy-Item -Force "$bin\AgentScopeWindows.exe" "$Output\AgentScope.exe"
Copy-Item -Force "$bin\agentscope.exe" "$Output\bin\agentscope.exe"
$runtime = (Get-Command swiftCore.dll -ErrorAction SilentlyContinue).Source
if (-not $runtime) { throw "The Swift runtime (swiftCore.dll) is not on PATH." }
Copy-Item -Force "$(Split-Path $runtime)\*.dll" $Output
Copy-Item -Force "$(Split-Path $runtime)\*.dll" "$Output\bin"
Remove-Item -ErrorAction SilentlyContinue Info.plist, index.html
"Built $Output\AgentScope.exe"
