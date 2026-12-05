PREFIX ?= /usr/local
DATADIR = $(DESTDIR)$(PREFIX)/share/blend-audio
BINDIR = $(DESTDIR)$(PREFIX)/bin
JOBS ?= 4

.PHONY: build test install
build:
	swift build -c release --force-resolved-versions -j $(JOBS)

test:
	BLEND_RESOURCE_DIR="$(CURDIR)" swift test -c release --force-resolved-versions -j $(JOBS)

install: build
	install -d "$(BINDIR)" "$(DATADIR)"
	install -m755 .build/release/blend-audio .build/release/blend-gui "$(BINDIR)"
	cp -R data presets headset-presets kick-fix "$(DATADIR)"
	install -m644 *.txt "$(DATADIR)"
	install -d "$(DESTDIR)$(PREFIX)/share/applications"
	sed 's|^Exec=blend-gui$$|Exec="$(PREFIX)/bin/blend-gui"|' packaging/io.github.novesce.Blend.desktop > "$(DESTDIR)$(PREFIX)/share/applications/io.github.novesce.Blend.desktop"
	install -Dm644 -t "$(DESTDIR)$(PREFIX)/share/licenses/blend-audio" LICENSE THIRD_PARTY.md
	install -Dm644 -t "$(DESTDIR)$(PREFIX)/share/licenses/blend-audio/LICENSES" LICENSES/*
	install -Dm644 -t "$(DESTDIR)$(PREFIX)/share/doc/blend-audio" README.md
