# Kramerius Helm chart — local dev.
# Optional: set GATEWAY_MANAGER_PORT / SLACK_SIGNING_SECRET, then:
#   make run      (make help lists every target)

CHART_ROOT  := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
DOCKER      ?= docker
DEV_DIR     := $(CHART_ROOT)dev
RUN_DIR     := $(CHART_ROOT).run

.DEFAULT_GOAL := help
MAKEFLAGS += --no-print-directory

.PHONY: help run stop logs check-fast mutation-check policy-gateway-check autoban-check policy-image policy-release policy-migration-check cleanup-check \
	check lint render-check negative-check rollout-check values-check netpol-check config-check clickhouse-check detection-check gateway-check redis-check lua-check python-check clickhouse-backup-check blackbox-check smoke-check renovate-config-check vector-check load-check

help: ## Show this help
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

# ─── Local dev ───

run: ## Start the local dev stack
	docker compose -f $(DEV_DIR)/docker-compose.dev.yaml up --build -d

stop: ## Stop the local dev stack
	docker compose -f $(DEV_DIR)/docker-compose.dev.yaml down

logs: ## Follow the local dev stack logs
	docker compose -f $(DEV_DIR)/docker-compose.dev.yaml logs -f

# ─── Quality gate ───
# CI runs check-fast on every pull request and push to main; it needs only Helm, Python
# and uv. check adds the container checks: run it before a release PR, or trigger the
# full workflow by hand.

check-fast: lint render-check negative-check rollout-check values-check netpol-check hpa-check policy-check ## Checks without containers (CI gate)

check: lint render-check negative-check rollout-check values-check netpol-check config-check clickhouse-check detection-check autoban-check gateway-check redis-check lua-check python-check clickhouse-backup-check hpa-check vector-check policy-check policy-db-check policy-gateway-check policy-migration-check ## Run every chart check

lint: ## helm lint against every values profile
	@for profile in minimal standard cdk maximal; do \
		helm lint $(CHART_ROOT) --quiet -f $(CHART_ROOT)values.$$profile.yaml \
			-f $(CHART_ROOT)ci/values.ci.yaml || exit 1; \
	done

render-check: ## Render every profile x networking mode and parse the YAML, plus targeted render cases
	$(CHART_ROOT)ci/render-matrix.sh
	$(CHART_ROOT)ci/render-cases.sh

negative-check: ## Renders that must fail with the intended message
	$(CHART_ROOT)ci/negative-cases.sh

rollout-check: ## A config change rolls exactly the pods that read it
	$(CHART_ROOT)ci/rollout-cases.sh

values-check: ## Every key in templates/*/values.part.yaml exists in values.yaml
	python3 $(CHART_ROOT)ci/values-drift.py

hpa-check: ## Render public autoscaling variants and check HPA/PDB structure
	$(CHART_ROOT)ci/hpa-cases.sh

netpol-check: ## NetworkPolicy selectors match rendered workloads
	$(CHART_ROOT)ci/network-policy-cases.sh

config-check: render-check ## Validate rendered Vector, collector and Lua configs (needs docker/podman, luajit)
	$(CHART_ROOT)ci/validate-configs.sh

clickhouse-check: render-check ## Run the maintenance Job against a real ClickHouse seeded with pre-1.4.0 tables (needs docker/podman)
	$(CHART_ROOT)ci/clickhouse-cases.sh

detection-check: render-check ## Run detector transitions against a real ClickHouse and a recording webhook (needs docker/podman)
	$(CHART_ROOT)ci/detection-cases.sh

autoban-check: render-check ## Run the rendered auto-ban CronJob end to end against ClickHouse, Postgres and the gateway (needs docker/podman)
	$(CHART_ROOT)ci/autoban-cases.sh

clickhouse-backup-check: render-check ## Exercise full and incremental S3 backups against an S3 server (rclone) (needs docker/podman)
	$(CHART_ROOT)ci/clickhouse-backup-cases.sh

