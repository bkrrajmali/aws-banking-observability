.PHONY: prereqs infra image k8s deploy validate apps drill1 drill2 drill3 drill4 chaos local-test lint teardown
prereqs:   ; scripts/00-check-prereqs.sh
infra:     ; scripts/01-deploy-infra.sh
image:     ; scripts/02-build-and-push.sh
k8s:       ; scripts/03-deploy-k8s.sh
deploy: infra image k8s
validate:  ; scripts/04-validate.sh
apps:      ; scripts/05-open-apps.sh
drill1:    ; scripts/drills/drill-1-inventory-down.sh $(STEP)
drill2:    ; scripts/drills/drill-2-inventory-latency.sh $(STEP)
drill3:    ; scripts/drills/drill-3-ec2-postgres-stop.sh $(STEP)
drill4:    ; scripts/drills/drill-4-atm-cash-out.sh $(STEP)
chaos:     ; scripts/chaos.sh $(CMD)
local-test: ; scripts/local/local-e2e-test.sh
lint:
	terraform -chdir=terraform fmt -check -recursive
	terraform -chdir=terraform init -backend=false -input=false >/dev/null && terraform -chdir=terraform validate
	shellcheck -S warning -x scripts/*.sh scripts/drills/*.sh apps/monolith/branch-healthcheck.sh
	python3 -m py_compile apps/microservices/bankapp/*.py apps/microservices/jobs/*.py apps/monolith/branch_monolith.py apps/monolith/chaos_ec2.py
teardown:  ; scripts/99-teardown.sh
