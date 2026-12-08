# Azure onboarding (FOCUS billing export → Blob)

Manual / Cloud Shell onboarding for Azure cost integrations. Provisions the same **direct blob** billing path as Wiv product onboarding (Generate Integration Link and in-app keyless installer).

Synapse is **not** part of this flow. Legacy Synapse scripts remain in the repo for older integrations only.

## What the script sets up

| Piece | Detail |
|-------|--------|
| **App registration** | `wiv_account` service principal (client-secret auth for manual installs) |
| **Billing account roles** | Enrollment Reader (EA) or Billing account reader (MCA / partner) |
| **Per-subscription ARM roles** | Reader, Monitoring Reader, Cost Management Reader on every billed subscription (`billingSubscriptions` API). Subscriptions owned by another tenant (CSP customers, transferred subscriptions) or no longer resolvable are detected automatically and skipped with a per-tenant summary; their cost still flows through the FOCUS export. **POC:** you can grant those roles only on subscriptions you pick, and skip the management group. **MSP / CSP partner:** answer **y** to *billing export only* to skip these entirely (customer subscriptions are in customer tenants and not reachable from the partner login). |
| **Reservations Reader** | Built-in role at `/providers/Microsoft.Capacity` so Wiv can read reservation orders. Not a per-subscription role; still granted in POC, skipped in MSP billing-export-only mode. Requires **User Access Administrator** at tenant level (Global Admin / subscription Owner is not enough; [elevate access](https://learn.microsoft.com/azure/role-based-access-control/elevate-access-global-admin) first). Onboarding fails if that assignment is denied. |
| **FOCUS export** | Daily Parquet/Snappy at billing-account scope → `rg-wiv` storage; seeds prior **12 months** via Custom `/run` plus MonthToDate (set `FOCUS_EXPORT_BACKFILL_MONTHS` to change; `0` skips) |
| **Export identity** | System-assigned managed identity on the export (required when storage has `allowSharedKeyAccess=false`) |
| **Blob access** | Storage Blob Data Reader on the export storage account for the SP |
| **Management group (optional)** | Reader + Monitoring Reader at a management group (inherits to subs under the MG, including new ones you place there) |

## Prerequisites

- Azure CLI (`az`), `curl`, `python3`
- Logged in as a tenant/billing admin with rights to create app registrations, billing exports, and role assignments
- **User Access Administrator** at tenant level to grant Reservations Reader at `/providers/Microsoft.Capacity` (Entra **Global Administrator** alone is not enough)
- A billing account visible to the login (EA, MCA, or CSP partner MCA) for partner / direct onboarding. **T2 CSP customer tenants** often have none — the script skips BA setup and creates one FOCUS export per visible subscription into a new storage account (`billing_scan_all_exports`); each export gets its own 12-month backfill

## Quick start (Cloud Shell)

1. Clone and open Cloud Shell profile (or run locally after `az login`):

```bash
git clone https://github.com/wiv-ai/AzureOnBoarding.git
cd AzureOnBoarding
```

2. Run the onboarding script:

```bash
bash .cloudshell/startup.sh
```

3. Follow prompts:

- Pick the **host subscription** (where `rg-wiv` and billing storage live)
- Paste the **billing account name** from `az billing account list`, or **Enter to skip** when none are listed (customer / T2 CSP tenant). Skipped runs can still grant local subscription ARM roles and accept an existing FOCUS storage account name
- **CSP customer tenants:** the billing-account list shows each account's status and relationship type. An account marked `CSPCustomer` belongs to a tenant that buys Azure through a CSP partner (for example Sherweb). The partner bills those subscriptions, so their cost is not on that account and a billing-account export of it is empty or partial. Press **Enter** to use subscription-only mode instead; picking a `CSPCustomer` account asks for confirmation. Disabled accounts are refused
- **MSP / CSP partner:** answer **y** to the **billing export only** prompt (default **y** when the billing account is a `MicrosoftPartnerAgreement`). This skips Reservations Reader, per-subscription ARM roles and the management group; only the billing-account roles and the FOCUS export are set up
- Optionally answer **y** to the **POC** prompt to grant Reader / Monitoring Reader only on chosen subscription IDs (skips all-billed ARM roles and the management-group step)
- Otherwise optionally select a **management group** from the numbered list (or **Skip** — new subscriptions will not inherit MG-scoped access)

4. Save the output **client secret** (always minted each run, including re-runs of an existing `wiv_account` — prior secrets stay valid). Store it in your secret manager; do not commit it.

5. In Wiv, create or verify an Azure integration with:

The script prints a ready-to-paste JSON secret at the end, including host `subscription_id`, storage resource ID, container, root folder, and export name. Shape:

```json
{
  "auth_method": "client_secret",
  "tenant_id": "<Azure AD tenant>",
  "app_id": "<from script output>",
  "client_secret": "<from script output>",
  "sp_object_id": "<from script output>",
  "billing_account_name": "<selected billing account>",
  "billing_query_backend": "blob",
  "billing_storage_account": "<wivbill… from script>",
  "billing_storage_resource_id": "<from script output>",
  "billing_container": "billing-exports",
  "billing_root_folder": "billing-data",
  "billing_export_name": "WivFocusDailyExport",
  "subscription_id": "<host subscription>"
}
```

For **keyless** (`federated_workload`) integrations, use **Generate Integration Link** or in-app onboarding instead — the script is the client-secret / manual operator path.

## Architecture (blob-only)

```
Billing account (EA / MCA / partner)
        │
        ▼
  FOCUS daily export (Parquet)
        │
        ▼
  Storage account (rg-wiv / wivbill*)
  allowSharedKeyAccess=false
        │
        ▼
  Wiv queries blobs directly
  (billing_query_backend: blob)
```

## Idempotency and re-runs

Safe to re-run, including to pick up new subscriptions or fill cost history gaps. The script:

- Reuses an existing `wiv_account` SP and, by default, its client secret: nothing new is created and the final JSON shows a placeholder, so the integration already in Wiv needs no change. Answer **y** at the secret prompt (or set `WIV_NEW_SECRET=y`) to add a new secret instead; earlier secrets keep working (`--append`)
- Reuses an existing FOCUS export when its destination storage is valid
- **Subscription-only mode:** reuses the storage account an existing Wiv export writes to (or a `wivbill*` account already in `rg-wiv`) instead of creating a new one. Exports already pointing there with Parquet/Snappy and month overwrite are left as they are; missing or mis-pointed ones are created or updated. New subscriptions get an export
- Backfills only months that have no Custom export run yet, on both billing-account and subscription exports. A repointed export is backfilled in full, since its earlier runs went elsewhere
- Patches billing storage security (`allowSharedKeyAccess=false`) when needed
- Skips role assignments that already exist

## Backfill existing subscription exports

Tenants onboarded in subscription-only mode before WIV-4353 have 12 months of history on the host subscription only. Run this from the same login that ran onboarding (it needs export rights on each subscription; Wiv's own service principal is read-only and cannot queue runs):

```bash
bash .cloudshell/backfill_focus_exports.sh                # all enabled subscriptions
bash .cloudshell/backfill_focus_exports.sh <sub-id> ...   # only these subscriptions
```

It finds `WivFocusDailyExport` on each subscription and queues one Custom run per missing month. It creates nothing and leaves export settings alone, so data lands in the storage account Wiv already reads. Months that already have a Custom run are skipped, so it is safe to re-run (`FORCE=1` re-queues them). `FOCUS_EXPORT_BACKFILL_MONTHS` sets the month count (default 12).

## Move a CSP customer tenant to subscription-only mode

A tenant onboarded at billing-account scope on a `CSPCustomer` account gets an export with little or no cost: in Wiv, Azure cost is empty or covers only directly billed subscriptions. To fix it:

1. Re-run onboarding in the customer tenant and press **Enter** at the billing account prompt. The script keeps the existing service principal and client secret, creates one `WivFocusDailyExport` per subscription under `billing-data/<subscription-id>`, and backfills 12 months on each.
2. Delete the old billing-account export and the files it wrote. Wiv's scan-all mode reads every Parquet file under `billing-data/`, so files left in `billing-data/WivFocusDailyExport/` would count directly billed subscriptions twice:

   ```bash
   az rest --method delete --url "https://management.azure.com/providers/Microsoft.Billing/billingAccounts/<billing-account-name>/providers/Microsoft.CostManagement/exports/WivFocusDailyExport?api-version=2025-03-01"
   az storage blob delete-batch --account-name <storage-account> --source billing-exports --pattern "billing-data/WivFocusDailyExport/*" --auth-mode login
   ```

3. Tell Wiv the tenant now uses one export per subscription. Wiv must update the integration to read the per-subscription exports, even when the script reused the existing storage account and client secret. Until then, Wiv shows no cost for these subscriptions.

## Product onboarding (recommended)

| Path | Auth | Same provisioning engine? |
|------|------|-----------------------------|
| In-app Azure wizard | `federated_workload` | Yes |
| Generate Integration Link | `federated_workload` | Yes |
| This Cloud Shell script | `client_secret` | Same resources; manual steps |

Backend docs (in `wiv-ai/backend`):

- `wf_operations/src/integrations/azure/AZURE_KEYLESS_INSTALLATION_API.md`
- `wf_operations/src/integrations/azure/AZURE_ONBOARD_LINK_API.md`
- `wf_operations/src/integrations/azure/AZURE_PLATFORM_HANDOFF.md`

## Legacy Synapse scripts (deprecated)

These are **not** used for new Wiv integrations:

| File | Notes |
|------|--------|
| `startup_with_billing_synapse.sh` | Old all-in-one Synapse + export setup |
| `csp_billing_synapse_setup.sh` | CSP-focused Synapse variant |
| `synapse_remote_query_client.py` | Query helper for legacy Synapse workspaces |
| `diagnose_synapse_auth.py` | Synapse auth diagnostics |

Existing integrations that still have `workspace_name` in the secret can use Synapse as a runtime fallback until migrated to blob-only.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|----------------|-----|
| Export create fails with shared-key / auth error | Storage has shared key disabled but export has no managed identity | Re-run script (adds `identity: SystemAssigned` on export) or recreate export |
| Subscription missing in Wiv after onboard | SP lacks Reader on that sub | Script grants via `billingSubscriptions`; re-run or assign roles manually |
| `AADSTS700016` in workflows | App registration deleted or wrong `tenant_id` | Re-onboard; do not bulk-delete `wiv_account-*` apps still referenced by integrations |
| Billing export 403 | Billing role not propagated | Wait a few minutes; confirm Enrollment Reader / Billing account reader on the SP |
| No data in Wiv yet | First export run pending | FOCUS export can take 5–30 minutes after creation |
| Export runs complete but Azure cost in Wiv is empty or tiny | Export is on a `CSPCustomer` billing account; CSP subscriptions are billed by the partner | [Move the tenant to subscription-only mode](#move-a-csp-customer-tenant-to-subscription-only-mode) |

## License

Part of the wiv.ai Azure onboarding suite.
