$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$root = Split-Path -Parent $PSScriptRoot
$compiler = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$payloadPath = Join-Path ([IO.Path]::GetTempPath()) ('HappBridge-' + [guid]::NewGuid() + '.zip')
$output = Join-Path $root 'HappBridge.exe'

try {
    $payload = [IO.Compression.ZipFile]::Open($payloadPath, 'Create')
    try {
        foreach ($file in @(
            'HappGuard.exe', 'engine/sing-box.exe', 'engine/libcronet.dll', 'engine/LICENSE',
            'src/HappBridge.ps1', 'src/Tunnel.json', 'src/HappBridge.ico'
        )) {
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($payload, (Join-Path $root $file), $file)
        }
    } finally {
        $payload.Dispose()
    }

    $compilerArgs = @(
        '/nologo', '/target:winexe', '/platform:x64', '/optimize+', '/warnaserror+', '/codepage:65001',
        '/reference:System.Windows.Forms.dll', '/reference:System.IO.Compression.dll',
        "/win32manifest:$PSScriptRoot\Launcher.manifest", "/resource:$payloadPath,HappBridge.payload",
        "/win32icon:$PSScriptRoot\HappBridge.ico",
        "/out:$output", "$PSScriptRoot\Launcher.cs"
    )
    & $compiler @compilerArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Could not build HappBridge.exe (exit code $LASTEXITCODE)."
    }
    Get-Item -LiteralPath $output
} finally {
    if (Test-Path -LiteralPath $payloadPath) {
        Remove-Item -LiteralPath $payloadPath
    }
}
