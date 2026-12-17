# Project 7 — Complete Project Commands (Git Bash)

**Docker + Trivy + GitHub Actions + ACR + AKS + Azure Policy**

> This is a **standalone lab**: create new resources instead of reusing resources from previous projects. Run commands from **Windows Git Bash** unless a section says to use the GitHub UI. Commands here are instructions; they do not automatically execute. Replace placeholders such as `<YOUR_GITHUB_USERNAME>` before running. **Azure resources cost money** until deleted.
>
> The current base-image choice is **`python:3.15-slim-trixie`** (Debian 13), following remediation of the Debian 12 Trivy findings. Keep the vulnerability gate enabled.

## Step 1 — Verify prerequisites and sign in

```bash
# Required: Azure CLI, Git, Docker Desktop engine, kubectl.
az version
git --version
docker --version
docker info
kubectl version --client

# Interactive Microsoft Entra authentication (MFA may be required).
az login
az account show --output table

# If needed: choose the subscription explicitly.
# az account set --subscription "<YOUR_SUBSCRIPTION_ID>"
```

## Step 2 — Create your new project and persist lab variables

```bash
cd ~
mkdir -p container-security-scanning-pipeline
cd container-security-scanning-pipeline
mkdir -p app .github/workflows policy docs

# Git Bash: prevent MSYS from converting Azure resource IDs into Windows paths.
export MSYS_NO_PATHCONV=1

# Set the actual GitHub owner before creating the federated identity.
export GH_OWNER="<YOUR_GITHUB_USERNAME>"
export GH_REPO="container-security-scanning-pipeline"
export RG="rg-container-security-p7"
export LOCATION="canadacentral"
export AKS="aks-container-security-p7"
export NS="container-security-demo"
export IMAGE_REPO="secure-web"
export APP_NAME="app-container-security-p7"
export POLICY_ASSIGNMENT="deny-unapproved-images-p7"
export ACR_NAME="acrp7${RANDOM}${RANDOM}"   # globally unique; generated ONCE

export SUB_ID=$(az account show --query id -o tsv)
export TENANT_ID=$(az account show --query tenantId -o tsv)

# Save the generated ACR name and other lab values across terminal sessions.
# This file stays local and must NOT be committed.
cat > .p7-env <<EOF_ENV
export MSYS_NO_PATHCONV=1
export GH_OWNER="$GH_OWNER"
export GH_REPO="$GH_REPO"
export RG="$RG"
export LOCATION="$LOCATION"
export AKS="$AKS"
export NS="$NS"
export IMAGE_REPO="$IMAGE_REPO"
export APP_NAME="$APP_NAME"
export POLICY_ASSIGNMENT="$POLICY_ASSIGNMENT"
export ACR_NAME="$ACR_NAME"
export SUB_ID="$SUB_ID"
export TENANT_ID="$TENANT_ID"
EOF_ENV

# On a NEW Git Bash session, load the saved values:
# source .p7-env

cat > .gitignore <<'EOF_IGNORE'
.p7-env
.env
*.tfstate
*.tfstate.backup
trivy-results.json
__pycache__/
*.pyc
EOF_IGNORE

printf 'GitHub: %s/%s\nResource group: %s\nACR: %s\n' \
  "$GH_OWNER" "$GH_REPO" "$RG" "$ACR_NAME"
```

> **Important:** Do **not** rerun Step 2 to recover values in a later terminal session; it generates a different registry name. Use `source .p7-env` instead. Verify that you replaced `<YOUR_GITHUB_USERNAME>` before proceeding.

## Step 3 — Create the sample Python app and hardened Dockerfile

