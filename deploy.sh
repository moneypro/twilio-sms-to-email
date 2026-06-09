#!/usr/bin/env bash
#
# Deploy the Twilio-SMS-to-Email Lambda via the AWS CLI.
#
# Idempotent: run it as many times as you like. It creates the IAM role,
# packages the code, creates/updates the function, creates a public Function
# URL, writes that URL back into .env, and pushes the final env vars to Lambda.
#
set -euo pipefail

cd "$(dirname "$0")"

# ---- Load .env ------------------------------------------------------------
if [[ ! -f .env ]]; then
  echo "ERROR: .env not found. Copy .env.example to .env and fill it in." >&2
  exit 1
fi
set -a; source .env; set +a

: "${FUNCTION_NAME:?set FUNCTION_NAME in .env}"
: "${AWS_REGION:?set AWS_REGION in .env}"
: "${SES_REGION:?set SES_REGION in .env}"
: "${TWILIO_AUTH_TOKEN:?set TWILIO_AUTH_TOKEN in .env}"

ROLE_NAME="${FUNCTION_NAME}-role"
RUNTIME="python3.13"
HANDLER="lambda_function.lambda_handler"
ZIP="build/function.zip"

echo "==> Region: $AWS_REGION   Function: $FUNCTION_NAME"

# ---- 1. IAM role ----------------------------------------------------------
if ! aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
  echo "==> Creating IAM role $ROLE_NAME"
  aws iam create-role \
    --role-name "$ROLE_NAME" \
    --assume-role-policy-document file://iam/trust-policy.json >/dev/null
  aws iam attach-role-policy \
    --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole
  echo "==> Waiting for role to propagate..."
  sleep 12
else
  echo "==> IAM role $ROLE_NAME exists"
fi

aws iam put-role-policy \
  --role-name "$ROLE_NAME" \
  --policy-name ses-send \
  --policy-document file://iam/ses-send-policy.json

ROLE_ARN="$(aws iam get-role --role-name "$ROLE_NAME" --query 'Role.Arn' --output text)"

# ---- 2. Package -----------------------------------------------------------
echo "==> Packaging $ZIP"
rm -rf build && mkdir build
zip -j "$ZIP" lambda_function.py config.json >/dev/null

# ---- 3. Create or update the function -------------------------------------
# Build the environment as JSON (robust against empty values / special chars).
write_env_json() {
  python3 - "$1" <<'PY'
import json, os, sys
out = sys.argv[1]
env = {
    "SES_REGION": os.environ["SES_REGION"],
    "TWILIO_AUTH_TOKEN": os.environ["TWILIO_AUTH_TOKEN"],
    "TWILIO_WEBHOOK_URL": os.environ.get("TWILIO_WEBHOOK_URL", ""),
}
with open(out, "w") as fh:
    json.dump({"Variables": env}, fh)
PY
}
ENV_JSON="build/env.json"
write_env_json "$ENV_JSON"

if aws lambda get-function --function-name "$FUNCTION_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
  echo "==> Updating function code"
  aws lambda update-function-code \
    --function-name "$FUNCTION_NAME" --region "$AWS_REGION" \
    --zip-file "fileb://$ZIP" >/dev/null
  aws lambda wait function-updated --function-name "$FUNCTION_NAME" --region "$AWS_REGION"
  echo "==> Updating function config"
  aws lambda update-function-configuration \
    --function-name "$FUNCTION_NAME" --region "$AWS_REGION" \
    --environment "file://$ENV_JSON" >/dev/null
else
  echo "==> Creating function"
  aws lambda create-function \
    --function-name "$FUNCTION_NAME" --region "$AWS_REGION" \
    --runtime "$RUNTIME" --handler "$HANDLER" \
    --role "$ROLE_ARN" --timeout 15 --memory-size 128 \
    --zip-file "fileb://$ZIP" \
    --environment "file://$ENV_JSON" >/dev/null
fi
aws lambda wait function-updated --function-name "$FUNCTION_NAME" --region "$AWS_REGION"

# ---- 4. HTTP API Gateway (public, no auth) --------------------------------
# Public Lambda Function URLs are unreliable in this org, so we front the
# Lambda with an HTTP API (API Gateway v2). The route is "POST /" on the
# $default stage, so the invoke URL has no stage path segment.
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
LAMBDA_ARN="arn:aws:lambda:${AWS_REGION}:${ACCOUNT_ID}:function:${FUNCTION_NAME}"
API_NAME="${FUNCTION_NAME}-api"

API_ID="$(aws apigatewayv2 get-apis --region "$AWS_REGION" \
  --query "Items[?Name=='${API_NAME}'].ApiId | [0]" --output text)"

if [[ "$API_ID" == "None" || -z "$API_ID" ]]; then
  echo "==> Creating HTTP API $API_NAME"
  API_ID="$(aws apigatewayv2 create-api --region "$AWS_REGION" \
    --name "$API_NAME" --protocol-type HTTP \
    --target "$LAMBDA_ARN" \
    --query ApiId --output text)"
  # --target auto-creates the integration, a POST /{proxy+}-style default route,
  # the $default stage, and the invoke permission. Ensure "POST /" specifically.
else
  echo "==> HTTP API $API_NAME exists ($API_ID)"
fi

# Ensure Lambda allows this API to invoke it (idempotent).
aws lambda add-permission --function-name "$FUNCTION_NAME" --region "$AWS_REGION" \
  --statement-id apigw-invoke \
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:${AWS_REGION}:${ACCOUNT_ID}:${API_ID}/*/*" \
  >/dev/null 2>&1 || true

API_URL="https://${API_ID}.execute-api.${AWS_REGION}.amazonaws.com/"

# ---- 5. Persist the URL and re-sync it into the Lambda env ----------------
if [[ "${TWILIO_WEBHOOK_URL:-}" != "$API_URL" ]]; then
  echo "==> Writing TWILIO_WEBHOOK_URL back into .env"
  if grep -q '^TWILIO_WEBHOOK_URL=' .env; then
    sed -i "s|^TWILIO_WEBHOOK_URL=.*|TWILIO_WEBHOOK_URL=$API_URL|" .env
  else
    echo "TWILIO_WEBHOOK_URL=$API_URL" >> .env
  fi
  echo "==> Re-syncing env vars (now including webhook URL)"
  TWILIO_WEBHOOK_URL="$API_URL" write_env_json "$ENV_JSON"
  aws lambda update-function-configuration \
    --function-name "$FUNCTION_NAME" --region "$AWS_REGION" \
    --environment "file://$ENV_JSON" >/dev/null
  aws lambda wait function-updated --function-name "$FUNCTION_NAME" --region "$AWS_REGION"
fi

echo
echo "============================================================"
echo " Deployed."
echo " Webhook URL (set this as the Twilio webhook, HTTP POST):"
echo "   $API_URL"
echo "============================================================"
