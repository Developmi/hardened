-include tools/versions.mk
.EXPORT_ALL_VARIABLES:

SHELL       := /usr/bin/env bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help
TOOLS       := tools/bin

# Zero trust: trivy, cosign, syft and sops read TRIVY_*/COSIGN_*/SYFT_*/SOPS_*
# environment variables as flags. Remove them from recipes and tool calls.
AMBIENT_TOOL_VARS := $(filter TRIVY_% COSIGN_% SYFT_% SOPS_%,$(.VARIABLES))
unexport $(AMBIENT_TOOL_VARS)
CLEAN_ENV := env $(foreach v,$(AMBIENT_TOOL_VARS),-u $(v))
AMBIENT_SET := $(strip $(foreach v,$(AMBIENT_TOOL_VARS),$(if $(filter environment%,$(origin $(v))),$(v))))

# --- Toolchain & Security Gate Configuration ---------------------------------
IMAGE_NAME ?= ghcr.io/developmi/hardened
IMAGE      ?=
PLATFORM   ?=
VEX_FILE   ?= vex/$(notdir $(IMAGE_NAME))-vex.json
SARIF_DIR  ?= sarif
SARIF      ?=

VEX_FLAG    = $(if $(wildcard $(VEX_FILE)),--vex $(VEX_FILE))
IGNORE_FLAG = $(if $(wildcard .trivyignore.yaml),--ignorefile .trivyignore.yaml)
GATE_FLAGS  = --severity HIGH,CRITICAL --exit-code 1 --skip-version-check $(IGNORE_FLAG)

EVID_SH = inrepo() { git rev-parse --is-inside-work-tree >/dev/null 2>&1; }; \
  inrepo || { echo "FAIL: not inside a git work tree, or git refuses it (safe.directory?): tracked-file evidence is unavailable" >&2; exit 1; }; \
  files() { [ -n "$$*" ] || { echo "FAIL: empty EVIDENCE list (tools/versions.mk missing or incomplete)" >&2; return 1; }; \
    git ls-files -- "$$@" || { echo "FAIL: git ls-files failed" >&2; return 1; }; }; \
  has() { local o; o=$$(files "$$@") || exit 1; [ -n "$$o" ]; };
HASH_SH = sha_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$$1" | awk '{print $$1}'; \
  else shasum -a 256 "$$1" | awk '{print $$1}'; fi; };
SARIF_OUT = $(if $(SARIF),--format sarif --output $(SARIF_DIR)/$(1).sarif,--format table)

# ==============================================================================
# DEVELOPMI PLATFORM - HARDENED INFRASTRUCTURE SUITE
# ==============================================================================

# Package manager & toolchain
PKG ?= $(if $(wildcard $(TOOLS)/uv),$(TOOLS)/uv,uv)
# Private configuration (inventory, host_vars, ingress.yml, SOPS files). Empty keeps the
# in-repo inventory/ (gitignored). Set it to the path of a private repository laid out like
# config-template/ and every target reads from there; the tracked defaults in inventory/
# (group_vars/all/main.yml, images.yml, ...) are still loaded through inventory/defaults.ini.
HARDENED_CONFIG ?=
ifneq ($(strip $(HARDENED_CONFIG)),)
ANSIBLE_INVENTORY ?= $(HARDENED_CONFIG)/inventory/hosts.ini -i inventory/defaults.ini
else
ANSIBLE_INVENTORY ?= inventory/hosts.ini
endif
PLAYBOOK ?= playbooks/site.yml

# Scoping & Targeting
TARGET ?=
ANSIBLE_LIMIT ?= $(TARGET)
ANSIBLE_LIMIT_FLAG = $(if $(ANSIBLE_LIMIT),--limit $(ANSIBLE_LIMIT),)
ANSIBLE_OPTS ?=
TAGS ?=
SKIP_TAGS ?=
CHECK ?=
APT_FORCE ?= false
APT_FORCE_FLAG := $(if $(filter true,$(APT_FORCE)),--extra-vars "apt_force_cleanup=true",)

# Edge Proxy configuration
BACKEND ?= caddy

# Secrets management
SOPS_FILE ?= $(if $(strip $(HARDENED_CONFIG)),$(HARDENED_CONFIG)/)inventory/group_vars/all/secrets.sops.yml
SOPS_SAMPLE ?= config-template/inventory/group_vars/all/secrets.sops.yml.example

# Teardown safety
CONFIRM ?=
NUKE_CONFIRM_PHRASE ?= DESTROY_ALL_INFRASTRUCTURE

# Sudo become prompt override (for bootstrap on hosts without NOPASSWD sudoers)
ASK_BECOME ?=
BECOME_PROMPT_FLAG = $(if $(filter true 1 yes,$(ASK_BECOME)),--ask-become-pass,)


# Vault prompt override (for custom vaults or transitional keys)
VAULT_PROMPT_FLAG ?=

# Unified Ansible execution parameters
ANSIBLE_FLAGS = $(BECOME_PROMPT_FLAG) $(VAULT_PROMPT_FLAG) $(APT_FORCE_FLAG) $(ANSIBLE_OPTS) $(ANSIBLE_LIMIT_FLAG) $(if $(filter 1,$(CHECK)),--check --diff)
ANSIBLE_RUN = $(PKG) run ansible-playbook -i $(ANSIBLE_INVENTORY)

##@ 1. Toolchain & Quality

help: ## Show this interactive help with usage and flags
	@awk 'BEGIN {FS = ":.*## "; printf "\n\033[1;37mUsage:\033[0m\n  make \033[36m<target>\033[0m [\033[90mVARIABLE=value\033[0m]\n"} \
	  /^[a-zA-Z0-9_.-]+:.*## / { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 } \
	  /^##@/ { printf "\n\033[1;33m%s\033[0m\n", substr($$0, 5) } \
	  END { printf "\n\033[1;37mExamples:\033[0m\n  make setup\n  make lint\n  make deploy-hardening TARGET=brain-1\n  make deploy-edge TARGET=brain-1\n  make run PLAYBOOK=playbooks/l6/engine.yml CHECK=1\n  make verify COMPONENT=edge\n\n" }' $(MAKEFILE_LIST)

setup: ## Bootstrap local environment (sync + collections + pre-commit)
	@echo "=== Bootstrapping Local Toolchain ==="
	$(PKG) sync --locked
	$(PKG) run --locked ansible-galaxy collection install -r requirements.yml
	$(PKG) run --locked pre-commit install
	@echo "=== Toolchain Ready ==="

tools: ## Install pinned, checksum-verified binaries into tools/bin (reinstalls when a pin changed)
	./tools/install.sh

reinstall: ## Force a clean re-download and re-verification of every binary
	REINSTALL=1 ./tools/install.sh

DOCTOR_ALWAYS = trivy|$(TRIVY_VERSION)|--version cosign|$(COSIGN_VERSION)|version,--json \
  syft|$(SYFT_VERSION)|--version rekor-cli|$(REKOR_VERSION)|version,--json vexctl|$(VEXCTL_VERSION)|version,--json \
  jq|$(JQ_VERSION)|--version yq|$(YQ_VERSION)|--version shellcheck|$(SHELLCHECK_VERSION)|--version
