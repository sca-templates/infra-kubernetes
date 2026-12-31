#!/usr/bin/env bash
# Copyright (c) 2026 sca-templates contributors
# SPDX-License-Identifier: MIT
# test-backup-iam.sh — prove the backup IAM policies before Terraform applies them.
# Starts a throwaway Floci with IAM enforcement on (the platform's emulator runs
# without it), creates the writer and reader roles from
# infrastructure/postgres-app/iam/, and checks with temporary credentials that:
#   - the real Barman Cloud binaries archive and restore WAL with the writer role;
#   - the writer cannot destroy a retained version or weaken the bucket;
#   - the reader (monthly restore verification) can read and nothing else.
# Needs only docker: no cluster, no AWS account.
#
# Known emulator gaps: Floci 2.3.0 authorizes a single DeleteObject carrying a
# version id as plain s3:DeleteObject, and does not authorize PutObjectRetention
# at all. Destruction is therefore asserted through the batch DeleteObjects API,
# which is authorized correctly, and the explicit denies through the IAM policy
# simulator. Only a real AWS account can prove the single-object calls.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=bootstrap/versions.sh
. bootstrap/versions.sh

ID="sca-iam-test-$$"
IAM_DIR="$PWD/infrastructure/postgres-app/iam"
BARMAN_IMAGE="${BARMAN_SIDECAR_IMAGE:-ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0}"
WORK="$(mktemp -d)"