```bash
cat > app/server.py <<'EOF_APP'
from http.server import BaseHTTPRequestHandler, HTTPServer
import json

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", "/health"):
            body = json.dumps({
                "application": "container-security-demo",
                "status": "healthy"
            }).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_error(404)

if __name__ == "__main__":
    print("Listening on port 8080", flush=True)
    HTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
EOF_APP

cat > Dockerfile <<'EOF_DOCKER'
# Debian 13 (Trixie) version selected after Debian 12 CVE investigation.
FROM python:3.15-slim-trixie
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1
WORKDIR /app
COPY app/server.py /app/server.py
# Run application without root privileges.
USER 10001:10001
EXPOSE 8080
CMD ["python", "/app/server.py"]
EOF_DOCKER

cat > .dockerignore <<'EOF_DOCKERIGNORE'
.git
.github
.p7-env
.env
README.md
PROJECT_COMMANDS.md
docs
policy
*.pyc
__pycache__
EOF_DOCKERIGNORE

# Pull latest base image layers and build a fresh local image.
docker build --pull --no-cache -t container-p7:local .

# Verify Debian base distribution.
docker run --rm --entrypoint cat container-p7:local /etc/os-release

# Test the app on localhost.
docker run -d --name container-p7-test -p 8080:8080 container-p7:local
curl http://localhost:8080/health

# Stop the local test container; it is no longer needed.
docker stop container-p7-test
docker rm container-p7-test
```

Expected health response: `{"application": "container-security-demo", "status": "healthy"}`. If the base image itself has new CRITICAL findings, investigate/remediate rather than disabling scanning.

## Step 4 — Create an independent Azure resource group and private registry

```bash
az group create \
  --name "$RG" \
  --location "$LOCATION" \
  --tags Project=ContainerSecurity Environment=Lab

# Explicit rbac mode keeps AcrPush/AcrPull roles compatible with this tutorial.
az acr create \
  --resource-group "$RG" \
  --name "$ACR_NAME" \
  --sku Basic \
  --role-assignment-mode rbac \
  --admin-enabled false

export ACR_ID=$(az acr show --name "$ACR_NAME" --query id -o tsv)
export ACR_LOGIN_SERVER=$(az acr show --name "$ACR_NAME" --query loginServer -o tsv)

az acr show --name "$ACR_NAME" \
  --query '{Name:name,LoginServer:loginServer,RoleAssignmentMode:roleAssignmentMode}' \
  -o table

echo "$ACR_LOGIN_SERVER"

# Keep important resource IDs and the real login server for later sessions.
printf 'export ACR_ID="%s"\nexport ACR_LOGIN_SERVER="%s"\n' \
  "$ACR_ID" "$ACR_LOGIN_SERVER" >> .p7-env
```

ACR may have a DNS-name label suffix on some configurations. Always use the real `ACR_LOGIN_SERVER`, not a guessed `${ACR_NAME}.azurecr.io` host when deploying or publishing.

## Step 5 — Create GitHub repository and dedicated Entra app for publishing

In GitHub: create a new **empty** repository named `container-security-scanning-pipeline` (no starter README). Then in Git Bash:

```bash
# New lab-specific app registration and service principal.
export APP_ID=$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)
export SP_OBJECT_ID=$(az ad sp create --id "$APP_ID" --query id -o tsv)

printf 'Client ID: %s\nService principal object ID: %s\n' "$APP_ID" "$SP_OBJECT_ID"

# Save only the lab-specific IDs so cleanup can work in a new session.
printf 'export APP_ID="%s"\nexport SP_OBJECT_ID="%s"\n' \
  "$APP_ID" "$SP_OBJECT_ID" >> .p7-env

# Least-privilege push role at the dedicated ACR scope, not the subscription.
az role assignment create \
  --assignee-object-id "$SP_OBJECT_ID" \
  --assignee-principal-type ServicePrincipal \
  --role AcrPush \
  --scope "$ACR_ID"

az role assignment list --assignee "$SP_OBJECT_ID" \
  --scope "$ACR_ID" \
  --query '[].{Role:roleDefinitionName,Scope:scope}' -o table
```

> **AuthorizationFailed?** Your signed-in Azure identity needs appropriate role-assignment permission at the ACR scope. **AADSTS700213?** Usually indicates incorrect GitHub OIDC subject configuration; see next step. Changes to RBAC can take time to propagate.

## Step 6 — Establish OIDC trust for GitHub main branch

