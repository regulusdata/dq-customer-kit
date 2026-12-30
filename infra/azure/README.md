# DQ App — Azure infrastructure

Creates everything the DQ app needs in **your** Azure subscription. The app is
**private**: it gets a private IP only and is reachable from your network, not
from the internet. Services reach each other through private endpoints, and
every permission is a role given to the app's managed identity.

There are two kinds of install, each in its own resource group:

1. **Shared** (once per client, first): the container registry, the rule
   migration queues and the AI Foundry account that the environments use.
2. **Environment** (once per environment in the client's list, e.g. dev, qa,
   prod or dev, test, uat, prod): the app, database, Key Vault and network.

## What gets created

### Shared install: `rg-dq-<client>-shared`

| Resource | Notes |
|---|---|
| Container Registry (Basic, ~$5/month; `acrSku` in `shared.bicep` to upgrade) | The image pipeline pushes here; every environment pulls the **same** image, so QA/PROD run exactly what was tested. Managed identity sign-in, no admin user |
| Storage account + one queue `dq-migration-<env>` per environment after the first (e.g. `dq-migration-qa`, `dq-migration-prod`) | "Migrate Table Rules" moves rules between environments through these. No public access, no account keys. The environment list is kept as the tag `dq-environments` on the account |
| AI Foundry account `aif-dq-<client>-<suffix>` *(only with LLM provider azure, the default)* | The LLM that writes DQ rules; only DEV uses it. Region asked separately (default `eastus2`, where the Claude models are offered). No public access, no API keys. **The Claude model is deployed in it by hand** (see [Deploy the Claude model](#deploy-the-claude-model)) |

### Environment install: `rg-dq-<client>-<env>`

| Resource | Notes |
|---|---|
| Resource group `rg-dq-<client>-<env>` | Everything below lives here. Deleting it removes the environment (the shared install is not touched) |
| Virtual network *(new mode)* or 2 subnets in your VNet *(existing mode)* | Container Apps subnet + private endpoint subnet |
| Managed identity `dataquality_uami_role_<env>` | App identity: pulls images, reads and writes Key Vault secrets, signs in to PostgreSQL as role `dataquality_uami_role` (no passwords; the role is created by your admin after the install). It also runs the image pipeline (below) |
| Log Analytics workspace | App logs (or use your existing workspace) |
| Container Apps environment (internal) | Private IP only |
| Container App `dqapp-<env>` | The DQ application, scales 0–20 |
| Container Apps job `user-idp-sync-<env>` | Nightly user/group sync |
| Container Apps job `db-migration-<env>` | On demand: runs `migration.py` with the app image (the database is prepared once by your PostgreSQL admin, POST-INSTALL step 4) |
| Key Vault (no public access) + private endpoint | Secrets |
| PostgreSQL Flexible Server 16 (no public access) + private endpoint | Database, Entra ID sign-in, `pg_cron` enabled. Size asked per environment (default `Standard_D2ds_v5`: General Purpose, 2 vCores, 8 GiB; 64 GB storage with auto-grow) |
| Private DNS zones *(optional)* | Name resolution for the app, Key Vault, PostgreSQL, the queue and AI Foundry |
| Access to the shared install | `AcrPull` on the shared registry; queue access depending on the migration role (below); `Cognitive Services User` on AI Foundry when the environment uses it; private endpoints to the shared storage account and Foundry in this VNet |

### Environments (dev, test, prod)

Each environment is a separate install: run `./dq-infra.sh deploy` once per
environment, usually in that environment's own subscription. The environment
is part of every name (for example `rg-dq-acme-dev`, `psql-dq-acme-prod-x1y2z`,
`dataquality_uami_role_qa`, `dqapp-test`) and the answers are saved per
environment (`clients/acme-dev.env`, `clients/acme-prod.env`). Use a separate
network range for each environment.

The **PostgreSQL role** the app signs in as is `dataquality_uami_role` in every
environment (`PG_USER`). Your admin maps it to that environment's identity by
its object ID (see [After the install](#after-the-install), step 3).

### Environments and moving rules between them (migration queues)

The shared install asks for the client's **environments in promotion order**,
for example `dev,prod`, `dev,qa,prod` or `dev,test,uat,prod` (2-10 lowercase
letters/digits each; client name + environment name at most 14 characters,
because of the Key Vault name). Environment installs then offer only these
names.

"Migrate Table Rules" in the app promotes rules one step at a time along that
list. Each environment install takes its **migration role** from its position
(it is shown, not asked):

| Position | Role | App stage (`ENVIRONMENT`) | Result |
|---|---|---|---|
| First | `send` | `dev` | Rules are made here. May send to the next environment's queue only (`MIGRATION_TARGET_QUEUE`) |
| Middle | `relay` | `qa` | Listens on `dq-migration-<own name>` and may send to the next environment's queue only |
| Last | `listen` | `prod` | Listens on `dq-migration-<own name>` only |
| Only environment | `none` | `dev` | No migration |

Every environment that listens gets the listener (`ENABLE_MIGRATION_LISTENER`)
and a scale rule on its queue, so the app wakes up from zero replicas when a
migration arrives. The resource names keep the real environment name
(`dqapp-test`, `rg-dq-<client>-uat`, …); only the app's `ENVIRONMENT` setting
is the stage, so the app locks editing everywhere except in the first
environment.

A shared install from before the list counts as `dev,qa,prod`, which gives the
same roles as before. To add an environment later, add it to `ENVIRONMENTS` in
`clients/<client>-shared.env`, re-run the shared install, then install the
environment.

### LLM provider: AI Foundry or Databricks

The shared install asks **"LLM provider (azure/databricks)"**:

- **azure**: creates the AI Foundry account (its region is asked next).
- **databricks**: creates no Foundry account. The app uses the Databricks
  Unity Gateway instead.

Environment installs ask the same question (default: azure when the shared
install has Foundry, otherwise databricks). The app setting `LLM_PROVIDER` is
set to the answer; `CLOUD_PROVIDER` stays `azure` (the hosting cloud).

**azure** (DEV only): the install then asks **"Use AI Foundry?"** (default yes for the first
environment, e.g. DEV, no for the others). When yes, it adds a private endpoint to the shared
Foundry account, gives the app identity `Cognitive Services User` on it and
sets `AZURE_FOUNDRY_ENDPOINT` and `AZURE_OPENAI_DEPLOYMENT_NAME` (the model
deployment name, default `claude-sonnet-4-6`).

**databricks**: the install asks the Unity Gateway model and sets `MODEL`
(default `system.ai.claude-sonnet-5-6`). No Foundry endpoint or role. Each
domain's Databricks identity needs EXECUTE on the model (POST-INSTALL 7).

Answer files from before this question keep AI Foundry (azure).

### Databricks OAuth scopes

Environment installs ask **"Databricks OAuth scopes"** and set the app setting
`DATABRICKS_OAUTH_SCOPES`. Default: `ai-gateway sql` with the databricks LLM
provider, `sql` with azure (`sql:restricted-query` cannot list SQL warehouses,
which the app needs). A value given in the client's answer file or environment
is used as is. These are the scopes
the app requests for Databricks service principal tokens, separated by spaces,
and must match the scopes assigned to the service principal in Databricks. New
service principals cannot get `all-apis`. `ai-gateway:read` is not enough to
call the LLM: use `ai-gateway`. PATs and Azure service principals do not use
this setting.

### Image pipeline access

Each environment install lets its own app identity run the image pipeline:
the identity gets `AcrPush` on the shared registry, `Contributor` on the app
and the migration job, and `Reader` on the resource group. There is no
question to answer. After the install you only create the DevOps service
connection to that identity (POST-INSTALL, "5a. Service connection"). The
grants follow the identity the install creates, whatever its name; rebuilding
an environment creates a new identity, so the service connection must be set
up again.

Clients who deploy with a separate pipeline identity set
`APP_IDENTITY_DEPLOYS=no` in `clients/<client>-<env>.env` (and optionally
`PIPELINE_PRINCIPAL_ID=<object id>` to have the install grant that identity
instead), then re-run the install.

## Before you start

1. **Permissions:** Owner (or Contributor + User Access Administrator) on the
   subscription. In existing-VNet mode, also Network Contributor on that VNet.
   For environment installs, also Owner on the shared resource group (to grant
   registry, queue and Foundry access and approve the private endpoints).
2. **Network range** (no overlap with your network):
   - *new VNet:* one `/25` or larger, e.g. `10.50.0.0/25`
   - *existing VNet:* a free `/26` (Container Apps, `/27` minimum) and a free `/28` (private endpoints)
   - Check that route tables / firewall rules on those subnets allow Container Apps
     to reach Azure services.
3. **Entra app registration** for DQ sign-in: create it first, the install
   asks for its client ID and secret. See
   [Create the app registration](#create-the-app-registration) below.
4. **PostgreSQL admin:** an Entra user or group that will administer the database.
   **PostgreSQL region:** the install checks that the subscription may create
   PostgreSQL servers in the region and that the chosen size is offered there
   (some regions, such as East US, are often restricted for new servers).
   Estimated monthly cost per environment:
   [Azure costs](https://www.pivotfinch.com/docs/administration/azure-costs).
5. **Claude on AI Foundry** (if used): a paid subscription that may buy
   Marketplace models, and quota for the model in the Foundry region.

### Create the app registration

One per environment (dev, qa, prod), in the client's tenant, by someone who
can grant admin consent. Entra ID → **App registrations → New registration**,
single tenant, no redirect URI yet (the app URL exists only after the install).

1. **Certificates & secrets → New client secret.** Copy the *value* right away
   (it is shown once); the install asks for it and stores it in Key Vault as
   `azure-client-secret`. Note the expiry date: when it expires, sign-in and
   user sync stop until a new secret is given to the install.
2. **Expose an API:** set the Application ID URI to `api://<client id>` (the
   app checks ETL-tool tokens against it).
3. **App roles → Create app role:**
   - `Admin`, allowed member types *Users/Groups* (matches `VITE_ADMIN_ROLES`).
   - `DQ.Access`, allowed member types *Applications* (ETL tools, client
     credentials).
4. **API permissions → Add a permission:**
   - Delegated: Microsoft Graph `openid`, `profile`, `offline_access`
     (sign-in). No Databricks permission: the app reaches Databricks as
     each data product's service principal.
   - Application: Microsoft Graph `User.Read.All` and `GroupMember.Read.All`
     (user sync), and *My APIs* → this app → `DQ.Access`.
   - Then **Grant admin consent**. Do not add Azure DevOps or Graph
     `Mail.Send`: e-mail rights are limited to one mailbox instead (POST-INSTALL,
     "E-mail notifications").
5. **Enterprise applications → the app → Users and groups:** assign the users
   or groups who may use DQ; give the admins the `Admin` role. The user sync
   copies these assignments into the app.

Values for the install:

| Value | Where | Used for |
|---|---|---|
| Application (client) ID | App registration → Overview | asked by the install (`AZURE_CLIENT_ID`) |
| Client secret value | step 1 | asked by the install (Key Vault `azure-client-secret`) |

The tenant ID comes from the subscription you install into. The app finds its
Enterprise application (service principal) from the client ID; no object ID is
needed.

## Install

Open **Azure Cloud Shell (Bash)**, upload or clone this folder, then:

```bash
cd infra/azure
./dq-infra.sh deploy     # environment: shared   (once per client, first)
./dq-infra.sh deploy     # each environment of the list, e.g. dev, then qa, prod
```

Environment installs ask for the shared resource group and find the registry,
storage account and Foundry account in it.

(If you get *Permission denied*, for example after unzipping an upload, run
`chmod +x dq-infra.sh` once, or use `bash dq-infra.sh deploy`.)

> **Use Cloud Shell with persistent storage.** The answers are saved in
> `clients/` in your Cloud Shell home folder. In an *ephemeral* session
> (shown at the top when it starts) that folder is wiped when the session ends.
> To switch: Cloud Shell → **Settings → Reset user settings**, start it again and
> choose **Mount storage account**. If the answers were lost anyway, rebuild
> them from Azure with `./dq-infra.sh recover <resource-group>`.
>
> The first deployment takes 15–30 minutes. If Cloud Shell disconnects in the
> meantime, the deployment keeps running in Azure; afterwards run
> `./dq-infra.sh deploy clients/<client>-<env>.env` again to finish the last steps.

Optional questions (extra DNS VNets, an existing Log Analytics workspace, a
separate pipeline identity) are skipped by pressing **Enter**.

The script asks its questions, saves the answers to `clients/<client>-<env>.env`
(no secrets), asks for the app secrets (stored only in Key Vault: Entra client
secret, ServiceNow password, DQ app certificate; Enter = not used), shows a **what-if preview**, and deploys after you confirm.

App settings that are not secret are in `clients/<client>-<env>.appsettings.json`
(a copy of `examples/app-settings.example.json`). Empty values are left out, so
`MAIL_SENDER` can stay blank until e-mail notifications are set up (see
POST-INSTALL, "E-mail notifications").
Infrastructure values (database, identity, URLs, queues, Foundry, `ENVIRONMENT`)
are set by the install and win over that file. The app derives the sign-in
settings for the browser (tenant, client ID, environment, redirect URL) from
them, so they are not set separately.

| Command | Purpose |
|---|---|
| `./dq-infra.sh deploy` | First install (asks questions) |
| `./dq-infra.sh deploy clients/<client>-<env>.env` | Re-run / update with saved answers |
| `./dq-infra.sh what-if clients/<client>-<env>.env` | Preview changes only |
| `./dq-infra.sh outputs clients/<client>-<env>.env` | Show app URL, registry, Key Vault, identity, … |
| `./dq-infra.sh migrate clients/<client>-<env>.env` | Run the database migration job |
| `./dq-infra.sh destroy clients/<client>-<env>.env` | Remove the install completely |
| `./dq-infra.sh recover <resource-group>` | Rebuild lost answer files from the last deployment |

Re-running is safe: it keeps the current app image and only updates secrets
when you choose to. Each run also generates a new PostgreSQL admin password
(stored in Key Vault; the app itself signs in with its managed identity).
A re-run also sets public network access on Key Vault, PostgreSQL and Foundry
back to **Disabled**, removing IP rules added by hand.

## After the install

The full checklist (app registration, secrets, database role, DevOps pipeline,
checks) is in [POST-INSTALL.md](POST-INSTALL.md). In short:

1. **Network access**
   - *new VNet:* peer it with your hub VNet (both directions).
   - **DNS:** your users' DNS must resolve `*.<environment domain>` (shown at the
     end of the install) to the app's private IP. Either link the private DNS
     zones to your hub/DNS VNet (the script can do this), or add a conditional
     forwarder in your DNS servers.
2. **App registration:** add the redirect URI `https://<app url>/callback` under
   **Single-page application** (the rest was done
   [before the install](#create-the-app-registration)).
3. **Create the app's database role** (once per environment). The app identity
   is not a PostgreSQL admin. Sign in to the `postgres` database as the Entra
   admin you chose during the install, then run (the identity object ID is shown
   at the end of the install, *Identity object ID*):
   ```sql
   CREATE ROLE dataquality_uami_role LOGIN;
   SECURITY LABEL FOR "pgaadauth" ON ROLE "dataquality_uami_role"
     IS 'aadauth,oid=<identity object ID>,type=service';
   ```
   followed by the database preparation (`app_rls_user`, `BYPASSRLS`,
   `pg_cron` and grants) in POST-INSTALL, "4. Database role for the app". Use
   the **object (principal) ID**, not the client ID.
4. **DevOps service connection:** the install has already given the app
   identity `dataquality_uami_role_<env>` the pipeline rights. Create the
   service connection to it (Azure Resource Manager → **Workload identity
   federation (manual)**) and add its issuer and subject as a federated
   credential on that identity. Put the connection name in the pipeline config
   (`serviceConnection`). Details: POST-INSTALL, "5a. Service connection".
5. **Deploy the app image** with the DQ image pipeline, using the registry,
   Container App and resource group names shown at the end of the install.
6. **Create the database objects** (once the app image is deployed, and again
   after each new image):
   ```bash
   ./dq-infra.sh migrate clients/<client>-<env>.env
   ```
   This starts the `db-migration-<env>` job with the app's current image and waits for
   it to finish. Step 3, including the database preparation, must be done
   first. The image pipeline does not run it; run this
   command after each new image.

## Deploy the Claude model

Once per client, after the shared install (and again if it is re-created). The
install does not do this, because Marketplace terms and quota differ per
subscription.

1. The Foundry account has no public access. To use the Foundry portal from your
   PC, temporarily allow your IP: Azure portal → the account
   `aif-dq-<client>-<suffix>` → **Networking** → *Selected networks*, add your
   client IP → Save.
2. Open the account in the **Azure AI Foundry portal** (ai.azure.com), create a
   project if asked, then **Models + endpoints → Deploy model**, choose
   **Claude Sonnet 4.6** and accept the Marketplace terms.
3. Name the deployment **`claude-sonnet-4-6`** (or the name you gave the DEV
   install; it becomes `AZURE_OPENAI_DEPLOYMENT_NAME`).
4. Set **Networking** back to *Disabled* (a re-run of the shared install does
   this too).

## Remove

```bash
./dq-infra.sh destroy clients/<client>-<env>.env
```

Deletes the resource group (including the **database and all data**), purges
the Key Vault, and in existing-VNet mode removes the two DQ subnets from your
VNet. For the shared install it also purges the Foundry account (a deleted
account otherwise keeps its name for 48 hours). Remove the environments before
the shared install.
