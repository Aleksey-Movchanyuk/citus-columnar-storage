#!/usr/bin/env bash
# Creates a throwaway, isolated GCP environment for the sharding benchmark:
#
#   citus-coord  e2-standard-4  (4 vCPU, 16GB)  coordinator, holds no shards
#   citus-w1     n2-standard-8  (8 vCPU, 32GB)  worker (also runs the single-node baseline)
#   citus-w2     n2-standard-8  (8 vCPU, 32GB)  worker
#
# Each VM: Container-Optimized OS (Docker preinstalled), 100GB pd-ssd boot
# disk (encrypted at rest by default), Shielded VM, no external IP, no
# service account. Own VPC; Postgres (5432) is open only inside the subnet;
# SSH only through Identity-Aware Proxy. Cloud NAT gives outbound access so
# the VMs can pull the citusdata/citus image.
#
# Usage: PROJECT=<gcp-project-id> ./11_gcp_up.sh
#        NODES=baseline creates only citus-w1 (single-node baseline).
# Tear down with 11_gcp_down.sh (same PROJECT/REGION/ZONE).
set -euo pipefail

PROJECT=${PROJECT:?set PROJECT to your GCP project id}
REGION=${REGION:-europe-west2}
ZONE=${ZONE:-europe-west2-b}
NET=citus-bench-net
CIDR=10.20.0.0/24
G="gcloud --project $PROJECT --quiet"

$G compute networks create "$NET" --subnet-mode=custom
$G compute networks subnets create citus-bench-subnet --network "$NET" \
  --region "$REGION" --range "$CIDR"
$G compute firewall-rules create citus-bench-allow-pg --network "$NET" \
  --allow tcp:5432 --source-ranges "$CIDR" --target-tags citus-bench
$G compute firewall-rules create citus-bench-allow-iap-ssh --network "$NET" \
  --allow tcp:22 --source-ranges 35.235.240.0/20 --target-tags citus-bench
$G compute routers create citus-bench-router --network "$NET" --region "$REGION"
$G compute routers nats create citus-bench-nat --router citus-bench-router \
  --region "$REGION" --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges

create_vm() {
  $G compute instances create "$1" --zone "$ZONE" --machine-type "$2" \
    --subnet citus-bench-subnet --no-address \
    --image-family cos-stable --image-project cos-cloud \
    --boot-disk-type pd-ssd --boot-disk-size 100GB \
    --no-service-account --no-scopes \
    --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring \
    --metadata enable-oslogin=TRUE \
    --tags citus-bench --labels purpose=citus-bench
}
create_vm citus-w1 n2-standard-8
if [ "${NODES:-all}" != baseline ]; then
  create_vm citus-coord e2-standard-4
  create_vm citus-w2 n2-standard-8
fi

$G compute instances list --filter="labels.purpose=citus-bench"
