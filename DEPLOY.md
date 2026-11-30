# Deploying DevBoard to AWS (EKS + ArgoCD)

A step-by-step runbook. Every step ends with **You know it worked when**: do not move on until that is true.

**Contents**
[0 Before you start](#0-before-you-start) ·
[1 Launch the EC2 machine](#1-launch-the-ec2-machine-by-hand) ·
[2 Tools with Ansible](#2-install-the-tools-with-ansible) ·
[3 Configure the repo](#3-log-in-and-configure-the-repo) ·
[4 State bucket](#4-create-the-state-bucket) ·
[5 Cluster](#5-build-the-cluster) ·
[6 Passwords](#6-set-your-passwords) ·
[7 Push](#7-push) ·
[Hard gate](#-hard-gate-) ·
[8 Deploy](#8-deploy-the-platform-and-the-app) ·
[9 Open the app](#9-open-the-app-and-smoke-test) ·
[10 HTTPS](#10-https-on-your-own-domain) ·
[11 Observability](#11-observability) ·
[12 CI/CD](#12-cicd) ·
[13 Tear down](#13-tear-it-all-down) ·
[14 Troubleshooting](#14-troubleshooting) ·
[15 Things to know](#15-things-to-know)

## Repo layout

```
terraform/        VPC, EKS, add-ons, Pod Identity, ArgoCD, Secrets Manager containers
  bootstrap/      the S3 bucket that holds Terraform state (local state, run once)
ansible/          sets up the EC2 machine you run everything from
scripts/          configure.sh, set-secrets.sh, deploy.sh, destroy.sh
gitops/           what ArgoCD installs: platform apps, cert-manager, ESO, Gateway class, observability
k8s/app/          DevBoard as plain manifests (default)
k8s/gateway-*/    HTTP or HTTPS Gateway for the plain-manifest mode
helm/devboard/    the same app as a Helm chart (alternative mode)
.github/          bump.yml (writes new image tags), terraform-ci.yml
```

## 0. Before you start

**On your laptop:** an AWS account with admin rights, the AWS CLI (`aws configure`), Terraform ≥ 1.11
(S3-native state locking), Ansible (`pip install ansible`), `git`, and an EC2 **key pair** in your region.

**Your Git repo:** `https://github.com/shashankcodes-10/devboard`, public (or give ArgoCD credentials), branch `main`
(or `configure.sh --branch`).

**Your images:** CI pushes `shashank971/devboard-backend`, `devboard-frontend` and `devboard-ai-service` tagged `sha-<7>`.
They are referenced in `k8s/app/*.yml` (raw mode) and `helm/devboard/values.yaml` (Helm mode); `bump.yml` keeps both in step.
The Docker Hub repositories must be public (or add an image pull secret). CI needs the repository variable
`DOCKERHUB_USERNAME` (and your existing Docker Hub secrets).

**Region:** set it once in `terraform/terraform.tfvars` (`aws_region`). `scripts/configure.sh --region` updates tfvars and the
Ansible vars. Pass the same value to bootstrap (`-var=region=<same>`) and `aws configure set region <same>` on the EC2 machine.
A region change is a **rebuild**, not a move.

**Cost:** EKS control plane (0.10 USD/h) + 3 × `t3.large` nodes (~0.25) + one NAT gateway (~0.045) + an NLB (~0.02) + EBS volumes:
roughly **0.45 USD/hour** (about 11 USD/day) in `us-west-2`, before data transfer. Tear down when you stop (step 13).

---

## 1. Launch the EC2 machine (by hand)

One small machine runs Ansible's tools, Terraform and kubectl. Create it in the **same region** as the cluster:

| Setting | Value |
| --- | --- |
| AMI | Ubuntu Server 24.04 LTS (x86_64) (the playbooks expect the `ubuntu` user) |
| Type | `t3.small` |
| Key pair | an existing one (`chmod 400` the `.pem`) |
| Network | default VPC, public subnet, auto-assign public IP **on** |
| Security group | inbound SSH (22) from **My IP** only |
| Storage | 20 GiB gp3 |
| AWS access | an IAM role on the instance (safer), **or** an IAM user's access keys via `aws configure` |

Terraform creates a VPC, EKS, IAM roles, an S3 bucket and Secrets Manager secrets from here, so the identity needs those
permissions (for learning: `AdministratorAccess`). Run **everything from here on from this machine with the same identity**:
EKS makes whoever ran `terraform apply` the cluster admin.

**You know it worked when** `ssh -i ~/.ssh/<key>.pem ubuntu@<public-ip>` gives you a shell.

## 2. Install the tools with Ansible

```bash
sudo apt update && sudo apt install -y ansible-core git
git clone https://github.com/shashankcodes-10/devboard.git && cd devboard/ansible   # or run Ansible from your laptop
vi inventory.ini              # your EC2 machine (or keep `localhost` when running on the machine itself)
vi group_vars/devboard.yml    # repo_url, git identity; leave the AWS keys empty
ansible-playbook -i inventory.ini site.yml
```

Installs AWS CLI v2, Terraform, kubectl, Helm, gh, jq, dig, git, clones the repo to `~/devboard` and verifies.
**You know it worked when** `04-verify` prints a version for every tool, `Terraform ... is fine` and `Logged in to AWS as arn:aws:...`.

Playbook 02 writes `AWS_REGION` and the `k` alias to `/etc/profile.d/devboard.sh`, which only a **new login shell** reads. Load it now,
or the `--region "$AWS_REGION"` commands later in this guide fail with an empty region:

```bash
source /etc/profile.d/devboard.sh && echo "$AWS_REGION"      # us-west-2
```

## 3. Log in and configure the repo

The git identity for commits made on this machine is set once by `03-clone-repo.yml` from `git_user_name` / `git_user_email`
in `ansible/group_vars/devboard.yml` (use the email of your GitHub account). Log in so you can push:

```bash
cd ~/devboard
gh auth login                       # GitHub.com -> HTTPS -> login with a browser code (scopes: repo, workflow)
gh auth setup-git                   # makes plain `git push` use that login; without it push asks for a password
```

Then point the files at your repo, region and (optionally) domain. Everything you can change is marked `# configure:`:

```bash
./scripts/configure.sh --repo shashankcodes-10/devboard --branch main --region us-west-2 --email YOUR_REAL_EMAIL
git add -A && git commit -m "configure for my environment" && git push
```

`--email` is the Let's Encrypt contact: use a **real address** (Let's Encrypt rejects `example.com`; it only matters from step 10 on,
but set it now). If the repo already has your address in `gitops/cert-manager/clusterissuers.yml`, the command changes nothing.
No domain yet? Skip `--domain`: the app is served over HTTP on the load balancer hostname. Add the domain in step 10.

> **Before every `git push` from this machine, run `git pull --rebase` first.** After each image build, CI (`bump.yml`) pushes a
> commit to `main`; your local clone does not have it, so a plain push is rejected as non-fast-forward.

**File naming: `.yml` only.** Every file in this repo ends in `.yml`; ArgoCD and the scripts rely on it.

## 4. Create the state bucket

```bash
cd terraform/bootstrap
terraform init
terraform apply                      # yes
terraform output -raw backend_hcl > ../backend.hcl
cd .. && terraform init -backend-config=backend.hcl
```

**You know it worked when** you see `Successfully configured the backend "s3"`. `backend.hcl` is git-ignored.
Commit `terraform/.terraform.lock.hcl` so provider versions are pinned.

## 5. Build the cluster

```bash
terraform plan                       # several dozen resources (VPC, EKS, node group, add-ons, IAM, ArgoCD, 2 secrets)
terraform apply                      # 15-20 minutes
$(terraform output -raw configure_kubectl)
```

**You know it worked when:**

```bash
kubectl get nodes                                    # 3 Ready
kubectl get storageclass                             # gp3 (default)
kubectl -n kube-system get pods | grep -E 'ebs-csi|metrics-server|pod-identity'
kubectl -n argocd get pods                           # Terraform installed ArgoCD too
```

> Terraform created the Secrets Manager secrets' **names**, not their **values**: that is step 6.
> If the first apply fails with a Kubernetes/Helm provider connection error, re-run `terraform apply`.

## 6. Set YOUR passwords

```bash
cd ~/devboard
./scripts/set-secrets.sh
```

It asks for each value (typing is hidden) and stores them in AWS Secrets Manager. They never touch Git or Terraform state.

| Prompt | Used for |
| --- | --- |
| Postgres username (default `devboard`) and database name (default `devboard`) | what the backend connects to |
| Postgres password | that user's password |
| Grafana admin password | login to Grafana (user `admin`) |

Want random passwords? `./scripts/set-secrets.sh --generate`. By hand (`$AWS_REGION` is set by Ansible, else export it):

```bash
aws secretsmanager put-secret-value --secret-id devboard/postgres --region "$AWS_REGION" \
  --secret-string "$(jq -nc --arg u 'devboard' --arg p 'DB_PW' --arg d 'devboard' '{username:$u, password:$p, dbname:$d}')"
aws secretsmanager put-secret-value --secret-id devboard/grafana --region "$AWS_REGION" \
  --secret-string "$(jq -nc --arg p 'GRAFANA_PW' '{username:"admin", password:$p}')"
```

**You know it worked when** the keys print and the values do not:

```bash
aws secretsmanager get-secret-value --secret-id devboard/postgres --query SecretString --output text | jq 'keys'
# ["dbname","password","username"]
```

> Postgres reads its password only when its volume is first created. Changing the secret later does **not** change the
> password inside an existing database and the backend stops connecting. Choose it once before the first deploy; to change it
> afterwards, delete the `data-postgres-0` PVC (this wipes the data).

## 7. Push

Done in step 3. If you changed anything since: `git pull --rebase && git push`. (`deploy.sh` warns about unpushed commits.)

---

### ══ HARD GATE ══

`scripts/deploy.sh` runs these checks first and stops at the first failure: kubeconfig for the cluster, nodes reachable, ArgoCD
installed, current branch on `origin`, every `repoURL` equal to your `origin`, every `targetRevision` equal to the branch, and both
secrets have a value. To see the same things yourself before you run it:

```bash
kubectl config current-context | grep devboard-eks
kubectl get nodes --no-headers | wc -l                                       # 3
git ls-remote --exit-code --heads origin main
aws secretsmanager get-secret-value --secret-id devboard/postgres >/dev/null && echo ok
aws secretsmanager get-secret-value --secret-id devboard/grafana  >/dev/null && echo ok
grep -rhoE 'repoURL: https://github.com/\S+' gitops/argocd | sort -u         # only YOUR repo
```

One more check, not in the script: the Envoy Gateway chart version it installs (`EG_VERSION` in `scripts/deploy.sh`) must exist.
If this command errors, install another version with `EG_VERSION=<version> ./scripts/deploy.sh`:

```bash
helm show chart oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 | head -3
```

---

## 8. Deploy the platform and the app

```bash
./scripts/deploy.sh                 # app from plain manifests (default)
./scripts/deploy.sh --mode helm     # or: app from the Helm chart
```

### Helm or plain manifests?

Both deploy the **same** thing (same resources, same names). For one app in one environment plain manifests are simpler.
Choose Helm if you will run several environments or want one `values.yaml`.

| | Plain manifests (`k8s/app`, default) | Helm chart (`helm/devboard`) |
| --- | --- | --- |
| HTTPS on/off | `k8s/gateway-http` or `k8s/gateway-https` (configure.sh switches it) | one flag, `gateway.hostname` |
| Image bump by CI | edits the three `image:` lines | edits the three `tag:` lines in `values.yaml` |

**Switching later** is safe: `kubectl apply -f gitops/argocd/devboard-helm.yml`. It has the same name, so ArgoCD takes the
resources over. Never apply both files.

It is idempotent (safe to re-run) and does this:

| # | Step | Manual equivalent |
| --- | --- | --- |
| 1 | Envoy Gateway + GatewayClass `envoy` (NLB) | `helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 -n envoy-gateway-system --create-namespace --wait`, then `kubectl apply -f gitops/gateway/gatewayclass.yml` |
| 2 | Platform app-of-apps | `kubectl apply -f gitops/argocd/platform.yml` |
| 3 | Waits for ESO, then **applies** the `ClusterSecretStore` (your region, from `terraform.tfvars`) and waits for it, then waits for cert-manager | `sed "s|__REGION__|us-west-2|" scripts/templates/cluster-secret-store.yml \| kubectl apply -f -` |
| 4 | The application | `kubectl apply -f gitops/argocd/devboard-raw.yml` (or `devboard-helm.yml`) |
| 5 | Waits, prints status and the load balancer address | |

Envoy Gateway goes first because it installs the Gateway API CRDs that cert-manager checks for at startup.

**You know it worked when:**

```bash
kubectl -n argocd get applications                       # platform + children + devboard, all Synced/Healthy (a few minutes)
kubectl get clustersecretstore aws-secrets-manager       # READY True
kubectl -n devboard get externalsecret devboard-secret   # SecretSynced
kubectl -n devboard get pvc                              # Bound, not Pending
kubectl -n devboard get pods
```

> `CreateContainerConfigError` for the first 30-60 seconds is **expected** (pods start before ESO has produced the Secret).
> Do not continue until the `ClusterSecretStore` is Ready: it proves the region, the Pod Identity association and the IAM policy.

ArgoCD UI (not public):

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n argocd port-forward svc/argocd-server 8080:80        # http://localhost:8080, user admin
```

## 9. Open the app and smoke test

```bash
ADDR=$(kubectl -n devboard get gateway devboard-gateway -o jsonpath='{.status.addresses[0].value}')
echo "$ADDR"                     # appears after 2-3 min; the NLB needs a bit longer to answer
curl -s -o /dev/null -w '%{http_code}\n' "http://$ADDR/"                 # 200 (the React app)
curl -s "http://$ADDR/api/tasks"                                         # JSON from the Go backend + Postgres
curl -s "http://$ADDR/api/ai/health"                                     # health JSON from the AI service
```

Ollama downloads its model (`llama3.2:1b`, ~1.3 GB) on first start and only turns Ready after that:

```bash
kubectl -n devboard logs deploy/ollama -c pull-model -f
kubectl -n devboard exec deploy/ollama -- ollama list
```

Then open `http://$ADDR/` in a browser, add a task, and use the AI assistant (summarise / ask). The first answer is slow while the
model loads into memory; replies stream, and the Gateway route allows up to 300 s.

> The load balancer is an AWS **NLB** (a hostname, never a fixed IP), so HTTPS uses a **CNAME**.

### Optional: DAST scan (OWASP ZAP), run by hand

There is no DAST workflow: Argo CD deploys the app, so the URL is only known now. Scan the live app from any machine with Docker
(your laptop; the EC2 machine has no Docker) once the smoke test above passes:

```bash
mkdir -p zap && chmod 777 zap     # the container writes its report here
docker run --rm -v "$PWD/zap:/zap/wrk:rw" -t ghcr.io/zaproxy/zaproxy:stable \
  zap-baseline.py -t "http://$ADDR" -r devboard-zap.html -I      # -I: report warnings without failing the run
```

**You know it worked when** the run ends with a `WARN-NEW / FAIL-NEW / PASS` summary and `zap/devboard-zap.html` exists.
Baseline is a passive scan (it only spiders and observes), safe for your own app. Typical findings are missing security headers
(CSP, `X-Frame-Options`) from the nginx config. Scan your own load balancer only. After HTTPS is on (step 10), scan
`https://<your-domain>` instead.

## 10. HTTPS on your own domain

Order matters: the DNS record cannot exist before the load balancer does, and the certificate cannot be issued before DNS resolves.

1. Set the domain and a real email, push, and re-apply the Application (it is applied by hand, so edits need a re-apply).
   From here on the app answers only on your domain; the bare load balancer hostname stops serving it:
   ```bash
   ./scripts/configure.sh --domain devboard.example.com --email YOUR_REAL_EMAIL
   git add -A && git commit -m "enable https" && git pull --rebase && git push
   kubectl apply -f gitops/argocd/devboard-raw.yml        # or devboard-helm.yml in Helm mode
   kubectl -n argocd annotate app devboard argocd.argoproj.io/refresh=hard --overwrite
   kubectl -n argocd annotate app cert-manager-config argocd.argoproj.io/refresh=hard --overwrite
   ```
2. Get the hostname and create the DNS record:
   ```bash
   kubectl -n devboard get gateway devboard-gateway -o jsonpath='{.status.addresses[0].value}'; echo
   ```
   | Type | Name | Value |
   | --- | --- | --- |
   | CNAME | `devboard` | the hostname above |

   **Do not continue until** `dig +short @8.8.8.8 devboard.example.com` returns the NLB and
   `curl -s -o /dev/null -w '%{http_code}\n' http://devboard.example.com/` returns **301** (the redirect to HTTPS; a 200 means the old HTTP gateway is still
   active: wait for ArgoCD to sync, or refresh the app). Let's Encrypt allows 5 failed validations per hostname per hour.
3. The first certificate comes from **staging** (browsers warn: expected):
   ```bash
   kubectl -n devboard get certificate,challenge        # READY True after ~1-2 min
   kubectl -n cert-manager get cm cert-manager -o jsonpath='{.data.config\.yaml}'   # must contain gatewayAPI: enabled: true
   ```
   If that flag is missing: `kubectl -n cert-manager rollout restart deploy cert-manager`.
4. Switch to a trusted certificate: set the issuer to `letsencrypt-prod` (raw: `cert-manager.io/cluster-issuer` in `k8s/gateway-https/gateway.yml`; Helm: `clusterIssuer` in `gitops/argocd/devboard-helm.yml`), then
   ```bash
   git add -A && git commit -m "use production certificate" && git pull --rebase && git push
   kubectl apply -f gitops/argocd/devboard-raw.yml        # or devboard-helm.yml
   kubectl -n argocd annotate app devboard argocd.argoproj.io/refresh=hard --overwrite
   kubectl -n argocd get app devboard                     # wait for Synced, so the Gateway carries the new issuer
   kubectl -n devboard delete certificate devboard-tls --ignore-not-found
   kubectl -n devboard delete secret devboard-tls --ignore-not-found
   kubectl -n devboard get certificate -w
   ```
   **You know it worked when** `curl -sI https://devboard.example.com/ | head -1` is `200` and the issuer does not say `(STAGING)`.
5. Plain HTTP on the domain now redirects (301) to HTTPS. Renewal is automatic.

## 11. Observability

Nothing is public. Open Grafana through a port-forward:

```bash
aws secretsmanager get-secret-value --secret-id devboard/grafana --query SecretString --output text | jq -r .password
kubectl -n observability port-forward svc/grafana 3000:80          # http://localhost:3000, user: admin
```

| Tool | Role | How you see it |
| --- | --- | --- |
| node-exporter | node CPU/memory/disk/network | Dashboards → *Node Exporter / Nodes* |
| cAdvisor | per-container CPU/memory (built into the kubelet) | Dashboards → *Kubernetes / Compute Resources / Pod* → `devboard` |
| Prometheus | metrics (nodes, kube-state, AI service via PodMonitor) | `kubectl -n observability port-forward svc/prometheus-operated 9090` → Status → Targets |
| Grafana | UI with Prometheus, Loki, Tempo datasources | port-forward above |
| Promtail → Loki | container logs | Explore → Loki → `{namespace="devboard", app="backend"}` |
| OpenTelemetry Collector → Tempo | traces from the backend and the AI service | Explore → Tempo → Search → service `backend` or `ai-service` |

**Prove it works** (generate traffic first, and ask the AI assistant a question):

- Prometheus targets `devboard/ai-service`, `node-exporter`, `kubelet` (incl. cadvisor), `kube-state-metrics` are **UP**.
- Query `ai_service_requests_total` returns series after the first AI call.
- A Loki query for the backend or frontend returns log lines.
- A Tempo search for `backend` shows a trace per request with one child span per SQL query; an AI call shows `ai-service` spans and its call to the backend's `/tasks` in the same trace.

**How traces are wired.** Both app services send OpenTelemetry traces to the collector:
the Python AI service through `opentelemetry-instrument` (zero code), the Go backend through `backend/tracing.go` (`otelgin` for
requests, `otelsql` for every SQL query). The manifests only set `OTEL_*` environment variables (`k8s/app/backend.yml`, `ai-service.yml`;
`helm/devboard/values.yaml`). Error logs from the backend carry `trace_id=...`, which Grafana turns into a link to Tempo. nginx exposes no
metrics or traces; its health comes from kube-state-metrics and its logs from Loki. Alertmanager is off (no receivers); the rules show
under Prometheus → Alerts.

> **Promtail is deprecated** upstream. It works today; the replacement is Grafana Alloy (`grafana/alloy` chart with
> `loki.source.kubernetes` + `loki.write` to `http://loki.observability.svc.cluster.local:3100/loki/api/v1/push`).

## 12. CI/CD

Push to `main` → your existing workflows build, scan and push `shashank971/devboard-*:sha-<7>` → `bump.yml` commits the new tag to
`k8s/app/*.yml` **and** `helm/devboard/values.yaml` (`[skip ci]`) → ArgoCD rolls it out. Roll back by reverting that commit.
If `main` is branch-protected, allow `github-actions[bot]` to push. On the EC2 machine, `git pull --rebase` before every push (CI commits to `main`). `terraform-ci.yml` lints `terraform/` on changes.
Never `kubectl edit` managed resources: `selfHeal` reverts them within minutes. Commit and push instead.

## 13. Tear it all down

There are **two layers**, destroyed separately:

| Layer | Folder | State | Removed by |
|---|---|---|---|
| main (cluster, VPC, ArgoCD, secrets) | `terraform/` | in the S3 bucket | `./scripts/destroy.sh` |
| bootstrap (the S3 state bucket) | `terraform/bootstrap/` | local file `terraform/bootstrap/terraform.tfstate` | `./scripts/destroy.sh --bootstrap` or `--bootstrap-only` |

The load balancer and EBS volumes were not created by Terraform, so `terraform destroy` alone stalls on the VPC.

```bash
./scripts/destroy.sh                   # main only; the state bucket stays
./scripts/destroy.sh --bootstrap       # main, then the state bucket
./scripts/destroy.sh --bootstrap-only  # main is already gone: just the state bucket
```

All three ask you to type the cluster name. The script deletes the ArgoCD applications, then the namespaces (removing the NLB and
volumes), waits until no LoadBalancer or PVC is left, uninstalls Envoy Gateway, checks for orphans and runs `terraform destroy`.
The bootstrap step refuses to run while the main state still lists resources. If you lost `terraform/bootstrap/terraform.tfstate`
the script prints the `terraform import` that re-adopts the bucket.

Afterwards delete the **DNS CNAME** and terminate the EC2 machine (created by hand). **Nothing is billing when these are empty:**

```bash
aws eks list-clusters --region "$AWS_REGION"
aws ec2 describe-volumes --region "$AWS_REGION" --filters Name=status,Values=available --query 'Volumes[].VolumeId'
aws elbv2 describe-load-balancers --region "$AWS_REGION" --query 'LoadBalancers[].LoadBalancerName'
aws secretsmanager list-secrets --region "$AWS_REGION" --query 'SecretList[].Name'
aws s3api list-buckets --query "Buckets[?starts_with(Name, 'devboard-tfstate')].Name"    # [] after --bootstrap
```

## 14. Troubleshooting

| Symptom | Check / fix |
| --- | --- |
| `deploy.sh`: "repoURL differs" / "targetRevision" | `./scripts/configure.sh --repo USER/devboard --branch main`, commit, push |
| ArgoCD `ComparisonError` / app `Unknown` | branch not pushed, or `repoURL`/`targetRevision` wrong. `kubectl -n argocd logs deploy/argocd-repo-server --tail=50`, then `kubectl -n argocd annotate app <name> argocd.argoproj.io/refresh=hard --overwrite` |
| Pods `CreateContainerConfigError` > 2 min | `kubectl -n devboard describe externalsecret devboard-secret`; `kubectl get clustersecretstore aws-secrets-manager -o yaml`; `kubectl -n external-secrets logs deploy/external-secrets`. Causes: step 6 not run; `aws_region` in `terraform.tfvars` differs from the secrets' region (re-run `./scripts/deploy.sh`); Pod Identity missing (`AccessDeniedException`) |
| Backend `CrashLoopBackOff`, logs say password authentication failed | The Postgres secret was changed after the volume was first created (step 6 warning). Restore the old password, or delete PVC `data-postgres-0` (wipes data) |
| Backend stuck in `Init:0/1` | Postgres is not up: `kubectl -n devboard describe pod postgres-0`; `kubectl -n devboard get pvc` |
| Frontend `CrashLoopBackOff`: `host not found in upstream` | nginx resolves `backend` and `ai-service` at start. It heals once those Services exist: `kubectl -n devboard get svc` |
| AI answers fail / 503 | `kubectl -n devboard get pods -l app=ollama` (model still downloading?); `kubectl -n devboard logs deploy/ai-service`. The AI tier failing never affects the task board |
| AI answer cut off after 15 s | an old Gateway route without `timeouts.request: 300s`; re-sync the app |
| PVC `Pending` | `kubectl get storageclass` (gp3 default?); `kubectl -n kube-system get pods | grep ebs-csi` |
| Pods `Pending` insufficient cpu/memory | raise `node_instance_type` / `node_desired_count` in `terraform.tfvars`, `terraform apply` |
| Ollama `OOMKilled` | a bigger model needs more memory: raise the `ollama` limits in `k8s/app/ollama.yml` (and `helm/devboard/values.yaml`) |
| Gateway has no address after 5 min | `kubectl -n devboard describe gateway devboard-gateway`; `kubectl -n envoy-gateway-system get pods,svc` |
| App Application `ComparisonError` about PodMonitor/ExternalSecret | CRDs not there yet; it retries by itself, or Sync once Prometheus/ESO are Healthy |
| Certificate stuck | `kubectl -n devboard describe certificate,challenge`; DNS not propagated; cert-manager started before Envoy Gateway (restart it, step 10.3); `rateLimited` → wait an hour, use staging |
| Loki / Tempo have no pods, app shows `Sync: Unknown` | The chart failed to **render**: `kubectl -n argocd get app observability-loki -o jsonpath='{.status.conditions[*].message}'`. Loki needs `backend/read/write.replicas: 0` in `loki-values.yml`; Tempo must **not** set `receivers.jaeger: null`. Push, then refresh the app |
| No traces | Tempo must be Ready; `kubectl -n observability logs deploy/otel-collector`; `kubectl -n devboard exec deploy/backend -- env | grep OTEL` |
| Nothing you change sticks | `selfHeal: true`: commit and push instead of `kubectl edit` |
| `terraform apply` helm/kubernetes provider error on the first run | re-run; the providers connect to a cluster created in the same run |

## 15. Things to know

- **Not validated end to end.** Terraform, the Helm chart, manifests and scripts were checked for syntax and structure
  (`terraform fmt`, YAML schemas for the core Kubernetes objects, `shellcheck`, `ansible --syntax-check`, `actionlint`, and a render
  comparison of the Helm chart against the plain manifests). `terraform validate/plan`, `helm lint/template` and a real deploy were
  **not** run. Expect to fix a detail or two on the first run (usually a chart value key); `terraform-ci.yml` runs `validate`/`tflint` on push.
- Secrets live only in AWS Secrets Manager. The old `k8s/secret.yml`, RBAC/dashboard files and the hostPath PV are gone on purpose.
- The Postgres init SQL exists three times: `init/postgres/*.sql` (docker-compose), `k8s/app/postgres-init.yml` and
  `helm/devboard/files/*.sql`. If you change the schema, update all three. It only runs on an empty data volume.
- Chart versions are pinned in `gitops/argocd/platform/*.yml` and `terraform/variables.tf` / `argocd.tf`; bump them by hand.
- Grafana and ArgoCD stay private (port-forward). Exposing them is deliberately not part of this setup.
- The backend runs one replica; the frontend scales with the HPA (2-6).