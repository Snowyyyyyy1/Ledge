#pragma once

// Resource identifiers shared by the resource script that compiles them in
// (version.rc.in) and the native code that loads them (Tray.cpp). Keep this the
// only definition: a second literal in either place is how an icon resource
// silently stops being the one the tray loads.
#define LEDGE_ICON_RESOURCE_ID 101
