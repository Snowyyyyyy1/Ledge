#pragma once
#include <windows.h>
namespace fixture_detail {
extern int originalCalls,seenIndex,seenAction,seen4,seen5;
extern void* seenSelf;
extern void* seenGroup;
void WINAPI fixture(void*,void*,int,int,int,int);
}
