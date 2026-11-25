"""Compile the actual taskbar toggle method against animation-state doubles."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from controller_source import controller_source
W = Path(__file__).resolve().parents[2]
PRE = r'''
#include <optional>
struct WindowController {
 enum class AnimationKind { stowing, expanding, collapsing };
 struct Animation { AnimationKind kind; };
 enum class Placement { floating, stowed, expanded };
 Placement placement_ = Placement::stowed;
 bool IsStowed() const { return placement_ != Placement::floating; }
 bool IsExpandedPlacement() const { return placement_ == Placement::expanded; }
 void ClearExpandedPlacement() { if (placement_ == Placement::expanded) placement_ = Placement::stowed; }
 bool maximizedSuspended_=false, pinned_=false;
 std::optional<Animation> animation_;
 int expands=0, collapses=0, restores=0;
 bool LeaveMaximizeState(){return true;}
 bool ResumeMaximizedTarget(){return true;}
 bool Restore(){++restores;return true;}
 bool Expand(bool){++expands;return true;}
 bool Collapse(){++collapses;return true;}
 bool CollapseExplicitly(){pinned_=false;return Collapse();}
 bool ToggleIndicator();
 bool ToggleTaskbar();
};
'''
MAIN=r'''
int main(){
 for(int state=0;state<4;++state) for(bool pin:{false,true}) {
  WindowController w;w.pinned_=pin;w.placement_=state!=0?WindowController::Placement::expanded:WindowController::Placement::stowed;
  if(state==2)w.animation_=WindowController::Animation{WindowController::AnimationKind::expanding};
  if(state==3)w.animation_=WindowController::Animation{WindowController::AnimationKind::collapsing};
  if(!w.ToggleTaskbar())return 1;
  if(state==0 ? (w.expands!=1||w.collapses!=0) : (w.expands!=0||w.collapses!=1||w.pinned_))return 10+state;
 }
 WindowController w;w.placement_=WindowController::Placement::floating;
 if(w.ToggleTaskbar()||w.expands||w.collapses)return 30;
}
'''
class ToggleRegression(unittest.TestCase):
 def test_actual_method(self):
  s=controller_source()
  indicator='bool WindowController::ToggleIndicator'+s.split('bool WindowController::ToggleIndicator',1)[1].split('void WindowController::HandleIndicatorClick',1)[0]
  # Before the fix, the taskbar uses the generic indicator toggle directly.
  method = '' if 'bool WindowController::ToggleTaskbar()' in indicator else 'bool WindowController::ToggleTaskbar(){return ToggleIndicator();}'
  with tempfile.TemporaryDirectory() as d:
   p=Path(d);(p/'test.cpp').write_text(PRE+indicator+method+MAIN)
   subprocess.run(['clang++','-std=c++20','-Wall','-Wextra','-Werror',str(p/'test.cpp'),'-o',str(p/'test')],check=True)
   subprocess.run([str(p/'test')],check=True)
if __name__=='__main__':unittest.main()
