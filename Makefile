.PHONY: up dev down logs db build build_console build_api \
	sdk_build sdk_build_js_core sdk_build_js_react sdk_build_go \
	sdk_publish_js_core sdk_publish_js_react sdk_tag_go \
	sdk_pack_js_core sdk_pack_js_react \
	pull_backups pull_latest prune_local_backups restore_backup

up:
	docker compose up db redis asynqmon -d

down:
	docker compose down

logs:
	docker compose logs -f

db:
	docker compose exec db psql -U postgres -d postgres

dev:
	$(MAKE) up
	tmux new-session -d -s bodhveda \
		"cd console && npm run dev" \; \
		split-window -v -t 0 "cd api && air -c air.toml" \; \
		split-window -h -t 1 "cd api && air -c air.worker.toml" \; \
		select-pane -t 0 \; \
		split-window -h -t 0 "bash" \; \
		select-pane -t 1 \; \
		send-keys "clear" C-m

	tmux attach -t bodhveda

kill:
	@docker compose down && tmux kill-session -t bodhveda;

compose:
	@docker compose build
	@docker compose up 


build:
	@echo ""
	@echo "🔨 Building api ..."
	@if $(MAKE) build-api; then \
		echo "✅ api build succeeded"; \
	else \
		echo "❌ api build failed"; exit 1; \
	fi
	@echo ""
	@echo "🔨 Building console ..."
	@if $(MAKE) build-console; then \
		echo "✅ console build succeeded"; \
	else \
		echo "❌ console build failed"; exit 1; \
	fi
	@echo ""

build_console:
	@cd console && npm run build

build_api:
	@cd api && go build -o ./bin/bodhveda ./cmd/api

# ---------------------------------------------------------------------------
# Backups
#
# The VPS backs up its own db nightly (scripts/prod-backup.sh, host crontab,
# keeps 7). To load prod's data into your local db:
#
#   make pull_latest      # fetch the newest archive
#   make restore_backup   # REPLACES your local db with it
# ---------------------------------------------------------------------------
VPS_USER ?= ceoshikhar
VPS_HOST ?= odin
VPS_BACKUP_DIR ?= /home/ceoshikhar/bodhveda-backups
LOCAL_BACKUP_DIR ?= $(HOME)/bodhveda-backups
KEEP_BACKUPS ?= 7

# Fetch every archive on the VPS that isn't already local. No -z: a zip is
# already compressed. A failed rsync stops make before anything is pruned.
pull_backups:
	@mkdir -p -m 700 "$(LOCAL_BACKUP_DIR)"
	@rsync -av --ignore-existing --include='bodhveda_db_*.zip' --exclude='*' \
		"$(VPS_USER)@$(VPS_HOST):$(VPS_BACKUP_DIR)/" "$(LOCAL_BACKUP_DIR)/"
	@$(MAKE) --no-print-directory prune_local_backups

# Fetch only the newest archive.
pull_latest:
	@mkdir -p -m 700 "$(LOCAL_BACKUP_DIR)"
	@latest=$$(ssh "$(VPS_USER)@$(VPS_HOST)" 'ls -1 $(VPS_BACKUP_DIR)/bodhveda_db_*.zip | sort | tail -n 1'); \
	[ -n "$$latest" ] || { echo "no backups found on $(VPS_HOST)"; exit 1; }; \
	rsync -av --ignore-existing "$(VPS_USER)@$(VPS_HOST):$$latest" "$(LOCAL_BACKUP_DIR)/"
	@$(MAKE) --no-print-directory prune_local_backups

# Keep the newest KEEP_BACKUPS local archives. Names sort chronologically.
prune_local_backups:
	@[ "$(KEEP_BACKUPS)" -ge 1 ] || { echo "KEEP_BACKUPS must be at least 1"; exit 1; }
	@find "$(LOCAL_BACKUP_DIR)" -maxdepth 1 -type f -name 'bodhveda_db_*.zip' | sort -r | tail -n +$$(($(KEEP_BACKUPS) + 1)) | \
		while IFS= read -r old; do rm -f -- "$$old" && echo "pruned $$(basename "$$old")"; done

# LOCAL only: the script refuses to run on the VPS. ARCHIVE=path/to.zip picks a
# specific archive instead of the newest.
restore_backup:
	@BACKUP_DIR="$(LOCAL_BACKUP_DIR)" ./scripts/db-restore.sh $(if $(ARCHIVE),"$(ARCHIVE)")