```bash
# Temporary file avoids quoting JSON directly in Git Bash.
export FED_FILE="$(mktemp)"

cat > "$FED_FILE" <<EOF_FED
{
  "name": "github-main-p7",
  "issuer": "https://token.actions.githubusercontent.com",
  "subject": "repo:${GH_OWNER}/${GH_REPO}:ref:refs/heads/main",
  "audiences": ["api://AzureADTokenExchange"]
}
EOF_FED

cat "$FED_FILE"  # verify owner, repository and main branch!
az ad app federated-credential create --id "$APP_ID" --parameters @"$FED_FILE"
rm -f "$FED_FILE"

az ad app federated-credential list --id "$APP_ID" \
  --query '[].{Name:name,Subject:subject,Issuer:issuer}' -o table
```

In **GitHub → Settings → Secrets and variables → Actions → Variables**, add **repository variables** (not client secrets):

| Name | Value to paste from Git Bash |
|---|---|
| `AZURE_CLIENT_ID` | `echo "$APP_ID"` |
| `AZURE_TENANT_ID` | `echo "$TENANT_ID"` |
| `AZURE_SUBSCRIPTION_ID` | `echo "$SUB_ID"` |
| `ACR_LOGIN_SERVER` | `echo "$ACR_LOGIN_SERVER"` |
| `ACR_NAME` | `echo "$ACR_NAME"` |

No stored Azure client secret or ACR admin password is required. This trust is only for `repo:OWNER/REPO:ref:refs/heads/main`; an environment-scoped GitHub token has a *different* subject.

## Step 7 — Create the GitHub Actions security pipeline

```bash
cat > .github/workflows/container-security.yml <<'EOF_WORKFLOW'
name: Container Security - Build Scan Publish

on:
  pull_request:
    branches: [main]
  push:
    branches: [main]

permissions:
  contents: read
  id-token: write

jobs:
  build-scan-publish:
    name: Build Scan Publish
    runs-on: ubuntu-24.04
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4

      # Build before logging into a registry.
      - name: Build Docker image
        run: docker build --pull -t "secure-web:${GITHUB_SHA}" .

      # Generate a JSON report including all severities; this step does not gate.
      - name: Generate Trivy vulnerability report
        uses: aquasecurity/trivy-action@v0.36.0
        with:
          scan-type: image
          image-ref: secure-web:${{ github.sha }}
          scanners: vuln
          vuln-type: os,library
          format: json
          output: trivy-results.json
          severity: UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL
          ignore-unfixed: false
          exit-code: '0'
          timeout: 10m

      - name: Upload vulnerability report
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: trivy-results
          path: trivy-results.json
          if-no-files-found: warn
          retention-days: 30

      # Critical vulnerabilities cause this job to FAIL, stopping the push.
      - name: Block CRITICAL vulnerabilities
        uses: aquasecurity/trivy-action@v0.36.0
        with:
          scan-type: image
          image-ref: secure-web:${{ github.sha }}
          scanners: vuln
          vuln-type: os,library
          format: table
          severity: CRITICAL
          ignore-unfixed: false
          exit-code: '1'
          timeout: 10m
          skip-setup-trivy: true

      - name: Azure login using OIDC
        if: github.event_name == 'push' && github.ref == 'refs/heads/main'
        uses: azure/login@v2
        with:
          client-id: ${{ vars.AZURE_CLIENT_ID }}
          tenant-id: ${{ vars.AZURE_TENANT_ID }}
          subscription-id: ${{ vars.AZURE_SUBSCRIPTION_ID }}

      - name: Push image to Azure Container Registry
        if: github.event_name == 'push' && github.ref == 'refs/heads/main'
        env:
          ACR_NAME: ${{ vars.ACR_NAME }}
          ACR_LOGIN_SERVER: ${{ vars.ACR_LOGIN_SERVER }}
        run: |
          # Use actual registry RESOURCE NAME for Azure CLI login.
          # Login server may include an auto-generated DNS hash suffix.
          az acr login --name "$ACR_NAME"
          docker tag "secure-web:${GITHUB_SHA}" \
            "${ACR_LOGIN_SERVER}/secure-web:${GITHUB_SHA}"
          docker push "${ACR_LOGIN_SERVER}/secure-web:${GITHUB_SHA}"
EOF_WORKFLOW
```

