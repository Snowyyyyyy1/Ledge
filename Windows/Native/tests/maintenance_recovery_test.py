"""Execute production maintenance aggregation with controlled recovery outcomes.

These are policy tests, not real HWND, installer or storage-fault acceptance.
"""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import unittest

NATIVE = Path(__file__).resolve().parents[1]


class MaintenanceRecoveryTests(unittest.TestCase):
    def test_all_slots_and_live_owners_fail_closed(self):
        source = (NATIVE / 'WindowCoordinator.cpp').read_text()
        start = source.index('maintenance::RestoreSummary WindowCoordinator::RestoreAllForMaintenance()')
        end = source.index('\nbool WindowCoordinator::Shutdown()', start)
        methods = source[start:end]
        program = r'''
#include <memory>
#include <vector>
#include <cstddef>
namespace ledge::core {
enum class RescueReadStatus { missing, valid, ioError, corrupt, tooLarge };
struct ReadResult { RescueReadStatus status = RescueReadStatus::missing; std::vector<int> records; };
ReadResult slots[32];
bool discardAllowed[32]{};
struct RescueStore {
    int slot;
    explicit RescueStore(int value):slot(value){}
    ReadResult read() const { return slots[slot]; }
};
}
namespace ledge::native {
namespace maintenance {
enum class Status { safe, unresolved, unknown };
struct RestoreSummary { Status status; bool cleanupPending; };
}
constexpr std::size_t kMaxRescueSlots = 32;
struct Controller {
    int slot; bool stowed = false, pending = false;
    bool IsStowed() const { return stowed; }
    bool HasCleanupPending() const { return pending; }
    bool ReplayPending() { return false; }
    bool DiscardUnreplayableRescueForMaintenance() {
        if (!ledge::core::discardAllowed[slot]) return false;
        ledge::core::slots[slot] = {};
        return true;
    }
};
struct WindowCoordinator {
    struct Entry {
        int slot;
        ledge::core::RescueStore rescueStore;
        std::unique_ptr<Controller> controller;
        explicit Entry(int s):slot(s),rescueStore(s),controller(new Controller{s}){}
    };
    std::vector<std::unique_ptr<Entry>> entries_;
    bool RestoreAll() { return false; } // controlled restore outcome remains below
    int PathForSlot(std::size_t slot) { return static_cast<int>(slot); }
    bool IsSlotInUse(std::size_t slot) {
        for (const auto& e:entries_) if (e->slot == static_cast<int>(slot)) return true;
        return false;
    }
    std::unique_ptr<Entry> CreateEntry(std::size_t slot, bool ui) {
        if (ui) return nullptr;
        return std::make_unique<Entry>(static_cast<int>(slot));
    }
    maintenance::RestoreSummary RestoreAllForMaintenance();
    maintenance::RestoreSummary ReplayPendingForMaintenance();
};
''' + methods + r'''
}
int main() {
    using namespace ledge::native;
    using ledge::core::RescueReadStatus;
    using ledge::core::slots;
    using maintenance::Status;
    WindowCoordinator c;
    if(c.RestoreAllForMaintenance().status != Status::safe) return 1;
    for(auto bad:{RescueReadStatus::corrupt,RescueReadStatus::ioError,RescueReadStatus::tooLarge}) {
        slots[31]={bad,{}};
        if(c.RestoreAllForMaintenance().status != Status::unknown) return 2;
    }
    slots[31]={RescueReadStatus::valid,{9}};
    if(c.RestoreAllForMaintenance().status != Status::unresolved) return 3;
    ledge::core::discardAllowed[31]=true;
    if(c.RestoreAllForMaintenance().status != Status::safe) return 4;
    auto live=std::make_unique<WindowCoordinator::Entry>(7);
    live->controller->stowed=true;
    c.entries_.push_back(std::move(live));
    if(c.RestoreAllForMaintenance().status != Status::unresolved) return 5;
    c.entries_[0]->controller->stowed=false;
    c.entries_[0]->controller->pending=true;
    if(!c.RestoreAllForMaintenance().cleanupPending) return 6;
    slots[7]={RescueReadStatus::corrupt,{}};
    if(c.RestoreAllForMaintenance().status != Status::unknown) return 7;
    slots[7]={RescueReadStatus::valid,{9}};
    ledge::core::discardAllowed[7]=true;
    if(c.RestoreAllForMaintenance().status != Status::unresolved) return 8;
    if(slots[7].records.empty()) return 9; // must not replay another live owner's slot
}
'''
        with tempfile.TemporaryDirectory(prefix='ledge-maintenance-summary-') as directory:
            cpp = Path(directory) / 'test.cpp'
            binary = Path(directory) / 'test'
            cpp.write_text(program)
            subprocess.run(shlex.split(os.environ.get('CXX', 'c++')) +
                           ['-std=c++20', '-Wall', '-Wextra', '-Werror', str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_installer_never_force_kills_on_timeout(self):
        script = (NATIVE.parent / 'tools' / 'Invoke-Maintenance.ps1').read_text()
        installer = (NATIVE.parent / 'tools' / 'LedgeSetup.nsi').read_text()
        self.assertIn('WaitForExit($TimeoutSeconds * 1000)', script)
        self.assertIn('exit 24', script)
        self.assertNotIn('Stop-Process', script)
        self.assertNotIn('.Kill(', script)
        self.assertNotIn('nsExec::', installer)
        self.assertNotIn('taskkill.exe', installer)
        self.assertIn('SetErrorLevel 1', installer)

    def test_no_resident_replay_requires_exclusive_singleton(self):
        source = (NATIVE / 'App.cpp').read_text()
        body = source.split('int App::RunMaintenance(', 1)[1].split('DWORD residentPid', 1)[0]
        self.assertLess(body.index('is_regular_file'), body.index('ReplayPendingForMaintenance'))
        self.assertLess(body.index('CreateMutexW'), body.index('ReplayPendingForMaintenance'))
        self.assertLess(body.index('ERROR_ALREADY_EXISTS'), body.index('ReplayPendingForMaintenance'))


if __name__ == '__main__':
    unittest.main()