blackbox-check: ## Poll an overlapping blackbox fixture through Vector into ClickHouse (needs docker/podman)
	$(CHART_ROOT)ci/blackbox-cases.sh

vector-check: render-check ## Exercise the rendered Vector parser and UA classes (needs docker/podman)
	$(CHART_ROOT)ci/vector-cases.sh

gateway-check: ## Run the gateway response cache in OpenResty; per-user responses stay per-user (needs docker/podman)
	$(CHART_ROOT)ci/gateway-cache-cases.sh
	$(CHART_ROOT)ci/gateway-health-cases.sh

redis-check: ## Upgrade an RDB-only gateway Redis to AOF without losing gw:state (needs docker/podman)
	$(CHART_ROOT)ci/redis-cases.sh

lua-check: ## Lua unit tests (ci/lua/) with resty against files/gateway (needs docker/podman)
	$(CHART_ROOT)ci/lua-cases.sh

python-check: ## Management client unit tests in its own image (needs docker/podman)
	$(CHART_ROOT)ci/python-cases.sh

smoke-check: ## Validate manifests against kind and run the observability subset (slow; needs Docker)
	$(CHART_ROOT)ci/smoke/run.sh

renovate-config-check: ## Validate Renovate config with the pinned Renovate image (needs Docker)
	$(CHART_ROOT)ci/renovate-config-check.sh

cleanup-check: ## Verify a TERM interrupted container check cleans up its resources (needs Docker)
	$(CHART_ROOT)ci/cleanup-cases.sh

mutation-check: ## Run a sampled mutation test suite (slow; not part of check)
	python3 $(CHART_ROOT)ci/mutation/mutate.py --max 40 --seed 1 $(MUTATION_ARGS)

load-check: ## Run gateway load scenarios (LOAD_SCENARIO selects one; needs docker/podman and k6 image)
	$(CHART_ROOT)ci/load/run.sh

policy-check: ## Gateway policy package unit checks
	$(MAKE) -C $(CHART_ROOT)files/gateway/policy check

policy-db-check: ## Gateway policy Postgres integration checks (needs docker/podman)
	$(MAKE) -C $(CHART_ROOT)files/gateway/policy test-db

policy-gateway-check: ## Exercise a published policy snapshot through the gateway (needs docker/podman)
	$(CHART_ROOT)ci/policy-gateway-cases.sh

policy-image: ## Build the gateway policy image for this chart version
	@version="$$(sed -n 's/^version: *//p' $(CHART_ROOT)Chart.yaml)"; \
	revision="$$(git -C $(CHART_ROOT) rev-parse HEAD)"; \
	$(DOCKER) build --platform linux/amd64 \
	  --build-arg VERSION="$$version" --build-arg REVISION="$$revision" \
	  --tag "kramerius-gateway-policy:$$version" \
	  -f $(CHART_ROOT)files/gateway/policy/Containerfile $(CHART_ROOT)files/gateway/policy

policy-release: ## Build and push policy image to REGISTRY with the chart version
	@test -n "$(REGISTRY)" || { echo 'FAIL policy-release: set REGISTRY=<host>'; exit 1; }
	@test -z "$$(git -C $(CHART_ROOT) status --porcelain)" || { echo 'FAIL policy-release: worktree is dirty'; exit 1; }
	@version="$$(sed -n 's/^version: *//p' $(CHART_ROOT)Chart.yaml)"; \
	image="$(REGISTRY)/kramerius-gateway-policy:$$version"; \
	if $(DOCKER) manifest inspect "$$image" >/dev/null 2>&1; then \
	  echo "FAIL policy-release: $$image already exists"; exit 1; \
	fi; \
	$(MAKE) policy-image; \
	$(DOCKER) tag "kramerius-gateway-policy:$$version" "$$image"; \
	$(DOCKER) push "$$image"

policy-migration-check: ## Import realistic Redis gw:state and compare the compiled result (needs Docker)
	$(CHART_ROOT)ci/policy-migration-cases.sh
