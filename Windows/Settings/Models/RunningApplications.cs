using System.Runtime.InteropServices;
using System.Text;

namespace Ledge.Settings.Models;

// The Applications page's "Running" list: executables that have a window the
// user could drag to an edge right now. The window filter is a light version of
// Native's WindowController::IsUsableTarget (visible, unowned, not a tool
// window, not the desktop or taskbar), plus the cloaked check Alt+Tab uses, so
// suspended UWP and shell surfaces do not show up. Elevated processes are left
// out: UIPI stops Native from moving their windows, so adding one would do
// nothing. Paths come from QueryFullProcessImageNameW, the same source Native
// records when it adds the foreground app.
internal static class RunningApplications
{
    // One host process for every UWP app: adding it would manage all of them.
    private static readonly string[] HostExecutables = ["ApplicationFrameHost.exe"];

    public static List<string> ProcessPaths()
    {
        var processIds = new HashSet<uint>();
        var ownProcess = (uint)Environment.ProcessId;
        EnumWindows((window, _) =>
        {
            if (IsCandidate(window) && GetWindowThreadProcessId(window, out var processId) != 0 &&
                processId != ownProcess)
            {
                processIds.Add(processId);
            }
            return true;
        }, 0);

        var ownElevated = IsElevated(GetCurrentProcess());
        var paths = new List<string>();
        foreach (var processId in processIds)
        {
            var path = ImagePath(processId, ownElevated);
            if (path is null || paths.Contains(path, StringComparer.OrdinalIgnoreCase) ||
                HostExecutables.Contains(Path.GetFileName(path), StringComparer.OrdinalIgnoreCase))
            {
                continue;
            }
            paths.Add(path);
        }
        return paths;
    }

    private static bool IsCandidate(nint window)
    {
        if (!IsWindowVisible(window) || GetWindow(window, GW_OWNER) != 0 || GetWindowTextLengthW(window) == 0)
            return false;
        var extendedStyle = (long)GetWindowLongPtrW(window, GWL_EXSTYLE);
        if ((extendedStyle & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) != 0) return false;
        if (DwmGetWindowAttribute(window, DWMWA_CLOAKED, out var cloaked, sizeof(int)) == 0 && cloaked != 0)
            return false;

        var className = new StringBuilder(64);
        GetClassNameW(window, className, className.Capacity);
        return className.ToString() is not ("Progman" or "WorkerW" or "Shell_TrayWnd" or "Shell_SecondaryTrayWnd");
    }

    private static string? ImagePath(uint processId, bool ownElevated)
    {
        var process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, processId);
        if (process == 0) return null;
        try
        {
            if (!ownElevated && IsElevated(process)) return null;
            var buffer = new StringBuilder(1024);
            var length = buffer.Capacity;
            return QueryFullProcessImageNameW(process, 0, buffer, ref length) && length > 0
                ? buffer.ToString(0, length)
                : null;
        }
        finally
        {
            CloseHandle(process);
        }
    }

    // A token that cannot be read is treated as not elevated, like Native's
    // RunsAboveOurIntegrity: an unknown level is not a higher one.
    private static bool IsElevated(nint process)
    {
        if (!OpenProcessToken(process, TOKEN_QUERY, out var token)) return false;
        try
        {
            return GetTokenInformation(token, TokenElevation, out var elevated, sizeof(int), out _) && elevated != 0;
        }
        finally
        {
            CloseHandle(token);
        }
    }

    private const uint GW_OWNER = 4;
    private const int GWL_EXSTYLE = -20;
    private const long WS_EX_TOOLWINDOW = 0x00000080;
    private const long WS_EX_NOACTIVATE = 0x08000000;
    private const uint DWMWA_CLOAKED = 14;
    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const uint TOKEN_QUERY = 0x0008;
    private const int TokenElevation = 20;

    private delegate bool EnumWindowsProc(nint window, nint parameter);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool EnumWindows(EnumWindowsProc callback, nint parameter);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool IsWindowVisible(nint window);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint GetWindow(nint window, uint command);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int GetWindowTextLengthW(nint window);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint GetWindowLongPtrW(nint window, int index);

    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int GetClassNameW(nint window, StringBuilder className, int maxCount);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetWindowThreadProcessId(nint window, out uint processId);

    [DllImport("dwmapi.dll", ExactSpelling = true)]
    private static extern int DwmGetWindowAttribute(nint window, uint attribute, out int value, int size);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint GetCurrentProcess();

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint OpenProcess(uint access, bool inherit, uint processId);

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageNameW(nint process, uint flags, StringBuilder name, ref int size);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern bool CloseHandle(nint handle);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern bool OpenProcessToken(nint process, uint access, out nint token);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern bool GetTokenInformation(nint token, int informationClass, out int information,
                                                   int length, out int returnLength);
}
