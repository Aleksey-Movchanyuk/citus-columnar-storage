#!/usr/bin/env bash
# Deletes everything 11_gcp_up.sh created. Safe to re-run.
# Usage: PROJECT=<gcp-project-id> ./11_gcp_down.sh
set -uo pipefail

PROJECT=${PROJECT:?set PROJECT to your GCP project id}
REGION=${REGION:-europe-west2}
ZONE=${ZONE:-europe-west2-b}
G="gcloud --project $PROJECT --quiet"

for vm in citus-coord citus-w1 citus-w2; do
  $G compute instances delete "$vm" --zone "$ZONE" --delete-disks=all 2>/dev/null
done
$G compute routers nats delete citus-bench-nat --router citus-bench-router --region "$REGION"
$G compute routers delete citus-bench-router --region "$REGION"
$G compute firewall-rules delete citus-bench-allow-pg citus-bench-allow-iap-ssh
$G compute networks subnets delete citus-bench-subnet --region "$REGION"
$G compute networks delete citus-bench-net

echo "Left over (should be empty):"
$G compute instances list --filter="labels.purpose=citus-bench"
$G compute disks list --filter="name~^citus-"
$G compute networks list --filter="name=citus-bench-net"
