# DQ App — after the install

Steps to finish an environment after `./dq-infra.sh deploy`, in order.
Values in `<angle brackets>` come from the end of the install, or later from:

```bash
./dq-infra.sh outputs clients/<client>-<env>.env
```

| Value | Shown as |
|---|---|
| App URL | `App URL` |
| Managed identity name / client ID / object ID | `Identity`, `Identity client ID`, `Identity object ID` |
| Key Vault, PostgreSQL server, Container App | `Key Vault`, `PostgreSQL`, `Container App` |
| Registry | `Registry` |

> Key Vault, PostgreSQL and AI Foundry have **no public access**. Steps that
> talk to them directly (SQL, `az keyvault secret …`) must run from a machine on
> the VNet (for example a jumpbox reached through Azure Bastion), or after
> adding your IP to the resource's networking settings for the time of the
> change. A re-run of the install removes such IP rules again.

## What the install already does

These used to be manual steps. Check them, but do not change them in the portal:
a re-run of the install puts back what is in the templates.

| Area | Set by the install |
|---|---|
| Key Vault secrets | `azure-client-secret`, `servicenow-password`, `dq-app-certificate` (asked during the install), `pg-admin-password` (generated) |
| Container App secrets | Key Vault references to the secrets above, read with the managed identity |
| Environment variables | Database, identity, tenant, URLs, `ENVIRONMENT`, queue and Foundry settings; the rest from `clients/<client>-<env>.appsettings.json` |
| Scale rules | `http` (20 concurrent requests per replica); `postgres-queue` (KEDA, one replica per DQ job queued or in progress); `migration-queue` on QA/PROD (wakes the app when rules arrive) |
| Replicas | 0 to 20 (`minReplicas`, `maxReplicas` in `main.bicep`); scales to zero after 1800 s with no traffic or queued jobs (`cooldownPeriod`) |
| Ingress | Port 8000, HTTPS only, reachable on the VNet only, session affinity on |
| PostgreSQL server parameters | `azure.extensions = PG_CRON`, `shared_preload_libraries = pg_cron,pg_stat_statements`; the server is restarted to load them |
| Database preparation | Not done by the install: role `app_rls_user`, `BYPASSRLS`, the `pg_cron` extension and its grants are run by your PostgreSQL admin (step 4) |

## 1. Network and DNS

- *New VNet:* peer it with the hub VNet (both directions).
- Users' DNS must resolve `*.<environment domain>` to the app's private IP:
  link the private DNS zones to the hub/DNS VNet, or add a conditional
  forwarder.

## 2. Entra app registration: redirect URI

The registration itself (secret, API, roles, permissions, consent, user
assignments) is created **before** the install: README, "Create the app
registration". Only the redirect URI needs the app URL, so it is added now.

On the app registration whose client ID was given to the install:

1. **Authentication → Add a platform → Single-page application:** redirect URI
   `<App URL>/callback`.
2. Check: the client secret is the one stored in Key Vault as
   `azure-client-secret` (a new secret is given with a re-run, section 3), and
   admin consent shows *Granted* for every permission.

## 3. Secrets (only to change them)

The install writes the secrets. To change one later, prefer the installer
(it writes through Azure Resource Manager, so the private vault is not a
problem):

```bash
./dq-infra.sh deploy clients/<client>-<env>.env   # answer "yes" to "Update app secrets in Key Vault?"
```

Or, from a machine that can reach the vault:

```bash
az keyvault secret set --vault-name <Key Vault> --name <secret name> --value '<value>'
```

| Secret | Used as |
|---|---|
| `azure-client-secret` | `AZURE_CLIENT_SECRET` |
| `servicenow-password` | `SERVICENOW_PASSWORD` |
| `dq-app-certificate` | `DQ_APP_CERTIFICATE` |
| `pg-admin-password` | The KEDA scaler; replaced by every install run, do not set by hand |

Then restart the app so it reads the new values:

```bash
az containerapp revision restart -g <resource group> -n <Container App> \
  --revision $(az containerapp revision list -g <resource group> -n <Container App> --query "[0].name" -o tsv)
```

