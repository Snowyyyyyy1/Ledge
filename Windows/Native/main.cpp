#include "App.h"

#include <windows.h>

int APIENTRY wWinMain(HINSTANCE instance, HINSTANCE, PWSTR, int showCommand) {
    return ledge::native::App{}.Run(instance, showCommand, GetCommandLineW());
}
