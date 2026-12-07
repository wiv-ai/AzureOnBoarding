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

# ---- FOCUS export helpers ----
# Kept in this file, not sourced from another one: Cloud Shell users download
# only this script (WIV-4384). startup.sh has the same functions; change both.
#
# 2025-03-01 is required for dataOverwriteBehavior=OverwritePreviousReport
# (one RunID per month folder), so re-running a month replaces it, not duplicates it.
COST_EXPORT_API_VERSION="${COST_EXPORT_API_VERSION:-2025-03-01}"
# Override with FOCUS_EXPORT_BACKFILL_MONTHS=<n> (0 skips) for tenants with many
# subscriptions: subscription-scoped exports queue n runs per subscription.
FOCUS_EXPORT_BACKFILL_MONTHS="${FOCUS_EXPORT_BACKFILL_MONTHS:-12}"

# Queue Custom /run for each of the prior N completed calendar months, then the
# caller triggers an empty MonthToDate run for the current month. Azure accepts
# at most one calendar month per Execute call; 429s are retried.
# $4 (optional): newline-separated YYYY-MM months to skip (already exported).
# Sets FOCUS_BACKFILL_QUEUED / FOCUS_BACKFILL_SKIPPED / FOCUS_BACKFILL_FAILED.
trigger_focus_export_backfill() {
  local export_scope_base="$1"
  local export_name="$2"
  local months="${3:-$FOCUS_EXPORT_BACKFILL_MONTHS}"
  local skip_months="${4:-}"
  local periods period_from period_to body attempt max_attempts=5 rest_out

  FOCUS_BACKFILL_QUEUED=0
  FOCUS_BACKFILL_SKIPPED=0
  FOCUS_BACKFILL_FAILED=0

  echo "🔄 Backfilling FOCUS export for prior ${months} month(s)..."
  periods=$(python3 - "$months" <<'PY'
import calendar
import sys
from datetime import datetime, timezone

months = int(sys.argv[1])
if months <= 0:
    raise SystemExit(0)
anchor = datetime.now(timezone.utc)
year, month = anchor.year, anchor.month - months
while month <= 0:
    month += 12
    year -= 1
for _ in range(months):
    last_day = calendar.monthrange(year, month)[1]
    print(f"{year:04d}-{month:02d}-01T00:00:00Z {year:04d}-{month:02d}-{last_day:02d}T00:00:00Z")
    month += 1
    if month > 12:
        month = 1
        year += 1
PY
)

  while IFS=' ' read -r period_from period_to; do
    [ -z "$period_from" ] && continue
    if [ -n "$skip_months" ] && printf '%s\n' "$skip_months" | grep -qx "${period_from:0:7}"; then
      echo "   ⏭️  ${period_from:0:7} already exported"
      FOCUS_BACKFILL_SKIPPED=$((FOCUS_BACKFILL_SKIPPED + 1))
      continue
    fi
    body=$(cat <<EOF
{"timeFrame":"Custom","timePeriod":{"from":"${period_from}","to":"${period_to}"}}
EOF
)
    for attempt in $(seq 1 "$max_attempts"); do
      if rest_out=$(az rest --method POST \
        --uri "${export_scope_base}/${export_name}/run?api-version=${COST_EXPORT_API_VERSION}" \
        --body "$body" \
        --headers "Content-Type=application/json" \
        -o none 2>&1); then
        echo "   ✅ Queued ${period_from:0:7}"
        FOCUS_BACKFILL_QUEUED=$((FOCUS_BACKFILL_QUEUED + 1))
        break
      fi
      if echo "$rest_out" | grep -qiE '429|TooManyRequests|throttl|Retry-After'; then
        if [ "$attempt" -lt "$max_attempts" ]; then
          echo "   ⏳ ${period_from:0:7} throttled — retry ${attempt}/${max_attempts} in 60s..."
          sleep 60
          continue
        fi
      fi
      echo "   ⚠️  Could not queue backfill for ${period_from:0:7} (continuing): ${rest_out:0:200}"
      FOCUS_BACKFILL_FAILED=$((FOCUS_BACKFILL_FAILED + 1))
      break
    done
  done <<< "$periods"
}

# Print the export JSON (with run history) when <scope>/<name> exists and is a
# FocusCost export; return 1 otherwise. <scope> ends in .../exports.
get_focus_export() {
  local scope="$1" name="$2" out
  out=$(az rest --method GET \
    --uri "${scope}/${name}?api-version=${COST_EXPORT_API_VERSION}&\$expand=runHistory" 2>/dev/null) || return 1
  printf '%s' "$out" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except ValueError:
    raise SystemExit(1)
kind = ((data.get("properties") or {}).get("definition") or {}).get("type")
raise SystemExit(0 if kind == "FocusCost" else 1)
' || return 1
  printf '%s' "$out"
}

# Read export JSON on stdin; print YYYY-MM for each month that already has a
# Custom run (Queued, InProgress or Completed). Failed runs are not listed, so
# they are retried.
focus_export_done_months() {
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

# Read export JSON on stdin; print one destination field: resourceId,
# container or rootFolderPath.
focus_export_destination() {
  python3 -c '
import json, sys
field = sys.argv[1]
try:
    data = json.load(sys.stdin)
except ValueError:
    raise SystemExit(0)
dest = (((data.get("properties") or {}).get("deliveryInfo") or {}).get("destination") or {})
print(dest.get(field) or "")
' "$1"
}
# ---- end FOCUS export helpers ----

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

  if ! export_json=$(get_focus_export "$scope" "$EXPORT_NAME"); then
    echo "   ⏭️  No '$EXPORT_NAME' FOCUS export on this subscription (not onboarded here, or no read access)"
    NO_EXPORT_SUBS="${NO_EXPORT_SUBS} ${sub_id}"
    echo ""
    continue
  fi

  skip_months=""
  if [ "$FORCE" != "1" ]; then
    skip_months=$(printf '%s' "$export_json" | focus_export_done_months)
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
