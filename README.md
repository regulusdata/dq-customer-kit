# DQ App — customer kit

Everything needed to run the DQ App in your own Azure subscription.

| Step | What | Guide |
|---|---|---|
| 1 | Create the Azure resources (registry, Container App, database, Key Vault, identity, network) | [infra/azure/README.md](infra/azure/README.md) |
| 2 | Finish the environment (app registration redirect URI, database role, pipeline access, e-mail) | [infra/azure/POST-INSTALL.md](infra/azure/POST-INSTALL.md) |
| 3 | Build the DQ App image from a release and deploy it (Azure DevOps pipeline) | [dqpipelines/whl-docker-image/readme.md](dqpipelines/whl-docker-image/readme.md) |

Copy this repo into your own Azure DevOps project or GitHub organization
(import, or clone and push; see step 1 of the pipeline guide). Your copy does
not change when the DQ team updates the kit.

Releases of the DQ App (compiled packages, no source code) are downloaded by
the pipeline from GitHub `regulusdata/dq-packages` with a read-only token that
the DQ team gives you.
