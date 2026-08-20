#!/usr/bin/env bash

# Copyright 2026 Datatonic
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Copy a filtered slice of bigquery-public-data Chicago taxi trips into a
# regional dataset in the same project (default: europe-west2).
#
# Public data lives in the US multi-region, so this script:
#   1. Materializes a date-filtered table into a temporary US dataset
#   2. Cross-region copies it into the destination regional dataset via
#      BigQuery Data Transfer Service (no GCS export/load)
#   3. Cleans up the temporary US dataset and transfer config
#
# Required environment variables (see README setup):
#   DEV_PROJECT_ID  Google Cloud project ID
#   DEV_LOCATION    Destination BigQuery region (e.g. europe-west2)
#
# Optional:
#   BQ_DATASET_ID       Destination dataset (default: chicago_taxi_trips)
#   BQ_TABLE_ID         Destination table (default: taxi_trips)
#   WINDOW_START        Inclusive trip date lower bound (default: 2013-05-01)
#   WINDOW_END          Inclusive trip date upper bound (default: 2013-06-01)
#                       Defaults match the training pipeline's preprocessing
#                       window for timestamp 2013-08-01 (2–3 months prior).
#   STAGING_DATASET_ID  Temporary US dataset (default: chicago_taxi_trips_us)
#   KEEP_STAGING        If set to true, leave the US staging dataset in place

set -euo pipefail

: "${DEV_PROJECT_ID:?Set DEV_PROJECT_ID (e.g. export DEV_PROJECT_ID=my-dev-gcp-project)}"
: "${DEV_LOCATION:?Set DEV_LOCATION (e.g. export DEV_LOCATION=europe-west2)}"

PROJECT_ID="${DEV_PROJECT_ID}"
DEST_LOCATION="${DEV_LOCATION}"
DEST_DATASET_ID="${BQ_DATASET_ID:-chicago_taxi_trips}"
DEST_TABLE_ID="${BQ_TABLE_ID:-taxi_trips}"
STAGING_DATASET_ID="${STAGING_DATASET_ID:-chicago_taxi_trips_us}"
WINDOW_START="${WINDOW_START:-2013-05-01}"
WINDOW_END="${WINDOW_END:-2013-06-01}"
KEEP_STAGING="${KEEP_STAGING:-false}"
PUBLIC_SOURCE="bigquery-public-data.chicago_taxi_trips.taxi_trips"
TRANSFER_DISPLAY_NAME="copy-${STAGING_DATASET_ID}-to-${DEST_DATASET_ID}-$(date -u +%Y%m%d%H%M%S)"

echo "Project:            ${PROJECT_ID}"
echo "Destination region: ${DEST_LOCATION}"
echo "Destination table:  ${PROJECT_ID}.${DEST_DATASET_ID}.${DEST_TABLE_ID}"
echo "Date window:        ${WINDOW_START} → ${WINDOW_END}"
echo

echo "Copying trips with DATE(trip_start_timestamp) BETWEEN ${WINDOW_START} AND ${WINDOW_END}"
echo

echo "Ensuring BigQuery Data Transfer API is enabled"
gcloud services enable bigquery.googleapis.com bigquerydatatransfer.googleapis.com \
  --project="${PROJECT_ID}" >/dev/null

echo "Ensuring destination dataset ${DEST_DATASET_ID} exists in ${DEST_LOCATION}"
if ! bq --project_id="${PROJECT_ID}" show --format=none "${PROJECT_ID}:${DEST_DATASET_ID}" >/dev/null 2>&1; then
  bq --location="${DEST_LOCATION}" --project_id="${PROJECT_ID}" mk \
    --dataset \
    --description="Chicago Taxi Trips with Turbo Template" \
    "${PROJECT_ID}:${DEST_DATASET_ID}"
fi

echo "Ensuring US staging dataset ${STAGING_DATASET_ID} exists"
if ! bq --project_id="${PROJECT_ID}" show --format=none "${PROJECT_ID}:${STAGING_DATASET_ID}" >/dev/null 2>&1; then
  bq --location=US --project_id="${PROJECT_ID}" mk \
    --dataset \
    --description="Temporary US staging dataset for cross-region taxi data copy" \
    "${PROJECT_ID}:${STAGING_DATASET_ID}"
fi

echo "Materializing filtered public data into ${PROJECT_ID}.${STAGING_DATASET_ID}.${DEST_TABLE_ID}"
bq query \
  --project_id="${PROJECT_ID}" \
  --location=US \
  --use_legacy_sql=false \
  --replace \
  --destination_table="${PROJECT_ID}:${STAGING_DATASET_ID}.${DEST_TABLE_ID}" \
  "SELECT * FROM \`${PUBLIC_SOURCE}\`
   WHERE DATE(trip_start_timestamp) BETWEEN DATE('${WINDOW_START}') AND DATE('${WINDOW_END}')"

cleanup() {
  local transfer_config="${1:-}"
  if [[ -n "${transfer_config}" ]]; then
    echo "Deleting transfer config ${transfer_config}"
    bq rm -f --transfer_config "${transfer_config}" >/dev/null 2>&1 || true
  fi
  if [[ "${KEEP_STAGING}" != "true" ]]; then
    echo "Deleting US staging dataset ${STAGING_DATASET_ID}"
    bq --project_id="${PROJECT_ID}" rm -r -f -d "${PROJECT_ID}:${STAGING_DATASET_ID}" >/dev/null 2>&1 || true
  else
    echo "Keeping US staging dataset ${STAGING_DATASET_ID} (KEEP_STAGING=true)"
  fi
}

