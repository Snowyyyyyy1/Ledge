"""Read-only packaging contracts for the single-process Windows bundle."""
from pathlib import Path
import os
import re
import unittest

ROOT = Path(__file__).resolve().parent

class SingleProcessPackagingTests(unittest.TestCase):
    def read(self, name):
        return (ROOT / name).read_text(encoding="utf-8-sig")

    def test_bundle_uses_winui_host_and_native_runtime(self):
        text = self.read("Build-WindowsBundle.ps1")
        self.assertIn('"Ledge.exe"', text)
        self.assertIn('"-p:Version=$Version"', text)
        self.assertIn('"LedgeNative.dll"', text)
        self.assertIn('"LedgeNative.exe"', text)
        self.assertNotIn('Zip root does not contain both LedgeNative.exe and LedgeSettings.exe.', text)

    def test_installer_shortcuts_and_launch_use_ledge_exe(self):
        text = self.read("LedgeSetup.nsi")
        self.assertIn('!define APP_EXE         "Ledge.exe"', text)
        self.assertIn('!define APP_MAINTENANCE "LedgeNative.exe"', text)
        self.assertIn(r'CreateShortcut "$DESKTOP\${APP_NAME}.lnk" "$INSTDIR\${APP_EXE}"', text)
        self.assertIn("Exec '\"$INSTDIR\\${APP_EXE}\"'", text)

    def test_upgrade_detects_legacy_resident_and_retargets_existing_shortcut(self):
        text = self.read("LedgeSetup.nsi")
        self.assertIn('IfFileExists "$INSTDIR\\${APP_EXE}" upgrade 0', text)
        self.assertIn('IfFileExists "$INSTDIR\\${APP_MAINTENANCE}" upgrade freshInstall', text)
        upgrade = text.split("\nupgrade:", 1)[1].split("\nfilesInstalled:", 1)[0]
        self.assertIn('!insertmacro _RunMaintenance', upgrade)
        self.assertIn('IfFileExists "$DESKTOP\\${APP_NAME}.lnk" 0 filesInstalled', upgrade)
        self.assertIn('CreateShortcut', upgrade)

    def test_validator_requires_host_runtime_and_legacy_helper(self):
        text = self.read("Validate-WindowsBundle.ps1")
        for name in ("Ledge.exe", "Ledge.dll", "Ledge.pri", "Ledge.deps.json", "Ledge.runtimeconfig.json", "LedgeNative.dll", "LedgeNative.exe", "zh-Hans\\Ledge.resources.dll"):
            self.assertIn(name, text)
        self.assertIn('foreach ($entryPoint in @("Ledge.exe", "LedgeNative.dll", "LedgeNative.exe"))', text)
        self.assertIn('-RelativePath "Ledge.dll" `', text)
        self.assertIn('-Kind "Managed"', text)
        hook = text.split('-RelativePath "LedgeTaskbarHook.dll"', 1)[1].split('}', 1)[0]
        self.assertIn('-Kind "Native"', hook)
        self.assertNotIn('-Kind "Native hook"', hook)

    def test_apphost_is_native_and_application_assembly_is_managed(self):
        text = self.read("Validate-WindowsBundle.ps1")
        for name, kind in (("Ledge.exe", "Native"), ("Ledge.dll", "Managed"),
                           ("LedgeNative.dll", "Native"), ("LedgeNative.exe", "Native")):
            self.assertRegex(text, rf'-RelativePath "{re.escape(name)}" `\s*'
                             rf'-BundleRoot \$bundleRoot `\s*'
                             rf'-ExpectedArchitecture \$script:EffectiveArchitecture `\s*'
                             rf'-Kind "{kind}"')

    def test_signing_covers_host_runtime_and_legacy_helper(self):
        text = self.read("Sign-WindowsBundle.ps1")
        self.assertIn('"Ledge.exe", "LedgeNative.dll", "LedgeNative.exe"', text)

    def test_signer_includes_optional_hook_without_logging_password(self):
        text = self.read("Sign-WindowsBundle.ps1")
        self.assertIn('"LedgeTaskbarHook.dll"', text)
        self.assertNotIn('($args -join " ")', text)

    def test_publisher_forwards_detours_to_bundle(self):
        text = self.read("Publish-WindowsRelease.ps1")
        self.assertIn('[string]$DetoursSourceDir', text)
        self.assertEqual(1, text.count('DetoursSourceDir = $DetoursSourceDir'))

    def test_both_architectures_build_and_stage_hook(self):
        bundle = self.read("Build-WindowsBundle.ps1")
        self.assertNotIn("if ($Architecture -eq 'ARM64')", bundle)
        self.assertEqual(1, bundle.count('[string]$DetoursSourceDir'))
        self.assertEqual(1, bundle.count('-DLEDGE_BUILD_TASKBAR_HOOK=ON'))
        self.assertEqual(1, bundle.count('-DDETOURS_SOURCE_DIR=$DetoursSourceDir'))
        cmake = (ROOT.parent / "TaskbarHookAdapter/CMakeLists.txt").read_text()
        self.assertIn('STREQUAL "x64"', cmake)

    def test_bridge_checks_architecture_before_loading_and_on_refresh(self):
        bridge = (ROOT.parent / "Native/TaskbarHookBridge.cpp").read_text()
        start = bridge.split("bool TaskbarHookBridge::Start(", 1)[1].split("bool TaskbarHookBridge::EnsureServer", 1)[0]
        self.assertLess(start.index("ResolveExplorer("), start.index("LoadLibraryW("))
        self.assertIn("MatchesNativeHostArchitecture(process)", bridge)
        refresh = bridge.split("void TaskbarHookBridge::Refresh(bool force)", 1)[1].split("void TaskbarHookBridge::Stop()", 1)[0]
        self.assertNotIn("if (!available_", refresh)
        rejected = refresh.split("if (!ResolveExplorer", 1)[1].split("DWORD sessionId", 1)[0]
        self.assertIn("available_ = false;", rejected)
        self.assertIn("ResetRemoteStatus();", rejected)

    @unittest.skipIf(os.name == "nt", "Portable C++ guard harness uses the host POSIX compiler")
    def test_architecture_guard_decisions(self):
        import subprocess
        import tempfile
        import textwrap
        bridge = (ROOT.parent / "Native/TaskbarHookBridge.cpp").read_text()
        guard = bridge.split("bool MatchesNativeHostArchitecture", 1)[1].split("bool ProcessCreation", 1)[0]
        stub = textwrap.dedent(r"""
            #include <cassert>
            using BOOL = int;
            using USHORT = unsigned short;
            using HANDLE = void*;
            using HMODULE = void*;
            #define WINAPI
            constexpr USHORT IMAGE_FILE_MACHINE_UNKNOWN = 0;
            constexpr USHORT IMAGE_FILE_MACHINE_AMD64 = 0x8664;
            constexpr USHORT IMAGE_FILE_MACHINE_ARM64 = 0xaa64;
            bool haveKernel = true, haveQuery = true, ownOk = true, peerOk = true;
            USHORT ownP = 0, ownN = 0, peerP = 0, peerN = 0;
            HANDLE GetCurrentProcess() { return reinterpret_cast<HANDLE>(1); }
            HMODULE GetModuleHandleW(const wchar_t*) { return haveKernel ? GetCurrentProcess() : nullptr; }
            BOOL Query(HANDLE h, USHORT* p, USHORT* n) {
                bool own = h == GetCurrentProcess();
                *p = own ? ownP : peerP; *n = own ? ownN : peerN;
                return own ? ownOk : peerOk;
            }
            using Proc = BOOL (*)(HANDLE, USHORT*, USHORT*);
            Proc GetProcAddress(HMODULE, const char*) { return haveQuery ? Query : nullptr; }
        """)
        main = textwrap.dedent(r"""
            int main() {
                HANDLE peer = reinterpret_cast<HANDLE>(2);
                ownN = peerN = EXPECTED_MACHINE;
                assert(MatchesNativeHostArchitecture(peer) == EXPECT_SUPPORTED);
                peerN = 0; assert(!MatchesNativeHostArchitecture(peer)); peerN = ownN;
                ownP = IMAGE_FILE_MACHINE_AMD64;
                ownN = peerN = IMAGE_FILE_MACHINE_ARM64;
                assert(!MatchesNativeHostArchitecture(peer));
                ownP = 0; ownN = peerN = EXPECTED_MACHINE;
                peerP = IMAGE_FILE_MACHINE_AMD64;
                assert(!MatchesNativeHostArchitecture(peer)); peerP = 0;
                ownOk = false; assert(!MatchesNativeHostArchitecture(peer)); ownOk = true;
                peerOk = false; assert(!MatchesNativeHostArchitecture(peer)); peerOk = true;
                haveKernel = false; assert(!MatchesNativeHostArchitecture(peer)); haveKernel = true;
                haveQuery = false; assert(!MatchesNativeHostArchitecture(peer));
            }
        """)
        with tempfile.TemporaryDirectory(prefix="ledge-arch-guard-") as tmp:
            source = Path(tmp) / "guard.cpp"
            source.write_text(stub + "bool MatchesNativeHostArchitecture" + guard + main)
            for macros in (("_M_X64", "EXPECTED_MACHINE=0x8664", "EXPECT_SUPPORTED=true"),
                           ("_M_ARM64", "EXPECTED_MACHINE=0xaa64", "EXPECT_SUPPORTED=true"),
                           ("_M_ARM64EC", "_M_X64", "EXPECTED_MACHINE=0xaa64", "EXPECT_SUPPORTED=false"),
                           ("EXPECTED_MACHINE=0", "EXPECT_SUPPORTED=false")):
                executable = Path(tmp) / "guard"
                subprocess.run([os.environ.get("CXX", "c++"), "-std=c++20",
                                *["-D" + m for m in macros], str(source), "-o", str(executable)], check=True, capture_output=True)
                subprocess.run([str(executable)], check=True, capture_output=True)

    def test_hook_lock_preflight_is_first_in_both_sections(self):
        text = self.read("LedgeSetup.nsi")
        for name in ("Ledge", "Uninstall"):
            section = text.split(f'Section "{name}"', 1)[1].split("SectionEnd", 1)[0]
            first = next(line.strip() for line in section.splitlines()
                         if line.strip() and not line.lstrip().startswith(";"))
            self.assertEqual(first, "!insertmacro _CheckHookWritable")

    def test_hook_lock_probe_never_writes_and_fails_closed(self):
        text = self.read("LedgeSetup.nsi")
        probe = text.split("!macro _CheckHookWritable", 1)[1].split("!macroend", 1)[0]
        self.assertIn('LedgeTaskbarHook.dll', probe)
        self.assertIn('i 0x40000000, i 7, p 0, i 3, i 0x80, p 0', probe)
        self.assertIn('kernel32::CloseHandle(p r0)', probe)
        self.assertIn('${If} $0 == -1', probe)
        self.assertIn('${If} $1 != 2', probe)
        self.assertIn('${AndIf} $1 != 3', probe)
        self.assertIn('SetErrorLevel 1', probe)
        self.assertIn('DetailPrint', probe)
        self.assertIn('Abort', probe)
        for unsafe in ('WriteFile', 'Delete ', 'RMDir ', 'Exec', 'Reboot', '/REBOOTOK'):
            self.assertNotIn(unsafe, probe)

if __name__ == "__main__":
    unittest.main()
