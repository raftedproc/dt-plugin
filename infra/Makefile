# dt-plugin/infra — one entry point for every operation.
# Every target is safe to run repeatedly; nothing here touches AWS: stands are created,
# resized and destroyed only by bench/aws/stand.sh (lifetime timer, watchdog, account pin).

SHELL := /bin/bash
.DEFAULT_GOAL := help

INVENTORY ?= ansible/inventories/local/hosts.yml

.PHONY: help
help: ## show this help
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'
	@echo ''
	@echo '  AWS stands have no make target here: use bench/aws/stand.sh SHAPE WORKSPACE up|resize|down'
	@echo '  (lifetime timer, watchdog, account pin); bench/aws/stand.sh SHAPE WORKSPACE inventory'
	@echo '  rewrites the stand inventory.'

# --- quality gates ---------------------------------------------------------

.PHONY: lint
lint: lint-yaml lint-sh lint-tf lint-md ## run every static check

.PHONY: lint-yaml
lint-yaml: ## check YAML syntax (skips when no interpreter has PyYAML)
	@python=$$(for candidate in python3 python3.13 python3.12 python3.11 python3.10 /usr/bin/python3; do \
	   command -v "$$candidate" >/dev/null 2>&1 || continue; \
	   "$$candidate" -c 'import yaml' >/dev/null 2>&1 && { printf '%s' "$$candidate"; break; }; \
	 done); \
	 if [ -z "$$python" ]; then echo 'yaml check: SKIP (no python3 with PyYAML)'; exit 0; fi; \
	 "$$python" -c "import sys,yaml,pathlib; [yaml.safe_load(p.read_text()) for p in pathlib.Path('.').rglob('*.yml') if '.git' not in p.parts]; print('yaml ok')"

.PHONY: lint-sh
lint-sh: ## shellcheck every script (skips when shellcheck is missing)
	@command -v shellcheck >/dev/null || { echo 'shellcheck: SKIP'; exit 0; }; \
	 find . -name '*.sh' -not -path './.git/*' -print0 | xargs -0 shellcheck -S warning

.PHONY: lint-tf
lint-tf: ## terraform fmt check for every env
	@command -v terraform >/dev/null || { echo 'terraform: SKIP'; exit 0; }; \
	 terraform fmt -check -recursive terraform/

.PHONY: lint-md
lint-md: ## check for unbalanced backticks in markdown
	@bash scripts/check-repo.sh --only markdown

.PHONY: secrets
secrets: ## scan the tree for leaked keys and passwords
	@bash scripts/check-secrets.sh

.PHONY: repo-check
repo-check: ## offline repository checks (fmt, ansible, yaml, compose, markdown)
	@bash scripts/check-repo.sh

.PHONY: ci-check
ci-check: ## check .github/workflows/infra.yml and every script it calls
	@bash tests/ci-workflow.sh

.PHONY: test
test: ## run the repository smoke suite
	@bash tests/smoke.sh

.PHONY: bench-test
bench-test: ## run the bench harness checks (no stand, no load)
	@bash bench/tests/smoke.sh

.PHONY: bench-stats-test
bench-stats-test: ## unit tests for bench/analyze_stages.py and bench/paired_ab.py
	@bash tests/bench_python.sh

.PHONY: pre-run
pre-run: ## gate before a measurement campaign (see docs/bench.md, «Гейт перед замерами»)
	@bash bench/prerun_gate.sh

.PHONY: check
check: ci-check repo-check secrets lint test bench-test bench-stats-test ## everything a CI run does

# --- local stand -----------------------------------------------------------

.PHONY: local-up
local-up: ## start the local stand (homelab)
	bash local/up.sh

.PHONY: local-down
local-down: ## stop the local stand
	bash local/down.sh

.PHONY: local-reset
local-reset: ## stop the stand and drop its volumes
	bash local/reset.sh

# --- Ansible ---------------------------------------------------------------

.PHONY: ansible-check
ansible-check: ## dry run of the full playbook
	cd ansible && ansible-playbook -i inventories/local/hosts.yml playbooks/site.yml --check --diff

.PHONY: ansible-site
ansible-site: ## configure the stand
	cd ansible && ansible-playbook -i $(INVENTORY) playbooks/site.yml

.PHONY: bench
bench: ## run the benchmark playbook against the configured stand
	cd ansible && ansible-playbook -i $(INVENTORY) playbooks/bench.yml
