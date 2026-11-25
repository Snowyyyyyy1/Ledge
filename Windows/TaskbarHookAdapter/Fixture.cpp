#include "Fixture.h"
namespace fixture_detail {
int originalCalls{},seenIndex{},seenAction{},seen4{},seen5{};
void* seenSelf{};void* seenGroup{};
// A separate TU is essential: otherwise an optimizer can remove/reorder writes
// to callback-only globals across a function it believes never reads them.
__declspec(noinline) void WINAPI fixture(void* self,void* group,int index,int action,int a4,int a5) {
    seenSelf=self;seenGroup=group;seenIndex=index;seenAction=action;seen4=a4;seen5=a5;
    ++originalCalls;
}
}
