# Makes a Windows shortcut (.lnk) to lite-xl with its own AppUserModelID, so that the
# windows started from it get their own taskbar group (with the shortcut's name and
# icon when it is pinned), apart from other lite-xl windows. Run it through
# make-shortcut.bat (Windows' default execution policy doesn't run .ps1 files).
param(
  [string]$Shortcut,
  [string]$Id,
  [string]$Arguments = '',
  [string]$Icon,
  [string]$Target,
  [string]$WorkingDirectory,
  [string]$Description,
  [switch]$Help
)
$ErrorActionPreference = 'Stop'

function Fail([string]$message) { [Console]::Error.WriteLine("make-shortcut: $message"); exit 1 }
# a path relative to the current directory (PowerShell's, which .NET's may not be)
function Get-FullPath([string]$path) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path) }

function Show-Usage {
  @'
Usage: make-shortcut -Shortcut NAME -Id APPID [options]

Makes a shortcut to lite-xl whose windows get their own taskbar group: Windows
groups taskbar buttons by AppUserModelID, and a window started from this
shortcut takes the shortcut's. Pin the shortcut (right-click it > Pin to
taskbar, or pin it from the Start menu) and its windows join the pin.

  -Shortcut NAME    The .lnk to write. A bare name ("Lite XL Terminal") goes in
                    the Start menu's Programs folder; else a path. ".lnk" is
                    added if missing. An existing shortcut is replaced.
  -Id APPID         The AppUserModelID, e.g. LiteXL.Terminal: at most 128
                    characters, no spaces. Different roles need different ids.
  -Arguments ARGS   Arguments for lite-xl, e.g. "--userdir C:\lite-xl\terminal"
                    (an instance with its own user dir keeps its own session).
  -Icon FILE[,N]    The icon: an .ico file, or the Nth icon in an .exe or .dll
                    (default: lite-xl.exe's own). For terminals:
                    resources\icons\terminal-window.ico.
  -Target EXE       The program (default: ..\build\lite-xl.exe from this script).
  -WorkingDirectory DIR   The directory lite-xl starts in.
  -Description TEXT The shortcut's tooltip.
  -Help             Show this.

Only windows started through the shortcut (or its pin) get the id: running
lite-xl.exe directly, or a project opened in a new window, uses the default
group. After changing a pinned shortcut's icon, unpin and pin it again.

Example, from the repository root: a shortcut for terminals, with its own user
dir and resources\icons\terminal-window.ico; a project folder after the user
dir opens it (\"...\" quotes a path with spaces):
  scripts\make-shortcut -Shortcut "Lite XL Terminal" -Id LiteXL.Terminal ^
    -Arguments "--userdir C:\Temp\lite-xl\user-terminal \"C:\my project\"" ^
    -Icon resources\icons\terminal-window.ico
'@
}

if ($Help -or (-not $Shortcut -and -not $Id)) { Show-Usage; exit 0 }
if (-not $Shortcut) { Fail "missing -Shortcut (run with -Help for usage)" }
if (-not $Id) { Fail "missing -Id (run with -Help for usage)" }
if ($Id.Length -gt 128 -or $Id -match '\s') { Fail "-Id: at most 128 characters, no spaces: '$Id'" }

if (-not $Target) { $Target = Join-Path $PSScriptRoot '..\build\lite-xl.exe' }
$Target = Get-FullPath($Target)
if (-not (Test-Path -LiteralPath $Target -PathType Leaf)) { Fail "no such program: $Target" }

if (-not $Shortcut.EndsWith('.lnk', [StringComparison]::OrdinalIgnoreCase)) { $Shortcut += '.lnk' }
if (-not (Split-Path $Shortcut)) {
  $Shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) $Shortcut
}
$Shortcut = Get-FullPath($Shortcut)

if ($Icon) {
  # FILE or FILE,N; the file must exist (the shell shows a blank icon otherwise)
  $iconFile = $Icon; $iconIndex = 0
  if ($Icon -match '^(.*),(-?\d+)$') { $iconFile = $Matches[1]; $iconIndex = [int]$Matches[2] }
  $iconFile = Get-FullPath($iconFile)
  if (-not (Test-Path -LiteralPath $iconFile -PathType Leaf)) { Fail "no such icon file: $iconFile" }
  $Icon = "$iconFile,$iconIndex"
}

$lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($Shortcut)
$lnk.TargetPath = $Target
$lnk.Arguments = $Arguments
if ($WorkingDirectory) { $lnk.WorkingDirectory = Get-FullPath($WorkingDirectory) }
if ($Icon) { $lnk.IconLocation = $Icon }
if ($Description) { $lnk.Description = $Description }
$lnk.Save()

# WScript can't set the AppUserModelID: set System.AppUserModel.ID through the
# shortcut's property store.
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class LiteXLShortcutAppId {
  [StructLayout(LayoutKind.Sequential)] public struct PKEY { public Guid fmtid; public uint pid; }
  [StructLayout(LayoutKind.Sequential)] public struct PV { public ushort vt, r1, r2, r3; public IntPtr p, p2; }
  [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IPropertyStore {
    void GetCount(out uint c); void GetAt(uint i, out PKEY k); void GetValue(ref PKEY k, out PV v);
    void SetValue(ref PKEY k, ref PV v); void Commit();
  }
  [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
  static extern void SHGetPropertyStoreFromParsingName(string path, IntPtr bc, int flags, ref Guid iid, out IPropertyStore ps);
  const ushort VT_LPWSTR = 31;
  static PKEY Key() { PKEY k; k.fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"); k.pid = 5; return k; }
  static IPropertyStore Open(string path, int flags) {
    Guid iid = typeof(IPropertyStore).GUID; IPropertyStore ps;
    SHGetPropertyStoreFromParsingName(path, IntPtr.Zero, flags, ref iid, out ps); return ps;
  }
  public static void Set(string path, string id) {
    IPropertyStore ps = Open(path, 2 /* GPS_READWRITE */);
    PKEY k = Key(); PV v = new PV(); v.vt = VT_LPWSTR; v.p = Marshal.StringToCoTaskMemUni(id);
    try { ps.SetValue(ref k, ref v); ps.Commit(); }
    finally { Marshal.FreeCoTaskMem(v.p); Marshal.ReleaseComObject(ps); }
  }
  public static string Get(string path) {
    IPropertyStore ps = Open(path, 0); PKEY k = Key(); PV v;
    try { ps.GetValue(ref k, out v); } finally { Marshal.ReleaseComObject(ps); }
    return v.vt == VT_LPWSTR ? Marshal.PtrToStringUni(v.p) : null;
  }
}
'@
[LiteXLShortcutAppId]::Set($Shortcut, $Id)
if ([LiteXLShortcutAppId]::Get($Shortcut) -ne $Id) { Fail "couldn't set the AppUserModelID on $Shortcut" }

"Wrote $Shortcut"
"  target:  `"$Target`" $Arguments"
"  app id:  $Id"
if ($Icon) { "  icon:    $Icon" }
