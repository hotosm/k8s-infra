#!/usr/bin/env bash
set -euo pipefail
# -------------------------------------------------------------
# Create an IAM user with SES send email permissions, and print its SMTP login
# Usage:
#   bash create-aws-email-user.sh <app-name>
#
# Environment:
#   AWS_PROFILE (optional) - defaults to admin
#   AWS_REGION (optional) - defaults to us-east-1
# -------------------------------------------------------------
if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <app-name>"
  exit 1
fi

APP_NAME="$1"
PROFILE="${AWS_PROFILE:-admin}"
REGION="${AWS_REGION:-us-east-1}"
IAM_USER="ses-${APP_NAME}-sender"
VERIFIED_IDENTITY="hotosm.org"  # SES verified domain

echo "========================================="
echo "👤 IAM User: $IAM_USER"
echo "🌎 Region: $REGION"
echo "👔 Profile: $PROFILE"
echo "📧 SES Verified Identity: $VERIFIED_IDENTITY"
echo "========================================="

# -------------------------------------------------------------
# 1. Create IAM user (idempotent)
# -------------------------------------------------------------
if aws iam get-user --user-name "$IAM_USER" --profile "$PROFILE" >/dev/null 2>&1; then
  echo "User $IAM_USER already exists, skipping creation."
else
  echo "Creating IAM user..."
  aws iam create-user --user-name "$IAM_USER" --profile "$PROFILE"
fi

# -------------------------------------------------------------
# 2. Attach SES send email policy (idempotent)
# -------------------------------------------------------------
POLICY_NAME="${IAM_USER}-policy"
POLICY_DOCUMENT=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "ses:SendEmail",
        "ses:SendRawEmail"
      ],
      "Resource": "arn:aws:ses:${REGION}:*:identity/${VERIFIED_IDENTITY}"
    }
  ]
}
EOF
)

# Check if policy exists
if aws iam get-user-policy --user-name "$IAM_USER" --policy-name "$POLICY_NAME" --profile "$PROFILE" >/dev/null 2>&1; then
  echo "Updating existing SES policy..."
else
  echo "Attaching new SES policy..."
fi

aws iam put-user-policy \
  --user-name "$IAM_USER" \
  --policy-name "$POLICY_NAME" \
  --policy-document "$POLICY_DOCUMENT" \
  --profile "$PROFILE"

# -------------------------------------------------------------
# 3. Create access key, and derive the SMTP password from it
# -------------------------------------------------------------
EXISTING_KEY=$(aws iam list-access-keys --user-name "$IAM_USER" --profile "$PROFILE" \
  | jq -r '.AccessKeyMetadata[0].AccessKeyId // empty')

if [[ -n "$EXISTING_KEY" ]]; then
  echo "⚠️ User already has access key $EXISTING_KEY, and its SMTP password cannot be retrieved."
  echo "If the password is lost, delete the key and re-run (this breaks any app still using it):"
  echo "  aws iam delete-access-key --user-name $IAM_USER --access-key-id $EXISTING_KEY --profile $PROFILE"
  exit 0
fi

echo "Creating new access key..."
CREDS_JSON=$(aws iam create-access-key --user-name "$IAM_USER" --profile "$PROFILE")
SMTP_USER=$(echo "$CREDS_JSON" | jq -r .AccessKey.AccessKeyId)
SECRET_ACCESS_KEY=$(echo "$CREDS_JSON" | jq -r .AccessKey.SecretAccessKey)

# SES SMTP rejects the raw secret key, the password has to be derived from it
# https://docs.aws.amazon.com/ses/latest/dg/smtp-credentials.html
SMTP_PASSWORD=$(SECRET="$SECRET_ACCESS_KEY" REGION="$REGION" python3 - <<'EOF'
import base64, hashlib, hmac, os

key = ("AWS4" + os.environ["SECRET"]).encode()
for part in ("11111111", os.environ["REGION"], "ses", "aws4_request", "SendRawEmail"):
    key = hmac.new(key, part.encode(), hashlib.sha256).digest()
print(base64.b64encode(b"\x04" + key).decode())
EOF
)

# -------------------------------------------------------------
# 4. Output SMTP credentials
# -------------------------------------------------------------
echo
echo "✅ Done!"
echo "-----------------------------------------"
echo "SMTP credentials for IAM user: $IAM_USER"
echo "-----------------------------------------"
cat <<EOF
SMTP_HOST=email-smtp.${REGION}.amazonaws.com
SMTP_PORT=587
SMTP_USER=${SMTP_USER}
SMTP_PASSWORD=${SMTP_PASSWORD}
EOF
echo "-----------------------------------------"
echo
echo "💡 Tip: Save these now, the password can't be shown again. Send from any @${VERIFIED_IDENTITY} address."
echo
