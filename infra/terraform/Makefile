# Terraform entry points for the CDC bench shapes.
#
# ENV selects a root module under envs/, TF_WORKSPACE selects the state
# workspace. Both are required by every target: the repository never relies on
# .terraform/environment, which is easy to leave pointing at another cluster.

SHELL := /bin/bash

ENV ?=
TF_WORKSPACE ?=
TF ?= terraform

ENV_DIR := envs/$(ENV)
PLAN := $(abspath $(ENV_DIR)/$(TF_WORKSPACE).tfplan)
SHAPES := $(filter-out archive,$(notdir $(wildcard envs/*)))

# Operator-specific values (see README.md). TF_VAR_* environment variables and
# a git-ignored envs/<shape>/local.auto.tfvars work too; these are shortcuts for
# one-liners:
#   make plan ENV=arm-article TF_WORKSPACE=htap-cdc4 KEY_NAME=ops SSH_CIDRS=...
KEY_NAME ?=
SSH_CIDRS ?=
AMI_ID ?=
VAR_FILE ?=
NEW_WORKSPACE ?=

VARS :=
ifneq ($(strip $(KEY_NAME)),)
VARS += -var 'key_name=$(KEY_NAME)'
endif
ifneq ($(strip $(SSH_CIDRS)),)
VARS += -var 'ssh_cidrs=$(SSH_CIDRS)'
endif
ifneq ($(strip $(VAR_FILE)),)
VARS += -var-file=$(VAR_FILE)
endif
ifneq ($(strip $(AMI_ID)),)
VARS += -var 'ami_id=$(AMI_ID)'
endif

# S3 backend: envs/<shape>/backend.hcl (git-ignored) is passed to init
# automatically once backend.tf is switched to the S3 template. The explicit
# BACKEND_CONFIG=... override wins when set.
BACKEND_HCL := $(wildcard $(ENV_DIR)/backend.hcl)
S3_BACKEND := $(shell grep -q 'backend "s3"' $(ENV_DIR)/backend.tf 2>/dev/null && echo yes)
BACKEND_CONFIG ?= $(if $(and $(BACKEND_HCL),$(S3_BACKEND)),backend.hcl,)

# destroy asks for an interactive confirmation by default; CI passes AUTO_APPROVE=1.
AUTO_APPROVE ?=
APPROVE := $(if $(filter 1 yes true,$(AUTO_APPROVE)),-auto-approve,)

.DEFAULT_GOAL := help
.PHONY: help guard init plan apply destroy output inventory fmt fmt-check validate test check backend-local backend-s3 clean-plan

help:
	@echo "CDC bench infrastructure - Terraform"
	@echo ""
	@echo "  make init      ENV=<shape> TF_WORKSPACE=<workspace>"
	@echo "  make plan      ENV=<shape> TF_WORKSPACE=<workspace>"
	@echo "  make apply     ENV=<shape> TF_WORKSPACE=<workspace>"
	@echo "  make destroy   ENV=<shape> TF_WORKSPACE=<workspace>"
	@echo "  make output    ENV=<shape> TF_WORKSPACE=<workspace>"
	@echo "  make inventory ENV=<shape> TF_WORKSPACE=<workspace>  # Ansible YAML"
	@echo ""
	@echo "  make fmt | fmt-check | validate | test | check       # repository-wide, no AWS calls"
	@echo ""
	@echo "  shapes: $(SHAPES)"
	@echo "  required variables: ssh_cidrs, key_name (see README.md)"
	@echo "  optional shortcuts: KEY_NAME=... SSH_CIDRS=[...] AMI_ID=..."
	@echo "  destroy confirmation: interactive by default, AUTO_APPROVE=1 for CI"

guard:
	@test -n "$(strip $(ENV))" || { echo "ERROR: ENV is required, e.g. make plan ENV=arm-article TF_WORKSPACE=htap-cdc4" >&2; exit 2; }
	@test -d "$(ENV_DIR)" || { echo "ERROR: unknown ENV '$(ENV)'. Shapes: $(SHAPES)" >&2; exit 2; }
	@test -n "$(strip $(TF_WORKSPACE))" || { echo "ERROR: TF_WORKSPACE is required, e.g. TF_WORKSPACE=htap-cdc4 (state is per workspace; .terraform/environment is not trusted)" >&2; exit 2; }

init: guard
	@test -f "$(ENV_DIR)/backend.tf" || cp backends/local.backend.tf "$(ENV_DIR)/backend.tf"
	@$(TF) -chdir=$(ENV_DIR) init -input=false $(if $(strip $(BACKEND_CONFIG)),-backend-config=$(BACKEND_CONFIG),) 1>&2
	@# make exports command-line variables, so TF_WORKSPACE must be unset while
	@# switching workspaces; the plan/apply commands below set it explicitly.
	@if env -u TF_WORKSPACE $(TF) -chdir=$(ENV_DIR) workspace select $(TF_WORKSPACE) >/dev/null 2>&1; then :; \
	elif [ "$(NEW_WORKSPACE)" = 1 ]; then env -u TF_WORKSPACE $(TF) -chdir=$(ENV_DIR) workspace new $(TF_WORKSPACE) >/dev/null; \
	else echo "ERROR: workspace $(TF_WORKSPACE) does not exist for $(ENV); it is created only by stand.sh up (NEW_WORKSPACE=1)" >&2; exit 2; fi

plan: init
	TF_WORKSPACE=$(TF_WORKSPACE) $(TF) -chdir=$(ENV_DIR) plan -input=false -lock-timeout=5m -out=$(PLAN) $(VARS)

apply: init
	@test -f "$(PLAN)" || { echo "ERROR: no saved plan for workspace $(TF_WORKSPACE); run make plan ENV=$(ENV) TF_WORKSPACE=$(TF_WORKSPACE) first" >&2; exit 2; }
	TF_WORKSPACE=$(TF_WORKSPACE) $(TF) -chdir=$(ENV_DIR) apply -input=false -lock-timeout=5m $(PLAN)
	@rm -f $(PLAN)

destroy: init
	TF_WORKSPACE=$(TF_WORKSPACE) $(TF) -chdir=$(ENV_DIR) destroy -input=false -lock-timeout=5m $(VARS) $(APPROVE)
	@rm -f $(PLAN)

output: init
	@TF_WORKSPACE=$(TF_WORKSPACE) $(TF) -chdir=$(ENV_DIR) output

inventory: init
	@TF_WORKSPACE=$(TF_WORKSPACE) $(TF) -chdir=$(ENV_DIR) output -raw ansible_hosts_yml

fmt:
	$(TF) fmt -recursive

fmt-check:
	$(TF) fmt -check -recursive

validate:
	@set -euo pipefail; \
	for dir in modules/bench-cluster $$(find envs -mindepth 1 -maxdepth 1 -type d ! -name archive | sort); do \
		echo "== $$dir"; \
		env -u TF_WORKSPACE $(TF) -chdir=$$dir init -backend=false -input=false >/dev/null; \
		env -u TF_WORKSPACE $(TF) -chdir=$$dir validate; \
	done

test:
	@set -euo pipefail; \
	for dir in modules/bench-cluster $$(find envs -mindepth 1 -maxdepth 1 -type d ! -name archive | sort); do \
		echo "== $$dir"; \
		env -u TF_WORKSPACE $(TF) -chdir=$$dir init -backend=false -input=false >/dev/null; \
		env -u TF_WORKSPACE $(TF) -chdir=$$dir test; \
	done

check: fmt-check validate test

backend-s3: guard
	@test -f "$(ENV_DIR)/backend.hcl" || { echo "ERROR: $(ENV_DIR)/backend.hcl is missing; cp backends/s3.hcl.example $(ENV_DIR)/backend.hcl and fill it in" >&2; exit 2; }
	@echo "switching $(ENV_DIR) to the S3 backend; terraform will offer to migrate the local state"
	cp backends/s3.backend.tf $(ENV_DIR)/backend.tf
	$(TF) -chdir=$(ENV_DIR) init -migrate-state -backend-config=$(if $(strip $(BACKEND_CONFIG)),$(BACKEND_CONFIG),backend.hcl)

backend-local: guard
	@echo "switching $(ENV_DIR) back to the local backend; terraform will offer to migrate the state"
	cp backends/local.backend.tf $(ENV_DIR)/backend.tf
	$(TF) -chdir=$(ENV_DIR) init -migrate-state
	@rm -f $(ENV_DIR)/backend.hcl

clean-plan: guard
	rm -f $(ENV_DIR)/*.tfplan