# ---------------------------------------------------------------------------
# SDK release
#
# Three packages ship in lockstep under one version number:
#   @bodhveda/js     (sdk/js/core)  — npm
#   @bodhveda/react  (sdk/js/react) — npm, depends on @bodhveda/js
#   sdk/go           — Go module, released by git tag
#
# Publish is irreversible (npm) or credential-gated (git push): the publish/
# tag targets are for a human to run, in the order below, one package at a
# time. Build/pack targets are safe to run anytime.
#
#   make sdk_build              # build all three (verify they compile)
#   make sdk_publish_js_core    # 1. publish @bodhveda/js   (must be first)
#   make sdk_publish_js_react   # 2. publish @bodhveda/react (needs core on npm)
#   make sdk_tag_go             # 3. tag + push the Go module
# Then tag the JS packages to match (see agent-docs runbook).
# ---------------------------------------------------------------------------

sdk_build: sdk_build_go sdk_build_js_core sdk_build_js_react
	@echo "✅ all SDKs built"

sdk_build_go:
	@echo "🔨 building sdk/go ..."
	@cd sdk/go && go build ./... && go vet ./...

sdk_build_js_core:
	@echo "🔨 building @bodhveda/js (sdk/js/core) ..."
	@cd sdk/js/core && npm ci && npm run build

# Verifies react against the LOCAL core (--no-save: never touches package.json /
# lockfile), so it builds even before @bodhveda/js is on npm. The real registry
# install + lockfile refresh happens in sdk_publish_js_react, after core is live.
sdk_build_js_react:
	@echo "🔨 building @bodhveda/react (sdk/js/react) against local core ..."
	@cd sdk/js/react && npm install --no-save ../core && npm run build

# Dry-run the publish tarballs — safe, shows exactly what would ship.
sdk_pack_js_core: sdk_build_js_core
	@cd sdk/js/core && npm pack --dry-run

sdk_pack_js_react: sdk_build_js_react
	@cd sdk/js/react && npm pack --dry-run

# --- Publish (irreversible; run one at a time, in order) ---
sdk_publish_js_core: sdk_build_js_core
	@npm whoami >/dev/null || (echo "run 'npm login' first" && exit 1)
	@cd sdk/js/core && npm pack --dry-run && npm publish

# Real registry install (resolves @bodhveda/js@^0.3.0 published in the step above
# and refreshes package-lock.json — commit it after), then build + publish.
sdk_publish_js_react:
	@npm whoami >/dev/null || (echo "run 'npm login' first" && exit 1)
	@cd sdk/js/react && npm install && npm run build && npm pack --dry-run && npm publish

# Tag + push the Go module. VERSION defaults to the sdk/go CHANGELOG's top entry.
#
# This tags HEAD. Guards below exist because sdk/go/v0.6.0 was tagged with the Go
# SDK changes still sitting UNCOMMITTED — so it shipped v0.5.0's code under a new
# number, and proxy.golang.org cached it within minutes. Go tags cannot be fixed
# after the proxy sees them (re-pointing one gives consumers a `checksum
# mismatch`, which reads as a supply-chain attack), so that version is now
# permanently a no-op and had to be superseded by v0.6.1.
#
# Hence: refuse to tag when sdk/go/ is dirty, or when the tag already exists.
sdk_tag_go:
	@ver=$${VERSION:-$$(grep -m1 -oE 'v[0-9]+\.[0-9]+\.[0-9]+' sdk/go/CHANGELOG.md)}; \
	if [ -n "$$(git status --porcelain -- sdk/go)" ]; then \
		echo "❌ sdk/go has uncommitted changes — commit them BEFORE tagging."; \
		echo "   (a Go tag is immutable once proxy.golang.org caches it)"; \
		git status --short -- sdk/go; \
		exit 1; \
	fi; \
	if git rev-parse -q --verify "refs/tags/sdk/go/$$ver" >/dev/null; then \
		echo "❌ tag sdk/go/$$ver already exists — bump the CHANGELOG instead."; \
		echo "   NEVER delete and re-push a Go tag the proxy has already served."; \
		exit 1; \
	fi; \
	echo "tagging sdk/go/$$ver at $$(git rev-parse --short HEAD)"; \
	git tag "sdk/go/$$ver" && git push origin "sdk/go/$$ver"
