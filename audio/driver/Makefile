CC := xcrun clang
ARCHS ?= arm64 x86_64
FLAGS := -std=c11 -O2 -Wall -Wextra -Werror -mmacosx-version-min=12.0
FRAMEWORKS := -framework CoreAudio -framework CoreFoundation
BUILD := .build
BUNDLE := $(BUILD)/CrispVirtualAudio.driver
BIN := $(BUNDLE)/Contents/MacOS/CrispVirtualAudio

.PHONY: all test check
all:
	plutil -lint Info.plist
	mkdir -p $(dir $(BIN))
	cp Info.plist $(BUNDLE)/Contents/
	if [ -n "$$CRISP_DRIVER_VERSION" ]; then \
		plutil -replace CFBundleShortVersionString -string "$$CRISP_DRIVER_VERSION" $(BUNDLE)/Contents/Info.plist && \
		plutil -replace CFBundleVersion -string "$$CRISP_DRIVER_VERSION" $(BUNDLE)/Contents/Info.plist; \
	fi
	$(CC) $(FLAGS) $(addprefix -arch ,$(ARCHS)) -bundle -fvisibility=hidden CrispVirtualAudio.c $(FRAMEWORKS) -o $(BIN)
	codesign --force --deep --sign - $(BUNDLE)
	codesign --verify --strict --deep $(BUNDLE)

$(BUILD)/test_driver: test_driver.c Makefile
	mkdir -p $(BUILD)
	$(CC) $(FLAGS) test_driver.c $(FRAMEWORKS) -o $@

test: check
	$(MAKE) check BUILD=.build/sanitized ARCHS="$(shell uname -m)" \
		FLAGS="$(FLAGS) -g -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer"

check: all $(BUILD)/test_driver
	$(BUILD)/test_driver "$(BIN)" "$(CURDIR)/$(BUNDLE)"
