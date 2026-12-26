PKGS = x11 xrender xrandr xft
CFLAGS ?= -O2 -Wall -Wextra
CFLAGS += $(shell pkg-config --cflags $(PKGS))
LDLIBS = $(shell pkg-config --libs $(PKGS))
PREFIX ?= $(HOME)/.local
ZIG ?= zig

all: same-app-switcher

same-app-switcher: same-app-switcher.c

install: same-app-switcher
	install -D -m 755 same-app-switcher $(PREFIX)/bin/same-app-switcher

zig:
	cd zig && $(ZIG) build -Doptimize=ReleaseSafe

install-zig: zig
	install -D -m 755 zig/zig-out/bin/same-app-switcher $(PREFIX)/bin/same-app-switcher

clean:
	rm -rf same-app-switcher zig/zig-out zig/.zig-cache

.PHONY: all install zig install-zig clean