## 4. Database role for the app (once per environment)

The app signs in to PostgreSQL as role `dataquality_uami_role` with its managed
identity (no password). Create the role and link it to this environment's
identity. Sign in to database `postgres` as the **Entra admin** chosen during
the install (user = your UPN, password = an Entra token):

```bash
export PGPASSWORD=$(az account get-access-token --resource-type oss-rdbms --query accessToken -o tsv)
psql "host=<PostgreSQL> dbname=postgres user=<your UPN> sslmode=require"
```

```sql
CREATE ROLE dataquality_uami_role LOGIN;

SECURITY LABEL FOR "pgaadauth" ON ROLE "dataquality_uami_role"
  IS 'aadauth,oid=<Identity object ID>,type=service';

GRANT CREATE, CONNECT ON DATABASE postgres TO dataquality_uami_role;

-- Database preparation for the migrations (row-level security role, pg_cron)
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_rls_user') THEN
    CREATE ROLE app_rls_user NOLOGIN;
  END IF;
END $$;
ALTER ROLE dataquality_uami_role BYPASSRLS;
GRANT app_rls_user TO dataquality_uami_role;
CREATE EXTENSION IF NOT EXISTS pg_cron;
GRANT USAGE ON SCHEMA cron TO dataquality_uami_role, app_rls_user;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA cron TO dataquality_uami_role;
GRANT SELECT ON ALL TABLES IN SCHEMA cron TO app_rls_user;
```

- Use the identity's **object ID**, not its client ID.
- The role name is the same in every environment; each environment links it to
  its own identity.
- Run all of it **before the first migration** (step 6). Without it the
  migrations stop with `role "app_rls_user" does not exist` or a missing
  `pg_cron`. The script is safe to run again.

## 5. Azure DevOps image pipeline

### 5a. Service connection

The install has already given the app identity `<Identity>` what the pipeline
needs: `AcrPush` on the shared registry, `Contributor` on the app and the
migration job, `Reader` on the resource group. Only the service connection is
left (**2.** below).

**1. Access: only with a separate pipeline identity** (`APP_IDENTITY_DEPLOYS=no`
in the answer file). Grant it yourself, as Owner or User Access Administrator
on the resource group and the shared resource group:

```bash
PRINCIPAL=<pipeline identity's object ID>
RG=<resource group>                 # this environment
SHARED_RG=<shared resource group>

ACR_ID=$(az acr show -n <Registry> -g "$SHARED_RG" --query id -o tsv)
APP_ID=$(az containerapp show -n <Container App> -g "$RG" --query id -o tsv)
JOB_ID=$(az containerapp job show -n db-migration-<env> -g "$RG" --query id -o tsv)
RG_ID=$(az group show -n "$RG" --query id -o tsv)

grant() { az role assignment create --assignee-object-id "$PRINCIPAL" \
  --assignee-principal-type ServicePrincipal --role "$1" --scope "$2" -o none; }
grant AcrPush     "$ACR_ID"   # push images
grant Contributor "$APP_ID"   # deploy the new image to the app
grant Contributor "$JOB_ID"   # ...and to the migration job
grant Reader      "$RG_ID"    # find the resources
```

A re-run of the install keeps these assignments.

**2. Service connection:**

1. Project settings → **Service connections** → New → **Azure Resource
   Manager** → **Workload identity federation (manual)**.
2. Choose the managed identity `<Identity>` (client ID `<Identity client ID>`),
   the subscription and the tenant. Copy the **Issuer** and **Subject
   identifier** it shows.
3. Azure portal → Managed Identities → `<Identity>` → **Federated credentials →
   Add → Other issuer**: paste the issuer and subject, save.
4. Finish the service connection.
5. **Security** tab of the connection: allow only the image pipeline (pipeline
   permissions) and the people who manage it (user permissions).

For a separate pipeline identity (not a managed identity), use its own
sign-in method in step 2; step 1 is the same with its object ID.

### 5b. Agent

