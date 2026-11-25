Add-Type @'
using System;
using System.Collections.Generic;
using System.Text;
using System.Runtime.InteropServices;
public static class LedgeOverlayProbe {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hWnd, uint command);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumWindowsProc callback, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder value, int length);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder value, int length);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int command);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    public static IntPtr[] GetTopLevelWindows() {
        var result = new List<IntPtr>();
        EnumWindows((hWnd, unused) => { result.Add(hWnd); return true; }, IntPtr.Zero);
        return result.ToArray();
    }
    public static IntPtr[] GetChildWindows(IntPtr parent) {
        var result = new List<IntPtr>();
        EnumChildWindows(parent, (hWnd, unused) => { result.Add(hWnd); return true; }, IntPtr.Zero);
        return result.ToArray();
    }
}
'@

function Get-WindowClass([IntPtr] $handle) {
    $value = New-Object Text.StringBuilder 256
    [void][LedgeOverlayProbe]::GetClassName($handle, $value, $value.Capacity)
    return $value.ToString()
}

function Get-WindowTitle([IntPtr] $handle) {
    $value = New-Object Text.StringBuilder 512
    [void][LedgeOverlayProbe]::GetWindowText($handle, $value, $value.Capacity)
    return $value.ToString()
}

function Get-WindowRectValue([IntPtr] $handle) {
    $value = New-Object LedgeOverlayProbe+RECT
    [void][LedgeOverlayProbe]::GetWindowRect($handle, [ref]$value)
    return $value
}

function Format-Window([IntPtr] $handle) {
    $processId = [uint32]0
    [void][LedgeOverlayProbe]::GetWindowThreadProcessId($handle, [ref]$processId)
    $rect = Get-WindowRectValue $handle
    $owner = [LedgeOverlayProbe]::GetWindow($handle, 4)
    "H=$handle PID=$processId OWNER=$owner V=$([LedgeOverlayProbe]::IsWindowVisible($handle)) CLASS=$(Get-WindowClass $handle) TITLE=$(Get-WindowTitle $handle) RECT=$($rect.Left),$($rect.Top),$($rect.Right),$($rect.Bottom)"
}

$process = Get-Process LedgeNative -ErrorAction Stop
$ledgeProcessId = [uint32]$process.Id
$root = [IntPtr]$process.MainWindowHandle
[void][LedgeOverlayProbe]::ShowWindow($root, 9)
[void][LedgeOverlayProbe]::SetForegroundWindow($root)
$root = [IntPtr]$process.MainWindowHandle
$rootRect = Get-WindowRectValue $root
Write-Output "ROOT $(Format-Window $root)"

Write-Output "CHILDREN"
$child = [LedgeOverlayProbe]::GetWindow($root, 5)
while ($child -ne [IntPtr]::Zero) {
    Write-Output (Format-Window $child)
    $child = [LedgeOverlayProbe]::GetWindow($child, 2)
}

Write-Output "TOPLEVEL_OVERLAPPING_ROOT"
foreach ($window in [LedgeOverlayProbe]::GetTopLevelWindows()) {
    $rect = Get-WindowRectValue $window
    $intersects = $rect.Left -lt $rootRect.Right -and $rect.Right -gt $rootRect.Left -and
        $rect.Top -lt $rootRect.Bottom -and $rect.Bottom -gt $rootRect.Top
    $width = $rect.Right - $rect.Left
    $height = $rect.Bottom - $rect.Top
    if ([LedgeOverlayProbe]::IsWindowVisible($window) -and $intersects -and $width -gt 2 -and $height -gt 2) {
        Write-Output (Format-Window $window)
    }
}

Write-Output "LARGE_VISIBLE_DESCENDANTS_OF_SYSTEM_WINDOWS"
foreach ($parent in [IntPtr]721796, [IntPtr]327874, [IntPtr]328704, [IntPtr]197388) {
    foreach ($window in [LedgeOverlayProbe]::GetChildWindows($parent)) {
        $rect = Get-WindowRectValue $window
        $width = $rect.Right - $rect.Left
        $height = $rect.Bottom - $rect.Top
        if ([LedgeOverlayProbe]::IsWindowVisible($window) -and $width -gt 100 -and $height -gt 20) {
            Write-Output (Format-Window $window)
        }
    }
}

Write-Output "TOPLEVEL_VISIBLE_LARGE"
foreach ($window in [LedgeOverlayProbe]::GetTopLevelWindows()) {
    $rect = Get-WindowRectValue $window
    $width = $rect.Right - $rect.Left
    $height = $rect.Bottom - $rect.Top
    if ([LedgeOverlayProbe]::IsWindowVisible($window) -and $width -gt 100 -and $height -gt 20) {
        Write-Output (Format-Window $window)
    }
}