cleanup() {
  docker rm -f "${ID}" >/dev/null 2>&1 || true
  docker network rm "${ID}" >/dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

for policy in backup-writer restore-reader; do
  sed -e 's/BACKUP_BUCKET/sca-test-cnpg/g' \
    -e 's#KMS_KEY_ARN#arn:aws:kms:us-east-1:000000000000:key/test#g' \
    "${IAM_DIR}/${policy}-policy.json" > "${WORK}/${policy}.json"
done
# The shipped trust policy only admits the EKS Pod Identity service; this test
# assumes the roles directly, so it trusts the emulated account instead.
cat > "${WORK}/trust.json" <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::000000000000:root"},"Action":"sts:AssumeRole"}]}
JSON

cat > "${WORK}/lib.sh" <<'SCRIPT'
export AWS_DEFAULT_REGION=us-east-1 AWS_PAGER="" HOME=/tmp
B=sca-test-cnpg
aws configure set default.s3.addressing_style path
allow() { local n="$1"; shift; "$@" >/dev/null 2>/tmp/err || { echo "FAIL: ${n} should be allowed: $(cat /tmp/err)" >&2; exit 1; }; echo "  allowed: ${n}"; }
deny() {
  local n="$1" out; shift
  out="$("$@" 2>&1)" || true
  printf '%s' "${out}" | grep -q 'AccessDenied' || { echo "FAIL: ${n} should be denied: ${out}" >&2; exit 1; }
  echo "  denied:  ${n}"
}
SCRIPT

cat > "${WORK}/setup.sh" <<'SCRIPT'
set -eu
. /work/lib.sh
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
for _ in $(seq 30); do aws s3api list-buckets >/dev/null 2>&1 && break; sleep 1; done
aws s3api create-bucket --bucket "$B" --object-lock-enabled-for-bucket >/dev/null
aws s3api create-bucket --bucket unrelated >/dev/null
aws s3api put-object-lock-configuration --bucket "$B" --object-lock-configuration \
  'ObjectLockEnabled=Enabled,Rule={DefaultRetention={Mode=GOVERNANCE,Days=14}}'
for role in backup-writer restore-reader; do
  aws iam create-role --role-name "$role" --assume-role-policy-document file:///work/trust.json >/dev/null
  aws iam put-role-policy --role-name "$role" --policy-name s3 --policy-document "file:///work/${role}.json"
  aws sts assume-role --role-arn "arn:aws:iam::000000000000:role/${role}" --role-session-name iam-test \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text \
    | awk '{print "AWS_ACCESS_KEY_ID="$1"\nAWS_SECRET_ACCESS_KEY="$2"\nAWS_SESSION_TOKEN="$3}' > "/work/${role}.env"
done
for action in s3:BypassGovernanceRetention s3:DeleteObjectVersion s3:PutObjectRetention s3:PutObjectLegalHold; do
  verdict="$(aws iam simulate-principal-policy --policy-source-arn arn:aws:iam::000000000000:role/backup-writer \
    --action-names "$action" --resource-arns "arn:aws:s3:::${B}/postgres-app/base" \
    --query 'EvaluationResults[0].EvalDecision' --output text)"
  [ "$verdict" = explicitDeny ] || { echo "FAIL: ${action} evaluates to ${verdict}, expected explicitDeny" >&2; exit 1; }
  echo "  explicit deny: ${action} (writer, policy simulator)"
done
SCRIPT

cat > "${WORK}/writer.sh" <<'SCRIPT'
set -eu
. /work/lib.sh
echo data > /tmp/body
version="$(aws s3api put-object --bucket "$B" --key postgres-app/base --body /tmp/body --query VersionId --output text)"
[ -n "$version" ] && [ "$version" != None ] || { echo "FAIL: bucket is not versioned" >&2; exit 1; }
allow "write and read a backup object" aws s3api get-object --bucket "$B" --key postgres-app/base /tmp/out
allow "expire a backup (delete marker)" aws s3api delete-object --bucket "$B" --key postgres-app/base
deny "destroy a retained version" aws s3api delete-objects --bucket "$B" \
  --delete "Objects=[{Key=postgres-app/base,VersionId=${version}}]"
deny "destroy a retained version with bypass" aws s3api delete-objects --bucket "$B" \
  --bypass-governance-retention --delete "Objects=[{Key=postgres-app/base,VersionId=${version}}]"
allow "the retained version is still there" aws s3api get-object --bucket "$B" --key postgres-app/base --version-id "$version" /tmp/out
deny "suspend versioning" aws s3api put-bucket-versioning --bucket "$B" --versioning-configuration Status=Suspended
deny "write to another bucket" aws s3api put-object --bucket unrelated --key x --body /tmp/body
SCRIPT

cat > "${WORK}/reader.sh" <<'SCRIPT'
set -eu
. /work/lib.sh
echo data > /tmp/body
allow "list backups" aws s3api list-objects-v2 --bucket "$B"
deny "write a backup" aws s3api put-object --bucket "$B" --key postgres-app/x --body /tmp/body
deny "delete a backup" aws s3api delete-object --bucket "$B" --key postgres-app/base
SCRIPT
chmod -R a+rX "${WORK}"

docker network create "${ID}" >/dev/null
docker run -d --name "${ID}" --network "${ID}" --network-alias floci \
  -e FLOCI_SERVICES_IAM_ENFORCEMENT_ENABLED=true "${FLOCI_IMAGE}" >/dev/null

aws_run() { # <script> [docker args]
  local script="$1"; shift
  docker run --rm --network "${ID}" --user "$(id -u):$(id -g)" -v "${WORK}:/work" \
    -e AWS_ENDPOINT_URL=http://floci:4566 "$@" --entrypoint bash "${AWS_CLI_IMAGE}" "/work/${script}"
}
barman() { # <role> <command> [args]
  local role="$1" cmd="$2"; shift 2
  docker run --rm --network "${ID}" --user "$(id -u):$(id -g)" -v "${WORK}:/work" --env-file "${WORK}/${role}.env" \
    -e HOME=/tmp -e AWS_DEFAULT_REGION=us-east-1 \
    -e AWS_REQUEST_CHECKSUM_CALCULATION=when_required -e AWS_RESPONSE_CHECKSUM_VALIDATION=when_required \
    --entrypoint "${cmd}" "${BARMAN_IMAGE}" --endpoint-url http://floci:4566 "$@"
}

echo "── backup IAM: roles from infrastructure/postgres-app/iam/ on an enforcing emulator"
aws_run setup.sh
echo "── backup IAM: writer role (data/postgres-app, data/zitadel-db)"
aws_run writer.sh --env-file "${WORK}/backup-writer.env"

echo "── backup IAM: Barman Cloud with temporary role credentials"
wal=000000010000000000000001
head -c 1048576 /dev/urandom > "${WORK}/${wal}"
barman backup-writer barman-cloud-wal-archive --gzip s3://sca-test-cnpg/postgres-app postgres-app "/work/${wal}"
echo "  allowed: barman-cloud-wal-archive (writer)"
barman restore-reader barman-cloud-wal-restore s3://sca-test-cnpg/postgres-app postgres-app "${wal}" /work/restored
cmp "${WORK}/${wal}" "${WORK}/restored" || { echo "FAIL: restored WAL differs" >&2; exit 1; }
echo "  allowed: barman-cloud-wal-restore (reader), content identical"

echo "── backup IAM: reader role (db-restore-test/postgres-app-restore-verify)"
aws_run reader.sh --env-file "${WORK}/restore-reader.env"
echo "[OK] backup IAM policies: Barman works with role credentials and cannot destroy retained backups"
