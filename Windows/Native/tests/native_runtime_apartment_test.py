"""Source contract only; Windows runtime validation is still required."""
from pathlib import Path
import unittest

WINDOWS = Path(__file__).resolve().parents[2]

class NativeRuntimeApartmentTests(unittest.TestCase):
    def test_windows_sta_is_selected_before_start(self):
        source = (WINDOWS / 'Settings/Bridge/NativeRuntimeHost.cs').read_text()
        setup = source.split('var nativeThread = new Thread(RunNativeLoop)', 1)[1].split('nativeThread.Start();', 1)[0]
        self.assertRegex(setup, r'if\s*\(OperatingSystem.IsWindows\(\)\)\s*\{\s*nativeThread.SetApartmentState\(ApartmentState.STA\);\s*\}')
        self.assertLess(source.index('nativeThread.SetApartmentState('), source.index('_handle = NativeApi.Create('))
        self.assertLess(source.index('nativeThread.Start();'), source.index('_nativeThread = nativeThread;'))

    def test_native_sta_and_separate_uia_mta_are_preserved(self):
        app = (WINDOWS / 'Native/App.cpp').read_text()
        worker = (WINDOWS / 'Native/TaskbarIntent.cpp').read_text()
        self.assertIn('CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)', app)
        self.assertIn('CoInitializeEx(nullptr, COINIT_MULTITHREADED)', worker)
        self.assertIn('if (taskbarComInitialized_) CoUninitialize();', app)

if __name__ == '__main__':
    unittest.main()
