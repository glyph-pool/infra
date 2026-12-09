SHELL := /bin/bash

COMPOSE ?= docker compose
ENV_FILE ?= .env
# `config` still works on a fresh clone without a .env file.
CONFIG_ENV_FILE ?= $(if $(wildcard $(ENV_FILE)),$(ENV_FILE),.env.example)
COMPOSE_FLAGS := --env-file $(ENV_FILE)

.PHONY: up down logs ps config backup

up:
	$(COMPOSE) $(COMPOSE_FLAGS) up -d --build

down:
	$(COMPOSE) $(COMPOSE_FLAGS) down

logs:
	$(COMPOSE) $(COMPOSE_FLAGS) logs -f --tail=200

ps:
	$(COMPOSE) $(COMPOSE_FLAGS) ps

config:
	$(COMPOSE) --env-file $(CONFIG_ENV_FILE) config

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
