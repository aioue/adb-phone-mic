# Phone Mic: build, install and uninstall without Ansible.
#
#   make             build everything into build/ (nothing outside build/ is touched)
#   make install     drivers into /Library/Audio/Plug-Ins/HAL (sudo), the app into ~/Applications,
#                    the LaunchAgents into ~/Library/LaunchAgents, then start them
#                    (scripts/adb-phone-mic does the work, and the Homebrew formula uses it too)
#   make uninstall   undo make install (keeps the logs and the support folder)
#
# Sources the build downloads can be supplied instead (the Homebrew formula does, as resources, so
# its build needs no network): RNNOISE_TARBALL=<rnnoise-0.2.tar.gz> (still checked against the pinned
# sha256) and BLACKHOLE_SRC=<BlackHole checkout at BLACKHOLE_REV>, used in place and not modified.
#
# Needs the Xcode Command Line Tools (swiftc, cc, clang, git, curl) and, at run time, scrcpy and adb
# from Homebrew. Settings can be passed on the command line, e.g. `make SLOTS=2`.

APP_NAME     := Phone Mic
# The app's version (CFBundleShortVersionString): the latest git tag, without its "v". The Homebrew
# formula passes it, since a release tarball has no git history; 0.0.0 when neither is there.
VERSION      ?= $(shell git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')
SLOTS        ?= 4
# Ad hoc by default: every rebuild is then a new app to macOS privacy control. scripts/setup-signing.sh
# makes a stable self-signed identity; pass its name or leaf hash here, and its keychain as KEYCHAIN.
SIGN_IDENTITY ?= -
KEYCHAIN     ?=

# Names the installed app and LaunchAgents use. They go into Info.plist, where the agent reads them.
APPS_DIR     ?= $(HOME)/Applications
INSTALL_APP  := $(APPS_DIR)/$(APP_NAME).app
LOG_DIR      ?= ~/Library/Logs/PhoneMic
SUPPORT_DIR  ?= ~/Library/Application Support/PhoneMic
AGENT_LABEL  ?= net.aioue.phonemic
ADB_LABEL    ?= net.aioue.phonemic.adb-server
HAL_DIR      := /Library/Audio/Plug-Ins/HAL
LAUNCH_DIR   := $(HOME)/Library/LaunchAgents
UID_NUM      := $(shell id -u)

# xiph RNNoise (BSD-3-Clause), linked statically into the agent for the RNNoise noise mode. The release
# tarball, not a git checkout: it carries the generated sources and the model data (rnnoise_data.c),
# where a checkout needs autogen.sh to download the model and autotools to build. The Homebrew
# "rnnoise" is werman's GPL plugin cask (disabled), not the library. sha256 of the tarball as
# downloaded 2026-12-07.
RNNOISE_VERSION := 0.2
RNNOISE_SHA256  := 90fce4b00b9ff24c08dbfe31b82ffd43bae383d85c5535676d28b0a2b11c0d37
# BlackHole commit the driver is built from (driver/build-driver.sh patches it; re-test before
# bumping). A main-branch commit after v0.7.2 (v0.7.2-9-g6008d29), not a tag: both v0.7.1 and v0.7.2
# lack the NULL check on the box's firmware-version lookup, and a driver built from them fails to load
# ("Couldn't communicate with a helper application" in coreaudiod's log).
BLACKHOLE_URL := https://github.com/ExistentialAudio/BlackHole.git
BLACKHOLE_REV := 6008d295ff00c8b57412a23564619963f4ecbeac
# Pre-fetched sources (see the header); empty means download into build/.
RNNOISE_TARBALL ?=
BLACKHOLE_SRC   ?=

B        := build
RN_DIR   := $(B)/rnnoise-$(RNNOISE_VERSION)
RN_LIB   := $(RN_DIR)/build/librnnoise.a
BH_DIR   := $(if $(BLACKHOLE_SRC),$(patsubst %/,%,$(BLACKHOLE_SRC)),$(B)/BlackHole)
RN_TAR   := $(if $(RNNOISE_TARBALL),$(RNNOISE_TARBALL),$(B)/rnnoise-$(RNNOISE_VERSION).tar.gz)
APP      := $(B)/$(APP_NAME).app
DRIVERS  := $(foreach n,$(shell seq 1 $(SLOTS)),$(B)/drivers/built-$(n))
TRAY     := $(wildcard resources/tray/*.png)

.PHONY: all app drivers install uninstall clean
all: app drivers
app: $(B)/app.stamp
drivers: $(DRIVERS)

$(B):
	mkdir -p $(B)

# ---- RNNoise ----------------------------------------------------------------------------------

$(B)/rnnoise-$(RNNOISE_VERSION).tar.gz: | $(B)
	curl -fsSL -o $@ "https://github.com/xiph/rnnoise/releases/download/v$(RNNOISE_VERSION)/rnnoise-$(RNNOISE_VERSION).tar.gz"
	@echo "$(RNNOISE_SHA256)  $@" | shasum -a 256 -c - || { rm -f $@; echo "RNNoise tarball checksum mismatch" >&2; exit 1; }

# The checksum is checked here too, so a tarball passed in as RNNOISE_TARBALL is verified as well.
$(RN_DIR)/COPYING: $(RN_TAR) | $(B)
	@echo "$(RNNOISE_SHA256)  $<" | shasum -a 256 -c - || { echo "RNNoise tarball checksum mismatch" >&2; exit 1; }
	/usr/bin/tar -xzf $< -C $(B)
	@touch $@

# A plain cc loop and ar, not the tarball's configure and libtool build: the sources are all there,
# and this needs no autotools. The two -D flags are the only config.h settings the code needs (no
# HAVE_CONFIG_H, so the unconfigured tarball has no config.h to find). The 0.2 tarball's vec_neon.h
# includes os_support.h (an Opus header it does not ship; the upstream main branch dropped it) and
# uses its OPUS_CLEAR macro, so a shim next to the objects supplies that one macro. Built at the
# Mac's own architecture.
$(RN_LIB): $(RN_DIR)/COPYING
	cd $(RN_DIR) && set -e; \
	rm -rf build && mkdir build && cd build; \
	printf '#include <string.h>\n#define OPUS_CLEAR(dst, n) memset((dst), 0, (n) * sizeof(*(dst)))\n' > os_support.h; \
	for f in denoise rnn pitch kiss_fft celt_lpc nnet nnet_default parse_lpcnet_weights rnnoise_data rnnoise_tables; do \
		/usr/bin/cc -O3 -DDISABLE_DEBUG_FLOAT=1 -DRNNOISE_BUILD -I. -I../src -I../include -c "../src/$$f.c" -o "$$f.o"; \
	done; \
	/usr/bin/ar rcs librnnoise.a ./*.o

# ---- agent and scrcpy library -----------------------------------------------------------------

# The Command Line Tools swiftc.
$(B)/phone-mic: src/phone-mic-agent.swift src/rnnoise-bridge.h $(RN_LIB)
	/usr/bin/swiftc -O -swift-version 5 -import-objc-header src/rnnoise-bridge.h \
		-Xcc -I$(RN_DIR)/include src/phone-mic-agent.swift $(RN_LIB) -o $@

# The agent loads this into every scrcpy it runs, so scrcpy's recorder thread (the live audio path)
# is not left at the lowest priority (why: the source's header). The linker's ad-hoc signature is
# enough to load it into Homebrew's scrcpy (no hardened runtime, so no library validation); the
# bundle signature seals it as a resource.
# DYLIB_ID sets its install name. Homebrew rewrites a dylib's id to the file's final path under
# opt/ after the install, which fails on this dylib (no header room) and would break the bundle
# seal; a build that already carries that exact id, passed in by the formula, is left alone.
# Nothing reads the id at run time: the agent loads the file by path.
DYLIB_ID ?=
$(B)/scrcpy-recorder-priority.dylib: src/scrcpy-recorder-priority.c | $(B)
	/usr/bin/cc -O2 -dynamiclib -undefined dynamic_lookup $(if $(DYLIB_ID),-install_name "$(DYLIB_ID)") -o $@ $<

# ---- drivers ----------------------------------------------------------------------------------

ifeq ($(BLACKHOLE_SRC),)
# Full clone: a shallow clone pinned to a commit is awkward to update, and the repo is small. https,
# so no SSH key is needed.
$(BH_DIR)/BlackHole/BlackHole.c: | $(B)
	rm -rf $(BH_DIR)
	git clone -q $(BLACKHOLE_URL) $(BH_DIR)
	git -C $(BH_DIR) checkout -q $(BLACKHOLE_REV)
else
# A supplied checkout is used as it is; build-driver.sh copies BlackHole.c before patching it, so
# the checkout is only read.
$(BH_DIR)/BlackHole/BlackHole.c:
	@test -f "$@" || { echo "BLACKHOLE_SRC has no BlackHole/BlackHole.c: $(BH_DIR)" >&2; exit 1; }
endif
# The driver must come from the commit the patches were tested on, supplied or cloned. Skipped when
# the folder is not a git checkout (a plain copy of the source).
$(B)/drivers/.rev-ok: $(BH_DIR)/BlackHole/BlackHole.c | $(B)
	@if git -C "$(BH_DIR)" rev-parse HEAD >/dev/null 2>&1; then \
		test "$$(git -C "$(BH_DIR)" rev-parse HEAD)" = "$(BLACKHOLE_REV)" || { echo "BlackHole checkout is not at $(BLACKHOLE_REV)" >&2; exit 1; }; \
	fi
	mkdir -p $(B)/drivers && touch $@

# One build per slot N, giving build/drivers/PhoneMic<N>.driver. xcodebuild is not used: the script
# patches BlackHole.c and compiles it with clang (both architectures), then signs the bundle ad hoc.
# built-<N> is the stamp that records it.
$(B)/drivers/built-%: driver/build-driver.sh $(BH_DIR)/BlackHole/BlackHole.c $(B)/drivers/.rev-ok
	mkdir -p $(B)/drivers
	driver/build-driver.sh $(BH_DIR) $(B)/drivers $*
	touch $@

# ---- app bundle -------------------------------------------------------------------------------

# Assets.car is the icon macOS 26 uses (CFBundleIconName), PhoneMic.icns the older fallback; the
# tray PNGs are the menu bar icons (template images, loaded by name). All come from
# icon/build-icon.sh. The RNNoise licence travels with the binary: BSD-3-Clause requires the notice
# in binary distributions, and the agent has RNNoise's code and model linked in.
# Signed with no hardened runtime (--options runtime): Phone Mic runs adb and scrcpy, and nothing
# here needs notarisation. The explicit identifier matches the bundle id macOS privacy grants are
# recorded under.
$(B)/app.stamp: $(B)/phone-mic $(B)/scrcpy-recorder-priority.dylib packaging/Info.plist.in \
		resources/Assets.car resources/PhoneMic.icns $(TRAY) $(RN_DIR)/COPYING Makefile
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp $(B)/phone-mic "$(APP)/Contents/MacOS/phone-mic"
	cp $(B)/scrcpy-recorder-priority.dylib "$(APP)/Contents/Resources/"
	cp resources/Assets.car resources/PhoneMic.icns $(TRAY) "$(APP)/Contents/Resources/"
	cp $(RN_DIR)/COPYING "$(APP)/Contents/Resources/RNNoise-COPYING.txt"
	sed -e 's|@SLOTS@|$(SLOTS)|' -e 's|@LOG_DIR@|$(LOG_DIR)|' -e 's|@SUPPORT_DIR@|$(SUPPORT_DIR)|' \
		-e 's|@AGENT_LABEL@|$(AGENT_LABEL)|' -e 's|@ADB_LABEL@|$(ADB_LABEL)|' \
		-e 's|@VERSION@|$(or $(VERSION),0.0.0)|' \
		packaging/Info.plist.in > "$(APP)/Contents/Info.plist"
	plutil -lint "$(APP)/Contents/Info.plist"
	/usr/bin/codesign --force --sign "$(SIGN_IDENTITY)" $(if $(KEYCHAIN),--keychain "$(KEYCHAIN)") \
		--identifier net.aioue.phonemic "$(APP)"
	touch $@

# ---- install ----------------------------------------------------------------------------------

# scripts/adb-phone-mic holds the install steps and the reasons for them (the Homebrew formula
# runs the same script). Here it copies the app into ~/Applications, so a rebuild does not change
# the running app until the next make install.
install: all
	scripts/adb-phone-mic setup --app "$(CURDIR)/$(APP)" --drivers "$(CURDIR)/$(B)/drivers" --copy-to "$(APPS_DIR)"

# Leaves the log and support folders.
uninstall:
	scripts/adb-phone-mic uninstall --app "$(CURDIR)/$(APP)" --copy-to "$(APPS_DIR)"

clean:
	rm -rf $(B)
