# DQ App — image pipeline (Azure DevOps)

This pipeline turns a DQ App release into a container image in **your** registry
and deploys it to **your** Container App:

```
DQ release (GitHub, regulusdata/dq-packages)        your Azure DevOps pipeline
  dq_app-<version>-cp3XX-...zip + SHA256SUMS  ──►  1. pick the base image (your hardened image, or a public fallback)
                                                    2. download the release that matches its Python, check SHA256SUMS
                                                    3. docker build, push to your registry
                                                    4. update the Container App and the db-migration job
```

Your source code is not needed: releases contain compiled packages only.

## Before you start

| Needed | Where it comes from |
|---|---|
| The DQ environment (registry, Container App, managed identity) | The DQ installer: `infra/azure/README.md` |
| Pipeline access for the app's managed identity `dataquality_uami_role_<env>` | Granted by the installer (unless `APP_IDENTITY_DEPLOYS=no`; then `infra/azure/POST-INSTALL.md`, section 5a) |
| A **GitHub token** that can read releases of `regulusdata/dq-packages` | Sent to you by the DQ team (read-only, with an expiry date) |
| An Azure DevOps project where you may create repos, pipelines, service connections and variable groups | Your Azure DevOps admin |

## 1. Copy the pipeline files into your Azure DevOps

Use either way; the result is the same: a repo of your own with the full
history. (A fork is not possible: Azure DevOps forks only within one
organization.)

**Option A: Import (browser only).** **Repos → Import repository**: give the
Git URL and the credentials you received from the DQ team. Azure DevOps copies
the repo on its servers.

**Option B: clone and push (git command line).** Create an empty repo in your
project, then:

```bash
git clone <Git URL from the DQ team> dq-pipeline     # sign in with the credentials you received
cd dq-pipeline
git remote set-url origin https://dev.azure.com/<your org>/<your project>/_git/<your repo>
git push -u origin --all
```

No access to that URL at all? Ask the DQ team for a zip, unpack it into an
empty repo and push.

Keep this folder path, the pipeline looks for the Dockerfile there:

```
dqpipelines/whl-docker-image/
  azure-pipelines-whl-docker-image.yml   the pipeline (do not change)
  azure-pipelines-config-dev.yml         your settings for one environment
  Dockerfile                             used by the build
```

Your copy does not change when the DQ team updates theirs. To take a new
pipeline version, import or pull it again and review the difference.

## 2. Service connection

Project settings → **Service connections** → New → **Azure Resource Manager**
→ **Workload identity federation (manual)**:

1. Name it, e.g. `sc-dq-dev`. Choose the managed identity
   `dataquality_uami_role_<env>` (client ID shown at the end of the install),
   your subscription and tenant.
2. Copy the **Issuer** and **Subject identifier** shown.
3. Azure portal → **Managed Identities** → that identity → **Federated
   credentials → Add → Other issuer**: paste both, save.
4. Finish the connection. On its **Security** tab, allow only this pipeline.

No password or secret is stored: Azure DevOps signs in as the identity.

## 3. Variable group

Pipelines → **Library** → **+ Variable group**, e.g.
`dq-image-values-dev`. Values come from the end of the install (or
`./dq-infra.sh outputs clients/<client>-<env>.env`):

| Variable | Value |
|---|---|
| `acrname` | Registry name, without `.azurecr.io` |
| `acrloginservername` | Registry login server, e.g. `crdq<client><suffix>.azurecr.io` |
| `resourcegroupname` | Resource group of the environment, e.g. `rg-dq-<client>-<env>` |
| `containerappname` | Container App name |
| `appimagename` | Image name in the registry, e.g. `dq-app` |
| `wheelversion` | `latest`, or a fixed version such as `1.0.992` |
| `baseimagerepository`, `baseimagetag` | Your hardened base image **in the same registry** (leave empty if you have none) |
| `fallbackbaseimage` | Public base image used when the hardened one is not found, e.g. `python:3.12-slim` |
| `baseimage` | Not used; may stay empty |
| `GITHUB_TOKEN` | The GitHub token from the DQ team. Click the **lock** to make it secret |

Base image: Debian/Ubuntu-based, x86-64, glibc (not Alpine). The pipeline
detects its Python version and downloads the matching release; the build
fails, without touching the app, if the image cannot run the DQ App.

## 4. Pipeline settings

Edit `dqpipelines/whl-docker-image/azure-pipelines-config-dev.yml` in your repo:

```yaml
extends:
  template: azure-pipelines-whl-docker-image.yml
  parameters:
    includePrerelease: false              # only releases marked "Latest"
    serviceConnection: 'sc-dq-dev'        # step 2
    variableGroupName: 'dq-image-values-dev'   # step 3
    useHostedAgent: true                  # Microsoft-hosted ubuntu-latest
    poolName: ''                          # self-hosted: your agent pool ...
    agentName: ''                         # ... and agent name, with useHostedAgent: false
```

Use a **self-hosted agent** (`useHostedAgent: false`) when your registry or
Container App is reachable only from your network, or when your organization
has no Microsoft-hosted agents. The agent needs Docker, Azure CLI, Python 3 and
outbound access to `github.com` and `api.github.com`.

Weekly rebuild on the latest base image: uncomment the `schedules:` block and
set `branches` to your repo's default branch.

For another environment (qa, prod), copy the file, e.g.
`azure-pipelines-config-qa.yml`, with that environment's connection and
variable group.

## 5. Create and run the pipeline

1. Pipelines → **New pipeline** → **Azure Repos Git** → your repo →
   **Existing Azure Pipelines YAML file** → choose
   `/dqpipelines/whl-docker-image/azure-pipelines-config-dev.yml` → **Save**
   (not Run). Rename it, e.g. `dq-image-dev`.
2. **Run pipeline**. On the first run Azure DevOps asks to use the service
   connection and the variable group: **View → Permit** for both.
3. Stage *Build and push* shows the release, the base image and the Python
   version it chose; stage *Update Azure Container App* deploys it.

## Troubleshooting

| Message | Cause / fix |
|---|---|
| `AADSTS70021: No matching federated identity record` | Issuer or subject on the managed identity does not match the service connection (step 2.3). |
| `AuthorizationFailed` on `acr` or `containerapp` | Role assignments can take a few minutes after the install: run again. If it persists, the install ran with `APP_IDENTITY_DEPLOYS=no` (POST-INSTALL 5a). |
| GitHub `401` / `404`, or `No releases found` in *Find release asset* | Token missing, expired, or without access to `dq-packages`. |
| `Release '<version>' not found` | `wheelversion` names a version that does not exist (or is a pre-release while `includePrerelease` is false). |
| `Release <tag> has no bundle for cp3XX` | Your base image's Python version has no DQ build. The message lists the available ones: use a base image with one of those, or ask the DQ team. |
| `Base image needs glibc 2.28+` | Alpine/musl or a very old base image: use a Debian/Ubuntu-based one. |
| `Checksum mismatch` | The download was changed or broken: run again; if it repeats, tell the DQ team. |
| Job waits for "permission" | Approve the service connection / variable group (step 5.2). |
