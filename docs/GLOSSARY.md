---
title: Developmi Hardened Glossary
type: architecture
owner: maintainers
audience: all
version: v6.0.0
last-reviewed: 2026-07-31
status: active
project: developmi-hardened
repo: github.com/Developmi/hardened
---

# Developmi Hardened Glossary

A single source of truth for terminology used across the **Developmi Hardened** (formerly stack). This consolidated glossary covers platform architecture, shared infrastructure, compliance frameworks, project governance, and our Spec-Driven Development (SDD) workflow.

---

## 1. Platform Architecture & Operations

Terms defining how nodes are classified, hardened, and operated within the infrastructure.

### Core Terminology

| Term                  | Definition                                                                                                                                                                                    |
| --------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **make target**       | A named Makefile command (e.g., `make deploy`, `make nuke`). The primary operator interface.                                                                                                  |
| **overlay transport** | The policy requiring Tailscale VPN for non-bootstrap playbook operations (e.g., `engine.yml`, `exporters.yml`, `nuke.yml`).                                                                   |
| **phase**             | A deployment stage in the Makefile orchestration (Phase 0 through Phase 7).                                                                                                                   |
| **ponytail mode**     | Lazy/YAGNI-first development mode. Enforces: stdlib before dependency, deletion over addition, shortest working diff.                                                                         |
| **Private Mesh**      | Network access model enforced via Tailscale ACLs, overlay-only transport, and pull-based management. Design informed by NIST SP 800-207 principles; not claimed as a zero trust architecture. |

### Host Classes & Profiles

