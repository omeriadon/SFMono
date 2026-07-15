PROJECT := sfmono
DYLIB_NAME := lib$(PROJECT).dylib
BUILD_DIR := build
SOURCE := SFMono.m
BLACKLIST := $(DYLIB_NAME).blacklist
INSTALL_DIR := /private/var/ammonia/core/tweaks

CC := $(shell xcrun -find clang)
SDKROOT := $(shell xcrun --sdk macosx --show-sdk-path)
ARCHS := -arch x86_64 -arch arm64 -arch arm64e
CFLAGS := -Wall -Wextra -Werror -O2 -fobjc-arc -isysroot $(SDKROOT)
LDFLAGS := -dynamiclib -install_name @rpath/$(DYLIB_NAME) \
	-compatibility_version 1.0.0 -current_version 1.0.0 \
	-framework AppKit -framework CoreImage -framework CoreText \
	-framework Foundation -framework QuartzCore -framework WebKit

.DEFAULT_GOAL := all

.PHONY: all clean install uninstall verify

all: $(BUILD_DIR)/$(DYLIB_NAME)

$(BUILD_DIR):
	mkdir -p $@

$(BUILD_DIR)/$(DYLIB_NAME): $(SOURCE) | $(BUILD_DIR)
	$(CC) $(CFLAGS) $(ARCHS) $(LDFLAGS) $< -o $@
	codesign --force --sign - $@

verify: $(BUILD_DIR)/$(DYLIB_NAME)
	file $(BUILD_DIR)/$(DYLIB_NAME)
	lipo -archs $(BUILD_DIR)/$(DYLIB_NAME)
	nm -gU $(BUILD_DIR)/$(DYLIB_NAME) | grep ' _LoadFunction$$'
	codesign --verify --verbose=2 $(BUILD_DIR)/$(DYLIB_NAME)

install: $(BUILD_DIR)/$(DYLIB_NAME) $(BLACKLIST)
	sudo install -d -m 755 $(INSTALL_DIR)
	sudo install -m 755 $(BUILD_DIR)/$(DYLIB_NAME) $(INSTALL_DIR)/$(DYLIB_NAME).new
	sudo mv -f $(INSTALL_DIR)/$(DYLIB_NAME).new $(INSTALL_DIR)/$(DYLIB_NAME)
	sudo install -m 644 $(BLACKLIST) $(INSTALL_DIR)/$(BLACKLIST)

uninstall:
	sudo rm -f $(INSTALL_DIR)/$(DYLIB_NAME) $(INSTALL_DIR)/$(BLACKLIST)

clean:
	rm -rf $(BUILD_DIR)
