// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Jonathan Burga
//
// The frame tap's protocol: a game's process (the tap, injected by NotProton, unsandboxed, often x86_64 under Rosetta)
// hands each finished frame to Postframe.app (sandboxed) through IOSurfaces the app owns, over raw Mach messages on a
// name in the app's app group. Shared by both sides: change it only together, and bump TAP_VERSION.
#pragma once
#include <stdint.h>
#include <mach/mach.h>

#define TAP_VERSION 1
#define TAP_GROUP   "5BWX7ZE7W8.com.jonaburg.postframe"   // the app group (com.apple.security.application-groups)
#define TAP_SERVICE TAP_GROUP ".tap"                      // registered by the app with bootstrap_check_in
#define TAP_RING    3                                     // IOSurfaces per session (the app may give up to TAP_MAX_RING)
#define TAP_MAX_RING 4

// Message ids.
enum {
    TAP_MSG_HELLO = 0x7a71,   // tap -> app (service port): a new session; carries the tap's receive port and the frame
                              // format. Sent again (a new session) whenever the game's size, format or colour changes.
    TAP_MSG_RING,             // app -> tap: the session port and the ring (IOSurface ports), or an error
    TAP_MSG_FRAME,            // tap -> app (session port): frame ready in a slot (sent from the copy's completed
                              // handler: the frame is complete on the GPU when it arrives)
    TAP_MSG_RELEASE,          // app -> tap: slot free (the app's GPU finished reading it)
    TAP_MSG_ACTIVE,           // app -> tap: whether the app wants frames (0: the tap copies nothing; saves GPU time)
    TAP_MSG_BYE,              // either way: the session ends
};

typedef struct {
    uint32_t version;         // TAP_VERSION
    int32_t  pid;             // the game's process (the app matches it to the window's owner)
    uint32_t width, height;   // the game's frames (drawable size)
    uint32_t pixel_format;    // MTLPixelFormat of the game's drawable (e.g. 80 BGRA8Unorm, 90 RGB10A2Unorm,
                              // 115 RGBA16Float); the app makes the ring in exactly this format
    uint32_t translated;      // 1: the game runs under Rosetta
    uint32_t edr;             // 1: the layer wants extended dynamic range
    uint32_t _pad;
    char     colorspace[64];  // CGColorSpace name of the game's layer ("" = none set)
    char     exe[64];         // the game's executable name, for the app's log and profile
} tap_hello_t;

typedef struct {
    uint32_t slot;
    uint32_t _pad;
    uint64_t index;           // the tap's frame number (consecutive while the session lasts; gaps = frames not copied)
    // ns on CLOCK_UPTIME_RAW (not mach_absolute_time: its timebase reads 1/1 under Rosetta). Same clock in both.
    uint64_t t_present;       // when the game called present for this frame
    uint64_t t_gpu_end;       // when the GPU finished the game's frame and our copy (the copy's command buffer)
    uint64_t t_send;          // when this message was sent
} tap_frame_t;

typedef struct {
    mach_msg_header_t          hdr;
    mach_msg_body_t            body;
    mach_msg_port_descriptor_t reply;     // the tap's receive port (the app gets a send right)
    tap_hello_t                hello;
} tap_msg_hello_t;

typedef struct {
    mach_msg_header_t          hdr;
    mach_msg_body_t            body;
    mach_msg_port_descriptor_t session;   // the app's per-session port: FRAME, BYE go there
    mach_msg_port_descriptor_t surf[TAP_MAX_RING];   // unused ones MACH_PORT_NULL (fixed layout)
    uint32_t                   count;
    int32_t                    error;     // 0, or why the app refused (TAP_ERR_*)
} tap_msg_ring_t;

enum { TAP_ERR_NONE = 0, TAP_ERR_VERSION = 1, TAP_ERR_FORMAT = 2, TAP_ERR_BUSY = 3, TAP_ERR_NOT_ALLOWED = 4 };

typedef struct { mach_msg_header_t hdr; tap_frame_t f; } tap_msg_frame_t;
typedef struct { mach_msg_header_t hdr; uint32_t slot; uint32_t _pad; uint64_t index; } tap_msg_release_t;
typedef struct { mach_msg_header_t hdr; uint32_t active; uint32_t _pad; } tap_msg_active_t;
typedef struct { mach_msg_header_t hdr; } tap_msg_bye_t;

// Rules (both sides):
// - The app owns the IOSurfaces; it moves the rights from IOSurfaceCreateMachPort into the RING message. The tap
//   frees the port it passes to IOSurfaceLookupFromMachPort, and drops the ring at once when the session ends or
//   the app's port dies (else ~44 MB at 1440p stays alive in the game).
// - The tap writes a slot only after RELEASE for it (all slots start free). No free slot: that frame isn't copied.
// - The tap never asks the game's command queue for a command buffer (asking a D3DMetal queue for one can block the
//   game): its copy is appended to the game's own command buffer before the game commits it, or, for a drawable
//   presented on its own, done on the tap's own queue after the game's last command buffer completed. Its
//   thread-local "ours" flag is never left set on shared (dispatch) threads.
// - The app checks the sender (audit token) and refuses what it doesn't expect; it holds off App Nap while a session
//   is live.