The pipeline runs on Microsoft-hosted agents (`useHostedAgent: true`). A
self-hosted agent VM is only needed when the client's rules block hosted
agents; then set `useHostedAgent: false` with `poolName` / `agentName`.

### 5c. Variable group `azure-pipelines-whl-docker-image-values-<env>`

| Variable | Value |
|---|---|
| `acrname` | `<Registry>` name (without `.azurecr.io`) |
| `acrloginservername` | `<Registry>` login server, e.g. `crdq<client><suffix>.azurecr.io` |
| `resourcegroupname` | `rg-dq-<client>-<env>` |
| `containerappname` | `dqapp-<env>` |
| `appimagename` | Image repository name in the registry |
| `wheelversion` | Release to build (`X.Y.Z`), or as your pipeline config expects |
| `baseimage`, `baseimagerepository`, `baseimagetag` | Hardened base image (if imported into the registry) |
| `fallbackbaseimage` | Public base image used when the hardened one is not in the registry |
| `GITHUB_TOKEN` (secret) | Token that can read releases of `regulusdata/dq-packages` |

Pipelines → Library → the group → **Pipeline permissions**: allow the image
pipeline.

### 5d. Pipeline config

In `dqpipelines/whl-docker-image/azure-pipelines-config-<env>.yml` set
`serviceConnection` to the connection name and `variableGroupName` to the
group above. Commit it to your repo, then run the pipeline. On the first run, approve the connection and
variable group when asked (**Permit**).

## 6. Database objects

After the image pipeline has deployed the app (and after every new image):

```bash
./dq-infra.sh migrate clients/<client>-<env>.env
```

It runs the `db-migration-<env>` job with the app's image: `migration.py` as the
app identity. The database preparation in step 4 must be done first.
Migrations already applied are skipped.

Alternative: the app's console (Container App → **Console**), then
`python3 /app/migration.py --migrations-dir /app/migration`.

## 7. LLM: AI Foundry model or Databricks LLM

Depends on the **LLM provider** given to the install.

### AI Foundry model (LLM provider azure; DEV, once per client)

See README, **Deploy the Claude model**: deploy Claude Sonnet in the shared
Foundry account and name the deployment as given to the install (default
`claude-sonnet-4-6`).

### Databricks LLM (LLM provider databricks)

The app calls the Databricks Unity Gateway model given to the install (app
setting `MODEL`, default `system.ai.claude-sonnet-5-6`), signed in as each
domain's registered Databricks identity (PAT owner, Databricks service
principal or Azure service principal). Grant each of those identities, in
every workspace a domain uses:

```sql
GRANT USE CATALOG ON CATALOG system TO `<identity>`;
GRANT USE SCHEMA ON SCHEMA system.ai TO `<identity>`;
GRANT EXECUTE ON MODEL system.ai.`claude-sonnet-5-6` TO `<identity>`;  -- or Catalog Explorer → model → Permissions
```

The exact GRANT form for a model may differ by workspace: if the last statement
is refused, give EXECUTE on the model in Catalog Explorer instead.

A **Databricks service principal** also needs, besides the grants above:

- the **`ai-gateway`** OAuth scope assigned to it in Databricks, and in the app
  setting `DATABRICKS_OAUTH_SCOPES` (asked by the install, default
  `ai-gateway sql`, separated by spaces). `ai-gateway:read`
  cannot call the model.
- the **Workspace access** entitlement (workspace Settings → Identity and
  access → Service principals → the service principal → Entitlements).

The app's 403 message says which of these is missing (grant, scope or
entitlement). Optional app settings: `LLM_MAX_TOKENS`
(reply limit, default 16000), `LLM_PRICE_INPUT_PER_M` / `LLM_PRICE_OUTPUT_PER_M`
(cost per 1M tokens for cost tracking).

## 8. E-mail notifications

The install does not set up e-mail. Ask the client one question:

> **Is your company e-mail on Microsoft 365 / Exchange Online?**
> - **Yes:** give us the mailbox the alerts are sent from (for example
>   `dq-alerts@client.com`), and your admin grants the DQ app send rights to
>   it (8a). No password is shared.
> - **No:** give us your SMTP server details (8b).

