SHELL := /bin/bash

COMPOSE ?= docker compose
ENV_FILE ?= .env
# `config` still works on a fresh clone without a .env file.
CONFIG_ENV_FILE ?= $(if $(wildcard $(ENV_FILE)),$(ENV_FILE),.env.example)
COMPOSE_FLAGS := --env-file $(ENV_FILE)

# The pool checkout owns the schema and the drizzle-kit migration command.
POOL_DIR ?= ../pool
BUN ?= bun

.PHONY: up down logs ps config backup db-up db-down db-migrate

up:
	$(COMPOSE) $(COMPOSE_FLAGS) up -d --build

down:
	$(COMPOSE) $(COMPOSE_FLAGS) down

logs:
	$(COMPOSE) $(COMPOSE_FLAGS) logs -f --tail=200

ps:
	$(COMPOSE) $(COMPOSE_FLAGS) ps

config:
	@set -a; \
	if [ -f "$(CONFIG_ENV_FILE)" ]; then . "$(CONFIG_ENV_FILE)"; fi; \
	set +a; \
	POSTGRES_PASSWORD="$${POSTGRES_PASSWORD:-config-only-postgres-password}" \
	BETTER_AUTH_SECRET="$${BETTER_AUTH_SECRET:-config-only-better-auth-secret-0123456789}" \
	PROVIDER_TOKEN="$${PROVIDER_TOKEN:-config-only-provider-token}" \
	GRAFANA_ADMIN_PASSWORD="$${GRAFANA_ADMIN_PASSWORD:-config-only-grafana-password}" \
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) config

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

# Writes an encrypted-ready custom-format dump. See docs/BACKUP.md for
# encryption, upload, retention, and restore.
backup:
	@mkdir -p backups
	@ts=$$(date -u +%Y%m%dT%H%M%SZ); \
	$(COMPOSE) $(COMPOSE_FLAGS) exec -T postgres \
		sh -c 'pg_dump -U "$$POSTGRES_USER" -d "$$POSTGRES_DB" -Fc' \
		> "backups/glyph-pool-$$ts.dump" \
		|| { rm -f "backups/glyph-pool-$$ts.dump"; echo "backup failed" >&2; exit 1; }; \
	echo "wrote backups/glyph-pool-$$ts.dump"
