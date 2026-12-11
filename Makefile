.DEFAULT_GOAL := all

CARGO ?= cargo
CARGO_FMT ?= cargo fmt
CARGO_CLIPPY ?= cargo clippy
CARGO_LLVM_COV ?= cargo llvm-cov
DOXYGEN ?= doxygen
SHELLCHECK ?= shellcheck
CPPCHECK ?= cppcheck
READELF ?= readelf
CC ?= cc
PYTHON ?= python3

PACKAGE := rptadv-ffmpeg-adapter
CRATE := rptadv_ffmpeg_adapter
PACKAGE_VERSION ?= 0.1.0-alpha.4
SOVERSION := 1
PREFIX ?= /usr/local
DESTDIR ?=
LIBDIR ?= $(PREFIX)/lib
CARGO_TARGET_DIR ?= target
TARGET_RELEASE := $(CARGO_TARGET_DIR)/release
LIBRARY_BASENAME := lib$(CRATE)
TARGET_LIBRARY := $(TARGET_RELEASE)/$(LIBRARY_BASENAME).so
LIBRARY_VERSIONED := build/$(LIBRARY_BASENAME).so.$(SOVERSION).$(PACKAGE_VERSION)
LIBRARY_SONAME := build/$(LIBRARY_BASENAME).so.$(SOVERSION)
LIBRARY_LINK := build/$(LIBRARY_BASENAME).so
HEADER := include/rptadv_ffmpeg_adapter/rptadv_ffmpeg_adapter.h
RUST_SOURCES := $(wildcard src/*.rs)
RUST_PRODUCTION_SOURCES := $(filter-out src/tests.rs,$(RUST_SOURCES))
C_BRIDGE_SOURCES := src/ffmpeg_bridge.c src/ffmpeg_bridge.h
RUST_DOXYGEN_INPUT := build/doxygen-input
RUST_DOXYGEN_GENERATOR := tools/rust_to_doxygen.py
PC_TEMPLATE := rptadv_ffmpeg_adapter.pc.in
PC_FILE := build/rptadv_ffmpeg_adapter.pc
C_SMOKE_SOURCE := tests/descriptor_smoke.c
C_SMOKE_BINARY := build/descriptor-smoke
C_FAULT_SOURCE := tests/bridge_faults.c
C_FAULT_BINARY := build/bridge-faults
QUALITY_BASE_IMAGE ?= ghcr.io/cpeter1207/rpt-advanced-quality-debian13:latest
QUALITY_IMAGE ?= $(PACKAGE)-quality:local
QUALITY_LAUNCHER := tools/run-in-quality-container.sh
DEBIAN_VERSION = $(shell dpkg-parsechangelog -S Version)
DEBIAN_ARCH = $(shell dpkg-architecture -qDEB_HOST_ARCH)
DEBIAN_MULTIARCH = $(shell dpkg-architecture -qDEB_HOST_MULTIARCH)
DEBIAN_SOURCE_PARENT = build/debian-source
DEBIAN_SOURCE_DIR = $(DEBIAN_SOURCE_PARENT)/$(PACKAGE)-$(PACKAGE_VERSION)
DEBIAN_OUTPUT_DIR = $(abspath $(DEBIAN_SOURCE_PARENT))
DEBIAN_RUNTIME_DEB = $(DEBIAN_OUTPUT_DIR)/librptadv-ffmpeg-adapter1_$(DEBIAN_VERSION)_$(DEBIAN_ARCH).deb
DEBIAN_DEV_DEB = $(DEBIAN_OUTPUT_DIR)/librptadv-ffmpeg-adapter-dev_$(DEBIAN_VERSION)_$(DEBIAN_ARCH).deb
DEBIAN_STAGE = build/debian-package-stage
COVERAGE_TOOLCHAIN ?= nightly-2025-02-20
COVERAGE_DIR = build/coverage
COVERAGE_TARGET_DIR = build/llvm-cov-target
COVERAGE_JSON = $(COVERAGE_DIR)/coverage.json
COVERAGE_PRODUCTION_ROOT = $(CURDIR)/src
COVERAGE_TEST_MODULE = $(COVERAGE_PRODUCTION_ROOT)/tests.rs

SONAME_RUSTFLAGS = $(RUSTFLAGS) -C link-arg=-Wl,-soname,$(LIBRARY_BASENAME).so.$(SOVERSION)

.PHONY: all quality lint static-analysis docs test install install-check dist \
	debian-package-check dist-contents-check distcheck platform-verify \
	quality-image container-test clean FORCE

all: $(LIBRARY_VERSIONED) $(LIBRARY_SONAME) $(LIBRARY_LINK)

build:
	mkdir -p $@

$(TARGET_LIBRARY): Cargo.toml Cargo.lock build.rs $(RUST_SOURCES) $(C_BRIDGE_SOURCES)
	CARGO_TARGET_DIR="$(CARGO_TARGET_DIR)" RUSTFLAGS="$(SONAME_RUSTFLAGS)" \
		$(CARGO) build --release --locked

$(LIBRARY_VERSIONED): $(TARGET_LIBRARY) | build
	cp $(TARGET_LIBRARY) $@

$(LIBRARY_SONAME): $(LIBRARY_VERSIONED)
	ln -sf $(notdir $<) $@

$(LIBRARY_LINK): $(LIBRARY_SONAME)
	ln -sf $(notdir $<) $@

$(PC_FILE): $(PC_TEMPLATE) FORCE | build
	sed -e 's|@PREFIX@|$(PREFIX)|' -e 's|@LIBDIR@|$(LIBDIR)|' \
		-e 's|@VERSION@|$(PACKAGE_VERSION)|' $< > $@

quality: lint static-analysis docs

lint:
	$(CARGO_FMT) --check
	$(SHELLCHECK) $(QUALITY_LAUNCHER) tools/coverage-cc.sh

static-analysis:
	$(CARGO_CLIPPY) --all-targets --all-features -- -D warnings
	$(CPPCHECK) --force --enable=warning,style,performance,portability \
		--check-level=exhaustive --error-exitcode=1 --std=c11 -Isrc \
		$(C_BRIDGE_SOURCES) $(C_SMOKE_SOURCE) $(C_FAULT_SOURCE)

$(RUST_DOXYGEN_INPUT): $(RUST_DOXYGEN_GENERATOR) $(RUST_PRODUCTION_SOURCES) | build
	$(PYTHON) $(RUST_DOXYGEN_GENERATOR) $@ $(RUST_PRODUCTION_SOURCES)

docs: $(RUST_DOXYGEN_INPUT) | build
	$(DOXYGEN) Doxyfile
	test ! -s build/doxygen-warnings.log

test: all
	CARGO_TARGET_DIR="$(CARGO_TARGET_DIR)" $(CARGO) test --all-targets --locked
	$(MAKE) $(C_SMOKE_BINARY)
	./$(C_SMOKE_BINARY)
	$(MAKE) $(C_FAULT_BINARY)
	./$(C_FAULT_BINARY)

coverage:
	rm -rf $(COVERAGE_DIR) $(COVERAGE_TARGET_DIR)
	mkdir -p $(COVERAGE_DIR)
	CC="$(CURDIR)/tools/coverage-cc.sh" RUSTFLAGS="-C link-arg=-lgcov" \
		RUSTUP_TOOLCHAIN=$(COVERAGE_TOOLCHAIN) CARGO_LLVM_COV_TARGET_DIR=$(abspath $(COVERAGE_TARGET_DIR)) \
		$(CARGO_LLVM_COV) --all-targets --locked --branch --json --output-path $(COVERAGE_JSON)
	$(CC) -std=c11 -Wall -Wextra -Werror --coverage \
		$$(pkg-config --cflags libavfilter libavutil libswresample) tests/bridge_faults.c \
		$$(pkg-config --libs libavfilter libavutil libswresample) -lm -o $(COVERAGE_DIR)/bridge-faults
	./$(COVERAGE_DIR)/bridge-faults
	gcovr --root . --filter 'src/ffmpeg_bridge.c' --json-summary $(COVERAGE_DIR)/c-summary.json \
		--fail-under-line 100 --fail-under-branch 100 $(COVERAGE_TARGET_DIR) $(COVERAGE_DIR)
	$(PYTHON) -c 'import json, os, sys; report=json.load(open(sys.argv[1], encoding="utf-8")); root=os.path.realpath(sys.argv[2]); test=os.path.realpath(sys.argv[3]); files={}; [files.setdefault(path, entry["summary"]) for datum in report.get("data", []) for entry in datum.get("files", []) for path in (os.path.realpath(entry["filename"]),) if os.path.commonpath((root,path)) == root and path != test and "{}tests{}".format(os.path.sep,os.path.sep) not in path]; failures=[(path,metric,summary.get(metric,{})) for path,summary in sorted(files.items()) for metric in ("lines","branches") if not isinstance(summary.get(metric),dict) or summary[metric].get("covered") != summary[metric].get("count")]; print("verified production coverage for {} source files".format(len(files))); [print("{}: {} {}/{}".format(path,metric,values.get("covered","missing"),values.get("count","missing")),file=sys.stderr) for path,metric,values in failures]; raise SystemExit(1 if not files or failures else 0)' $(COVERAGE_JSON) $(COVERAGE_PRODUCTION_ROOT) $(COVERAGE_TEST_MODULE)
quality-image:
	docker image pull $(QUALITY_BASE_IMAGE)
	docker build --pull --build-arg BASE_IMAGE=$(QUALITY_BASE_IMAGE) --tag $(QUALITY_IMAGE) \
		--file containers/quality.Dockerfile containers

container-test: quality-image
	RPTADV_CONTAINER_PULL=0 sh $(QUALITY_LAUNCHER) $(QUALITY_IMAGE) $(MAKE) test install-check

$(C_SMOKE_BINARY): $(C_SMOKE_SOURCE) $(HEADER) $(LIBRARY_LINK) | build
	$(CC) -std=c11 -Wall -Wextra -Werror -Iinclude $< -Lbuild \
		-l$(CRATE) -Wl,-rpath,'$$ORIGIN' -o $@

$(C_FAULT_BINARY): $(C_FAULT_SOURCE) $(C_BRIDGE_SOURCES) | build
	$(CC) -std=c11 -Wall -Wextra -Werror \
		$$(pkg-config --cflags libavfilter libavutil libswresample) $< \
		$$(pkg-config --libs libavfilter libavutil libswresample) -lm -o $@

install: all $(PC_FILE)
	install -d $(DESTDIR)$(LIBDIR) \
		$(DESTDIR)$(PREFIX)/include/rptadv_ffmpeg_adapter \
		$(DESTDIR)$(LIBDIR)/pkgconfig
	install -m 0755 $(LIBRARY_VERSIONED) $(DESTDIR)$(LIBDIR)/
	ln -sf $(notdir $(LIBRARY_VERSIONED)) $(DESTDIR)$(LIBDIR)/$(notdir $(LIBRARY_SONAME))
	ln -sf $(notdir $(LIBRARY_SONAME)) $(DESTDIR)$(LIBDIR)/$(notdir $(LIBRARY_LINK))
	install -m 0644 $(HEADER) $(DESTDIR)$(PREFIX)/include/rptadv_ffmpeg_adapter/
	install -m 0644 $(PC_FILE) $(DESTDIR)$(LIBDIR)/pkgconfig/

install-check: all
	rm -rf build/stage
	$(MAKE) DESTDIR=$(CURDIR)/build/stage PREFIX=/usr LIBDIR=/usr/lib install
	test -f build/stage/usr/lib/$(notdir $(LIBRARY_VERSIONED))
	test -L build/stage/usr/lib/$(notdir $(LIBRARY_SONAME))
	test -L build/stage/usr/lib/$(notdir $(LIBRARY_LINK))
	test ! -e build/stage/usr/lib/$(LIBRARY_BASENAME).a
	$(READELF) -d build/stage/usr/lib/$(notdir $(LIBRARY_VERSIONED)) | \
		grep -F '$(LIBRARY_BASENAME).so.$(SOVERSION)'
	$(READELF) -d build/stage/usr/lib/$(notdir $(LIBRARY_VERSIONED)) | grep -F 'libavfilter.so'
	$(READELF) -d build/stage/usr/lib/$(notdir $(LIBRARY_VERSIONED)) | grep -F 'libavutil.so'
	$(READELF) -d build/stage/usr/lib/$(notdir $(LIBRARY_VERSIONED)) | grep -F 'libswresample.so'
	test -f build/stage/usr/include/rptadv_ffmpeg_adapter/$(notdir $(HEADER))
	test -f build/stage/usr/lib/pkgconfig/rptadv_ffmpeg_adapter.pc
	$(CC) -std=c11 -Wall -Wextra -Werror $(C_SMOKE_SOURCE) \
		$$(PKG_CONFIG_LIBDIR="$(CURDIR)/build/stage/usr/lib/pkgconfig" \
			PKG_CONFIG_SYSROOT_DIR="$(CURDIR)/build/stage" \
			pkg-config --cflags --libs rptadv_ffmpeg_adapter) \
		-Wl,-rpath,'$$ORIGIN/usr/lib' -o build/stage/descriptor-smoke
	LD_LIBRARY_PATH="$(CURDIR)/build/stage/usr/lib" build/stage/descriptor-smoke

# Reuse the clean archive tree built by dpkg for its staged-install check.
debian-package-check: dist-contents-check
	rm -rf $(DEBIAN_SOURCE_PARENT) $(DEBIAN_STAGE)
	mkdir -p $(DEBIAN_SOURCE_PARENT)
	set -e; build_root=$$(mktemp -d); \
	trap 'rm -rf "$$build_root"' EXIT; \
	tar -C "$$build_root" -xzf build/$(PACKAGE)-$(PACKAGE_VERSION).tar.gz; \
	source_dir="$$build_root/$(PACKAGE)-$(PACKAGE_VERSION)"; \
	chmod 0644 "$$source_dir"/debian/changelog "$$source_dir"/debian/control \
		"$$source_dir"/debian/copyright "$$source_dir"/debian/*.docs \
		"$$source_dir"/debian/*.install "$$source_dir"/debian/source/*; \
	chmod 0755 "$$source_dir"/debian/rules; \
	cd "$$source_dir"; \
	dpkg-buildpackage -us -uc -b; \
	$(MAKE) install-check; \
	cp "$$build_root"/*.deb "$(DEBIAN_OUTPUT_DIR)/"
	test -f "$(DEBIAN_RUNTIME_DEB)"
	test -f "$(DEBIAN_DEV_DEB)"
	rm -rf $(DEBIAN_STAGE)
	mkdir -p $(DEBIAN_STAGE)
	dpkg-deb --extract "$(DEBIAN_RUNTIME_DEB)" $(DEBIAN_STAGE)
	dpkg-deb --extract "$(DEBIAN_DEV_DEB)" $(DEBIAN_STAGE)
	test ! -e "$(DEBIAN_STAGE)/usr/lib/$(DEBIAN_MULTIARCH)/$(LIBRARY_BASENAME).a"
	test -L "$(DEBIAN_STAGE)/usr/lib/$(DEBIAN_MULTIARCH)/$(LIBRARY_BASENAME).so"
	$(READELF) -d "$(DEBIAN_STAGE)/usr/lib/$(DEBIAN_MULTIARCH)/$(LIBRARY_BASENAME).so.$(SOVERSION)" | grep -F '$(LIBRARY_BASENAME).so.$(SOVERSION)'
	$(READELF) -d "$(DEBIAN_STAGE)/usr/lib/$(DEBIAN_MULTIARCH)/$(LIBRARY_BASENAME).so.$(SOVERSION)" | grep -F 'libavfilter.so'
	$(READELF) -d "$(DEBIAN_STAGE)/usr/lib/$(DEBIAN_MULTIARCH)/$(LIBRARY_BASENAME).so.$(SOVERSION)" | grep -F 'libswresample.so'
	! $(READELF) -d "$(DEBIAN_STAGE)/usr/lib/$(DEBIAN_MULTIARCH)/$(LIBRARY_BASENAME).so.$(SOVERSION)" | grep -E 'res_usbradio.so|libportaudio.so|libasound.so|libhamlib.so'

dist: | build
	rm -rf build/dist
	mkdir -p build/dist/$(PACKAGE)-$(PACKAGE_VERSION)
	tar --exclude=.git --exclude=.work --exclude=build --exclude=target \
		--exclude=debian/.debhelper --exclude=debian/debhelper-build-stamp \
		--exclude=debian/files --exclude=debian/tmp \
		--exclude=debian/librptadv-ffmpeg-adapter1 --exclude=debian/librptadv-ffmpeg-adapter-dev \
		--exclude='debian/*.substvars' --exclude='debian/*.debhelper.log' \
		--transform='s|^|$(PACKAGE)-$(PACKAGE_VERSION)/|' -czf build/$(PACKAGE)-$(PACKAGE_VERSION).tar.gz \
		AGENTS.md Cargo.lock Cargo.toml COPYING Doxyfile Makefile QUALITY.md README.md \
		rptadv_ffmpeg_adapter.pc.in rust-toolchain.toml build.rs containers debian include src tests tools

dist-contents-check: dist
	! tar -tzf build/$(PACKAGE)-$(PACKAGE_VERSION).tar.gz | \
		grep -E '/debian/(\.debhelper/|debhelper-build-stamp$$|files$$|tmp/|librptadv-ffmpeg-adapter(1|-dev)/|.*\.(substvars|debhelper\.log)$$)'

distcheck: dist-contents-check
	rm -rf build/dist-unpacked
	mkdir -p build/dist-unpacked
	tar -C build/dist-unpacked -xzf build/$(PACKAGE)-$(PACKAGE_VERSION).tar.gz
	$(MAKE) -C build/dist-unpacked/$(PACKAGE)-$(PACKAGE_VERSION) install-check

platform-verify: test install-check debian-package-check

ci: quality platform-verify

clean:
	rm -rf build target

FORCE:
