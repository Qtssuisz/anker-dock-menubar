APP := .build/Dock Menu Bar.app
SIGN ?= 1
INSTALL_DIR ?= $(HOME)/Applications
SOURCES := $(wildcard Sources/*.swift)

.PHONY: build install uninstall
build:
	mkdir -p "$(APP)/Contents/MacOS"
	cp Info.plist "$(APP)/Contents/Info.plist"
	xcrun swiftc -O -target arm64-apple-macos14.0 -import-objc-header Sources/IOAVService.h $(SOURCES) -o "$(APP)/Contents/MacOS/DockMenuBar"
ifeq ($(SIGN),1)
	codesign --force --sign - "$(APP)"
endif

install: build
	mkdir -p "$(INSTALL_DIR)"
	ditto "$(APP)" "$(INSTALL_DIR)/Dock Menu Bar.app"

uninstall:
	rm -rf "$(INSTALL_DIR)/Dock Menu Bar.app"
