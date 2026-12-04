#!/bin/bash
#
# Wiv Azure - backfill existing FOCUS exports (no onboarding)
# ------------------------------------------------------------
# For tenants already onboarded with subscription-scoped FOCUS exports
# (no billing account visible, e.g. T2 CSP customers). Before WIV-4353 the
# onboarding script backfilled only the host subscription, so every other
# subscription has cost history only from its onboarding date.
#
# For each subscription this script finds the existing Wiv export and queues a
# Custom run for each of the prior N completed months it has not run yet. It
# creates nothing and changes no export settings; data lands in the storage
# account Wiv already reads.
#
# Usage (Azure Cloud Shell, Bash or PowerShell):
#   bash .cloudshell/backfill_focus_exports.sh                # all enabled subscriptions
#   bash .cloudshell/backfill_focus_exports.sh <sub-id> ...   # only these subscriptions
#
# Environment:
#   FOCUS_EXPORT_BACKFILL_MONTHS   months to backfill (default 12)
#   EXPORT_NAME                    export to backfill (default WivFocusDailyExport)
#   FORCE=1                        re-queue months that already have a Custom run
#
# Needs Cost Management export rights (Owner, Contributor or Cost Management
# Contributor) on each subscription: the same login that ran onboarding.

set -o pipefail

# shellcheck source=lib/focus_export_backfill.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/focus_export_backfill.sh"

EXPORT_NAME="${EXPORT_NAME:-WivFocusDailyExport}"
FORCE="${FORCE:-0}"

if ! az account show >/dev/null 2>&1; then
  echo "❌ Not logged in. Run: az login"
  exit 1
fi

echo "Tenant ID: $(az account show --query tenantId -o tsv)"
echo "Export:    $EXPORT_NAME"
echo "Months:    $FOCUS_EXPORT_BACKFILL_MONTHS"
echo ""

if [ "$#" -gt 0 ]; then
  SUB_IDS="$*"
else
  SUB_IDS=$(az account list --query "[?state=='Enabled'].id" -o tsv 2>/dev/null)
fi
if [ -z "$SUB_IDS" ]; then
  echo "❌ No enabled subscriptions visible to this login."
  exit 1
fi

# Prints YYYY-MM for each completed calendar month that already has a Custom run
# (Queued, InProgress or Completed). Failed runs are not listed, so they are retried.
done_months_from_run_history() {
  python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    raise SystemExit(0)
runs = ((data.get("properties") or {}).get("runHistory") or {}).get("value") or []
seen = set()
for run in runs:
    props = run.get("properties") or {}
    if str(props.get("status", "")).lower() not in {"queued", "inprogress", "completed"}:
        continue
    settings = props.get("runSettings") or {}
    if str(settings.get("timeFrame", "")).lower() != "custom":
        continue
    start = str((settings.get("timePeriod") or {}).get("from") or "")
    if len(start) >= 7:
        seen.add(start[:7])
for month in sorted(seen):
    print(month)
'
}

TOTAL_SUBS=0
NO_EXPORT_SUBS=""
FAILED_SUBS=""
QUEUED_TOTAL=0
SKIPPED_TOTAL=0

for sub_id in $SUB_IDS; do
  TOTAL_SUBS=$((TOTAL_SUBS + 1))
  sub_name=$(az account show --subscription "$sub_id" --query name -o tsv 2>/dev/null || true)
  echo "📊 ${sub_name:-$sub_id} ($sub_id)"
  scope="https://management.azure.com/subscriptions/${sub_id}/providers/Microsoft.CostManagement/exports"

  if ! export_json=$(az rest --method GET \
    --uri "${scope}/${EXPORT_NAME}?api-version=${COST_EXPORT_API_VERSION}&\$expand=runHistory" 2>&1); then
    if echo "$export_json" | grep -qiE 'NotFound|404|does not exist'; then
      echo "   ⏭️  No '$EXPORT_NAME' export on this subscription (not onboarded here)"
      NO_EXPORT_SUBS="${NO_EXPORT_SUBS} ${sub_id}"
    else
      echo "   ❌ Could not read the export: ${export_json:0:240}"
      FAILED_SUBS="${FAILED_SUBS} ${sub_id}"
    fi
    echo ""
    continue
  fi

  skip_months=""
  if [ "$FORCE" != "1" ]; then
    skip_months=$(printf '%s' "$export_json" | done_months_from_run_history)
  fi

  trigger_focus_export_backfill "$scope" "$EXPORT_NAME" "$FOCUS_EXPORT_BACKFILL_MONTHS" "$skip_months"
  QUEUED_TOTAL=$((QUEUED_TOTAL + FOCUS_BACKFILL_QUEUED))
  SKIPPED_TOTAL=$((SKIPPED_TOTAL + FOCUS_BACKFILL_SKIPPED))
  if [ "$FOCUS_BACKFILL_FAILED" -gt 0 ]; then
    FAILED_SUBS="${FAILED_SUBS} ${sub_id}"
  fi
  echo ""
done

echo "====================================================================="
echo "Subscriptions checked:   $TOTAL_SUBS"
echo "Months queued:           $QUEUED_TOTAL"
echo "Months already exported: $SKIPPED_TOTAL"
if [ -n "$NO_EXPORT_SUBS" ]; then
  echo "No Wiv export (skipped):${NO_EXPORT_SUBS}"
fi
if [ -n "$FAILED_SUBS" ]; then
  echo "⚠️  Some months failed on:${FAILED_SUBS}"
  echo "   Check the login has export rights there, then re-run this script."
  echo "   Months already queued are skipped on re-run."
  exit 2
fi
echo "✅ Done. Azure runs the queued exports over the next minutes to hours;"
echo "   Wiv picks the files up on its next billing sync."
