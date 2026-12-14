[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$dist = Join-Path $root 'dist\windows'
$stage = Join-Path $dist ('.publish-' + [Guid]::NewGuid().ToString('N'))
$final = Join-Path $dist 'Plio.exe'

Push-Location -LiteralPath $root
try {
    if (-not [Environment]::Is64BitOperatingSystem -or $env:OS -ne 'Windows_NT') {
        throw 'Build Plio on 64-bit Windows.'
    }
    foreach ($command in 'cargo', 'rustc', 'dotnet') {
        if (-not (Get-Command $command -CommandType Application -ErrorAction SilentlyContinue)) {
            throw "Missing $command. See apps/windows/README.md for the required build tools."
        }
    }
    $toolchain = rustc -vV
    if ($LASTEXITCODE -ne 0 -or -not ($toolchain -match '^host: x86_64-pc-windows-(msvc|gnu)$')) {
        throw 'Select an x86_64-pc-windows-msvc or x86_64-pc-windows-gnu Rust toolchain.'
    }
    [void][IO.Directory]::CreateDirectory($stage)
    $publish = @(
        'publish', 'apps/windows/Paste/Paste.csproj', '-c', 'Release', '-r', 'win-x64',
        '--self-contained', 'true', '-warnaserror', '-p:PublishSingleFile=true',
        '-p:IncludeNativeLibrariesForSelfExtract=true', '-p:EnableCompressionInSingleFile=true',
        '-p:DebugType=None', '-o', $stage
    )
    & dotnet @publish
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed ($LASTEXITCODE)." }

    # Only replace the last successful build once the self-contained EXE exists.
    $built = Join-Path $stage 'Plio.exe'
    if (-not (Test-Path -LiteralPath $built -PathType Leaf)) { throw 'No executable was published.' }
    if ($env:PLIO_VERSION) {
        $actual = [Diagnostics.FileVersionInfo]::GetVersionInfo($built).ProductVersion
        if ($actual -cne $env:PLIO_VERSION) {
            throw "Packaged EXE version $actual does not match $env:PLIO_VERSION."
        }
    }
    if (Test-Path -LiteralPath $final -PathType Leaf) {
        [IO.File]::Replace($built, $final, (Join-Path $stage 'previous.exe'))
    } else {
        [IO.File]::Move($built, $final)
    }
    Write-Host "Built $final"
    Write-Host ('SHA256 ' + (Get-FileHash -LiteralPath $final -Algorithm SHA256).Hash)
} finally {
    if (([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($stage)) -eq $dist) -and
        ([IO.Path]::GetFileName($stage) -match '^\.publish-[a-f0-9]{32}$') -and
        (Test-Path -LiteralPath $stage -PathType Container)) {
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
    Pop-Location
}
