<div align="center">

# DevBoard

**A task and project board with an on-cluster AI assistant, shipped through a DevSecOps pipeline and run on AWS EKS with Terraform and GitOps.**

[![Go](https://img.shields.io/badge/Go-1.26-00ADD8.svg)](backend/)
[![React](https://img.shields.io/badge/React-18-61DAFB.svg)](frontend/)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-16-336791.svg)](k8s/app/postgres.yml)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-EKS%201.36-326CE5.svg)](terraform/)
[![Terraform](https://img.shields.io/badge/IaC-Terraform-7B42BC.svg)](terraform/)
[![GitOps](https://img.shields.io/badge/GitOps-ArgoCD-EF7B4D.svg)](gitops/)
[![CI](https://img.shields.io/badge/CI-GitHub%20Actions-orange.svg)](.github/workflows/devsecops.yml)

</div>

<p align="center">
  <img src="docs/screenshots/01-dashboard.png" alt="DevBoard dashboard served over HTTPS from EKS" width="900">
</p>

---

## Contents

1. [Overview](#overview)
2. [Screenshots](#screenshots)
3. [Project tiers](#project-tiers)
4. [Architecture](#architecture)
5. [How a request flows](#how-a-request-flows)
6. [CI/CD pipeline](#cicd-pipeline)
7. [GitOps and deployment order](#gitops-and-deployment-order)
8. [Secrets](#secrets)
9. [Observability](#observability)
10. [Security](#security)
11. [Scaling and reliability](#scaling-and-reliability)
12. [Technology stack](#technology-stack)
13. [Run it locally](#run-it-locally)
14. [Deploy to AWS](#deploy-to-aws)
15. [Configuration reference](#configuration-reference)
16. [Repository layout](#repository-layout)
17. [Design decisions](#design-decisions)
18. [Known limits](#known-limits)
19. [Credits](#credits)

---

## Overview

DevBoard is a task and project management web app. You create projects, add tasks, move them across a Kanban board (To do, In progress, Blocked, Done), search them, and ask an AI assistant to summarise a project or answer questions about its tasks. The assistant is a small language model (Ollama, `llama3.2:1b`) running inside the same cluster, so no project data leaves the platform. Answers stream into the page as they are generated.

The application is the open-source [LondheShubham153/devboard](https://github.com/LondheShubham153/devboard) (React, Go, PostgreSQL). This repository adds everything needed to go from a `git push` to a running, observable, HTTPS-protected deployment on AWS:

| You push | What happens automatically |
| --- | --- |
| Application code (`backend/`, `frontend/`, `ai-service/`) | Secret scan, lint, SAST, dependency scan, tests, SonarCloud, image scan, image build and push, manifest bump, rollout to EKS |
| Kubernetes manifests, Helm values or GitOps files | ArgoCD syncs the change to the cluster |
| Terraform | CI checks formatting, validity and misconfigurations; you apply it from the control machine |

## Screenshots

### The application

| Dashboard | Project board |
| --- | --- |
| <img src="docs/screenshots/01-dashboard.png" alt="DevBoard dashboard with project velocity, task counts and recent tasks"> | <img src="docs/screenshots/02-project-board.png" alt="Kanban board with To do, In progress, Blocked and Done columns"> |

**AI assistant: a project summary streaming from the model running in the cluster**

<img src="docs/screenshots/03-ai-assistant.png" alt="AI Assistant page streaming a project summary" width="900">

### Running on AWS

**GitOps: every ArgoCD application Healthy and Synced**

<img src="docs/screenshots/04-argocd-applications.png" alt="ArgoCD showing 12 healthy and synced applications" width="900">

**The DevBoard application as ArgoCD sees it: deployments, replica sets, pods, StatefulSet and volume**

<img src="docs/screenshots/05-argocd-devboard-tree.png" alt="ArgoCD resource tree for the devboard application" width="900">

**CI/CD: DevSecOps pipeline, all gates green, then image push and manifest bump**

<img src="docs/screenshots/06-ci-pipeline.png" alt="GitHub Actions run with secrets scan, lint, SAST, SCA, tests, Sonar, image scan, push and bump" width="900">

### Observability

**Metrics: Grafana node dashboard (Prometheus)**

<img src="docs/screenshots/07-grafana-node-exporter.png" alt="Grafana Node Exporter dashboard" width="900">

**Logs: application logs in Loki**

<img src="docs/screenshots/08-grafana-loki-logs.png" alt="Grafana Explore showing Loki logs for namespace devboard" width="900">

**Traces: backend request traces in Tempo**

<img src="docs/screenshots/09-grafana-tempo-traces.png" alt="Grafana Explore showing Tempo traces for the backend service" width="900">

---

## Project tiers

The platform is built in layers. Each tier has one job and talks only to its neighbours.

| Tier | Responsibility | Components | Where it lives |
| --- | --- | --- | --- |
| **1. Edge** | Public entry, TLS, routing | AWS Network Load Balancer, Envoy Gateway (Gateway API), cert-manager + Let's Encrypt | `k8s/gateway-*`, `gitops/gateway`, `gitops/cert-manager` |
| **2. Web** | Static UI, API routing | React (Vite) build served by nginx; routes `/api/` to the backend and `/api/ai/*` to the AI service | `frontend/`, `k8s/app` |
| **3. Application** | Projects and tasks API | Go with Gin, health endpoint, OpenTelemetry tracing | `backend/`, `k8s/app` |
| **4. Data** | Persistent storage | PostgreSQL 16 StatefulSet on a gp3 volume, schema and seed data from SQL files | `k8s/app`, `init/postgres` |
| **5. AI** | Summaries and Q&A | Python (Flask, gunicorn) AI service streaming from Ollama serving `llama3.2:1b` from a persistent model volume | `ai-service/`, `k8s/app` |
| **6. Platform services** | Things every workload needs | External Secrets Operator, cert-manager (via ArgoCD); metrics-server, EBS CSI driver (EKS add-ons) | `gitops/argocd/platform`, `terraform/` |
| **7. Observability** | See what is happening | Prometheus, Grafana, Loki, Promtail, Tempo, OpenTelemetry Collector, alert rules | `gitops/observability` |
| **8. Infrastructure** | The cloud itself | VPC, EKS, IAM Pod Identity roles, Secrets Manager, S3 state bucket | `terraform/` |
| **9. Delivery** | Build, scan, deploy | GitHub Actions, Docker Hub, ArgoCD, Ansible control machine | `.github/workflows`, `gitops/argocd`, `ansible/`, `scripts/` |

## Architecture

### System overview

```mermaid
flowchart TB
    user([User browser]) -->|HTTPS| nlb[AWS Network Load Balancer]

    subgraph eks["Amazon EKS cluster"]
        direction TB
        subgraph tiers["Application tiers (devboard)"]
            direction TB
            eg[Envoy Gateway<br/>TLS + routing] --> fe[Frontend<br/>nginx, 2 to 6 pods]
            fe -->|/api/| be[Backend<br/>Go API]
            fe -->|/api/ai/*| ai[AI service<br/>Flask]
            be --> db[(PostgreSQL)]
            ai -->|reads tasks| be
            ai --> llm[Ollama<br/>llama3.2:1b]
        end
        subgraph plat["Platform services"]
            direction LR
            argo[ArgoCD]
            eso[External<br/>Secrets]
            cm[cert-<br/>manager]
            obs[Observability<br/>stack]
        end
    end

    nlb --> eg
    gh[GitHub repo]
    sm[(Secrets<br/>Manager)]
    hub[(Docker Hub)]
    argo -->|pulls manifests| gh
    eso -->|reads| sm
    hub -.->|image pull| fe
```

### Network layout

One VPC, three availability zones, three subnet tiers.

```mermaid
flowchart TB
    internet((Internet))

    subgraph vpc["VPC 10.0.0.0/16, three availability zones"]
        subgraph pub["Public subnets 10.0.1-3.0/24"]
            direction LR
            nlb[Load balancer]
            nat[NAT gateway]
        end
        subgraph priv["Private subnets 10.0.4-6.0/24"]
            nodes[EKS worker nodes<br/>app, PostgreSQL, Ollama, platform pods]
        end
        subgraph intra["Isolated subnets 10.0.7-9.0/24"]
            cp[EKS control plane network interfaces]
        end
    end

    internet -->|inbound| nlb
    nlb --> nodes
    nodes -->|outbound only| nat
    nat --> internet
    nodes <--> cp
```

- Worker nodes have no public IPs. Inbound traffic reaches them only through the load balancer; outbound traffic (image pulls, Let's Encrypt, Docker Hub) leaves through one NAT gateway.
- The control plane network interfaces sit in isolated subnets that have no route to the internet.

## How a request flows

```mermaid
%%{init: {"sequence": {"width": 120, "actorMargin": 20, "messageMargin": 28, "boxMargin": 8}}}%%
sequenceDiagram
    autonumber
    actor U as User
    participant E as Envoy Gateway
    participant F as Frontend (nginx)
    participant B as Backend (Go)
    participant D as PostgreSQL
    participant A as AI service
    participant O as Ollama

    U->>E: HTTPS request
    E->>E: Terminate TLS
    E->>F: HTTP :8080
    alt Page or static file
        F-->>E: React build
    else /api/tasks, /api/projects
        F->>B: Strip /api, proxy to :8080
        B->>D: SQL query
        D-->>B: Rows
        B-->>F: JSON
    else /api/ai/summarise or /api/ai/ask
        F->>A: Proxy to :3005, buffering off
        A->>B: Fetch the project's tasks
        A->>O: Chat request with the tasks as context
        O-->>A: Tokens
        A-->>F: Server-sent events
    end
    F-->>E: Response
    E-->>U: Response over TLS
```

HTTP on port 80 is redirected to HTTPS by an `HTTPRoute` filter. AI answers take a while on a CPU-only model, so streaming is on end to end: nginx has buffering off with 300 s timeouts, and the Gateway route allows 300 s per request. Only three AI paths are exposed (`/api/ai/summarise`, `/api/ai/ask`, `/api/ai/health`); everything else under `/api/ai/` returns 404, which keeps the AI service's `/metrics` endpoint internal.

## CI/CD pipeline

```mermaid
flowchart TB
    push([Push to main or pull request])

    subgraph par["Run in parallel"]
        direction TB
        subgraph c1["Code checks"]
            direction LR
            g1[Gitleaks<br/>secrets] ~~~ g2[ESLint, gofmt,<br/>go vet, ruff] ~~~ g3[Semgrep<br/>SAST]
        end
        subgraph c2["Dependency, test and quality checks"]
            direction LR
            g4[npm audit,<br/>govulncheck,<br/>pip-audit] ~~~ g5[Go, Vitest,<br/>pytest] ~~~ g6[SonarCloud]
        end
        c1 ~~~ c2
    end

    push --> par
    par --> scan[Hadolint + Trivy<br/>backend, frontend, ai-service]
    scan --> build[Build and push images<br/>Docker Buildx]
    build --> hub[(Docker Hub<br/>sha-xxxxxxx)]
    build --> bump[bump.yml commits<br/>the new tags to the repo]
    bump --> argo[ArgoCD detects the commit<br/>and rolls out the new pods]
```

| Stage | Workflow | Tool | Catches |
| --- | --- | --- | --- |
| Secret scan | `secrets_scanning.yml` | Gitleaks | Credentials committed to Git |
| Lint | `code_quality.yml` | ESLint, gofmt, go vet, ruff | Style and correctness problems in the three languages |
| SAST | `sast.yml` | Semgrep | Insecure code patterns |
| SCA | `dependency_check.yml` | npm audit, govulncheck, pip-audit | Known CVEs in npm, Go and Python dependencies |
| Test | `code_test.yml` | Go tests, Vitest, pytest | Failing tests |
| Quality | `sonar_scan.yml` | SonarCloud | Code smells, bugs, security hotspots |
| Image scan | `docker_scan.yml` | Hadolint, Trivy (matrix of 3 images) | Dockerfile problems, OS and library CVEs |
| Push | `docker_push.yml` | Docker Buildx | Builds `<user>/devboard-<service>:sha-<7>` for backend, frontend and ai-service |
| Bump | `bump.yml` | sed, git | Writes the new tags into `k8s/app` and `helm/devboard/values.yaml`, commits with `[skip ci]` |

`devsecops.yml` calls these as reusable workflows and runs the checks in parallel; the image push waits for all of them. It runs only when `backend/`, `frontend/`, `ai-service/`, the workflows or `sonar-project.properties` change, and the bump commit touches only `k8s/` and `helm/`, so it never triggers another build. A pull request runs the checks but never pushes images or bumps tags.

Also in `.github/`: `terraform-ci.yml` (fmt, validate, tflint, Trivy config scan) and Dependabot for GitHub Actions, npm, Go modules, pip and Docker. Actions are pinned to commit SHAs. A `Jenkinsfile` and [a Jenkins runbook](DevBoard_Jenkins_DevSecOps_README.md) are kept as an alternative to GitHub Actions.

## GitOps and deployment order

ArgoCD uses the **app-of-apps** pattern: one root Application (`gitops/argocd/platform.yml`) creates a child Application per component. Sync waves control the order, so CRDs exist before the resources that use them.

```mermaid
flowchart TB
    w0["Wave 0<br/>External Secrets, cert-manager"]
    w1["Wave 1<br/>Secret store config, ClusterIssuers,<br/>Prometheus + Grafana, Loki, Tempo"]
    w2["Wave 2<br/>Promtail, OTel Collector"]
    w4["Wave 4<br/>Alert rules"]
    app["DevBoard application<br/>(its own Application, applied by deploy.sh)"]
    w0 --> w1 --> w2 --> w4 --> app
```

Bootstrapping:

1. **Terraform** builds the VPC and EKS cluster and installs ArgoCD.
2. **`scripts/deploy.sh`** installs Envoy Gateway, creates the Gateway class and the secret store, and applies the root Application.
3. **ArgoCD** installs everything else from Git. Changing anything afterwards is a `git push`.

The application can be deployed from plain manifests (`k8s/app`, default) or the Helm chart (`helm/devboard`). Both describe the same 16 objects; apply only one. Switching later is safe because both use the same Application name.

## Secrets

No password is stored in Git, Terraform state or container images.

```mermaid
flowchart TB
    you([You]) -->|scripts/set-secrets.sh| sm[(AWS Secrets Manager<br/>devboard/postgres<br/>devboard/grafana)]
    sm -->|read-only, only devboard/*| eso[External Secrets Operator<br/>uses EKS Pod Identity]
    eso -->|creates| ks[Kubernetes Secrets<br/>devboard-secret, Grafana admin]
    ks --> pods[Backend, PostgreSQL and Grafana pods]
```

Terraform creates the empty secret containers and the IAM role; you supply the values. The External Secrets role can read only secrets whose name starts with `devboard/`. The `devboard/postgres` secret holds a username, password and database name; External Secrets assembles `POSTGRES_URL` from them (with the password URL-encoded) so the backend gets one connection string.

> PostgreSQL reads its password only when its data volume is first created. Choose the values before the first deploy; changing the secret later does not change the password inside an existing database.

## Observability

```mermaid
flowchart TB
    subgraph src["Sources"]
        direction LR
        app[Backend and AI service<br/>OTel SDK, /metrics]
        k8s[Nodes, kubelet,<br/>cAdvisor, kube-state]
        logs[Container logs]
    end

    subgraph store["Collectors and storage"]
        direction LR
        prom[Prometheus]
        loki[Loki<br/>via Promtail]
        tempo[Tempo<br/>via OTel Collector]
    end

    gf[Grafana<br/>dashboards and Explore]
    alerts[Alert rules]

    app -->|metrics, PodMonitor| prom
    k8s --> prom
    logs --> loki
    app -->|OTLP traces| tempo
    prom --> gf
    loki --> gf
    tempo --> gf
    prom --> alerts
```

| Signal | Stack | Retention |
| --- | --- | --- |
| Metrics | kube-prometheus-stack: Prometheus, node-exporter, kube-state-metrics, cAdvisor; a `PodMonitor` scrapes the AI service's `/metrics` | 7 days / 8 GB |
| Logs | Promtail to Loki (single binary, gp3 volume) | 7 days |
| Traces | Go backend (otelgin, otelsql) over OTLP gRPC and the AI service (zero-code `opentelemetry-instrument`) over OTLP HTTP, both into the OTel Collector, then Tempo | 72 hours |
| Dashboards | Grafana with Prometheus, Loki and Tempo data sources | |
| Alerts | `DevBoardBackendDown`, `DevBoardFrontendDown`, `DevBoardDatabaseDown`, `DevBoardPodsCannotStart`, `DevBoardPodRestarting`, `AIServiceDown`, `OllamaDown`, `AIServiceHighErrorRate`, `StoragePending` | |

The backend's error log lines carry `trace_id=`, and Grafana is configured to link a Loki log line to its Tempo trace and back. Nothing is exposed publicly; open Grafana and ArgoCD with port-forwards from the control machine:

```bash
kubectl -n observability port-forward svc/grafana 3000:80       # http://localhost:3000
kubectl -n argocd port-forward svc/argocd-server 8080:80        # http://localhost:8080
```

The Grafana login is the username and password you stored in `devboard/grafana`.

## Security

| Layer | Control |
| --- | --- |
| Source | Gitleaks on every push; Dependabot for dependencies, base images and actions; Actions pinned to SHAs |
| Build | Semgrep (SAST), npm audit, govulncheck and pip-audit (SCA), SonarCloud, Hadolint, Trivy; multi-stage Dockerfiles; Docker Hardened Images for the Go, Node and nginx stages |
| Image | Immutable `sha-<7>` tags, never `latest` for the application images |
| Network | Private worker nodes; the load balancer is the only public entry; control plane in isolated subnets |
| Transport | TLS terminated at the Gateway with Let's Encrypt certificates; HTTP redirects to HTTPS |
| Runtime | All pods use the default seccomp profile and `allowPrivilegeEscalation: false`; the backend and AI service also run as non-root with all Linux capabilities dropped; the frontend image runs nginx as a non-root user on port 8080 |
| Identity | EKS Pod Identity gives each controller its own narrowly scoped IAM role; no node-wide credentials |
| Secrets | Secrets Manager + External Secrets; encrypted EBS volumes; secrets never in Git or state |
| API surface | nginx exposes only three exact AI paths; the AI service's `/metrics` stays inside the cluster |

## Scaling and reliability

- **Web tier:** a HorizontalPodAutoscaler keeps 2 to 6 frontend replicas, scaling on 70 % CPU (fast scale-up, slow scale-down). The Go backend and AI service run one replica each.
- **Data tier:** one PostgreSQL replica (StatefulSet) on a 5 GiB gp3 volume that survives pod restarts. Schema and seed data come from the SQL files in `init/postgres`.
- **AI tier:** one Ollama replica; the model is pulled once by an init container and lives on a 10 GiB persistent volume, so restarts do not download it again. The Deployment uses the `Recreate` strategy because an EBS volume can be attached to only one pod at a time.
- **Probes:** startup, readiness and liveness probes on the backend, PostgreSQL and Ollama; readiness and liveness on the frontend and AI service.
- **Cluster:** a managed node group across three availability zones, 3 `t3.large` nodes by default (maximum 5). There is no cluster autoscaler, so adding nodes is a change to `node_desired_count` in Terraform.
- **Safe rollouts:** ArgoCD deploys the new image tag, Kubernetes replaces pods one by one, and a bad commit is undone with `git revert`.

## Technology stack

| Area | Technology |
| --- | --- |
| Frontend | React 18, Vite, Tailwind CSS, React Router, TanStack Query, Vitest; served by nginx |
| Backend | Go 1.26, Gin, `lib/pq`, OpenTelemetry (otelgin, otelsql) |
| AI service | Python 3.13, Flask, gunicorn, httpx, Prometheus client, OpenTelemetry auto-instrumentation |
| Database | PostgreSQL 16 |
| AI model | Ollama, `llama3.2:1b` |
| Containers | Docker (multi-stage, Docker Hardened Images), Docker Hub |
| Orchestration | Amazon EKS (Kubernetes 1.36), Envoy Gateway (Gateway API), HPA |
| Infrastructure as code | Terraform (S3 remote state with native locking), Ansible |
| GitOps | ArgoCD (app-of-apps, sync waves), Helm |
| CI/CD | GitHub Actions: Gitleaks, ESLint, gofmt, ruff, Semgrep, npm audit, govulncheck, pip-audit, SonarCloud, Hadolint, Trivy |
| Secrets | AWS Secrets Manager, External Secrets Operator, EKS Pod Identity |
| TLS | cert-manager, Let's Encrypt (HTTP-01) |
| Observability | Prometheus, Grafana, Loki, Promtail, Tempo, OpenTelemetry Collector |

## Run it locally

Requirements: Docker with Compose.

```bash
make setup        # creates .env from .env.example (change the passwords if you like)
make up           # builds and starts everything
```

Open <http://localhost:8080>. Compose starts PostgreSQL, the backend, the frontend, Ollama and the AI service. The first start downloads the AI model (about 1.3 GB, once). Other commands:

```bash
make smoke        # checks the backend health endpoint and the frontend page
make logs         # follow the logs
make down         # stop
make reset        # wipe the database and start fresh
```

The backend is also published on port 8081 for direct testing (`curl localhost:8081/health`). Local image tags default to `latest`; set `IMAGE_TAG=sha-<7>` in `.env` to run an image CI built.

## Deploy to AWS

The full step-by-step runbook is **[DEPLOY.md](DEPLOY.md)**. The path is:

```mermaid
flowchart TB
    subgraph a["Prepare"]
        direction LR
        s1[1. Control EC2<br/>created by hand] --> s2[2. Ansible<br/>installs tools] --> s3[3. configure.sh<br/>repo, region, email]
    end
    subgraph b["Build and deploy"]
        direction LR
        s4[4. Terraform bootstrap<br/>S3 state bucket] --> s5[5. Terraform main<br/>VPC, EKS, ArgoCD] --> s6[6. set-secrets.sh<br/>your passwords] --> s7[7. deploy.sh<br/>Gateway + apps]
    end
    s8[8. configure.sh --domain<br/>HTTPS]
    a --> b --> s8
```

| Script | Purpose |
| --- | --- |
| `scripts/configure.sh` | Sets repo URL, branch, region, domain and Let's Encrypt email across the repo |
| `scripts/set-secrets.sh` | Stores your database and Grafana passwords in Secrets Manager (or generates them with `--generate`) |
| `scripts/deploy.sh` | Runs pre-flight checks, installs Envoy Gateway and the ArgoCD app-of-apps, then waits and prints the public URL; safe to re-run |
| `scripts/destroy.sh` | Tears everything down in a safe order; `--bootstrap` also removes the state bucket |

HTTPS needs a domain you control: create a CNAME from your hostname to the load balancer's DNS name, then run `scripts/configure.sh --domain <hostname> --email <you>`. Start on `letsencrypt-staging`, and switch to `letsencrypt-prod` once the certificate is issued (DEPLOY.md, section 10).

**Cost note:** EKS (0.10 USD/hour), three `t3.large` nodes, the NAT gateway and the load balancer bill by the hour, roughly 0.45 USD/hour in `us-west-2` before data transfer. Destroy the environment when you are not using it.

## Configuration reference

**GitHub Actions** (Settings, Secrets and variables, Actions):

| Name | Type | Used for |
| --- | --- | --- |
| `DOCKERHUB_USERNAME` | variable | Image repository owner, and the Docker Hub login |
| `DOCKERHUB_TOKEN` | secret | Docker Hub login, and pulling Docker Hardened Images from `dhi.io` |
| `SONAR_TOKEN` | secret | SonarCloud |
| `SONAR_HOST_URL` | secret | `https://sonarcloud.io` |

SonarCloud also needs the organization and project key set in `sonar-project.properties`, and Automatic Analysis turned off for the project (the CI job does the analysis).

**Terraform** (`terraform/terraform.tfvars`): `aws_region`, `cluster_name`, `cluster_version`, `node_instance_type`, `node_desired_count`, `node_max_count`, `node_disk_size`. Also available as variables: `postgres_secret_name`, `grafana_secret_name`, `enable_argocd`, `argocd_chart_version`. The region is set here once and every script reads it from here.

**Application:**

| Where | Values |
| --- | --- |
| ConfigMap `devboard-configmap` | `MODEL_NAME`, `MODEL_API_BASE`, `TASK_SERVICE_URL` |
| Secret `devboard-secret` (built by External Secrets from `devboard/postgres`) | `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`, `POSTGRES_URL` |
| Backend environment | `PORT`, `OTEL_SERVICE_NAME`, `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_INSECURE`, `OTEL_RESOURCE_ATTRIBUTES` |
| Local (`.env`) | `POSTGRES_*`, `BACKEND_PORT`, `*_HOST_PORT`, `MODEL_NAME`, `IMAGE_TAG` |

**API** (backend, reached through nginx at `/api/`): `GET /health`, `GET /projects`, `POST /projects`, `GET /tasks`, `POST /tasks`, `PATCH /tasks/:id`, `GET /search`. **AI service** (through nginx at `/api/ai/`): `POST /summarise`, `POST /ask`, `GET /health`.

## Repository layout

```
.
├── backend/                Go API, tests, OpenTelemetry tracing, Dockerfile
├── frontend/               React + Vite app, nginx config, Dockerfile
├── ai-service/             Flask service that talks to Ollama, tests, Dockerfile
├── init/postgres/          schema and seed SQL for local runs (the cluster uses the same SQL in the postgres-init ConfigMap)
├── k8s/
│   ├── app/                backend, frontend, AI service, PostgreSQL, Ollama, HPA, PodMonitor, ExternalSecret
│   ├── gateway-http/       Gateway + route without TLS
│   └── gateway-https/      Gateway + routes with TLS and HTTP-to-HTTPS redirect
├── helm/devboard/          the same application as a Helm chart
├── gitops/
│   ├── argocd/             root Application, app Applications, platform/ (one per component)
│   ├── gateway/            GatewayClass for Envoy Gateway
│   ├── cert-manager/       Let's Encrypt ClusterIssuers (staging and production)
│   ├── external-secrets/   ExternalSecret for Grafana, namespaces
│   └── observability/      Helm values per tool, alert rules
├── terraform/
│   ├── bootstrap/          S3 state bucket (local state)
│   └── *.tf                VPC, EKS, Pod Identity, secrets, storage class, ArgoCD
├── ansible/                playbooks that prepare the control EC2 machine
├── scripts/                configure, set-secrets, deploy, destroy
├── .github/workflows/      CI pipeline, bump, Terraform CI
├── docker-compose.yml      local run
├── Makefile                make up / down / logs / smoke / reset
├── Jenkinsfile             alternative Jenkins pipeline
└── DEPLOY.md               deployment runbook
```

## Design decisions

- **GitOps over pipeline-driven deploys.** CI never talks to the cluster. It commits image tags; ArgoCD pulls and applies them. The cluster state is always readable in Git, and rollback is a `git revert`.
- **Terraform stops where Kubernetes begins.** Terraform builds the cloud and installs ArgoCD; everything inside the cluster is declared in Git.
- **Secrets stay outside Git.** Values go to Secrets Manager; External Secrets turns them into Kubernetes Secrets at runtime. The manifests contain no `Secret` objects.
- **Gateway API instead of Ingress.** Envoy Gateway implements the current standard and handles TLS, redirects and long request timeouts for streamed AI answers.
- **A small, local model.** The model runs next to the app, so project data never leaves the cluster, and `llama3.2:1b` fits on the `t3.large` nodes without GPUs.
- **Only the needed AI paths are public.** nginx matches three exact paths instead of a prefix, so internal endpoints such as `/metrics` stay unreachable.
- **Immutable image tags.** `sha-<7>` ties every running pod to a commit.
- **One source of truth for the region.** `terraform.tfvars`; scripts read it instead of keeping copies.
- **Plain manifests and Helm, side by side.** Plain manifests are the default and what the live deployment runs; the chart renders the same objects for people who prefer Helm. Use one.
- **`.yml` everywhere.** Scripts and ArgoCD name files exactly, so one extension avoids silent misses. Helm's `Chart.yaml` and `values.yaml` are the only exceptions, because Helm requires those names.

## Known limits

- PostgreSQL is a single instance with no automated backups, and Ollama runs on CPU, so AI answers can take a while to finish. Both are fine for a demo or learning setup, not for production.
- During an Ollama rollout the AI assistant is briefly unavailable (the `Recreate` strategy), because its volume can be attached to only one pod.
- There is one NAT gateway (cheaper, but a single point of failure for outbound traffic) and no cluster autoscaler.
- DevBoard itself has no user accounts or authentication (as in the upstream app), so do not store real data in it.
- The Docker Hub repositories must be public, or a pull secret must be added.
- The platform tools are installed from public Helm charts; their versions are pinned by hand and not tracked by Dependabot.
- Kubelet health-check requests show up as traces in Tempo; there is no filter for them yet.
- The live deployment runs the plain manifests. The Helm chart renders the same 16 objects, but it has not been deployed to a cluster, so prefer the plain manifests unless you need the chart.
