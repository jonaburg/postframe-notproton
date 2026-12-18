# SPDX-License-Identifier: GPL-3.0-or-later
# PostframeNotProton.dylib: universal (arm64, x86_64), macOS 15+.
#   make                                   build/PostframeNotProton.dylib, signed ad hoc
#   make SIGN="Developer ID Application: …" signed for release (scripts/release.sh does this, and notarizes)
CC      ?= clang
MIN_VER ?= 15.0
ARCHS   ?= -arch arm64 -arch x86_64
BUILD   ?= build
SIGN    ?= -

WARN    := -Wall -Wextra -Wno-unused-parameter -Werror=unguarded-availability-new -Wno-unused-command-line-argument
FLAGS   := $(ARCHS) -mmacosx-version-min=$(MIN_VER) -O2 $(WARN) -fobjc-arc

TAP     := $(BUILD)/PostframeNotProton.dylib

all: $(TAP)

# Nothing is exported (the constructor does the work); local symbols are stripped.
$(TAP): src/tap.m src/tap_protocol.h
	@mkdir -p $(BUILD)
	$(CC) $(FLAGS) -fvisibility=hidden -dynamiclib -install_name @rpath/PostframeNotProton.dylib \
	  -Wl,-exported_symbols_list,/dev/null -Wl,-dead_strip \
	  -framework Foundation -framework Metal -framework QuartzCore -framework CoreGraphics -framework IOSurface \
	  -o $@ src/tap.m
	strip -x $@
	codesign -fs "$(SIGN)" $(if $(filter -,$(SIGN)),,--options runtime --timestamp) $@

clean:
	rm -rf $(BUILD)

.PHONY: all clean
