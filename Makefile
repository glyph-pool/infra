SHELL := /bin/bash

COMPOSE ?= docker compose
ENV_FILE ?= .env
# `config` still works on a fresh clone without a .env file.
CONFIG_ENV_FILE ?= $(if $(wildcard $(ENV_FILE)),$(ENV_FILE),.env.example)
COMPOSE_FLAGS := --env-file $(ENV_FILE)
OBS_COMPOSE := $(COMPOSE) $(COMPOSE_FLAGS) -f compose.yaml -f compose.observability.yaml

# The pool checkout owns the schema and the drizzle-kit migration command.
POOL_DIR ?= ../pool
BUN ?= bun
# Container images used only by local static validation (never production).
CADDY_IMAGE ?= caddy:2-alpine
PROMETHEUS_IMAGE ?= prom/prometheus:v3.16.0

.PHONY: up down logs ps config validate check-release smoke obs-up obs-down backup backup-verify restore db-up db-down db-migrate

up:
	$(COMPOSE) $(COMPOSE_FLAGS) up -d --build

down:
	$(COMPOSE) $(COMPOSE_FLAGS) down

logs:
	$(COMPOSE) $(COMPOSE_FLAGS) logs -f --tail=200

ps:
	$(COMPOSE) $(COMPOSE_FLAGS) ps

# Render every supported model: base, API-only VPS, digest-pinned release,
# observability overlay, local scale overlay, and the developer tunnel profile.
# Values needed only by a profile are defaulted here so a fresh checkout
# validates without inventing secrets in .env.
config:
	@set -a; \
	if [ -f "$(CONFIG_ENV_FILE)" ]; then . "$(CONFIG_ENV_FILE)"; fi; \
	set +a; \
	export POSTGRES_PASSWORD="$${POSTGRES_PASSWORD:-config-only-postgres-password}"; \
	export BETTER_AUTH_SECRET="$${BETTER_AUTH_SECRET:-config-only-better-auth-secret-0123456789}"; \
	export PROVIDER_TOKEN="$${PROVIDER_TOKEN:-config-only-provider-token}"; \
	export GRAFANA_ADMIN_PASSWORD="$${GRAFANA_ADMIN_PASSWORD:-config-only-grafana-password}"; \
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) config --quiet && \
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) -f compose.yaml -f compose.vps.yaml config --quiet && \
	POOL_IMAGE="$${POOL_IMAGE:-registry.example/glyph-pool/pool@sha256:0000000000000000000000000000000000000000000000000000000000000000}" \
	POOL_MIGRATOR_IMAGE="$${POOL_MIGRATOR_IMAGE:-registry.example/glyph-pool/pool-migrator@sha256:0000000000000000000000000000000000000000000000000000000000000000}" \
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) -f compose.yaml -f compose.vps.yaml -f compose.release.yaml config --quiet && \
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) -f compose.yaml -f compose.observability.yaml config --quiet && \
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) -f compose.yaml -f compose.scale.yaml config --quiet && \
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) --profile tunnel config --quiet && \
	echo "compose models valid"

# Static checks that need no running stack and never contact production. This
# is the same gate CI runs, plus the local Caddy and Prometheus validators.
validate: config
	@echo "==> environment and repository checks"
	@missing=0; \
	while IFS= read -r variable; do \
		if ! grep -qE "^$${variable}=" .env.example; then \
			echo ".env.example is missing $${variable}" >&2; \
			missing=1; \
		fi; \
	done < <(grep -hoE '\$${[A-Z_][A-Z0-9_]*' \
		compose.yaml compose.vps.yaml \
		compose.observability.yaml compose.scale.yaml \
		| sed 's/^\$${//' | sort -u); \
	if [ "$$missing" -ne 0 ]; then exit 1; fi
	@if grep -Eq '^(POSTGRES_PASSWORD|BETTER_AUTH_SECRET|PROVIDER_TOKEN|GRAFANA_ADMIN_PASSWORD|TURNSTILE_SECRET_KEY)=[^[:space:]]' .env.example; then \
		echo ".env.example must ship empty required secrets" >&2; exit 1; \
	fi
	@if command -v git >/dev/null 2>&1; then \
		tracked="$$(git ls-files -- .env .env.release)"; \
		if [ -n "$$tracked" ]; then \
			echo "secret environment files are tracked: $$tracked" >&2; exit 1; \
		fi; \
	fi
	@$(MAKE) --no-print-directory check-release
	@echo "==> prometheus config"
	@docker run --rm --entrypoint /bin/sh \
		-v "$(CURDIR)/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro" \
		$(PROMETHEUS_IMAGE) -c \
		'touch /tmp/metrics-token && promtool check config /etc/prometheus/prometheus.yml'
	@echo "==> Caddyfile"
	@docker run --rm \
		-e POOL_SITE_ADDRESS=http://pool.glyphq.org \
		-e API_SITE_ADDRESS=http://api.pool.glyphq.org \
		-v "$(CURDIR)/caddy/Caddyfile:/etc/caddy/Caddyfile:ro" \
		$(CADDY_IMAGE) caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
	@echo "validation passed"

# Require digest pins in a release env file when one is present. Floating tags
# are never a valid production release.
check-release:
	@if [ -f ".env.release" ]; then \
		for key in POOL_IMAGE POOL_MIGRATOR_IMAGE; do \
			value="$$(sed -n "s/^$${key}=//p" .env.release | tail -1)"; \
			case "$$value" in \
				*@sha256:*) hex="$${value##*@sha256:}"; \
					if ! printf '%s' "$$hex" | grep -Eq '^[0-9a-f]{64}$$'; then \
						echo "$$key has a malformed digest" >&2; exit 1; \
					fi ;; \
				"") echo "$$key is unset in .env.release" >&2; exit 1 ;; \
				*) echo "$$key must be pinned by digest, not a tag" >&2; exit 1 ;; \
			esac; \
		done; \
		echo "release pins valid"; \
	else \
		echo "no .env.release; skipping release pin check"; \
	fi