**Behavior:** PR → build + scan, no push. `main` push → build + scan + OIDC + push if Trivy finds **no CRITICAL** vulnerabilities. The image is *not* pushed before the vulnerability scan. A scan tool failure also fails the job.

## Step 8 — Push the project to GitHub and verify ACR

```bash
git init
git branch -M main
git add .
git commit -m "Project 7: secure container scanning and Azure policy lab"

# First push to a new EMPTY GitHub repository.
git remote add origin "https://github.com/${GH_OWNER}/${GH_REPO}.git"
git push -u origin main

# Then in GitHub, open Actions > Container Security - Build Scan Publish.
# Download the 'trivy-results' artifact from the workflow run.

# After a successful main-branch run:
az acr repository list --name "$ACR_NAME" -o table
az acr repository show-tags --name "$ACR_NAME" --repository secure-web -o table
```

If Trivy reports any CRITICAL vulnerabilities, **do not** disable the check. Investigate the CVE, impacted package, fixed version, and whether the image is actually affected. Record findings before remediation. The image is only published after the scan passes.

## Step 9 — Prove vulnerability blocking (controlled pull request test)

```bash
# From main, make a test branch. Do NOT push deliberately vulnerable code to main.
git switch -c test/vulnerable-image

# In Dockerfile, TEMPORARILY replace the first line with:
# FROM python:3.8-bullseye
# Python 3.8 is outdated: the finding count depends on the current Trivy DB.

git add Dockerfile
git commit -m "Test Trivy gate with outdated Python base image"
git push -u origin test/vulnerable-image
```

Create a **pull request to `main`**. Check the `Block CRITICAL vulnerabilities` job step. If it fails on a reported CRITICAL finding, capture a screenshot as evidence. If it does not fail, document that fact and select a verified vulnerable test fixture; do not invent scan findings.

Then restore the Dockerfile's first line to `FROM python:3.15-slim-trixie`, and run:

```bash
git add Dockerfile
git commit -m "Remediate vulnerable base image with Debian 13"
git push
```

In GitHub, create an **enforced main-branch ruleset** requiring the `Build Scan Publish` status check and a pull request before merge (where your plan/repository permissions support it). A red CI result alone does **not** always prevent merging. Merge the remediated PR; the `main` workflow will rerun and publish if the Trivy gate passes.

```bash
git switch main
git pull --ff-only origin main
```

## Step 10 — Create AKS and enable the Azure Policy add-on

```bash
# Ensure Step 4 succeeded and the workflow has published a valid image.
# Note: AKS worker VMs/disks incur charges even with --tier free.
az aks create \
  --resource-group "$RG" \
  --name "$AKS" \
  --location "$LOCATION" \
  --node-count 1 \
  --node-vm-size Standard_D2s_v5 \
  --enable-managed-identity \
  --enable-addons azure-policy \
  --attach-acr "$ACR_ID" \
  --tier free \
  --generate-ssh-keys

az aks get-credentials --resource-group "$RG" --name "$AKS" --overwrite-existing
kubectl get nodes

az aks show --resource-group "$RG" --name "$AKS" \
  --query addonProfiles.azurepolicy -o jsonc

kubectl get pods -n gatekeeper-system
kubectl get pods -n kube-system

# Verify the kubelet's pull permission to the registry.
az role assignment list --scope "$ACR_ID" \
  --query '[].{Role:roleDefinitionName,Principal:principalId}' -o table
```

If the VM SKU is unavailable or your quota is insufficient, check supported alternative node sizes or choose another supported region, instead of rerunning a known-failing command. ACR attachment uses `AcrPull` for the `rbac` registry mode used here.

## Step 11 — Assign policy: allow only images from this ACR