| Class / Term              | Definition / Attributes                                                                                                                      |
| ------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- |
| **brain**                 | Hetzner management node - central services and observability host, reached only through Tailscale (no edge proxy). (Allowed: All L1-L6 roles |
| **muscle**                | OCI compute nodes - workload execution and optional edge services. (Allowed: L1-L4, L5 app-specific                                          |
| **local**                 | Local workstation nodes. (Allowed: L1-L2, L6 engine only                                                                                     |
| **hardening profile**     | Security configuration applied per node type (e.g., `server` for brain/muscle vs. `workstation` for local).                                  |
| **workstation hardening** | A tailored hardening profile for local devices (desktops, laptops) with relaxed UFW policy and skipped CrowdSec.                             |

---

## 2. Infrastructure Layers & Topologies

The Developmi Hardened is segregated into a strict 7-layer architecture.

**Layer 0 (Commercial Infra)**: Bare-metal/cloud provisioning with OpenTofu. See [ARCHITECTURE.md §1](../architecture/ARCHITECTURE.md).
**Layer 1 (OS Baseline)**: Package manager, update/hold policies, auto-upgrade, OS detection, AMD64/ARM64 compatibility.
**Layer 2 (Compliance)**: SSH hardening, firewall, fail2ban, CrowdSec, kernel hardening, NIST/CIS evidence.
**Layer 3 (Observability)**: VictoriaMetrics, Grafana, Loki, scrape targets, alerting.
**Layer 4 (Networking/Edge)**: Caddy reverse proxy, TLS certs, WAF, ingress routing.
**Layer 5 (Application Profiles)**: Declarative YAML profile schema per app under `apps/`. Profiles are tested references - deployment is operator-managed.
**Layer 6 (Runtime Adapters)**: Docker Engine (Compose), Portainer (optional), consolidated backups.

---

## 3. Technical Implementation

Mappings for variables, paths, and configurations across the codebase.

### Variable Hierarchy (4 Layers)

The stack follows a strict precedence model for variables:

1. `app_<name>/vars.yml` _(Per-application profile overrides)_
2. `brain|muscle|local/main.yml` _(Per-group host class config)_
3. `all/main.yml` _(Global safe defaults)_
4. `roles/<role>/defaults/main.yml` _(Role-level fallbacks)_

### Secrets Management (SOPS + age)

SOPS + age (`inventory/group_vars/all/secrets.sops.yml`, `make sops-*`) is the strict Single Source of Truth (SSOT) for secrets. The only Ansible Vault exception is the Tailscale trio (`tailscale_auth_key`, `tailscale_acl_key`, `tailscale_acl_client_id`), which stays vaulted until retirement gate D4 (see [OPERATIONS_RUNBOOK §7.4](operations/OPERATIONS_RUNBOOK.md#74-tailscale-key-rotation)).

- **Global secrets** (`group_vars/all/secrets.sops.yml`): GitHub token, Portainer admin, Telegram bot (SOPS-encrypted with age).
- **Tailscale trio** (`group_vars/all/secrets.yml`): the only remaining Ansible Vault contents, until gate D4 (OPERATIONS_RUNBOOK §7.4).
- **App secrets**: operator-managed `.env` files derived from `apps/<name>/.env.example` (secrets carry `changeme` placeholders - never commit real values).

> **Note:** Any alerts raised by `detect-secrets` inside `apps/*/profile.yml` are known false positives related to operational parameters (e.g., backup paths).

### Key Directories

| Path                          | Layer      | Purpose                                                                                                                                                                                                        |
| ----------------------------- | ---------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `apps/<name>/`                | L5         | Application profiles: `docker-compose.yml` (x-`<app>`-env anchor pattern), `.env.example`, `profile.yml` (reduced 6-field schema), `assets/` only when compose bind-mounts files. Operator-managed references. |
| `runtime/compose/`            | L6         | Docker Compose adapter (deploy.yml.j2, defaults.yml)                                                                                                                                                           |
| `inventory/group_vars/all/`   | L1-L6      | Global safe defaults + secrets                                                                                                                                                                                 |
| `inventory/group_vars/brain/` | Host Class | Server-grade, backups + observability definitions                                                                                                                                                              |

### App Profile Schema Terms

| Term                | Definition                                                                                                                                                                                                                                                       |
| ------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **profile schema**  | The reduced 6-field `profile.yml` contract: `supported_arch`, `depends_on`, `monitoring`, `compliance_tags`, `dr_tier`, `backup`. See [ARCHITECTURE.md §8](architecture/ARCHITECTURE.md#8-application-profile-schema-reduced-6-field-specification).             |
| **dr_tier**         | Disaster recovery priority declared per app: `tier1` (RPO ≤ 4h / RTO ≤ 24h), `tier2` (RPO 24h / RTO 48h), `tier3` (best-effort). Replaces the legacy `critical`/`standard`/`best-effort` enum (2026-07-31).                                                      |
| **compliance_tags** | Uniform compliance vocabulary per app: CIS Docker/OS references + SOC 2 + ISO 27001 controls - baseline `[cis-docker:4.1, cis-docker:5.1, cis-os:5.1.2, soc2:cc6.1, iso27001:a.8.2.3]`; DB/cache services add `[cis-docker:4.5, soc2:cc6.6, iso27001:a.12.4.1]`. |
| **app name**        | Derived from the app directory path (`apps/<name>/` → `<name>`) by the backup role - profiles no longer carry a `name` field.                                                                                                                                    |
| **image pin**       | Exact immutable tag in the compose default `${APP_IMAGE:-org/image:tag}` and `.env.example`; the version table in [VERSION_PINS.md](operations/VERSION_PINS.md) is the SSOT - profiles no longer carry a `version` field.                                        |

### Playbooks & Roles

| File / Prefix                 | Purpose                                                                         |
| ----------------------------- | ------------------------------------------------------------------------------- |
| `playbooks/site.yml`          | Full OS baseline + compliance (L1 + L2).                                        |
| `playbooks/l6/*.yml`          | Runtime, Portainer, and backup deployment (L6).                                 |
| `playbooks/l3/*.yml`          | Observability stack and exporters deployment (L3).                              |
| `playbooks/l2/compliance.yml` | Auto-collects NIST 800-53 evidence (L2).                                        |
| `stack_*` (Role)              | Legacy naming - roles are now under `L6_runtime/` (backup, portainer, general). |
| `*-timers` (Role)             | Scheduled task roles (L5) e.g., `backup-timers`.                                |

### Tag Conventions

- **Functional:** lowercase (e.g., `ssh`, `firewall`, `docker`, `backup`).
- **Compliance:** `nist,<control-id>` (e.g., `nist,ac-2`, `nist,sc-7`).
- **Layer:** `l<number>-<name>` (e.g., `l1-os-baseline`).

---

## 4. Toolchain, Technologies & Compliance

| Term               | Category   | Definition                                                                                  |
| ------------------ | ---------- | ------------------------------------------------------------------------------------------- |
| **Caddy**          | Toolchain  | Reverse proxy and ingress layer. Handles TLS termination, routing, and security headers.    |
| **CIS Benchmarks** | Compliance | Consensus-developed secure configuration guidelines for Ubuntu/Debian.                      |
| **Coraza WAF**     | Toolchain  | Web Application Firewall integrated into Caddy.                                             |
| **CrowdSec**       | Toolchain  | Collaborative IPS. Behavior-based detection with global threat intelligence.                |
| **DORA**           | Compliance | Digital Operational Resilience Act (EU). Monitored and repeatable via Ansible automation.   |
| **ENS**            | Compliance | Esquema Nacional de Seguridad (Spain). Technical equivalence mapped internally.             |
| **evidence model** | Compliance | Evidence collection workflow - defined in `EVIDENCE_MODEL.md`.                              |
| **finops**         | Operations | Cost tracking and optimization discipline.                                                  |
| **MITRE ATT&CK**   | Compliance | Defensive mapping framework for adversary tactics and techniques.                           |
| **NIST 800-53**    | Compliance | Primary compliance framework. Controls AC-2, CM-7, SC-7, SI-4, AU-12, SC-28 implemented.    |
| **NIST control**   | Compliance | A specific security control from NIST SP 800-53 (e.g., AC-2, SC-7).                         |
| **OpenTofu**       | Toolchain  | Open-source infrastructure-as-code tool (Terraform fork) used for Layer 0 provisioning.     |
| **Portainer**      | Toolchain  | Docker management UI using a pull-based Edge Agent architecture (zero open ports).          |
| **Tailscale**      | Toolchain  | WireGuard-based private VPN mesh. Provides ACL-driven access with NAT traversal.            |
| **uv**             | Toolchain  | Python package manager. Used for all toolchain operations (sync, lint, playbook execution). |

### Evidence Paths

Compliance artifacts are systematically exported to:

```text
/srv/evidence/
├── nist/
│   ├── ac-2/  (ssh_config, sudoers_audit, user_list)
│   ├── cm-7/  (kernel modules)
│   ├── sc-7/  (ufw/nftables status, fail2ban)
│   ├── si-4/  (crowdsec alerts, auditd rules)
│   └── au-12/ (audit logs)
├── cis/
└── app-specific/ (e.g., chatwoot, n8n)
```

---

## 5. SDD & Project Workflow

Terminology specific to our internal operations, AI-assisted persistence, and document management.

### Persistence & Context

| Term                | Definition                                                                                                                               |
| ------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- |
| **engram**          | Persistent memory system utilized by our AI tools (`mem_save`, `mem_search`, `mem_context`) + `.atl` flat files for session persistence. |
| **SDD persistence** | Hybrid backend - Engram for cross-session AI memory, `.atl` flat files for specification versioning.                                     |

### Spec-Driven Development (SDD)

| Term              | Definition                                                                                                                   |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| **SDD**           | Spec-Driven Development - the structured workflow for proposing, specifying, designing, implementing, and verifying changes. |
| **Change**        | A unit of work: proposal → spec → design → tasks → apply → verify → archive.                                                 |
| **Proposal**      | The intent document: what, why, scope, risks, success criteria.                                                              |
| **Spec**          | Requirements with GIVEN/WHEN/THEN scenarios and acceptance criteria.                                                         |
| **Design**        | Technical approach with architecture decisions, data flow, file changes, interfaces.                                         |
| **Tasks**         | Implementation checklist broken into phases.                                                                                 |
| **Apply**         | Implementation phase - writing code/docs according to specs and design.                                                      |
| **Verify**        | Validation phase - checking implementation against specs, design, and tasks.                                                 |
| **Archive**       | Closing a completed change and syncing delta specs to main specs.                                                            |
| **Artifact**      | Any output document of an SDD phase (e.g., `proposal.md`, `spec.md`).                                                        |
| **Delta spec**    | A spec written for a specific change containing only modified/introduced requirements.                                       |
| **Mainline spec** | The canonical spec for the project, built by merging delta specs post-archive.                                               |

### Project Governance & Documentation

| Term                       | Definition                                                                               |
| -------------------------- | ---------------------------------------------------------------------------------------- |
| **Audience**               | The primary reader persona for a document (maintainer, contributor, operator, auditor).  |
| **Cross-reference**        | A link from one doc to another with a brief "why" explanation to avoid SSOT duplication. |
| **Frontmatter**            | YAML block at the top of every document with title, type, owner, version, status.        |
| **Owner**                  | The person or team responsible for a document's accuracy and review cadence.             |
| **Review cadence**         | How often a document must be reviewed (quarterly, per release, per audit cycle).         |
| **Status**                 | Document lifecycle state: `active` (current), `reference` (informational), `deprecated`. |
| **Trace**                  | The `trace` field in frontmatter - links a document to its parent SDD artifact.          |
| **DOC_ARCHITECTURE**       | Meta-document defining documentation conventions, structures, and styles.                |
| **CROSS_REFERENCE_MAP**    | Matrix showing every document and its related boundaries.                                |
| **OWNERSHIP_REGISTRY**     | The registry mapping every document to its owner and schedule.                           |
| **CONTRIBUTORS_DOC_GUIDE** | Guide for contributors on how to add, update, or deprecate documentation.                |
