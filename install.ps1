<#
.SYNOPSIS
    Installs or updates lazymcp.exe for the current user, on Windows. install.sh does the same on Linux and macOS.

.DESCRIPTION
    Downloads the program for this computer's processor from a GitHub release, checks it against the release's SHA-256,
    and puts it into %LOCALAPPDATA%\LazyMcp\bin as lazymcp.exe. Nothing else is touched: no PATH, no registry, no MCP
    client's settings.

    A copy that is running cannot be overwritten, but it can be renamed. So the old file is renamed to
    lazymcp.exe.old-<time>, open sessions go on with it, and new ones get the new file. Renamed files that nobody runs
    any more are deleted by the next run of this script.

.PARAMETER Version
    A release such as 0.4.0, or 'latest'. Older releases named their one file differently: take that one by hand.

.PARAMETER Folder
    Where lazymcp.exe goes. Your MCP clients' settings name this path, so keep it once they do.

.PARAMETER File
    A lazymcp.exe you built yourself, to be installed the same way instead of a download.

.EXAMPLE
    irm https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.ps1 | iex

.EXAMPLE
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.ps1))) -Version 0.4.0

.EXAMPLE
    .\install.ps1 -File src\LazyMcpAsm\bin\Release\freestanding\win-x64\lazymcp.exe

.OUTPUTS
    What was installed, and the path for your MCP client's settings.

.NOTES
    Throws when the release does not exist, when the download is damaged, or when the folder cannot be written. Whatever was installed before is still in place then. Works in Windows PowerShell 5.1 and in PowerShell 7.
#>
param(
    [string]$Version = 'latest',
    [string]$Folder = (Join-Path $env:LOCALAPPDATA 'LazyMcp\bin'),
    [string]$File
)

# A block of its own, so that `irm | iex` leaves none of these settings and variables behind in the user's session.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue' # Windows PowerShell draws its progress bar more slowly than it downloads
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    <#
    .SYNOPSIS
        The SHA-256 of a file, in lower case. Not Get-FileHash: Windows PowerShell does not find it when a shell with
        PowerShell 7's module path started it.
    .PARAMETER Path
        The file's full path.
    .OUTPUTS
        64 hexadecimal digits.
    .NOTES
        Throws when the file cannot be read.
    #>
    function Get-Sum([string]$Path) {
        $algorithm = [Security.Cryptography.SHA256]::Create()
        $stream = [IO.File]::OpenRead($Path)
        try { -join ($algorithm.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') }) }
        finally { $stream.Dispose(); $algorithm.Dispose() }
    }

    $Folder = (New-Item -ItemType Directory -Force $Folder).FullName
    $target = Join-Path $Folder 'lazymcp.exe'
    $new = "$target.new"
    if ($File) {
        Copy-Item $File $new -Force
    }
    else {
        # Plain links, not GitHub's API: that answers 60 anonymous questions an hour for a whole office behind one address.
        $release = if ($Version -eq 'latest') { 'latest/download' } else { 'download/v' + $Version.TrimStart('v') }
        # The computer's own setting: a PowerShell for x64 runs on ARM64, too, and takes the processor for one of its kind.
        $processor = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
        $platform = switch ($processor) {
            'AMD64' { 'win-x64' }
            'ARM64' { 'win-arm64' }
            default { throw "there is no lazymcp for a processor of the kind $processor" }
        }
        $from = "https://github.com/Nucs/LazyMcpAsm/releases/$release/lazymcp-$platform.exe"
        Invoke-WebRequest $from -OutFile $new -UseBasicParsing
        Invoke-WebRequest "$from.sha256" -OutFile "$new.sha256" -UseBasicParsing
        $sum = ([IO.File]::ReadAllText("$new.sha256").Trim() -split '\s+')[0]
        Remove-Item "$new.sha256"
        if ((Get-Sum $new) -ne $sum) {
            Remove-Item $new
            throw 'the download is damaged: its SHA-256 is not the one of the release. Run the script again.'
        }
    }

    if ((Test-Path $target) -and (Get-Sum $target) -eq (Get-Sum $new)) {
        Remove-Item $new -Force
        $what = 'already installed'
    }
    else {
        # The name is missing only between these two renames.
        if (Test-Path $target) { Move-Item $target ('{0}.old-{1:yyyyMMddHHmmssfff}' -f $target, (Get-Date)) }
        Move-Item $new $target
        $what = 'installed'
    }

    # A file that is still running refuses to go; the next run tries again.
    Get-ChildItem $Folder -Filter 'lazymcp.exe.old-*' | Remove-Item -Force -ErrorAction SilentlyContinue
    'lazymcp {0} {1}: {2}' -f (Get-Item $target).VersionInfo.ProductVersion, $what, $target
}