Use one of the two, not both.

### 8a. Microsoft 365 (recommended)

The app sends with Microsoft Graph as its own app registration (the one from
step 2), from **one** mailbox only. No mail password is stored.

**The client's admin** (Exchange Administrator or Global Administrator) does this
once:

1. Create a **shared mailbox** (Microsoft 365 admin center → Teams & groups →
   Shared mailboxes), or pick an existing mailbox for the alerts. A shared
   mailbox needs no license.
2. Look up the app registration's IDs:
   - **App ID** = the client ID from step 2.
   - **Object ID** = Entra → **Enterprise applications** → the app → *Object ID*
     (or `az ad sp show --id <app id> --query id -o tsv`).
3. In PowerShell on their own computer (not Azure Cloud Shell: it cannot choose
   the account):

   ```powershell
   Install-Module ExchangeOnlineManagement -Scope CurrentUser   # once
   Connect-ExchangeOnline -UserPrincipalName <admin>@<client domain>

   # Only needed once per tenant; harmless if already done
   Enable-OrganizationCustomization

   # Make the app known to Exchange
   New-ServicePrincipal -AppId <app id> -ObjectId <object id> -DisplayName "DQ App"

   # A scope that matches only the alerts mailbox
   New-ManagementScope -Name "DQ Alerts Mailbox" -RecipientRestrictionFilter "PrimarySmtpAddress -eq '<mailbox>'"

   # Allow the app to send mail as that mailbox only
   New-ManagementRoleAssignment -App <app id> -Role "Application Mail.Send" -CustomResourceScope "DQ Alerts Mailbox"

   # Check: True for the alerts mailbox, False for any other mailbox
   Test-ServicePrincipalAuthorization -Identity <app id> -Resource <mailbox>
   Test-ServicePrincipalAuthorization -Identity <app id> -Resource <any other mailbox>
   ```

4. **Do not** add `Mail.Send` under the app registration's *API permissions* in
   Entra. That grant covers every mailbox in the company and overrides the
   restriction above.

Then set the app setting (in `clients/<client>-<env>.appsettings.json`, then
re-run the install; or on the Container App):

| Setting | Value |
|---|---|
| `MAIL_SENDER` | The alerts mailbox, e.g. `dq-alerts@client.com` |

The app uses its existing `AZURE_TENANT_ID`, `AZURE_CLIENT_ID` and
`AZURE_CLIENT_SECRET`; nothing else is needed. The permission can take up to an
hour to start working.

Known messages on a tenant where Exchange was only just turned on:

| Message | What to do |
|---|---|
| "...you first need to run the command: Enable-OrganizationCustomization" | Run it, wait a few minutes, run the command again. |
| "You don't have access to create, change, or remove the ... management role assignment" | The admin's role has not reached Exchange yet. Reconnect, or sign in with another Global/Exchange admin, or try again after a few hours. |
| "...can only be performed by a manager of the group" (on `Add-RoleGroupMember`) | Same cause; use another admin or wait. |

### 8b. SMTP (e-mail not on Microsoft 365)

Ask the client for:

| Setting | What it is | Example |
|---|---|---|
| `SMTP_HOST` | SMTP server (required) | `smtp.client.com` |
| `SMTP_PORT` | Port (default `587`) | `587` |
| `SMTP_TLS` | `true` = STARTTLS (default). Port 465 (SSL from the start) is not supported. | `true` |
| `SMTP_USER` | Login user (leave empty if the server needs no login) | `dq-alerts@client.com` |
| `SMTP_PASSWORD` | Password for `SMTP_USER` (secret) | |
| `SMTP_FROM` | Sender address (defaults to `SMTP_USER`) | `dq-alerts@client.com` |

Leave `MAIL_SENDER` empty when using SMTP.

1. Put the non-secret settings (`SMTP_HOST`, `SMTP_PORT`, `SMTP_TLS`,
   `SMTP_USER`, `SMTP_FROM`) in `clients/<client>-<env>.appsettings.json`, so a
   re-run of the install keeps them.
