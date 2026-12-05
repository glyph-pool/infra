.PHONY: up down logs ps health backup deploy
up:
	docker compose --env-file /opt/abysspool/.env up -d --remove-orphans
down:
	docker compose --env-file /opt/abysspool/.env down
logs:
	docker compose --env-file /opt/abysspool/.env logs -f --tail=200
ps:
	docker compose --env-file /opt/abysspool/.env ps
health:
	./scripts/health.sh
backup:
	./scripts/backup.sh
deploy:
	./scripts/deploy.sh all latest
