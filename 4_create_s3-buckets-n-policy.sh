#!/bin/bash
cd "$(dirname "$0")" || exit 1   # run from the repo root, wherever it lives
source ./env.sh
#
# 4. Cloud Foundation (one-time)
# This section creates the storage, permissions and groups that every Pi relies on. 
# Run each block in order in the same terminal, after source ./env.sh (from the repo root).
# 
#4.1 S3 buckets
# What and why: two private buckets. DATA_BUCKET receives the APRS CSV files. ART_BUCKET holds your component artifacts (scripts the Pis download). Both are encrypted, versioned and blocked from public access.
#

# WORKSTATION
for B in $DATA_BUCKET $ART_BUCKET; do
  if [ "$AWS_REGION" = "us-east-1" ]; then
    aws s3api create-bucket --bucket $B --region $AWS_REGION
  else
    aws s3api create-bucket --bucket $B --region $AWS_REGION \
      --create-bucket-configuration LocationConstraint=$AWS_REGION
  fi
  aws s3api put-public-access-block --bucket $B \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-encryption --bucket $B \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
  aws s3api put-bucket-versioning --bucket $B --versioning-configuration Status=Enabled
done

#
# 4.1 S3 buckets (continued)
# Refuse any unencrypted (non-HTTPS) access to the data bucket, and
# move CSVs older than 90 days to cheaper storage:
#

# WORKSTATION
cat > iam/data-bucket-policy.json <<EOF
{"Version":"2012-10-17","Statement":[{"Sid":"DenyInsecureTransport","Effect":"Deny","Principal":"*",
 "Action":"s3:*","Resource":["arn:aws:s3:::${DATA_BUCKET}","arn:aws:s3:::${DATA_BUCKET}/*"],
 "Condition":{"Bool":{"aws:SecureTransport":"false"}}}]}
EOF
aws s3api put-bucket-policy --bucket $DATA_BUCKET --policy file://iam/data-bucket-policy.json

aws s3api put-bucket-lifecycle-configuration --bucket $DATA_BUCKET --lifecycle-configuration '{
 "Rules":[{"ID":"tier-aprs","Status":"Enabled","Filter":{"Prefix":"aprs/"},
  "Transitions":[{"Days":90,"StorageClass":"GLACIER_IR"}],
  "NoncurrentVersionExpiration":{"NoncurrentDays":30}}]}'

# Check if buckets and policy created correctly
aws s3 ls | grep aprs-