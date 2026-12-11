# platform-compose. Run `make help` for the list.
SHELL := /bin/bash
COMPOSE := docker compose
LOAD_DATE ?= $(shell date +%F)

.DEFAULT_GOAL := help
.PHONY: help env up down ps logs init seed-samples dags-status cert reset docs

help: ## list the targets
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-14s %s\n", $$1, $$2}'

env: ## create or complete .env with random secrets (never overwrites a value)
	@scripts/init-env.sh

up: env ## start everything (init services re-run and re-apply passwords, catalogs, roles)
	$(COMPOSE) up -d --remove-orphans
	@scripts/wait-ready.sh
	@$(COMPOSE) ps -a --format 'table {{.Service}}\t{{.Status}}'

down: ## stop everything; data volumes are kept
	$(COMPOSE) down

ps: ## status of every service
	@$(COMPOSE) ps -a --format 'table {{.Service}}\t{{.Status}}'

logs: ## follow logs (SVC=<service> for one)
	$(COMPOSE) logs -f --tail=100 $(SVC)

init: ## re-run every init service (e.g. after editing .env)
	$(COMPOSE) up -d --force-recreate --no-deps postgres-init silo-init polaris-admin-bootstrap polaris-init \
	  starrocks-init airflow-init metabase-init
	@scripts/wait-ready.sh

seed-samples: ## load the Olist samples into sample_olist + ldz [LOAD_DATE=yyyy-mm-dd]
	@LOAD_DATE=$(LOAD_DATE) scripts/seed-samples.sh

cert: ## HTTPS certificate signed by your root CA: HOST=<name> CA_DIR=<dir with ca .crt/.key>
	@HOST=$(HOST) CA_DIR=$(CA_DIR) scripts/make-cert.sh

dags-status: ## which platform-dags commit Airflow is running
	@$(COMPOSE) exec -T git-sync sh -c 'cd /git/current && git log -1 --format="%h %cd %s" --date=iso' 2>/dev/null \
	  || $(COMPOSE) logs --tail=5 git-sync

reset: ## DELETE all data (volumes) after a confirmation
	@read -r -p "Delete ALL platform data (Postgres, Silo, StarRocks metadata)? Type 'delete': " a; \
	  [ "$$a" = delete ] && $(COMPOSE) down -v --remove-orphans || echo "cancelled"

docs: ## renumber README sections and contents
	python3 scripts/md_toc.py