# Prefer the resource name printed by `bq mk`; fall back to listing by display name.
# Avoid --format=csv here — bq returns an empty list for transfer configs in that format.
resolve_transfer_config() {
  local display_name="$1"
  local attempt config
  for attempt in $(seq 1 10); do
    config="$(
      bq ls --transfer_config \
        --project_id="${PROJECT_ID}" \
        --transfer_location="${DEST_LOCATION}" \
        --format=prettyjson \
        --max_results=100 \
      | awk -v n="${display_name}" '
          /"displayName":/ {
            display = $0
            sub(/.*"displayName":[[:space:]]*"/, "", display)
            sub(/".*/, "", display)
          }
          /"name":/ {
            name = $0
            sub(/.*"name":[[:space:]]*"/, "", name)
            sub(/".*/, "", name)
            if (display == n) {
              print name
              exit 0
            }
          }
        '
    )"
    if [[ -n "${config}" ]]; then
      printf '%s\n' "${config}"
      return 0
    fi
    sleep 2
  done
  return 1
}

echo "Creating cross-region copy transfer into ${DEST_LOCATION}"
echo "(Complete any BigQuery Data Transfer authorization prompts if shown.)"
CREATE_LOG="$(mktemp)"
# Keep stdin on the TTY for auth prompts; tee preserves visible output while we parse the name.
bq mk --transfer_config \
  --project_id="${PROJECT_ID}" \
  --location="${DEST_LOCATION}" \
  --data_source=cross_region_copy \
  --target_dataset="${DEST_DATASET_ID}" \
  --display_name="${TRANSFER_DISPLAY_NAME}" \
  --no_auto_scheduling \
  --params="{
    \"source_project_id\":\"${PROJECT_ID}\",
    \"source_dataset_id\":\"${STAGING_DATASET_ID}\",
    \"overwrite_destination_table\":\"true\"
  }" 2>&1 | tee "${CREATE_LOG}"

TRANSFER_CONFIG="$(
  sed -n "s/.*Transfer configuration ['\"]\\([^'\"]*\\)['\"].*/\\1/p" "${CREATE_LOG}" | head -1
)"
rm -f "${CREATE_LOG}"

if [[ -z "${TRANSFER_CONFIG}" ]]; then
  echo "Resolving transfer config ${TRANSFER_DISPLAY_NAME}"
  TRANSFER_CONFIG="$(resolve_transfer_config "${TRANSFER_DISPLAY_NAME}")" || {
    echo "Failed to find transfer config with display name ${TRANSFER_DISPLAY_NAME}" >&2
    cleanup ""
    exit 1
  }
fi
echo "Using transfer config ${TRANSFER_CONFIG}"

trap 'cleanup "${TRANSFER_CONFIG}"' EXIT

echo "Starting transfer run for ${TRANSFER_CONFIG}"
RUN_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_LOG="$(mktemp)"
# Keep stdin on the TTY for prompts; tee preserves output while we parse the run name.
bq mk --transfer_run --run_time="${RUN_TIME}" "${TRANSFER_CONFIG}" 2>&1 | tee "${RUN_LOG}"

TRANSFER_RUN="$(
  tr -s '[:space:]' '\n' < "${RUN_LOG}" \
    | tr -d "\"'" \
    | grep -m1 '^projects/.*/runs/' \
    || true
)"
rm -f "${RUN_LOG}"

# Read state from JSON. The table output puts `state` in a column position that shifts
# because `params` contains spaces, so positional parsing never sees the real value.
transfer_run_state() {
  local json
  if [[ -n "${TRANSFER_RUN}" ]]; then
    json="$(bq show --transfer_run --format=prettyjson "${TRANSFER_RUN}" 2>/dev/null || true)"
  else
    json="$(
      bq ls --transfer_run \
        --run_attempt=LATEST \
        --max_results=1 \
        --transfer_location="${DEST_LOCATION}" \
        --format=prettyjson \
        "${TRANSFER_CONFIG}" 2>/dev/null || true
    )"
  fi
  printf '%s\n' "${json}" \
    | sed -n 's/.*"state"[[:space:]]*:[[:space:]]*"\([A-Z_]*\)".*/\1/p' \
    | head -1
}

echo "Waiting for cross-region copy to finish (typically 2-3 minutes)"
RUN_STATE=""
for _ in $(seq 1 60); do
  RUN_STATE="$(transfer_run_state)"
  case "${RUN_STATE}" in
    SUCCEEDED)
      echo "Cross-region copy succeeded"
      break
      ;;
    FAILED|CANCELLED)
      echo "Cross-region copy ${RUN_STATE}" >&2
      if [[ -n "${TRANSFER_RUN}" ]]; then
        bq ls --transfer_log --message_type='messageTypes:ERROR' "${TRANSFER_RUN}" >&2 || true
      fi
      exit 1
      ;;
    *)
      sleep 10
      ;;
  esac
done

if [[ "${RUN_STATE}" != "SUCCEEDED" ]]; then
  echo "Timed out waiting for cross-region copy (last state: ${RUN_STATE:-unknown})" >&2
  exit 1
fi

echo
echo "Done. Destination table:"
bq --project_id="${PROJECT_ID}" show "${PROJECT_ID}:${DEST_DATASET_ID}.${DEST_TABLE_ID}"