# Probe the local loopback stack. Fails fast when a service is not running;
# never point this at the production host.
smoke:
	@curl -fsS http://127.0.0.1:4000/readyz >/dev/null && echo "pool ready"
	@curl -fsS http://127.0.0.1:4100/readyz >/dev/null && echo "scorer ready"
	@curl -fsS http://127.0.0.1:3000/ >/dev/null && echo "web serving"

# Local observability stack (Prometheus + Grafana). Requires
# GRAFANA_ADMIN_PASSWORD; set METRICS_TOKEN to scrape the pool /metrics.
obs-up:
	$(OBS_COMPOSE) up -d prometheus grafana

# Stop only the observability containers; `down` on the combined model would
# remove the application stack too.
obs-down:
	$(OBS_COMPOSE) stop prometheus grafana

# Data-plane only: the local auth/integration dependencies. `--wait` blocks
# until both healthchecks pass, so a following migration sees a ready database.
db-up:
	$(COMPOSE) $(COMPOSE_FLAGS) up -d --wait postgres redis

# Stop the data plane without deleting named volumes. Use `make down` for the
# whole stack.
db-down:
	$(COMPOSE) $(COMPOSE_FLAGS) stop postgres redis

# Schema changes belong to the pool repository. DATABASE_URL wins when already
# set; otherwise it is derived from the same POSTGRES_* values compose uses,
# pointed at the loopback-published port.
db-migrate:
	@env_file="$(abspath $(ENV_FILE))"; \
	if [ -f "$$env_file" ]; then . "$$env_file"; fi; \
	url="$${DATABASE_URL:-postgres://$${POSTGRES_USER:-glyph}:$${POSTGRES_PASSWORD:?set POSTGRES_PASSWORD in $(ENV_FILE) or DATABASE_URL}@127.0.0.1:$${POSTGRES_HOST_PORT:-5432}/$${POSTGRES_DB:-glyph_pool}}"; \
	DATABASE_URL="$$url" $(BUN) run --cwd "$(POOL_DIR)" db:migrate

# Writes a verified custom-format dump plus `.toc` and `.sha256` sidecars. See
# docs/BACKUP.md for encryption, upload, retention, and restore.
backup:
	@umask 077; \
	mkdir -p backups; \
	ts=$$(date -u +%Y%m%dT%H%M%SZ); \
	file="backups/glyph-pool-$$ts.dump"; \
	$(COMPOSE) $(COMPOSE_FLAGS) exec -T postgres \
		sh -c 'pg_dump -U "$$POSTGRES_USER" -d "$$POSTGRES_DB" -Fc' \
		> "$$file" \
		|| { rm -f "$$file"; echo "backup failed" >&2; exit 1; }; \
	$(COMPOSE) $(COMPOSE_FLAGS) exec -T postgres pg_restore --list \
		< "$$file" > "$$file.toc" \
		|| { rm -f "$$file" "$$file.toc"; echo "backup verification failed" >&2; exit 1; }; \
	sha256sum "$$file" > "$$file.sha256"; \
	date -u +%Y-%m-%dT%H:%M:%SZ > backups/last-success; \
	echo "wrote $$file ($$(wc -c < "$$file") bytes)"; \
	echo "toc $$file.toc"; \
	echo "sha256 $$(cut -d' ' -f1 "$$file.sha256")"

# Verify a dump copied from elsewhere before trusting it. When the `.sha256`
# sidecar travelled with the dump, the checksum is checked first.
backup-verify:
	@if [ -z "$(FILE)" ]; then \
		echo "usage: make backup-verify FILE=backups/<dump>" >&2; exit 1; \
	fi; \
	if [ -f "$(FILE).sha256" ]; then \
		sha256sum -c "$(FILE).sha256" || exit 1; \
	fi; \
	$(COMPOSE) $(COMPOSE_FLAGS) exec -T postgres pg_restore --list \
		< "$(FILE)" > /dev/null \
		&& echo "archive ok: $(FILE)"

# Destructive restore into the configured database. Stop the pool first; the
# target refuses to run while the pool container is up. Decrypt age archives
# before passing FILE. Run migrations and reconcile the ledger afterwards.
restore:
	@if [ -z "$(FILE)" ]; then \
		echo "usage: make restore FILE=/path/to/glyph-pool-<ts>.dump CONFIRM=yes" >&2; exit 1; \
	fi; \
	case "$(FILE)" in *.age) echo "decrypt the archive before restoring" >&2; exit 1;; esac; \
	if [ "$(CONFIRM)" != "yes" ]; then \
		echo "refusing to overwrite the database; pass CONFIRM=yes" >&2; exit 1; \
	fi; \
	if $(COMPOSE) $(COMPOSE_FLAGS) ps --status running --services 2>/dev/null | grep -qx pool; then \
		echo "stop the pool first: $(COMPOSE) $(COMPOSE_FLAGS) stop pool (and web on local compose)" >&2; exit 1; \
	fi; \
	$(COMPOSE) $(COMPOSE_FLAGS) exec -T postgres \
		sh -c 'pg_restore -U "$$POSTGRES_USER" -d "$$POSTGRES_DB" --clean --if-exists --no-owner' \
		< "$(FILE)"