```bash
export POLICY_DEF_ID="/providers/Microsoft.Authorization/policyDefinitions/febd0533-8e55-448f-b837-bd0e06f16469"
export RG_ID=$(az group show --name "$RG" --query id -o tsv)

# Validate that this built-in Kubernetes policy is present.
az policy definition show \
  --name "febd0533-8e55-448f-b837-bd0e06f16469" \
  --query '{Name:displayName,Mode:mode}' -o table

# Derive the allowlist from the ACTUAL login server (escapes dots for regex).
# Avoid allowing all *.azurecr.io registries.
export ACR_REGEX_HOST=$(printf '%s' "$ACR_LOGIN_SERVER" | sed 's/[.]/[.]/g')

cat > policy/allowed-images-params.json <<EOF_POLICY
{
  "effect": { "value": "Deny" },
  "allowedContainerImagesRegex": {
    "value": "^${ACR_REGEX_HOST}/.+$"
  },
  "excludedNamespaces": {
    "value": [
      "kube-system",
      "gatekeeper-system",
      "azure-arc",
      "azure-extensions-usage-system"
    ]
  }
}
EOF_POLICY

cat policy/allowed-images-params.json

az policy assignment create \
  --name "$POLICY_ASSIGNMENT" \
  --display-name "Deny Unapproved Container Registries" \
  --description "Only allow AKS workload images from the Project 7 ACR" \
  --scope "$RG_ID" \
  --policy "$POLICY_DEF_ID" \
  --params @policy/allowed-images-params.json \
  --enforcement-mode Default

az policy assignment show \
  --name "$POLICY_ASSIGNMENT" --scope "$RG_ID" \
  --query '{Name:name,Effect:parameters.effect.value,Regex:parameters.allowedContainerImagesRegex.value}' \
  -o jsonc

kubectl get constrainttemplates
kubectl get constraints
```

**Policy may take time to synchronize.** Confirm Gatekeeper has the allowed-images constraint in place before claiming that blocking works. The policy evaluates **Pods**, so `kubectl create deployment` may succeed even when its child Pods are denied.

## Step 12 — Test denied and permitted deployments

```bash
kubectl create namespace "$NS"

# NEGATIVE TEST: image outside approved ACR must be rejected by admission.
kubectl run unapproved-nginx \
  --image=docker.io/library/nginx:latest \
  --restart=Never \
  --namespace "$NS"

# An admission Forbidden error is the expected result.
# If the pod is admitted, the test FAILED: investigate policy synchronization.
kubectl delete pod unapproved-nginx -n "$NS" --ignore-not-found

# POSITIVE TEST: list tags of an image that passed the main-branch scan.
az acr repository show-tags --name "$ACR_NAME" \
  --repository "$IMAGE_REPO" -o table

# Replace this placeholder with the ACTUAL SHA from ACR.
export IMAGE_TAG="<PUBLISHED_GIT_COMMIT_SHA>"
export APPROVED_IMAGE="${ACR_LOGIN_SERVER}/${IMAGE_REPO}:${IMAGE_TAG}"

echo "$APPROVED_IMAGE"
kubectl create deployment secure-web --image="$APPROVED_IMAGE" -n "$NS"
kubectl rollout status deployment/secure-web -n "$NS"
kubectl get pods -n "$NS"
```

Test the running service. In **terminal 1**:

```bash
kubectl port-forward deployment/secure-web 8080:8080 -n "$NS"
```

In **terminal 2**:

```bash
curl http://localhost:8080/health
```

Return to terminal 1 and press `Ctrl+C` to stop port forwarding. Capture the rejection and successful Pod/health evidence.

## Step 13 — Troubleshooting and evidence commands

```bash
# Azure RBAC on registry and status of attached kubelet identity.
az aks show --resource-group "$RG" --name "$AKS" \
  --query identityProfile.kubeletidentity.objectId -o tsv
az role assignment list --scope "$ACR_ID" -o table

# Registry tags and image metadata.
az acr repository show-tags --name "$ACR_NAME" --repository secure-web -o table

# Kubernetes pod events and ReplicaSet diagnostics.
kubectl get pods -n "$NS"
kubectl get events -n "$NS" --sort-by=.lastTimestamp
kubectl describe deployment secure-web -n "$NS"
kubectl get rs -n "$NS"
kubectl describe rs -n "$NS"

# Azure Policy and Gatekeeper status.
az policy assignment show --name "$POLICY_ASSIGNMENT" --scope "$RG_ID" -o jsonc
kubectl get pods -n gatekeeper-system
kubectl get constrainttemplates
kubectl get constraints
```

**Common failures**

