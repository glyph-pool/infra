.PHONY: up down logs ps health backup deploy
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
deploy:
	./scripts/deploy.sh all latest