2. Add the password as a Container App secret and point `SMTP_PASSWORD` at it:

   ```bash
   az containerapp secret set -g <resource group> -n <Container App> \
     --secrets smtp-password='<password>'
   az containerapp update -g <resource group> -n <Container App> \
     --set-env-vars SMTP_PASSWORD=secretref:smtp-password
   ```

   **A re-run of the install removes this secret and variable** (the install
   sets the app's secrets and variables from the templates). Add them again
   after every install run.

Microsoft 365 does not accept SMTP with a username and password any more, so
8b is only for other mail systems (Google Workspace, Zoho, an own mail server,
SendGrid and so on).

## 9. Lineage (optional)

**Observability → Lineage** shows, for an onboarded table, the tables that feed
it and the tables built from it. It reads Unity Catalog lineage
(`system.access.table_lineage`) as each domain's registered Databricks identity.
In every workspace a domain uses:

1. A metastore admin turns on the `access` system schema (once per metastore;
   it may already be on).
2. Grant each domain's identity:

```sql
GRANT USE CATALOG ON CATALOG system TO `<identity>`;
GRANT USE SCHEMA ON SCHEMA system.access TO `<identity>`;
GRANT SELECT ON TABLE system.access.table_lineage TO `<identity>`;
```

Without these the tab shows a "Lineage is not available" message listing
them; nothing else in the app is affected. Lineage covers work run in
Databricks (notebooks, jobs, SQL); tables loaded by outside tools such as an
ADF copy show no upstream tables.

## 10. Check

From a machine on the VNet:

1. Open `<App URL>` and sign in.
2. Container App → **Monitoring → Log stream**: `GET /callback 200`,
   `POST /useraccess 200`, no errors.
3. Upload a small table: rule generation should call Foundry without `401`.
4. QA: run "Migrate Table Rules" from DEV; the QA log shows the listener
   picking up the message. PROD: run it from QA; the PROD log shows the same.
5. E-mail: trigger a notification (for example a failed DQ rule) and check it
   arrives from the alerts mailbox.

## Removed settings (kept here for later use)

### VM scaler (VMSS)

The app can grow and shrink an Azure **VM Scale Set** of worker VMs based on
the number of queued DQ jobs (`Backend/vm_scaler.py`, started from `main.py`).
Container Apps scale on their own (KEDA), so the install does not use it and
these settings were removed from the Container Apps in December 2026 (release
1.0.990). The code is still in the app. To use it again on a VM-based
deployment, add these settings:

| Setting | Default | Meaning |
|---|---|---|
| `ENABLE_VM_SCALER` | `false` | `true` starts the scaler thread |
| `AZURE_SUBSCRIPTION_ID` | none | Subscription of the scale set |
| `AZURE_RESOURCE_GROUP` | none | Resource group of the scale set |
| `AZURE_VMSS_NAME` | none | Name of the VM Scale Set |
| `MIN_VMS` | `0` | Fewest VMs to keep |
| `MAX_VMS` | `10` | Most VMs to start |
| `JOBS_PER_VM` | `2` | Queued jobs one VM handles; VMs wanted = queued jobs / this, rounded up |
| `POLL_INTERVAL_SECONDS` | `30` | How often the queue is checked |
| `SCALE_IN_COOLDOWN_SECONDS` | `60` | Seconds to wait before removing VMs (scale-in only) |
| `VM_IDLE_TIMEOUT_MINUTES` | `20` | Remove VMs only when no user has called the API for this long |

The scaler signs in with `USER_ASSIGNED_IDENTITY_CLIENT_ID` (or the service
principal: `AZURE_CLIENT_ID` / `AZURE_CLIENT_SECRET`), which needs
**Virtual Machine Contributor** on the scale set.

## Open items

- **Scale and size** (`minReplicas`, `maxReplicas`, `appCpu`, `appMemory`) are
  template defaults (0–20 replicas, 0.5 CPU, 1 GiB); change them in
  `main.bicep` per client until they are asked by the installer.