| Failure | Likely fix |
|---|---|
| `AADSTS700213` | Federated identity's issuer/subject/audience must match GitHub token exactly. |
| Azure login invalid tenant | Check `AZURE_TENANT_ID` and tenant selected by `az login`. |
| ACR push `denied` | `AcrPush` on ACR scope and `rbac` registry mode; allow for propagation. |
| Trivy exits 1 | Examine CVEs/fixed versions; maintain `exit-code: '1'` for CRITICAL. |
| No Gatekeeper constraints | Check add-on and policy sync; retry the **deny test** only when enforced. |
| `ImagePullBackOff` | Verify actual tag/login server and kubelet `AcrPull`. |
| Deployment accepted but no Pod | `kubectl describe rs` may show policy denial of child Pods. |

Capture proof: failed Trivy job, remediated passed job, JSON report artifact, ACR image, policy assignment, rejected Docker Hub Pod, successful ACR Pod and `/health` response. **Do not invent successful results.**

## Step 14 — CLEANUP (destructive: execute only when finished)

> Review `$RG` and `$APP_ID` before deletion. The resource group and Entra application belong to **this lab only**. Do not run cleanup against resources you want to keep.

```bash
# Load saved values in a NEW terminal, if needed:
# cd ~/container-security-scanning-pipeline && source .p7-env

export RG_ID=$(az group show --name "$RG" --query id -o tsv)

# Remove test workloads.
kubectl delete deployment secure-web -n "$NS" --ignore-not-found
kubectl delete pod unapproved-nginx -n "$NS" --ignore-not-found
kubectl delete namespace "$NS" --ignore-not-found

# Remove policy assignment scoped to this lab resource group.
az policy assignment delete \
  --name "$POLICY_ASSIGNMENT" \
  --scope "$RG_ID"

# Record the AKS-managed node group before deleting its parent cluster.
export AKS_NODE_RG=$(az aks show --resource-group "$RG" --name "$AKS" \
  --query nodeResourceGroup -o tsv)

echo "Deleting lab resource group: $RG"
echo "AKS-managed node RG: $AKS_NODE_RG"

# Removes ACR, AKS, and other project resources together.
az group delete --name "$RG" --yes
az group wait --name "$RG" --deleted

# Verify both resource groups have been removed.
az group exists --name "$RG"
az group exists --name "$AKS_NODE_RG"

# Entra app and service principal are tenant-scoped and require separate cleanup.
# Obtain the app ID before deletion if this terminal lacks it:
# az ad app list --display-name "$APP_NAME" --query '[].{Name:displayName,AppId:appId}' -o table
# export APP_ID="<PROJECT_7_ENTRA_APP_CLIENT_ID>"

az ad app delete --id "$APP_ID"
# Only if the associated service principal still exists:
# az ad sp delete --id "$APP_ID"

# Clean up local Docker image (if it exists).
docker image rm container-p7:local
```

**After cleanup:** remove the project-specific GitHub Actions variables and, if you want the pipeline to remain as an archived demo, disable the workflow in GitHub Actions. Keep the repository and screenshots as portfolio evidence. Do not claim AKS and registry resources are still running after deletion.

## Step 15 — Commit README, commands guide, policy file, and final results

```bash
# From project root; .p7-env remains ignored.
git status
git add README.md PROJECT_COMMANDS.md Dockerfile app .github policy .dockerignore .gitignore
# Add docs/ only when you have actual results to record:
# git add docs/security-findings.md

git commit -m "Document Project 7 security pipeline and live walkthrough commands"
git push origin main
```

If branch protection requires pull requests, use a documentation branch and merge after required checks instead of pushing directly to `main`.

## Official references

- https://github.com/aquasecurity/trivy-action
- https://learn.microsoft.com/en-us/azure/developer/github/connect-from-azure-openid-connect
- https://learn.microsoft.com/en-us/azure/aks/use-azure-policy
- https://github.com/Azure/azure-policy/blob/master/built-in-policies/policyDefinitions/Kubernetes/ContainerAllowedImages.json
- https://learn.microsoft.com/en-us/azure/container-registry/container-registry-rbac-abac-repository-permissions
