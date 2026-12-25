//
//  B2EmulatorCore.h
//
//  The interface between the app and the two emulator cores. The 68k core (Basilisk II) is part of the
//  app target. The PowerPC core (SheepShaver) has many functions and variables of the same names, so it
//  is linked into a library of its own, ppc_core, that shows nothing but B2CorePPC.
//

#ifndef B2_EMULATOR_CORE_H
#define B2_EMULATOR_CORE_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct B2EmulatorCore {
    // Preferences and system routines; needed before start(), released by stop()
    void (*load)(const char *fileSharingPath);
    void (*unload)(void);

    // On the emulator thread: start() prepares a cold start, run() returns when the emulated Mac has
    // stopped, and stop() releases everything. If start() fails, it has already unloaded the core.
    bool (*start)(void);
    void (*run)(void);
    void (*stop)(void);

    // From any thread. Repeat requestStop() until run() has returned.
    void (*requestStop)(void);
    void (*clearStopRequest)(void);
    void (*tick)(bool secondElapsed);       // 60 times a second while run() is active
    void (*backupPRAM)(void);

    // Keyboard and mouse
    void (*keyDown)(int adbKeyCode);
    void (*keyUp)(int adbKeyCode);
    void (*mouseDown)(int button);
    void (*mouseUp)(int button);
    void (*mouseMoved)(int x, int y);
    void (*setRelativeMouseMode)(bool relative);
} B2EmulatorCore;

extern const B2EmulatorCore B2Core68k;
extern const B2EmulatorCore B2CorePPC;

/// The core that is loaded. It only changes while the emulated Mac is not running.
extern const B2EmulatorCore *B2ActiveCore;

// Provided by the app for the cores
void B2RequestColdRestartOnMacReset(void);  // Mac OS restarts: call run() again from scratch
void B2MacDidShutDown(void);                // Mac OS was shut down
void B2ShowCoreAlert(const char *title, const char *text);

#ifdef __cplusplus
}
#endif

#endif
