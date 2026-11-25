# Installer-only launcher. A timeout aborts installation, but never kills the
# helper or resident: a synchronous HWND restore may still be completing.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$HelperPath,
    [Parameter(Mandatory = $true)][string]$InstallRoot,
    [ValidateRange(1, 120)][int]$TimeoutSeconds = 30
)
$ErrorActionPreference = 'Stop'
$process = $null
try {
    $root = [System.IO.Path]::GetFullPath($InstallRoot)
    # Windows paths cannot contain quotes. Escape a trailing slash for the
    # native CommandLineToArgvW convention, including a drive-root install.
    if ($root.Contains('"')) { exit 20 }
    $quotedRoot = '"' + ($root -replace '(\\+)$', '$1$1') + '"'
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = [System.IO.Path]::GetFullPath($HelperPath)
    $start.Arguments = '--maintenance --maintenance-root ' + $quotedRoot
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($start)
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) { exit 24 }
    exit $process.ExitCode
} catch {
    Write-Error -ErrorAction Continue ('Maintenance launch failed: ' + $_.Exception.Message)
    exit 25
} finally {
    # Dispose releases our process handle; it does not terminate the child.
    if ($null -ne $process) { $process.Dispose() }
}
