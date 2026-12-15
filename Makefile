.PHONY: test test-image validate-container integration-test lint policy rules-test k8s-validate-live stacks-check deploy-stacks stack-recover audit ansible-deps ansible-proxmox-nodes-update-check ansible-proxmox-nodes-update backup-check ansible-proxmox-vzdump ansible-proxmox-vzdump-check validate inventory-lint ansible-ping ansible-health ansible-proxmox-update-check ansible-proxmox-update help status check app-backup-check

help:
	@echo "Troubleshoot on burndev:"
	@echo "  make status                 Last nightly results and paths to failures"
	@echo "  make check CHECK=caddy      Run one live check (see README for names)"
	@echo "  make ansible-health HOST=x  Linux health (omit HOST for all)"
	@echo "  make app-backup-check       Latest app-data recovery point (optional VMID=x)"
	@echo "  make audit                  Compare live state with inventory"
	@echo "  make validate               Offline checks and tests"
	@echo "Deploy, recovery and maintenance commands: docs/operator-reference.md"

status:
	@bash scripts/homelab-health-check.sh --status

check:
	@test -n "$(CHECK)" || { echo "usage: make check CHECK=caddy"; exit 2; }
	@bash scripts/homelab-health-check.sh "$(CHECK)"

validate: inventory-lint lint policy test
	@echo "Validation complete."

audit:
	bash scripts/audit/collect.sh
	python3 scripts/audit/compare.py > audit/latest-drift.md; rc=$$?; echo "drift report: audit/latest-drift.md (exit $$rc: 0 clean, 1 drift, 2 error)"; exit $$rc

V := iac/ansible/.venv/bin
PLAY := cd iac/ansible && .venv/bin/ansible-playbook
LIMIT = $(if $(HOST),--limit "$(HOST)")
# Every *.sh or sh/bash-shebang file (scripts/list-shell-scripts.sh).
SHELL_SCRIPTS = $(shell scripts/list-shell-scripts.sh)

lint:
	$(V)/yamllint -s inventory iac
	$(V)/shellcheck -S warning -e SC2034 $(SHELL_SCRIPTS)
	cd iac/ansible && .venv/bin/ansible-lint -q playbooks roles

test:
	bash tests/run.sh

# The same checks in the pinned test image (tests/Dockerfile). The checkout is
# mounted read-only; nothing in the container can write to the host.
TEST_IMAGE ?= homelab-test:local
test-image:
	docker build -f tests/Dockerfile -t $(TEST_IMAGE) .

validate-container: test-image
	docker run --rm --network none -v "$(CURDIR):/repo:ro" $(TEST_IMAGE) make validate rules-test

# Real-software checks the offline fakes copy (throwaway privileged k3s in
# Docker; needs network to pull images once). Touches no homelab host.
integration-test:
	bash tests/integration/k3s.sh
	bash tests/integration/compose.sh

policy:
	python3 scripts/check-policy.py

# promtool unit tests of the Grafana alert queries; needs promtool or Docker
# with the prom/prometheus image (e.g. run on kwsdisplay). Not in validate.
rules-test:
	bash scripts/test-alert-rules.sh

# Needs the cluster (kubectl asks the API server which kinds exist), so it is
# not part of the offline `make validate`; the policy check covers the
# manifests' shape offline (scripts/k8s_policy.py manifest_violations).
k8s-validate-live:
	kubectl apply --dry-run=client --validate=false -f iac/kubernetes/namespaces -f iac/kubernetes/storage -f iac/kubernetes/apps >/dev/null && echo "OK: k8s manifests parse"

# Drift check for every Compose stack (changes nothing).
stacks-check:
	$(PLAY) playbooks/deploy-stacks.yml --check --diff -e stacks_serial=100% $(LIMIT)

# make deploy-stacks HOST=lxc-114 [STACK=filebrowser]; HOST is required.
deploy-stacks:
	@test -n "$(HOST)" || { echo "usage: make deploy-stacks HOST=<inventory host> [STACK=a,b]"; exit 2; }
	$(PLAY) playbooks/deploy-stacks.yml --diff -l $(HOST) $(if $(STACK),-e compose_stack_only=$(STACK))

# Restores the files kept in /var/tmp/compose-<stack>.deploy/ by a deploy whose
# rollback could not be verified, verifies them and the stack, drops the lock.
stack-recover:
	@test -n "$(HOST)" -a -n "$(STACK)" || { echo "usage: make stack-recover HOST=<inventory host> STACK=<stack>"; exit 2; }
	$(PLAY) playbooks/deploy-stacks.yml -l $(HOST) -e compose_stack_recover=true -e compose_stack_only=$(STACK)

inventory-lint:
	python3 scripts/validate-inventory.py
	python3 scripts/backup_plan.py check
	python3 scripts/check-ansible-inventory.py

ansible-ping:
	$(PLAY) playbooks/ping.yml $(LIMIT)

ansible-health:
	$(PLAY) playbooks/health.yml $(LIMIT)

ansible-deps:
	cd iac/ansible && python3 -m venv .venv
	cd iac/ansible && .venv/bin/python -m pip install -r requirements.txt
	cd iac/ansible && .venv/bin/ansible-galaxy collection install -r requirements.yml -p collections

ansible-proxmox-update-check:
	$(PLAY) playbooks/update-proxmox.yml --check

ansible-proxmox-update:
	$(PLAY) playbooks/update-proxmox.yml

app-backup-check:
	python3 scripts/check-app-data-freshness.py $(if $(VMID),--vmid "$(VMID)",--all)

backup-check:
	python3 scripts/check-backup-freshness.py

ansible-proxmox-vzdump-check:
	$(PLAY) playbooks/proxmox-vzdump.yml --check --diff

ansible-proxmox-vzdump:
	$(PLAY) playbooks/proxmox-vzdump.yml --diff

ansible-rsyslog-check:
	$(PLAY) playbooks/rsyslog-receiver.yml --check --diff

ansible-rsyslog:
	$(PLAY) playbooks/rsyslog-receiver.yml --diff

ansible-rsyslog-forwarder-check:
	$(PLAY) playbooks/rsyslog-forwarder.yml --check --diff -K

ansible-rsyslog-forwarder:
	$(PLAY) playbooks/rsyslog-forwarder.yml --diff -K

ansible-proxmox-nodes-update-check:
	$(PLAY) playbooks/update-proxmox-nodes.yml --check

ansible-proxmox-nodes-update:
	$(PLAY) playbooks/update-proxmox-nodes.yml
