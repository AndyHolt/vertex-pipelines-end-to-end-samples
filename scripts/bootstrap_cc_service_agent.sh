#!/usr/bin/env bash

# Copyright 2026 Datatonic

# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at

#     https://www.apache.org/licenses/LICENSE-2.0

# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Ensures the Vertex AI Custom Code Service Agent exists in the target project.
#
# Google creates service-<project number>@gcp-sa-aiplatform-cc.iam.gserviceaccount.com
# only the first time custom training code runs in a project, so a newly created project
# has no agent for Terraform to grant Artifact Registry access to, and the apply fails
# with "Service account ... does not exist". Submitting a throwaway CustomJob is the only
# supported way to force the agent into existence.

set -euo pipefail

PROJECT_ID="${1:?Usage: $0 <project_id> <region>}"
REGION="${2:?Usage: $0 <project_id> <region>}"

agent_exists() {
  gcloud projects get-iam-policy "$PROJECT_ID" \
    --flatten="bindings[].members" \
    --filter="bindings.members~gcp-sa-aiplatform-cc" \
    --format="value(bindings.members)" 2>/dev/null | grep -q .
}

if agent_exists; then
  echo "Vertex AI Custom Code Service Agent already exists in $PROJECT_ID"
  exit 0
fi

echo "Creating Vertex AI Custom Code Service Agent in $PROJECT_ID via a throwaway CustomJob"
JOB=$(gcloud ai custom-jobs create \
  --project="$PROJECT_ID" \
  --region="$REGION" \
  --display-name=bootstrap-cc-service-agent \
  --worker-pool-spec=replica-count=1,machine-type=n1-standard-4,container-image-uri=gcr.io/google-appengine/python \
  --format="value(name)" 2>/dev/null | grep '^projects/' | tail -1)

# The agent appears within seconds of submission. The job itself does no useful work,
# so cancel it as soon as the agent shows up rather than paying for the training node.
for _ in $(seq 1 30); do
  if agent_exists; then
    break
  fi
  sleep 5
done

gcloud ai custom-jobs cancel "$JOB" --project="$PROJECT_ID" --region="$REGION" >/dev/null 2>&1 || true

if ! agent_exists; then
  echo "Timed out waiting for the Vertex AI Custom Code Service Agent to be created" >&2
  exit 1
fi

echo "Vertex AI Custom Code Service Agent created"
