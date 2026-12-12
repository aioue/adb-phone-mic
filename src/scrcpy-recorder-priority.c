// Loaded into each scrcpy the Phone Mic agent runs (DYLD_INSERT_LIBRARIES, set by the agent for
// scrcpy only): keeps scrcpy's recorder thread at normal priority instead of the lowest.
//
// Why: scrcpy's recorder thread, which writes the PCM into the agent's FIFO, lowers itself with
// SDL_SetCurrentThreadPriority(SDL_THREAD_PRIORITY_LOW) ("Recording is a background task",
// app/src/recorder.c); SDL makes that sched_get_priority_min(SCHED_OTHER), timeshare priority 15.
// For a recording to a file that is harmless, but here the recorder is the live audio path, and at
// priority 15 it starved whenever the Mac's cores were busy: every stream paused 100-300 ms at once
// (about 17 times in 45 minutes, 2026-12-07) while scrcpy's demuxer, at 31, kept receiving packets
// every 20 ms; the recorder then wrote the queued packets in one burst (fs_usage). Reproduced with
// eight default-QoS busy loops: the agent's streams paused up to 530 ms; a scrcpy with this library
// never paused over 77 ms under the same load, and after the install the roles swapped (the agent's
// USB stream under 62 ms, a plain scrcpy 213 ms). Normal (SDL makes that 37 on macOS, just above
// the demuxer thread's 31 that feeds it), not high: high (SCHED_RR 45) measured no better.
// Remove when scrcpy stops lowering the recorder's priority, or offers an option for it.
//
// Not linked against SDL (weak import): loaded into anything without SDL it does nothing. The
// constructor removes DYLD_INSERT_LIBRARIES from scrcpy's environment, so the adb it runs does not
// load this (checked with `ps eww`).
#include <stdbool.h>
#include <stdlib.h>

typedef enum {
    SDL_THREAD_PRIORITY_LOW,
    SDL_THREAD_PRIORITY_NORMAL,
    SDL_THREAD_PRIORITY_HIGH,
    SDL_THREAD_PRIORITY_TIME_CRITICAL
} SDL_ThreadPriority;

extern bool SDL_SetCurrentThreadPriority(SDL_ThreadPriority priority) __attribute__((weak_import));

static bool set_priority(SDL_ThreadPriority priority) {
    if (priority == SDL_THREAD_PRIORITY_LOW) priority = SDL_THREAD_PRIORITY_NORMAL;
    return SDL_SetCurrentThreadPriority ? SDL_SetCurrentThreadPriority(priority) : false;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement, *replacee;
} interposers[] = {{(const void *)set_priority, (const void *)SDL_SetCurrentThreadPriority}};

// scrcpy runs adb (and adb its own children); they need none of this.
__attribute__((constructor)) static void drop_from_children(void) { unsetenv("DYLD_INSERT_LIBRARIES"); }
