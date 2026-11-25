"""Source guards only; real IPC races are tested by commit_ipc_tests on Windows."""
import unittest
from pathlib import Path
W = Path(__file__).resolve().parents[2]
class Contracts(unittest.TestCase):
    def test_claim_precedes_side_effects(self):
        c=(W/'Native/WindowCoordinator.cpp').read_text().split('bool WindowCoordinator::ToggleTaskbarWindow',1)[1].split('bool WindowCoordinator::ToggleWindow',1)[0]
        self.assertLess(c.index('ValidateEventToken'),c.index('InterlockedCompareExchange'))
        self.assertLess(c.index('InterlockedCompareExchange'),c.index('controller->ToggleTaskbar()'))
    def test_single_owner_during_bootstrap(self):
        a=(W/'Native/App.cpp').read_text()
        self.assertIn('if (taskbarHookBridge_.available() && !taskbarHookBridge_.rejectedBuild()) return false;',a)
        self.assertIn('click.processCreated, click.claimState',a)
        self.assertIn('GetTickCount64() - click.tick > 750',a)
        self.assertIn('taskbarHookBridge_.HandleMessage',a)
    def test_rejected_build_uses_explicit_fallback(self):
        a=(W/'Native/App.cpp').read_text()
        self.assertIn('identity.executablePath) ||',a)
        self.assertIn('windows_.ToggleTaskbarFallback(click.target, click.session)',a)
        b=(W/'Native/TaskbarHookBridge.cpp').read_text()
        self.assertIn('if (hook_ && (installed() || rejectedBuild())) return;',b)
        self.assertIn('result == ERROR_REVISION_MISMATCH',b)
        c=(W/'Native/WindowCoordinator.cpp').read_text().split('bool WindowCoordinator::ToggleTaskbarFallback',1)[1].split('bool WindowCoordinator::CollapseWindow',1)[0]
        self.assertIn('expectedSessionToken == 0',c)
        self.assertIn('controller->ToggleTaskbar()',c)
        self.assertNotIn('ToggleIndicator()',c)
    def test_timeout_is_atomic_not_ack_based(self):
        s=(W/'TaskbarHookAdapter/CommitIpc.cpp').read_text()
        self.assertIn('InterlockedCompareExchange(claim.state, 2, 0)',s)
        self.assertIn('return prior == 1 ? Decision::committed',s)
        self.assertIn('GetNamedPipeServerProcessId',s)
        self.assertIn('serverSession == currentSession',s)
        self.assertIn('ERROR_BROKEN_PIPE, context_',s)
    def test_loader_bootstrap_and_fixture_isolation(self):
        e=(W/'TaskbarHookAdapter/HookEntry.cpp').read_text()
        self.assertIn('wParam == PM_REMOVE',e)
        self.assertIn('TryAcquireSRWLockExclusive',e)
        c=(W/'TaskbarHookAdapter/CMakeLists.txt').read_text()
        production=c.split('add_library(ledge_taskbar_ipc STATIC',1)[1].split('add_executable(commit_ipc_tests',1)[0]
        self.assertNotIn('LEDGE_IPC_SELF_TEST',production)
        self.assertIn('HookTests.cpp Fixture.cpp',c)
    def test_embedded_runtime_wired(self):
        c=(W/'Native/CMakeLists.txt').read_text()
        self.assertIn('foreach(_target LedgeNative LedgeNativeRuntime)',c)
        self.assertIn('PRIVATE ledge_taskbar_ipc',c)
        self.assertIn('add_library(LedgeNativeRuntime SHARED',c)
if __name__=='__main__': unittest.main()
