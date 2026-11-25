import pathlib
import unittest
ROOT = pathlib.Path(__file__).resolve().parent

class SourceContracts(unittest.TestCase):
    def test_no_remote_injection_or_process_termination(self):
        source = (ROOT / 'HookAdapter.cpp').read_text()
        for api in ('CreateRemoteThread', 'WriteProcessMemory', 'TerminateProcess', 'DllMain'):
            # DllMain appears only in a prohibition comment.
            if api != 'DllMain':
                self.assertNotIn(api, source)
        self.assertIn('thread!=GetCurrentThreadId()', source)
        self.assertIn('FindWindowW(L"Shell_TrayWnd", nullptr)', source)
        self.assertIn('resolveVerified(module,resolved,reason,&failure)', source)

    def test_attach_and_explicit_commit_semantics(self):
        source = (ROOT / 'HookAdapter.cpp').read_text()
        self.assertIn('DetourAttach(', source)
        self.assertIn('DetourTransactionCommit()', source)
        self.assertIn('DetourTransactionAbort()', source)
        self.assertIn('GET_MODULE_HANDLE_EX_FLAG_PIN', source)
        self.assertIn('if(suppressOriginal(decision))return;', source)
        self.assertIn('original(self,group,index,action,arg4,arg5);', source)

    def test_protocol_has_explicit_operation_and_reserved_fields(self):
        protocol = (ROOT / 'CommitProtocol.h').read_text()
        ipc = (ROOT / 'CommitIpc.cpp').read_text()
        self.assertIn('enum class RequestKind', protocol)
        self.assertIn('installStatus = 2', protocol)
        self.assertIn('std::uint8_t reserved[8];', protocol)
        self.assertIn('static_assert(sizeof(RequestPacket) == 96)', protocol)
        self.assertIn('static_assert(sizeof(ResponsePacket) == 32)', protocol)
        self.assertIn('ValidResponse', ipc)
        self.assertIn('FILE_FLAG_FIRST_PIPE_INSTANCE', ipc)
        self.assertIn('PIPE_REJECT_REMOTE_CLIENTS', ipc)
        self.assertIn('IsExpectedLedgeServer', ipc)
        self.assertIn('GetNamedPipeServerProcessId', ipc)
        self.assertIn('sizeof(request), INFINITE)', ipc)
        self.assertNotIn('const_cast<RequestPacket*>', ipc)

    def test_exact_build_catalog_and_failure_routing(self):
        catalog = (ROOT / 'VerifiedBuildCatalog.h').read_text()
        arm64 = (ROOT / 'VerifiedBuild.h').read_text()
        x64 = (ROOT / 'VerifiedBuildX64.h').read_text()
        gate = (ROOT / 'SymbolGate.cpp').read_text()
        hook = (ROOT / 'HookAdapter.cpp').read_text()
        self.assertIn('#include "VerifiedBuild.h"', catalog)
        self.assertIn('#include "VerifiedBuildX64.h"', catalog)
        self.assertIn('std::array<BuildManifest, 1> kArm64Builds', catalog)
        self.assertIn('std::array<BuildManifest, 1> kX64Builds', catalog)
        self.assertIn('CurrentBuildManifests()', gate)
        self.assertIn('verified_build_arm64', arm64)
        self.assertIn('verified_build_x64', x64)
        self.assertNotIn('#include "VerifiedBuildX64.h"', gate)
        self.assertIn('ERROR_INVALID_DATA', hook)
        self.assertIn('ResolveFailure::revisionMismatch', hook)

    def test_fixture_entry_is_not_in_production(self):
        source = (ROOT / 'HookAdapter.cpp').read_text()
        fixture = source.index('DWORD InstallFixture')
        self.assertIn('#ifdef LEDGE_HOOK_SELF_TEST', source[:fixture])
        cmake = (ROOT / 'CMakeLists.txt').read_text()
        self.assertIn('target_compile_definitions(hook_fixture_tests PRIVATE LEDGE_HOOK_SELF_TEST)', cmake)
        self.assertNotIn('target_compile_definitions(LedgeTaskbarHook PRIVATE LEDGE_HOOK_SELF_TEST)', cmake)

if __name__ == '__main__':
    unittest.main()
