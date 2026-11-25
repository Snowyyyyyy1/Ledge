"""Compile the actual coordinator method with strict identity/claim test doubles."""
from pathlib import Path
import subprocess, tempfile, unittest
W = Path(__file__).resolve().parents[2]
PRELUDE = r'''
#include <optional>
#include <string>
#include <vector>
#include <memory>
#include <cstdio>
using HWND=void*; using DWORD=unsigned long; using ULONGLONG=unsigned long long;
using ULONG_PTR=unsigned long long; using LONG=long;
LONG InterlockedCompareExchange(volatile LONG* p,LONG n,LONG expected){LONG old=*p;if(old==expected)*p=n;return old;}
void Log(const wchar_t*,... ){}
struct Admission {DWORD processId=7;ULONGLONG processCreationTime=99;std::wstring imagePath=L"C:\\App.exe";};
std::optional<Admission> admission=Admission{};
std::optional<Admission> CaptureWindowAdmission(HWND){return admission;}
int toggleCount=0;
struct Controller { bool ToggleTaskbar(){++toggleCount;return true;} bool stowed=true; HWND target(){return reinterpret_cast<HWND>(1);} bool IsStowed(){return stowed;} ULONG_PTR sessionToken(){return 3;} };
struct Entry {std::unique_ptr<Controller> controller=std::make_unique<Controller>();};
struct WindowCoordinator {
 HWND activeWindow_=nullptr; void PruneInactiveEntries(){} void CollapseExpandedSiblings(){} void ReflowIndicators(){}
 bool maintenanceMode_=false, markerValid=true; std::vector<std::unique_ptr<Entry>> entries_;
 WindowCoordinator(){entries_.push_back(std::make_unique<Entry>());}
 bool ValidateEventToken(HWND,ULONG_PTR token,DWORD pid,ULONGLONG created,const std::wstring& image={}) {
  return token==3&&pid==7&&created==99&&!image.empty()&&markerValid;
 }

 bool ToggleTaskbarWindow(HWND,DWORD,ULONGLONG,volatile LONG*);
};
'''
MAIN = r'''
int main(){
 auto hwnd=reinterpret_cast<HWND>(1);
 for(int scenario=0;scenario<9;++scenario){
  WindowCoordinator w; toggleCount=0; volatile LONG claim=0; admission=Admission{};
  DWORD pid=7;ULONGLONG created=99;
  if(scenario==1)pid=8;
  if(scenario==2)created=100;
  if(scenario==3)admission.reset();
  if(scenario==4)w.markerValid=false;
  if(scenario==5)claim=2;
  if(scenario==6)w.maintenanceMode_=true;
  if(scenario==7)w.entries_[0]->controller->stowed=false;
  if(scenario==8)admission->imagePath.clear();
  bool ok=w.ToggleTaskbarWindow(hwnd,pid,created,&claim);
  if(ok!=(scenario==0)||toggleCount!=(scenario==0?1:0))return 10+scenario;
  if(scenario==0 && (claim!=1||w.ToggleTaskbarWindow(hwnd,pid,created,&claim)||toggleCount!=1))return 30;
 }
 std::puts("PASS actual coordinator method: valid click, stale identities, cancelled/duplicate claims");
}
'''
class IdentityRegression(unittest.TestCase):
 def test_actual_method(self):
  source=(W/'Native/WindowCoordinator.cpp').read_text()
  method=source.split('bool WindowCoordinator::ToggleTaskbarWindow',1)[1].split('bool WindowCoordinator::ToggleWindow',1)[0]
  with tempfile.TemporaryDirectory() as temp:
   root=Path(temp);(root/'test.cpp').write_text(PRELUDE+'bool WindowCoordinator::ToggleTaskbarWindow'+method+MAIN)
   subprocess.run(['clang++','-std=c++20','-Wall','-Wextra','-Werror',str(root/'test.cpp'),'-o',str(root/'test')],check=True)
   subprocess.run([str(root/'test')],check=True)
if __name__=='__main__':unittest.main()
