.PHONY: up down logs ps health backup deploy obs-up obs-down obs-logs obs-status backup-verify

ENV_FILE ?= /opt/glyph-pool/.env
COMPOSE ?= docker compose --env-file $(ENV_FILE)
OBS_COMPOSE ?= $(COMPOSE) -f docker-compose.yml -f docker-compose.observability.yml
up:
	docker compose --env-file /opt/glyph-pool/.env up -d --remove-orphans
down:
	docker compose --env-file /opt/glyph-pool/.env down
logs:
	docker compose --env-file /opt/glyph-pool/.env logs -f --tail=200
ps:
	docker compose --env-file /opt/glyph-pool/.env ps
health:
	./scripts/health.sh
backup:
	./scripts/backup.sh
backup-verify:
	./scripts/restore-verify.sh
obs-up:
	$(OBS_COMPOSE) --profile observability up -d
obs-down:
	$(OBS_COMPOSE) --profile observability stop prometheus alertmanager blackbox-exporter postgres-exporter redis-exporter node-exporter glyph-exporter
obs-logs:
	$(OBS_COMPOSE) --profile observability logs -f --tail=100 prometheus alertmanager blackbox-exporter postgres-exporter redis-exporter node-exporter glyph-exporter
obs-status:
	$(COMPOSE) exec -T caddy wget -qO- http://glyph-exporter:9118/healthz
	$(COMPOSE) exec -T caddy wget -qO- http://caddy:9090/metrics/gateway | head -5
deploy:
	./scripts/deploy.sh all latest
