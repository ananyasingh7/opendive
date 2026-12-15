.PHONY: setup build-app build-app-debug run test test-daemon test-app lint previews clean

REPO_ROOT := $(CURDIR)

setup:
	cd daemon && uv sync

build-app:
	cd app && ./scripts/bundle.sh release

build-app-debug:
	cd app && ./scripts/bundle.sh debug

run: build-app
	OPENDIVE_DAEMON_DIR=$(REPO_ROOT)/daemon open app/build/OpenDive.app

test: test-daemon test-app

test-daemon:
	PYTEST_ADDOPTS='-o cache_dir=daemon/.pytest_cache' uv run --project daemon pytest -q

test-app:
	cd app && swift test

lint:
	cd daemon && uv lock --check && uv run ruff format --check src tests && uv run ruff check src tests

previews:
	cd app && swift build && ./.build/debug/OpenDive --render-previews /tmp/opendive-previews
	@echo "Previews rendered to /tmp/opendive-previews"

clean:
	rm -rf app/.build app/build daemon/.pytest_cache