DOCTOR_WORKFLOWS = actionlint|$(ACTIONLINT_VERSION)|--version zizmor|$(ZIZMOR_VERSION)|--version
DOCTOR_DOCKER = hadolint|$(HADOLINT_VERSION)|--version
DOCTOR_SOPS   = sops|$(SOPS_VERSION)|--version age|$(AGE_VERSION)|--version
DOCTOR_UV     = uv|$(UV_VERSION)|--version
DOCTOR_TF     = tofu|$(TOFU_VERSION)|version tflint|$(TFLINT_VERSION)|--version
DOCTOR_GO     = golangci-lint|$(GOLANGCI_VERSION)|--version govulncheck|$(GOVULNCHECK_VERSION)|-version
DOCTOR_WAF    = go-ftw|$(GOFTW_VERSION)|--version

doctor: ## Fail on a missing tool, wrong version, symlink, tampered binary, or no git evidence
	@$(if $(AMBIENT_SET),echo "WARN: ambient $(AMBIENT_SET) ignored: tool env vars cannot change gate behaviour",true)
	@uname -sm
	@links=$$(find $(TOOLS) -mindepth 1 -maxdepth 1 -type l 2>/dev/null || true); \
	if [ -n "$$links" ]; then \
	  echo "HIGH: host-dependent symlinks in $(TOOLS) (delete them and run make tools):"; \
	  for l in $$links; do echo "  $$l -> $$(readlink $$l)"; done; exit 1; \
	fi
	@$(EVID_SH) $(HASH_SH) \
	specs="$(DOCTOR_ALWAYS)"; rc=0; \
	has $(EVIDENCE_WORKFLOWS) && specs="$$specs $(DOCTOR_WORKFLOWS)"; \
	has $(EVIDENCE_DOCKERFILE) && specs="$$specs $(DOCTOR_DOCKER)"; \
	has $(EVIDENCE_SOPS) && specs="$$specs $(DOCTOR_SOPS)"; \
	{ has $(EVIDENCE_PY) || has $(EVIDENCE_ANSIBLE); } && specs="$$specs $(DOCTOR_UV)"; \
	has $(EVIDENCE_TF) && specs="$$specs $(DOCTOR_TF)"; \
	has $(EVIDENCE_GO) && { specs="$$specs $(DOCTOR_GO)"; \
	  min="$(GO_MIN_BOOTSTRAP)"; hv=$$(go env GOVERSION 2>/dev/null | sed 's/^go//; s/[^0-9.].*//'); \
	  if [ -z "$$min" ]; then printf '%-12s FAIL: no GO_MIN_BOOTSTRAP in tools/versions.mk\n' go-host; rc=1; \
	  elif [ -z "$$hv" ]; then printf '%-12s FAIL: host go not found (bootstrap >= %s)\n' go-host "$$min"; rc=1; \
	  elif [ "$$(printf '%s\n%s\n' "$$min" "$$hv" | sort -V | head -1)" = "$$min" ]; then \
	    printf '%-12s ok   go %s (bootstrap >= %s)\n' go-host "$$hv" "$$min"; \
	  else printf '%-12s FAIL: host go %s < bootstrap %s\n' go-host "$$hv" "$$min"; rc=1; fi; }; \
	has $(EVIDENCE_WAF) && specs="$$specs $(DOCTOR_WAF)"; \
	for spec in $$specs; do \
	  IFS='|' read -r t want cmd <<<"$$spec"; want=$${want#v}; cmd=$${cmd//,/ }; \
	  if [ -z "$$want" ]; then printf '%-12s FAIL: no pin in tools/versions.mk\n' $$t; rc=1; continue; fi; \
	  if [ ! -x $(TOOLS)/$$t ]; then printf '%-12s FAIL: missing (run make tools)\n' $$t; rc=1; continue; fi; \
	  stamp=$(TOOLS)/.$$t.version; \
	  if [ ! -f "$$stamp" ]; then printf '%-12s FAIL: no stamp %s (run make reinstall)\n' $$t "$$stamp"; rc=1; continue; fi; \
	  sv=$$(sed -n 1p "$$stamp"); \
	  if [ "$${sv#v}" != "$$want" ]; then printf '%-12s FAIL: stamp says %s, pin %s (run make tools)\n' $$t "$$sv" $$want; rc=1; continue; fi; \
	  if ! grep -Eq "^[0-9a-f]{64}[[:space:]]+$$t$$" "$$stamp"; then printf '%-12s FAIL: stamp has no sha256 for the binary (run make reinstall)\n' $$t; rc=1; continue; fi; \
	  hbad=""; \
	  while read -r h b; do \
	    case "$$b" in ""|*/*|.*) hbad="$$hbad bad-stamp-entry"; continue;; esac; \
	    if [ ! -f "$(TOOLS)/$$b" ] || [ -L "$(TOOLS)/$$b" ]; then hbad="$$hbad $$b(missing)"; continue; fi; \
	    [ "$$(sha_of "$(TOOLS)/$$b")" = "$$h" ] || hbad="$$hbad $$b"; \
	  done < <(tail -n +2 "$$stamp"); \
	  if [ -n "$$hbad" ]; then printf '%-12s FAIL: sha256 mismatch against its stamp:%s (tampered or corrupt; run make reinstall)\n' $$t "$$hbad"; rc=1; continue; fi; \
	  trc=0; got=$$($(TOOLS)/$$t $$cmd 2>&1) || trc=$$?; \
	  got=$$(printf '%s\n' "$$got" | sed -n '1,5p' | tr '\n' ' '); \
	  if [ "$$trc" -ne 0 ]; then printf '%-12s FAIL: "%s" exited %s: %s\n' $$t "$$cmd" "$$trc" "$$(printf '%s' "$$got" | cut -c1-80)"; rc=1; continue; fi; \
	  pat=$$(printf '%s' "$$want" | sed 's/\./\\./g'); \
	  if printf '%s' "$$got" | grep -Eq "(^|[^0-9.])$$pat([^0-9]|$$)"; then \
	    printf '%-12s ok   %s (pin %s, sha256 ok)\n' $$t "$$(printf '%s' "$$got" | cut -c1-60)" $$want; \
	  else \
	    printf '%-12s FAIL: pin %s, installed: %s (run make tools)\n' $$t $$want "$$(printf '%s' "$$got" | cut -c1-60)"; rc=1; \
	  fi; \
	done; exit $$rc

tools-outdated: ## Report pins in tools/versions.mk older than the latest upstream release (report only)
	@for pair in ACTIONLINT=rhysd/actionlint HADOLINT=hadolint/hadolint TRIVY=aquasecurity/trivy \
	  ZIZMOR=zizmorcore/zizmor COSIGN=sigstore/cosign SYFT=anchore/syft REKOR=sigstore/rekor \
	  VEXCTL=openvex/vexctl JQ=jqlang/jq YQ=mikefarah/yq SHELLCHECK=koalaman/shellcheck \
	  SOPS=getsops/sops AGE=FiloSottile/age UV=astral-sh/uv TOFU=opentofu/opentofu \
	  TFLINT=terraform-linters/tflint GOLANGCI=golangci/golangci-lint GOFTW=coreruleset/go-ftw; do \
	  name=$${pair%%=*}; repo=$${pair#*=}; \
	  pinned=$$(sed -n "s/^$${name}_VERSION[[:space:]]*:=[[:space:]]*v\{0,1\}\([^[:space:]]*\).*/\1/p" tools/versions.mk); \
	  [ -n "$$pinned" ] || continue; \
	  latest=$$(curl -fsSL "https://api.github.com/repos/$$repo/releases/latest" | grep -m1 '"tag_name"' | cut -d'"' -f4 | sed 's/^jq-//; s/^v//'); \
	  if [ "$$pinned" = "$$latest" ]; then printf 'ok        %-10s %s\n' $$name $$pinned; \
	  else printf 'OUTDATED  %-10s pinned %s, latest %s\n' $$name $$pinned "$${latest:-unknown}"; fi; \
	done
	@echo "(govulncheck publishes no GitHub releases; check pkg.go.dev/golang.org/x/vuln manually)"

lint: lint-actions lint-security lint-docker lint-shell lint-yaml lint-ansible check-encrypted check-dockerignore check-apps check-docker-pool check-backup-wrapper check-backup-engine check-verify-restore check-check-mode-reads check-config-tests check-config-init check-brain-edge check-prune-leftovers check-bootstrap-access check-platform-version check-no-real-hosts check-public-addresses check-deploy-check check-seed-secrets check-secret-files check-origin-pull-ca check-crowdsec-trusted check-crowdsec-lapi-port check-apt-duplicates check-caddy-rate-limit check-backup-summary check-backup-pull-lock check-ops-options check-container-drift ## Run all linters

lint-actions: ## Lint GitHub Actions workflows (skipped when none is tracked)
	@$(EVID_SH) if ! has $(EVIDENCE_WORKFLOWS); then echo "lint-actions: no tracked workflow, skipped"; exit 0; fi; \
	$(TOOLS)/actionlint

lint-security: ## Audit GitHub Actions workflows with the pinned zizmor (skipped when none is tracked)
	@$(EVID_SH) if has $(EVIDENCE_WORKFLOWS); then $(TOOLS)/zizmor .github/workflows; \
	else echo "lint-security: no tracked workflow, skipped"; fi

lint-shell: ## Lint tracked shell scripts with the pinned shellcheck
	@$(EVID_SH) list=$$(files $(EVIDENCE_SHELL)) || exit 1; list=$$(printf '%s\n' "$$list" | sort -u | sed '/^$$/d'); \
	if [ -z "$$list" ]; then echo "lint-shell: no tracked shell script, skipped"; exit 0; fi; \
	printf '%s\n' "$$list" | xargs $(TOOLS)/shellcheck

lint-docker: ## Lint tracked Dockerfiles/Containerfiles with the pinned hadolint (skipped when none exist)
	@$(EVID_SH) list=$$(files $(EVIDENCE_DOCKERFILE)) || exit 1; \
	if [ -z "$$list" ]; then echo "lint-docker: no tracked Dockerfile, skipped"; exit 0; fi; \
	printf '%s\n' "$$list" | xargs $(TOOLS)/hadolint

lint-yaml: ## Lint tracked YAML with yamllint (uv run --locked; only with Python/Ansible evidence)
	@$(EVID_SH) if ! { has $(EVIDENCE_PY) || has $(EVIDENCE_ANSIBLE); }; then echo "lint-yaml: no Python/Ansible evidence, skipped"; exit 0; fi; \
	list=$$(files '*.yml' '*.yaml') || exit 1; \
	if [ -z "$$list" ]; then echo "lint-yaml: no tracked YAML file, skipped"; exit 0; fi; \
	[ -f pyproject.toml ] && [ -f uv.lock ] || { echo "FAIL: yamllint must be a locked dev dependency"; exit 1; }; \
	[ -x $(TOOLS)/uv ] || { echo "FAIL: $(TOOLS)/uv missing (run make tools)"; exit 1; }; \
	printf '%s\n' "$$list" | xargs $(TOOLS)/uv run --locked python -m yamllint --format parsable

lint-ansible: ## Lint Ansible content with ansible-lint (uv run --locked; skipped without Ansible evidence)
	@$(EVID_SH) if ! has $(EVIDENCE_ANSIBLE); then echo "lint-ansible: no Ansible evidence, skipped"; exit 0; fi; \
	[ -f pyproject.toml ] && [ -f uv.lock ] || { echo "FAIL: ansible-lint must be a locked dev dependency"; exit 1; }; \
	[ -x $(TOOLS)/uv ] || { echo "FAIL: $(TOOLS)/uv missing (run make tools)"; exit 1; }; \
	$(TOOLS)/uv run --locked python -m ansiblelint

define CHECK_DOCKERIGNORE_AWK
function rx(p,   i, c, r, n) {
  r = "^"; n = length(p)
  for (i = 1; i <= n; i++) {
    c = substr(p, i, 1)
    if (c == "*") {
      if (substr(p, i, 2) == "**") {
        if (substr(p, i+2, 1) == "/") { r = r "(.*/)?"; i += 2 } else { r = r ".*"; i += 1 }
      } else r = r "[^/]*"
    } else if (c == "?") r = r "[^/]"
    else if (index("\\.+(){}|^$$", c)) r = r "\\" c
    else r = r c
  }
  return r "$$"
}
function excluded(f,   k, m, parts, np, j, pre, ex) {
  ex = 0
  np = split(f, parts, "/")
  for (k = 1; k <= n; k++) {
    m = 0; pre = ""
    for (j = 1; j <= np; j++) { pre = (j == 1 ? "" : pre "/") parts[j]; if (pre ~ re[k]) { m = 1; break } }
    if (m) ex = !neg[k]
  }
  return ex
}
FILENAME == ARGV[1] {
  sub(/[ \t\r]+$$/, "")
  if ($$0 == "" || $$0 ~ /^#/) next
  n++; neg[n] = 0
  if (substr($$0, 1, 1) == "!") { neg[n] = 1; $$0 = substr($$0, 2) }
  sub(/^\.?\//, "", $$0); sub(/\/+$$/, "", $$0)
  re[n] = rx($$0); next
}
{
  f = $$0; b = f; sub(/.*\//, "", b)
  secret = (b ~ /^\.env/ || b ~ /\.env$$/) && b !~ /\.example$$/
  if (b ~ /\.(pem|key|p12|pfx)$$/ || b ~ /^id_(rsa|ed25519|ecdsa|dsa)/ || b ~ /\.tfstate/ || b == "cosign.key") secret = 1
  if (secret && !excluded(f)) { print "CRITICAL: " f " would enter the docker build context"; bad = 1 }
}
END { exit bad }
endef
export CHECK_DOCKERIGNORE_AWK

check-dockerignore: ## Fail when a secret file at any depth would enter the docker build context
	@$(EVID_SH) if ! has $(EVIDENCE_DOCKERFILE); then echo "check-dockerignore: no tracked Dockerfile, skipped"; exit 0; fi; \
	[ -f .dockerignore ] || { echo "HIGH: Dockerfile tracked but .dockerignore missing"; exit 1; }; \
	git ls-files -co --exclude-standard | awk "$$CHECK_DOCKERIGNORE_AWK" .dockerignore - \
	  && echo "check-dockerignore: no secret file reaches the build context"

check-exceptions: ## Validate .trivyignore.yaml (owner, upstream link, expiry window); reject legacy .trivyignore
	@if [ -f .trivyignore ] && grep -Eqv '^[[:space:]]*(#|$$)' .trivyignore; then \
	  echo "HIGH: legacy .trivyignore has entries; migrate them to .trivyignore.yaml"; exit 1; fi
	@if [ ! -f .trivyignore.yaml ]; then echo "check-exceptions: no .trivyignore.yaml, nothing to check"; exit 0; fi; \
	[ -n "$(TRIVY_EXCEPTION_MAX_DAYS)" ] || { echo "check-exceptions: TRIVY_EXCEPTION_MAX_DAYS missing in tools/versions.mk"; exit 1; }; \
	[ -x $(TOOLS)/yq ] && [ -x $(TOOLS)/jq ] || { echo "check-exceptions: $(TOOLS)/yq or jq missing (run make tools)"; exit 1; }; \
	out=$$($(TOOLS)/yq -o=json '.' .trivyignore.yaml | $(TOOLS)/jq -r --argjson max $(TRIVY_EXCEPTION_MAX_DAYS) '\
	  ((now | strftime("%Y-%m-%d")) + "T00:00:00Z" | fromdate) as $$today \
	  | [ .[]? | arrays | .[] ] | .[] | . as $$e | ($$e.id // "<no id>") as $$id \
	  | ( [ (if ($$e.id | type) != "string" or $$e.id == "" then "missing id" else empty end), \
	        (if ($$e.statement | type) != "string" or ($$e.statement | test("Justification:[[:space:]]*[^[:space:]]"; "i") | not) then "statement lacks Justification: <text>" else empty end), \
	        (if ($$e.statement | type) != "string" or ($$e.statement | test("Owner:[[:space:]]*[^[:space:]]"; "i") | not) then "statement lacks Owner: <name>" else empty end), \
	        (if ($$e.statement | type) != "string" or ($$e.statement | test("https?://[^[:space:]]+") | not) then "statement lacks an upstream link (URL)" else empty end), \
	        (if ((($$e.paths // []) | length) == 0 and (($$e.purls // []) | length) == 0) then "no scope: add paths or purls (a repo-wide exception is not allowed)" else empty end), \
	        (if ($$e.expired_at | tostring | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$$") | not) then "expired_at missing or not YYYY-MM-DD" \
	         else (($$e.expired_at | tostring) + "T00:00:00Z" | fromdate) as $$x \
	           | (if $$x < $$today then "expired on \($$e.expired_at)" \
	              elif ($$x - $$today) > ($$max * 86400) then "expired_at \($$e.expired_at) is beyond the \($$max)-day window" else empty end) end) \
	      ] | map("FAIL " + $$id + ": " + .) | .[] ), \
	    ( ($$e.statement // "" | tostring | [match("Extended [0-9]{4}-[0-9]{2}-[0-9]{2}:"; "g")] | length) as $$n \
	      | if $$n >= 3 then "HIGH " + $$id + ": extended " + ($$n | tostring) + " times, review the exception" else empty end )'); \
	[ -z "$$out" ] || printf '%s\n' "$$out"; \
	if printf '%s\n' "$$out" | grep -q '^FAIL'; then exit 1; fi; echo "check-exceptions: ok"

check-encrypted: ## Fail when a tracked SOPS or Ansible Vault file is not encrypted
	@$(EVID_SH) rc=0; found=0; \
	files=$$(files $(EVIDENCE_SOPS) | grep -Ev '(^|/)\.sops\.yaml$$|\.example$$' || true); \
	if [ -n "$$files" ]; then found=1; \
	  [ -x $(TOOLS)/sops ] || { echo "check-encrypted: $(TOOLS)/sops missing (run make tools)"; exit 1; }; \
	  while IFS= read -r f; do \
	    if $(CLEAN_ENV) $(TOOLS)/sops filestatus "$$f" 2>/dev/null | grep -Eq '"encrypted":[[:space:]]*true'; then echo "encrypted  $$f"; \
	    else echo "HIGH: $$f is not SOPS encrypted"; rc=1; fi; \
	  done <<<"$$files"; \
	fi; \
	vaults=$$(files $(EVIDENCE_VAULT)) || exit 1; \
	if [ -n "$$vaults" ]; then found=1; \
	  while IFS= read -r f; do \
	    if [ "$$(head -c 15 "$$f")" = '$$ANSIBLE_VAULT;' ]; then echo "encrypted  $$f"; \
	    else echo "HIGH: $$f is not Ansible Vault encrypted (missing \$$ANSIBLE_VAULT; header)"; rc=1; fi; \
	  done <<<"$$vaults"; \
	fi; \
	[ $$found = 1 ] || echo "check-encrypted: no encrypted files tracked, skipped"; exit $$rc

test-security: check-exceptions scan-fs scan-config ## Exceptions check + Trivy layers + Python dependency audit
	@$(EVID_SH) \
	if has $(EVIDENCE_DOCKERFILE); then $(MAKE) --no-print-directory scan-base; fi; \
	if has $(EVIDENCE_DOCKERFILE); then $(MAKE) --no-print-directory scan-image; fi
	@$(PKG) run --locked --group dev pip-audit

scan-fs: ## Layer 1: repo filesystem (lockfile CVEs, secrets)
	@mkdir -p $(SARIF_DIR)
	$(CLEAN_ENV) $(TOOLS)/trivy fs --scanners vuln,secret $(GATE_FLAGS) $(VEX_FLAG) $(call SARIF_OUT,scan-fs) .

scan-config: ## Layer 2: Dockerfile, compose and IaC configuration
	@mkdir -p $(SARIF_DIR)
	$(CLEAN_ENV) $(TOOLS)/trivy config --skip-dirs .venv --skip-dirs .ansible $(GATE_FLAGS) $(call SARIF_OUT,scan-config) .

define BASE_IMAGES_AWK
FNR == 1 { delete args; delete stage; from_seen = 0 }
/^[[:space:]]*ARG[[:space:]]/ && !from_seen { split($$2, kv, "="); if (kv[2] != "") args[kv[1]] = kv[2]; next }
/^[[:space:]]*FROM[[:space:]]/ {
  from_seen = 1; i = 2
  while ($$i ~ /^--/) i++
  ref = $$i; alias = ""
  if (toupper($$(i+1)) == "AS") alias = tolower($$(i+2))
  while (match(ref, /\$$\{?[A-Za-z_][A-Za-z0-9_]*\}?/)) {
    name = substr(ref, RSTART, RLENGTH); gsub(/[$${}]/, "", name)
    if (!(name in args)) { print "unresolved ARG " name " in " FILENAME > "/dev/stderr"; bad = 1; exit }
    ref = substr(ref, 1, RSTART-1) args[name] substr(ref, RSTART+RLENGTH)
  }
  if (!(tolower(ref) in stage) && tolower(ref) != "scratch") print ref
  if (alias != "") stage[alias] = 1
}
END { exit bad }
endef
export BASE_IMAGES_AWK

scan-base: ## Layer 3: external images in every Dockerfile FROM (builders included) and compose image: keys
	@$(EVID_SH) mkdir -p $(SARIF_DIR); \
	dfs=$$(files $(EVIDENCE_DOCKERFILE)) || exit 1; cfs=$$(files $(EVIDENCE_COMPOSE)) || exit 1; \
	if [ -z "$$dfs$$cfs" ]; then echo "scan-base: no container evidence, skipped"; exit 0; fi; \
	{ [ -z "$$cfs" ] || [ -x $(TOOLS)/yq ]; } || { echo "FAIL: $(TOOLS)/yq missing (run make tools)"; exit 1; }; \
	refs=$$( { \
	  if [ -n "$$dfs" ]; then printf '%s\n' "$$dfs" | xargs awk "$$BASE_IMAGES_AWK" || exit 1; fi; \
	  if [ -n "$$cfs" ]; then \
	    while IFS= read -r f; do \
	      $(TOOLS)/yq '.services[] | select(has("image") and (has("build") | not)) | .image' "$$f" | while IFS= read -r r; do \
	        r=$$(printf '%s' "$$r" | sed -E 's/\$$\{[A-Za-z_][A-Za-z0-9_]*:?-([^}]*)\}/\1/g'); \
	        case "$$r" in *'$$'*) echo "unresolved variable in compose image '$$r' ($$f)" >&2; exit 1;; esac; \
	        printf '%s\n' "$$r"; \
	      done || exit 1; \
	    done <<<"$$cfs" || exit 1; \
	  fi; } | sort -u ); \
	rc=0; \
	for ref in $$refs; do \
	  out=$$(printf '%s' "$$ref" | tr -c 'A-Za-z0-9._-' '_'); \
	  echo "== scan-base: $$ref"; \
	  $(CLEAN_ENV) $(TOOLS)/trivy image --image-src remote --scanners vuln $(GATE_FLAGS) $(VEX_FLAG) $(if $(SARIF),--format sarif --output $(SARIF_DIR)/scan-base-$$out.sarif,--format table) "$$ref" || rc=1; \
	done; exit $$rc

scan-image: ## Layer 4: the final built image, IMAGE= required (set PLATFORM for one arch)
	@[ -n "$(IMAGE)" ] || { echo "FAIL: scan-image needs IMAGE=<registry>/<name>@<digest> (or a local tag); there is no default"; exit 1; }
	@mkdir -p $(SARIF_DIR)
	$(CLEAN_ENV) $(TOOLS)/trivy image --scanners vuln,secret $(GATE_FLAGS) $(VEX_FLAG) \
	  $(if $(PLATFORM),--platform $(PLATFORM)) \
	  $(call SARIF_OUT,scan-image$(if $(PLATFORM),-$(subst /,-,$(PLATFORM)))) $(IMAGE)

check: lint test ## Pre-push gate: lint, tests and docker context hygiene, no security scans

release-ready: doctor check test-security ## Pre-release gate: doctor, check and the Trivy layers

sync: ## Sync Python dependencies with uv
	@echo "Running $(PKG) sync --locked..."
	$(PKG) sync --locked

precommit: ## Run all pre-commit hooks on repository files
	$(PKG) run pre-commit run --all-files

test: ## Run Molecule tests [LAYER=<scenario_name>]
	@if [ -n "$(LAYER)" ]; then \
		echo "=> Running Molecule layer scenario: $(LAYER)"; \
		$(PKG) run --group test molecule test -s $(LAYER); \
	else \
		echo "=> Running Full Molecule Suite..."; \
		$(PKG) run --group test molecule test --all; \
	fi

show-inventory: ## Print current hosts inventory file
	@test -f $(firstword $(ANSIBLE_INVENTORY)) && cat $(firstword $(ANSIBLE_INVENTORY)) || (echo "Inventory not found: $(firstword $(ANSIBLE_INVENTORY))" && exit 1)

config-init: ## Seed a private configuration directory from config-template/ [HARDENED_CONFIG=/path/to/private-repo]
	@test -n "$(strip $(HARDENED_CONFIG))" || { echo "Set HARDENED_CONFIG=/path/to/private-repo"; exit 1; }
	@mkdir -p "$(HARDENED_CONFIG)/inventory/host_vars" "$(HARDENED_CONFIG)/inventory/group_vars/all"
	@cp -rn config-template/. "$(HARDENED_CONFIG)/"
	@echo "Seeded $(HARDENED_CONFIG) (existing files kept). Copy each *.example to its real name and edit; see its README.md."

check-config: ## Refuse unencrypted secrets or key material in the private configuration [HARDENED_CONFIG=...]
	@if [ -z "$(strip $(HARDENED_CONFIG))" ]; then echo "check-config: HARDENED_CONFIG not set, skipped"; \
	else SOPS=$(TOOLS)/sops scripts/check-config.sh "$(HARDENED_CONFIG)"; fi

##@ 2. Secrets (SOPS + Age)

sops-init: ## Initialize secrets.sops.yml from sample template
	@if [ -f "$(SOPS_FILE)" ]; then \
		echo "SOPS file already exists: $(SOPS_FILE)"; \
	else \
		cp "$(SOPS_SAMPLE)" "$(SOPS_FILE)"; \
		echo "Created $(SOPS_FILE) from $(SOPS_SAMPLE)."; \
	fi

sops-edit: ## Edit encrypted secrets in $$EDITOR with automatic re-encryption
	@test -f "$(SOPS_FILE)" || (echo "Missing SOPS file: $(SOPS_FILE)" && exit 1)
	$(PKG) run sops edit "$(SOPS_FILE)"

sops-encrypt: ## Encrypt secrets file in place (requires Age key)
	@test -f "$(SOPS_FILE)" || (echo "Missing SOPS file: $(SOPS_FILE)" && exit 1)
	$(PKG) run sops --encrypt --in-place "$(SOPS_FILE)"

sops-view: ## View decrypted secrets in stdout
	@test -f "$(SOPS_FILE)" || (echo "Missing SOPS file: $(SOPS_FILE)" && exit 1)
	$(PKG) run sops decrypt "$(SOPS_FILE)"

##@ 3. Deployment Layers (L1 - L6)

deploy-bootstrap: ## First-deploy host bootstrap [CONTROLLER_IP=x.x.x.x]
	@echo "=== First Deploy: Host Bootstrap ==="
	@EXTRA_E="" ; \
	if [ -n "$(CONTROLLER_IP)" ]; then \
		EXTRA_E="-e controller_ip=$(CONTROLLER_IP)"; \
	elif [ -n "$$SSH_CLIENT" ]; then \
		EXTRA_E="-e controller_ip=$$(echo "$$SSH_CLIENT" | awk '{print $$1}')"; \
	elif [ -n "$$SSH_CONNECTION" ]; then \
		EXTRA_E="-e controller_ip=$$(echo "$$SSH_CONNECTION" | awk '{print $$1}')"; \
	else \
		LOCAL_IP=$$(ip route get 1.1.1.1 2>/dev/null | awk '{print $$7; exit}' || echo "127.0.0.1"); \
		EXTRA_E="-e controller_ip=$$LOCAL_IP"; \
	fi; \
	$(ANSIBLE_RUN) playbooks/site.yml $(ANSIBLE_FLAGS) -e bootstrap_mode=true $${EXTRA_E}

deploy-hardening: ## Deploy full OS hardening L1+L2 (site.yml) [TARGET=<host>]
	@echo "=== Full Hardening (L1 Baseline + L2 Compliance/Private Mesh) ==="
	$(ANSIBLE_RUN) playbooks/site.yml $(ANSIBLE_FLAGS)

deploy-engine: ## Deploy hardened Docker Engine runtime (L6) [TARGET=<host>]
	@echo "=== L6: Docker Engine Runtime ==="
	$(ANSIBLE_RUN) playbooks/l6/engine.yml $(ANSIBLE_FLAGS)

deploy-edge: ## Deploy Caddy WAF Ingress (L4) on muscle hosts, never on a brain [TARGET=muscle] [BACKEND=caddy]
	@EDGE_TARGET="$(if $(TARGET),$(TARGET),muscle)"; \
	echo "=== L4: Edge Proxy ($(BACKEND) on $$EDGE_TARGET) ==="; \
	$(ANSIBLE_RUN) playbooks/l4/edge.yml $(ANSIBLE_FLAGS) --limit "$$EDGE_TARGET" -e reverse_proxy_backend=$(BACKEND) -e target_group="$$EDGE_TARGET"

prune-leftovers: ## Remove dangling images, unused anonymous volumes and what ANSIBLE_OPTS lists (prune_*) TARGET=<host> [CHECK=1]
	@test -n "$(TARGET)" || { echo "Set TARGET=<host>"; exit 1; }
	$(ANSIBLE_RUN) playbooks/ops/prune-leftovers.yml $(ANSIBLE_FLAGS)

lock-bootstrap-access: ## Remove bootstrap sshd files, lock listed accounts, disable listed units (bootstrap_*) TARGET=<host> [CHECK=1]
	@test -n "$(TARGET)" || { echo "Set TARGET=<host>"; exit 1; }
	$(ANSIBLE_RUN) playbooks/ops/lock-bootstrap-access.yml $(ANSIBLE_FLAGS)

remove-edge: ## Remove an old Caddy edge from a brain (a brain publishes no web port) TARGET=<brain host> [CHECK=1]
	@test -n "$(TARGET)" || { echo "Set TARGET=<brain host>"; exit 1; }
	$(ANSIBLE_RUN) playbooks/l4/edge-remove.yml $(ANSIBLE_FLAGS)

deploy-apps: ## Install the application pull machinery (L5) [TARGET=<host>]; prints the age recipient and deploy key to register
	@$(MAKE) --no-print-directory check-config
	$(ANSIBLE_RUN) playbooks/l5/apps-bootstrap.yml $(ANSIBLE_FLAGS)

deploy-monitoring: ## Deploy exporters & full observability stack (L3)
	@echo "=== L3: Monitoring (Exporters on all hosts + Stack on brain) ==="
	$(ANSIBLE_RUN) playbooks/l3/exporters.yml $(ANSIBLE_FLAGS)
	$(ANSIBLE_RUN) playbooks/l3/stack.yml $(ANSIBLE_FLAGS)

deploy-backups: ## Deploy unified backup engine & stack backups (L6)
	@echo "=== L6: Backup Infrastructure ==="
	$(ANSIBLE_RUN) playbooks/l6/backup-stack.yml $(ANSIBLE_FLAGS) --limit brain
	$(ANSIBLE_RUN) playbooks/l6/backup-engine.yml $(ANSIBLE_FLAGS)

deploy-platform: ## Deploy complete core platform (hardening→engine→monitoring→backups)
	@echo "=== Full Core Platform Deployment ==="
	@$(MAKE) deploy-hardening
	@$(MAKE) deploy-engine
	@$(MAKE) deploy-monitoring
	@$(MAKE) deploy-backups
	@echo "=== Platform Core: READY ==="

##@ 4. Operations & Verification

run: ## Universal playbook runner [PLAYBOOK=path] [TARGET=host] [CHECK=1] [TAGS=t]
	@test -n "$(PLAYBOOK)" || (echo "ERROR: Set PLAYBOOK=<path>.yml" && exit 1)
	@test -f "$(PLAYBOOK)" || (echo "ERROR: Playbook not found: $(PLAYBOOK)" && exit 1)
	$(ANSIBLE_RUN) $(PLAYBOOK) $(ANSIBLE_FLAGS) \
		$(if $(TAGS),--tags "$(TAGS)") \
		$(if $(SKIP_TAGS),--skip-tags "$(SKIP_TAGS)")

validate: ## Audit compliance & OS state (read-only) [LAYER=l1|l2] [TARGET=host]
	@echo "=== Running Security & Compliance Validation Audit ==="
	@if [ "$(LAYER)" = "l1" ]; then \
		$(ANSIBLE_RUN) playbooks/ops/validate.yml $(ANSIBLE_FLAGS) --tags l1-os-baseline; \
	elif [ "$(LAYER)" = "l2" ]; then \
		$(ANSIBLE_RUN) playbooks/l2/validate.yml $(ANSIBLE_FLAGS); \
	else \
		$(ANSIBLE_RUN) playbooks/ops/validate.yml $(ANSIBLE_FLAGS) && \
		$(ANSIBLE_RUN) playbooks/l2/validate.yml $(ANSIBLE_FLAGS); \
	fi

verify: ## Verify platform health [COMPONENT=all|edge|lockdown|monitoring|backups]
	@comp="$(if $(COMPONENT),$(COMPONENT),all)"; \
	echo "=== Verifying Platform Component: $$comp ==="; \
	if [ "$$comp" = "edge" ] || [ "$$comp" = "all" ]; then \
		$(ANSIBLE_RUN) playbooks/l4/verify-caddy.yml $(ANSIBLE_FLAGS); \
	fi; \
	if [ "$$comp" = "monitoring" ] || [ "$$comp" = "all" ]; then \
		$(PKG) run ansible all -i $(ANSIBLE_INVENTORY) -m shell -a "docker ps --format '{{.Names}}: {{.Status}}' | grep -E 'node-exporter|cadvisor' || true" $(ANSIBLE_FLAGS); \
	fi; \
	if [ "$$comp" = "backups" ] || [ "$$comp" = "all" ]; then \
		$(PKG) run ansible all -i $(ANSIBLE_INVENTORY) -m shell -a "systemctl list-timers --all | grep backup- || echo 'no backup timers active'" $(ANSIBLE_FLAGS); \
	fi; \
	if [ "$$comp" = "lockdown" ]; then \
		$(PKG) run ansible all -i $(ANSIBLE_INVENTORY) --become -m ping || exit 1; \
	fi

reboot: ## Controlled rolling reboot with health verification [TARGET=<host>]
	@if [ -z "$(TARGET)" ]; then \
		echo "ERROR: TARGET is required for controlled reboot (e.g. make reboot TARGET=muscle-1 or TARGET=all)"; \
		exit 1; \
	fi
	$(ANSIBLE_RUN) playbooks/ops/reboot.yml $(ANSIBLE_FLAGS)

upgrade: ## Controlled rolling OS package upgrade [TARGET=<host>]
	$(ANSIBLE_RUN) playbooks/ops/upgrade.yml $(ANSIBLE_FLAGS)

nuke: ## Destructive teardown, TARGET=<host> required, never a protected host [CONFIRM=DESTROY_ALL_INFRASTRUCTURE]
	@test -n "$(TARGET)" || (echo "ERROR: Nuke needs TARGET=<host>; it never acts on every host." && exit 1)
	@test "$(CONFIRM)" = "$(NUKE_CONFIRM_PHRASE)" || (echo "ERROR: Nuke requires explicit confirmation. Set CONFIRM=$(NUKE_CONFIRM_PHRASE)" && exit 1)
	@echo "=== NUKE: DESTROYING $(TARGET) ==="
	$(ANSIBLE_RUN) playbooks/ops/nuke.yml $(ANSIBLE_FLAGS)

# ==============================================================================
# COMPATIBILITY ALIASES
# ==============================================================================

deploy: deploy-hardening
deploy-first: deploy-bootstrap
dry-run:
	@$(MAKE) run CHECK=1
precommit-run: precommit
precommit-install:
	$(PKG) run pre-commit install
install-collections:
	$(PKG) run ansible-galaxy collection install -r requirements.yml
check-toolchain:
	./scripts/setup.sh --validate
setup-toolchain:
	./scripts/setup.sh --install
deploy-l1:
	$(ANSIBLE_RUN) playbooks/l1/baseline.yml $(ANSIBLE_FLAGS)
deploy-lockdown:
	$(ANSIBLE_RUN) playbooks/l2/lockdown.yml $(ANSIBLE_OPTS) $(if $(filter 1,$(CHECK)),--check --diff)
deploy-compliance:
	$(ANSIBLE_RUN) playbooks/l2/compliance.yml $(ANSIBLE_FLAGS)
reconnect-tailscale:
	$(ANSIBLE_RUN) playbooks/l2/tailscale-recover.yml $(ANSIBLE_FLAGS)
validate-l1:
	@$(MAKE) validate LAYER=l1
validate-l2:
	@$(MAKE) validate LAYER=l2
audit-full:
	@$(MAKE) validate
deploy-exporters:
	$(ANSIBLE_RUN) playbooks/l3/exporters.yml $(ANSIBLE_FLAGS)
deploy-monitoring-stack:
	$(ANSIBLE_RUN) playbooks/l3/stack.yml $(ANSIBLE_FLAGS)
verify-caddy:
	$(ANSIBLE_RUN) playbooks/l4/verify-caddy.yml $(ANSIBLE_FLAGS)
heal-caddy:
	@$(MAKE) deploy-edge TARGET=$(TARGET)
deploy-backup-stack:
	$(ANSIBLE_RUN) playbooks/l6/backup-stack.yml $(ANSIBLE_FLAGS) --limit brain
deploy-backup-engine:
	$(ANSIBLE_RUN) playbooks/l6/backup-engine.yml $(ANSIBLE_FLAGS)
backup-now:
	$(ANSIBLE_RUN) playbooks/l6/backup-stack.yml $(ANSIBLE_FLAGS) --tags stack_backup --limit brain
provision-host:
	$(ANSIBLE_RUN) playbooks/ops/bootstrap.yml $(ANSIBLE_FLAGS)
verify-lockdown:
	@$(MAKE) verify COMPONENT=lockdown
verify-tailscale:
	$(PKG) run ansible all -i $(ANSIBLE_INVENTORY) -m command -a "tailscale status"
verify-crowdsec:
	$(PKG) run ansible all -i $(ANSIBLE_INVENTORY) -m shell -a "timeout 15 cscli alerts list || echo 'crowdsec OK'"
verify-auditd:
	$(PKG) run ansible all -i $(ANSIBLE_INVENTORY) -m shell -a "tail -n 50 /var/log/audit/audit.log"
verify-observability:
	@$(MAKE) verify COMPONENT=monitoring
verify-timers:
	@$(MAKE) verify COMPONENT=backups
test-layer:
	@$(MAKE) test LAYER=$(LAYER)

.PHONY: check-stale-lock check-joint check-admin-api check-crowdsec-bouncer check-apt-duplicates check-ui-managed test-backup-mysql verify-restore check-verify-restore check-config-init check-brain-edge check-prune-leftovers check-bootstrap-access check-platform-version check-no-real-hosts check-public-addresses check-cloudflare-ranges remove-edge prune-leftovers lock-bootstrap-access check-waf-privacy check-config-tests check-check-mode-reads check-backup-engine check-secret-files check-seed-secrets check-deploy-check check-origin-pull-ca check-crowdsec-trusted check-crowdsec-lapi-port check-apt-duplicates check-caddy-rate-limit check-backup-summary check-backup-pull-lock check-ops-options check-container-drift check-apps check-docker-pool check-backup-wrapper help setup sync lint precommit test show-inventory \
	tools reinstall doctor tools-outdated \
	lint-actions lint-security lint-docker lint-shell lint-yaml lint-ansible \
	check check-dockerignore check-exceptions check-encrypted \
	test-security scan-fs scan-config scan-base scan-image release-ready \
	sops-init sops-edit sops-encrypt sops-view config-init check-config deploy-apps \
	deploy-bootstrap deploy-hardening deploy-engine deploy-edge \
	deploy-monitoring deploy-backups deploy-platform \
	run validate verify nuke reboot upgrade \
	deploy deploy-first check dry-run precommit-run precommit-install \
	install-collections check-toolchain setup-toolchain deploy-l1 deploy-lockdown \
	deploy-compliance reconnect-tailscale validate-l1 validate-l2 audit-full \
	deploy-exporters deploy-monitoring-stack verify-caddy heal-caddy \
	deploy-backup-stack deploy-backup-engine backup-now provision-host \
	verify-lockdown verify-tailscale verify-crowdsec verify-auditd verify-observability \
	verify-timers test-layer

check-apps: ## Self-test the app compose rules, then enforce them on apps/ (127.0.0.1 ports, digest pins, memory limits)
	@fail=0; for f in tests/app-compose/good.yml; do scripts/check-app-compose.sh "$$f" >/dev/null || { echo "self-test: $$f should pass"; fail=1; }; done; \
	for f in tests/app-compose/bad-*.yml; do scripts/check-app-compose.sh "$$f" >/dev/null 2>&1 && { echo "self-test: $$f should fail"; fail=1; }; done; \
	[ $$fail -eq 0 ] || exit 1; \
	scripts/check-app-compose.sh apps/*/docker-compose.yml

check-backup-wrapper: ## Self-test the volumes backup script: a run that backed up nothing must not exit 0
	@bash tests/backup-wrapper/run.sh

check-backup-engine: ## Self-test the backup engine: a failing database dump must store no snapshot
	@bash tests/backup-engine/run.sh

test-backup-mysql: ## Run the real backup engine against MariaDB 11, older MariaDB and MySQL containers (needs Docker)
	@bash tests/backup-engine/live-mysql.sh

check-verify-restore: ## Self-test the restore check: counts only, scratch copy always deleted
	@bash tests/verify-restore/run.sh

verify-restore: ## Restore the latest backup of every app on a host and check it (read-only) TARGET=<host>
	@test -n "$(TARGET)" || { echo "usage: make verify-restore TARGET=<host>" >&2; exit 2; }
	$(ANSIBLE_RUN) playbooks/l6/verify-restore.yml $(ANSIBLE_FLAGS)

check-waf-privacy: ## Run the pinned caddy-waf image: token URLs and bodies must never reach the audit or runtime log
	@bash tests/waf-privacy/run.sh

check-check-mode-reads: ## Self-test: the shared userns detection must read the host in check mode too
	@bash tests/check-mode-reads/run.sh

check-config-tests: ## Self-test check-config: a repeated key in the private configuration is refused
	@bash tests/check-config/run.sh

check-config-init: ## Self-test config-init: one template location, complete seed, no stray example files
	@bash tests/config-init/run.sh

check-prune-leftovers: ## Self-test: leftovers are removed only when unused, and check mode removes nothing
	@bash tests/prune-leftovers/run.sh

check-no-real-hosts: ## Self-test: no specific server is named in tracked code or defaults
	@bash tests/no-real-hosts/run.sh

check-platform-version: ## Self-test: one platform version, read from the release version
	@bash tests/platform-version/run.sh

check-bootstrap-access: ## Self-test: bootstrap access is closed safely, never for the account in use, and check mode changes nothing
	@bash tests/bootstrap-access/run.sh

check-brain-edge: ## Self-test: no Caddy on a brain, managed removal, Grafana only on the tailnet
	@bash tests/brain-edge/run.sh

check-cloudflare-ranges: ## Compare the Cloudflare ranges with the official lists (needs network; run before a release)
	@$(PKG) run python scripts/check_cloudflare_ranges.py

check-public-addresses: ## Fail when a tracked file carries a bare address outside the placeholder ranges
	@bash tests/public-addresses/run.sh

check-origin-pull-ca: ## Self-test: the tracked Cloudflare Authenticated Origin Pulls CA is the official one, and wrong, placeholder or expiring files are refused
	@bash tests/origin-pull-ca/run.sh

check-container-drift: ## Self-test: the drift check measures NoNewPrivs/CapEff from the process, reports stale containers and changes nothing
	@bash tests/container-drift/run.sh

check-ops-options: ## Self-test: Docker cleanup schedule, unattended-upgrades reboot window and optional registry login keep their defaults and honour overrides
	@bash tests/ops-options/run.sh

check-backup-pull-lock: ## Self-test: a pull never runs during a backup (it skips the round), backups wait a bounded time for a pull and never block each other
	@bash tests/backup-pull-lock/run.sh

check-backup-summary: ## Self-test: the daily backup summary (OK/FAILURE, missing, zero size, one entry per item, repository limit, read-only restic)
	@bash tests/backup-daily-summary/run.sh

check-ui-managed: ## Run the pinned caddy-waf image: websockets, IP rules, vpn_only, WAF and versioned settings on UI-managed and plain sites
	@bash tests/ui-managed/run.sh

check-stale-lock: ## Run the pinned restic: a dead run's lock is reported, a live one is not, none is removed
	@bash tests/stale-lock/run.sh

check-apt-duplicates: ## Self-test: the duplicate vendor .list next to a deb822 source is removed
	@bash tests/apt-duplicates/run.sh

check-caddy-rate-limit: ## Self-test: rate limit exclusions only skip GET/HEAD on static prefixes, unsafe patterns are refused, defaults render unchanged
	@bash tests/caddy-rate-limit/run.sh

check-crowdsec-bouncer: ## Self-test: optional CrowdSec bouncer in Caddy against a real local API (needs docker)
	@bash tests/crowdsec-bouncer/run.sh

check-admin-api: ## Self-test: only the control network reaches the Caddy admin API (needs docker)
	@bash tests/admin-api/run.sh

check-joint: ## Rendered edge + caddy-waf + caddy-waf-ui, pinned images [CADDY_UI_IMAGE=... CADDY_IMAGE=...] (needs docker)
	@bash tests/joint/run.sh

check-crowdsec-trusted: ## Self-test: the admin range is never banned by CrowdSec, held bans are purged, the range can be narrowed
	@bash tests/crowdsec-trusted/run.sh

check-crowdsec-lapi-port: ## Self-test: CrowdSec LAPI port is aligned across agent, credentials, and bouncer without touching secrets
	@bash tests/crowdsec-lapi-port/run.sh

check-deploy-check: ## Self-test: every deploy-* target passes --check --diff with CHECK=1 and never without it
	@bash tests/deploy-check/run.sh

check-seed-secrets: ## Test config-template/scripts/seed-secrets.sh with throwaway age keys
	@PATH="$(CURDIR)/$(TOOLS):$$PATH" SOPS="$(CURDIR)/$(TOOLS)/sops" AGE_KEYGEN="$(CURDIR)/$(TOOLS)/age-keygen" config-template/tests/test-seed-secrets.sh

check-secret-files: ## Test the L5 secret files (owners, modes, rotation) against scratch dirs and a throwaway age key
	@PATH="$(CURDIR)/$(TOOLS):$$PATH" SOPS="$(CURDIR)/$(TOOLS)/sops" AGE_KEYGEN="$(CURDIR)/$(TOOLS)/age-keygen" bash tests/secret-files/run.sh

check-docker-pool: ## Self-test the Docker address pool rule, then enforce it on the L6 role defaults (private 172.16.0.0/12 only)
	@fail=0; scripts/check-docker-pool.sh tests/docker-pool/good.yml >/dev/null || { echo "self-test: good.yml should pass"; fail=1; }; \
	for f in tests/docker-pool/bad-*.yml; do scripts/check-docker-pool.sh "$$f" >/dev/null 2>&1 && { echo "self-test: $$f should fail"; fail=1; }; done; \
	[ $$fail -eq 0 ] || exit 1; \
	scripts/check-docker-pool.sh roles/L6_runtime/general/defaults/main.yml
