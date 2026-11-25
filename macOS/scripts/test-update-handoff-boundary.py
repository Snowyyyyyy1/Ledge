from pathlib import Path
import unittest
R=Path(__file__).resolve().parents[1]/'Sources/Ledge'
class Boundary(unittest.TestCase):
 def test_explicit_and_staged_install_both_latch_handoff(self):
  s=(R/'UpdaterService.swift').read_text()
  self.assertIn('willInstallUpdate item: SUAppcastItem',s)
  self.assertIn('willInstallUpdateOnQuit item: SUAppcastItem',s)
  self.assertEqual(s.count('UpdaterService.shared.noteUpdateInstallOnQuit(item.displayVersionString)'),2)
 def test_refused_quit_does_not_cancel_sparkle_install_marker(self):
  s=(R/'AppDelegate.swift').read_text()
  self.assertNotIn('cancelUpdateInstallOnQuit',s)
  self.assertIn('coordinator.cancelUpdateHandoff()',s)
if __name__=='__main__':unittest.main()
