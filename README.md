# Project 7 — Container Security Scanning Pipeline

**Docker · GitHub Actions · Trivy · Azure Container Registry · AKS · Azure Policy · Microsoft Entra ID**

## 🎥 YouTube walkthrough

> **Watch the live project walkthrough:** [ADD YOUR YOUTUBE VIDEO LINK HERE](https://youtu.be/W_2Qz3aHzkY)


This project demonstrates **shift-left container security** and **deployment-time governance** using a standalone Azure lab. A GitHub Actions pipeline builds a container image, scans it using Trivy, and **blocks publishing on CRITICAL vulnerabilities**. When the image passes, GitHub Actions uses **OpenID Connect (OIDC)** to authenticate to Azure and pushes the image to a private Azure Container Registry (ACR). An Azure Policy assignment on an Azure Kubernetes Service (AKS) cluster then rejects Pods referencing images outside that approved registry.

## Business problem

Organizations need to prevent known vulnerable container images from progressing through CI/CD, while also restricting where Kubernetes workloads obtain their images. This lab implements two complementary controls:

| Control | Stage | Enforcement |
|---|---|---|
| Trivy image vulnerability scan | Build / CI | GitHub Actions fails when Trivy detects **CRITICAL** known vulnerabilities; image is not pushed by the workflow. |
| Azure Policy built-in **Kubernetes cluster containers should only use allowed images** | AKS Pod admission | Gatekeeper rejects Pods using image references outside the approved ACR. |

> **Security boundary:** Registry allowlisting does **not** prove an image passed the pipeline. A person with separate ACR push permission could publish an unscanned image to the same registry. Stronger supply-chain assurance needs image signing/provenance verification, restricted publishing rights, and continuous rescanning.

## Architecture

```mermaid
flowchart LR
    A[GitHub repository] --> B[GitHub Actions: Docker build]
    B --> C[Trivy image scan]
    C -->|CRITICAL findings| X[Fail pipeline / no push]
    C -->|No blocking findings| D[OIDC: Microsoft Entra ID]
    D --> E[Azure Container Registry]
    E --> F[AKS workload]
    P[Azure Policy + Gatekeeper] -->|Deny unapproved registry references| F
```

## Technologies

- **Docker** — packages the sample Python HTTP service.
- **Trivy** — scans operating-system and language dependencies and produces a JSON report.
- **GitHub Actions** — automates build, scan, publish, and report-artifact retention.
- **Microsoft Entra ID / GitHub OIDC** — avoids stored long-lived cloud credentials.
- **ACR** — stores images that have passed the publishing workflow.
- **AKS** — runs the approved container.
- **Azure Policy + Gatekeeper** — enforces registry restrictions at Kubernetes Pod admission.

## Repository layout

```text
container-security-scanning-pipeline/
├── app/
│   └── server.py
├── .github/
│   └── workflows/
│       └── container-security.yml
├── policy/
│   └── allowed-images-params.json
├── docs/
│   └── security-findings.md       # optional: recorded observations and evidence
├── Dockerfile
├── .dockerignore
├── .gitignore
├── PROJECT_COMMANDS.md           # step-by-step setup and cleanup
└── README.md
```

**Start here:** [PROJECT_COMMANDS.md](PROJECT_COMMANDS.md) contains the full Git Bash commands, sample application, Dockerfile, workflow YAML, policy assignment, validation tests, Git commands, troubleshooting, and cleanup steps. It also creates the other project files if they are not already present.

## Prerequisites

- Windows with **Git Bash**, Git, Docker Desktop (running), Azure CLI, `kubectl`, and optionally VS Code.
- A GitHub account and an Azure subscription.
- Permissions to create resource groups, ACR and AKS, Entra applications/service principals, Azure RBAC assignments, and policy assignments.
- Sufficient AKS VM quota in the selected region (example: **Canada Central**).

**Cost warning:** AKS nodes/disks and ACR incur charges. Delete lab resources when finished.

## Build and run overview

1. Follow **Steps 1–4** in [PROJECT_COMMANDS.md](PROJECT_COMMANDS.md) to set up the application, build the Docker image, and create a standalone Azure resource group and registry.
2. Follow **Steps 5–8** to create the GitHub repository, configure the dedicated Entra application, federated credential, `AcrPush` role, repository variables, and the GitHub Actions workflow.
3. Push to `main`. The workflow creates a Trivy JSON report, enforces a **CRITICAL-only** failure gate, and pushes the image only if the scan passes.
4. Follow **Step 9** to test and remediate a deliberately outdated base image in a **pull request**. A failing PR check does not by itself block merging: configure an enforced required-status-check ruleset on `main`.
5. Follow **Steps 10–12** to create AKS, apply the Azure Policy allowed-registry assignment, verify a Docker Hub Pod is rejected, and deploy the approved ACR image.
6. Collect evidence and follow **Step 14** for full cleanup (including the separate Entra application).

## Remediation note: Debian 12 → Debian 13

During this project, Trivy reported two **CRITICAL** findings from a Debian 12 (`bookworm`) base image:

| CVE | OS package | Observed result |
|---|---|---|
| `CVE-2025-7458` | `libsqlite3-0` | CRITICAL in the recorded Debian 12 scan. |
| `CVE-2023-45853` | `zlib1g` | CRITICAL; reported `will_not_fix` in the recorded Debian 12 scan. |

The working tutorial uses **`python:3.15-slim-trixie`** (Debian 13) instead. This is a **remediation candidate**, not a guarantee that future scans will always be free of findings. Keep Trivy's `exit-code: '1'`, `severity: CRITICAL`, and `ignore-unfixed: false`; investigate any new blocking findings instead of silently ignoring them.

## Security validation / evidence checklist

Use actual run results; **do not mark outcomes as complete before testing**.

- [ ] Docker image builds locally and `/health` responds on port 8080.
- [ ] GitHub Actions publishes `trivy-results.json` as a workflow artifact.
- [ ] Deliberately vulnerable pull request fails the CRITICAL gate **if the current database reports blocking CVEs**.
- [ ] Updated base image passes the Trivy gate (record actual result).
- [ ] Main-branch publish uses OIDC and writes the image to the dedicated ACR.
- [ ] AKS reports the Azure Policy add-on enabled and the Gatekeeper constraint present.
- [ ] Attempted `docker.io/library/nginx:latest` Pod is **denied** by admission.
- [ ] Approved image from the project's ACR reaches `Running` in AKS.
- [ ] `/health` responds when port-forwarding the AKS Deployment.
- [ ] All Azure lab resources and dedicated identity are cleaned up.

Suggested proof: GitHub Actions failure/success screenshots, Trivy artifact/report, ACR repository/tag, Azure Policy assignment settings, Kubernetes denial event, successful Pod/health response.

## Troubleshooting highlights

| Symptom | Where to check |
|---|---|
| `AADSTS700213` | The federated credential's exact `repo:OWNER/REPO:ref:refs/heads/main` subject; avoid an unintended GitHub environment subject. |
| `denied` on image push | The publishing principal has `AcrPush` at ACR scope; registry is in **RBAC** (not ABAC repository) mode. |
| `ImagePullBackOff` on AKS | The image tag and the AKS kubelet identity's `AcrPull` permissions. |
| Unapproved Pod is admitted | Policy assignment sync, `Deny` effect, non-excluded namespace, Gatekeeper constraints; do not assume policy works just because it was created. |
| Deployment created but no Pods | Inspect ReplicaSet events; Pod admission can fail after Deployment creation. |
| Trivy reports CRITICAL findings | Inspect affected OS/dependency packages and fixed versions; remediate the image. |

## Scope and limitations

- This lab enforces a Kubernetes **image-reference allowlist**, not a universal Azure-wide registry restriction.
- The policy applies to AKS Pod admission in selected non-system namespaces; exempt system namespaces are deliberately configured.
- The pipeline blocks known **CRITICAL** findings at scan time, but it is not a guarantee that an image is vulnerability-free forever.
- Images are tagged with the Git SHA. Production deployments should additionally pin **immutable image digests** and validate signatures/provenance.
- This is a **standalone lab**; it does not use resources from other projects.

## Useful references

- [Trivy GitHub Action](https://github.com/aquasecurity/trivy-action)
- [GitHub Actions to Azure using OIDC](https://learn.microsoft.com/en-us/azure/developer/github/connect-from-azure-openid-connect)
- [Azure Policy for AKS](https://learn.microsoft.com/en-us/azure/aks/use-azure-policy)
- [Microsoft built-in allowed-images policy](https://github.com/Azure/azure-policy/blob/master/built-in-policies/policyDefinitions/Kubernetes/ContainerAllowedImages.json)
- [ACR RBAC vs ABAC permissions](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-rbac-abac-repository-permissions)

---

**Project 7 | Azure Cloud Security • DevSecOps • Container Supply Chain Security**
