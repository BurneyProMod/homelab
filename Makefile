.PHONY: test test-image validate-container integration-test lint policy rules-test k8s-validate-live stacks-check deploy-stacks stack-recover audit ansible-deps ansible-proxmox-nodes-update-check ansible-proxmox-nodes-update backup-check ansible-proxmox-vzdump ansible-proxmox-vzdump-check ansible-rsyslog ansible-rsyslog-check ansible-rsyslog-forwarder ansible-rsyslog-forwarder-check validate inventory-lint ansible-ping ansible-health ansible-proxmox-update-check ansible-proxmox-update help

help:
	@echo "Available targets:"
	@echo "  make validate       - run all validation checks (includes make test)"
	@echo "  make test           - offline regression tests (tests/, fake ssh/rsync/kubectl)"
	@echo "  make validate-container - make validate + rules-test in the pinned test image"
	@echo "  make integration-test   - k3s lease/quiesce and the Compose deploy role against throwaway k3s / Docker daemons"
	@echo "  make inventory-lint - inventory YAML, Ansible inventory and backup plan"
	@echo "  make stacks-check   - drift report for every Compose stack (no changes)"
	@echo "  make deploy-stacks HOST=x [STACK=a,b] - deploy Compose stacks to one host"
	@echo "  make stack-recover HOST=x STACK=s - restore a stack whose rollback was not verified"
	@echo "  make lint / policy  - yamllint, shellcheck, ansible-lint / repo policy rules"
	@echo "  make rules-test     - promtool tests of the alert queries (needs promtool or Docker)"
	@echo "  make audit          - collect live state (read-only) and diff it against the repo"
	@echo "  make ansible-ping   - check SSH reachability of every host"
	@echo "  make ansible-health - read-only health report for Linux hosts"
	@echo "  make ansible-deps   - create iac/ansible/.venv and install pinned collections"
	@echo "  make ansible-proxmox-update-check - preview Proxmox guest updates"
	@echo "  make ansible-proxmox-update      - apply Proxmox guest updates (apt only; image"
	@echo "      pulls are opt-in: -e proxmox_guest_update_compose_pull=true on the playbook)"
	@echo "  make backup-check                - fail if any backed-up guest has no backup in 28h"
	@echo "  make ansible-proxmox-nodes-update-check - preview the rolling Proxmox node update"
	@echo "  make ansible-proxmox-nodes-update  - upgrade and reboot Proxmox nodes one at a time"
	@echo "  make ansible-proxmox-vzdump-check - preview vzdump.conf changes on Proxmox nodes"
	@echo "  make ansible-proxmox-vzdump      - apply vzdump.conf on Proxmox nodes"
	@echo "  make ansible-rsyslog-check       - preview the central syslog receiver on CT 115"
	@echo "  make ansible-rsyslog             - apply it (restarts rsyslog on CT 115)"
	@echo "  make ansible-rsyslog-forwarder-check - preview the syslog forwarder (burndev; asks for sudo)"
	@echo "  make ansible-rsyslog-forwarder   - apply it (restarts rsyslog on the host)"

validate: inventory-lint lint policy test
	@echo "Validation complete."

audit:
	bash scripts/audit/collect.sh
	python3 scripts/audit/compare.py > audit/latest-drift.md; rc=$$?; echo "drift report: audit/latest-drift.md (exit $$rc: 0 clean, 1 drift, 2 error)"; exit $$rc

V := iac/ansible/.venv/bin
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
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/deploy-stacks.yml --check --diff -e stacks_serial=100%

# make deploy-stacks HOST=lxc-114 [STACK=filebrowser]; HOST is required.
deploy-stacks:
	@test -n "$(HOST)" || { echo "usage: make deploy-stacks HOST=<inventory host> [STACK=a,b]"; exit 2; }
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/deploy-stacks.yml --diff -l $(HOST) $(if $(STACK),-e compose_stack_only=$(STACK))

# Restores the files kept in /var/tmp/compose-<stack>.deploy/ by a deploy whose
# rollback could not be verified, verifies them and the stack, drops the lock.
stack-recover:
	@test -n "$(HOST)" -a -n "$(STACK)" || { echo "usage: make stack-recover HOST=<inventory host> STACK=<stack>"; exit 2; }
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/deploy-stacks.yml -l $(HOST) -e compose_stack_recover=true -e compose_stack_only=$(STACK)

inventory-lint:
	python3 scripts/validate-inventory.py
	python3 scripts/backup_plan.py check
	python3 -m py_compile iac/ansible/inventory/homelab.py
	python3 scripts/check-ansible-inventory.py

ansible-ping:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/ping.yml

ansible-health:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/health.yml

ansible-deps:
	cd iac/ansible && python3 -m venv .venv
	cd iac/ansible && .venv/bin/python -m pip install -r requirements.txt
	cd iac/ansible && .venv/bin/ansible-galaxy collection install -r requirements.yml -p collections

ansible-proxmox-update-check:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/update-proxmox.yml --check

ansible-proxmox-update:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/update-proxmox.yml

backup-check:
	python3 scripts/check-backup-freshness.py

ansible-proxmox-vzdump-check:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/proxmox-vzdump.yml --check --diff

ansible-proxmox-vzdump:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/proxmox-vzdump.yml --diff

ansible-rsyslog-check:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/rsyslog-receiver.yml --check --diff

ansible-rsyslog:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/rsyslog-receiver.yml --diff

ansible-rsyslog-forwarder-check:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/rsyslog-forwarder.yml --check --diff -K

ansible-rsyslog-forwarder:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/rsyslog-forwarder.yml --diff -K

ansible-proxmox-nodes-update-check:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/update-proxmox-nodes.yml --check

ansible-proxmox-nodes-update:
	cd iac/ansible && .venv/bin/ansible-playbook playbooks/update-proxmox-nodes.yml
