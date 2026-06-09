# twilio-sms-to-email

Forward inbound Twilio SMS to an email inbox using AWS Lambda + Amazon SES, with
Twilio request-signature validation. Deploys entirely with the AWS CLI — no
console clicking, no `serverless`/CDK toolchain required.

```
Twilio inbound SMS → API Gateway (HTTP API) → Lambda → SES → your inbox
```

## Why this exists

Most "Twilio SMS to email" examples skip signature validation, hardcode
addresses in the handler, or assume an old Python runtime. This one:

- **Validates `X-Twilio-Signature`** on every request (HMAC-SHA1 over the exact
  webhook URL + sorted POST params). Unsigned/forged requests get `403`.
- **Separates config from secrets**: email addresses and the phone number live
  in `config.json` (bundled into the deploy package); the Twilio auth token and
  deploy options live in `.env`. Both are git-ignored.
- **Filters by destination number** so only SMS sent to *your* number are
  forwarded.
- Runs on **Python 3.13** and ships as a single idempotent `deploy.sh`.

## Architecture note: API Gateway vs Function URL

A Lambda **Function URL** is the simplest public endpoint and works fine in many
accounts. If yours is governed by AWS Organizations / Control Tower guardrails,
public Function URLs can be blocked at the auth layer even with a correct
resource policy. This project fronts the Lambda with an **HTTP API (API Gateway
v2)** instead, which is broadly allowed and just as simple to script. The Lambda
handler works behind either one (it decodes the base64 body API Gateway sends).

## Files

| File | Purpose |
|------|---------|
| `lambda_function.py`   | Handler: verifies signature, sends the SES email |
| `config.json`          | **Your** non-secret config — `email_from` / `email_to` / `phone_number` (git-ignored) |
| `config.example.json`  | Template to copy to `config.json` |
| `.env`                 | **Your** secrets — `TWILIO_AUTH_TOKEN`, regions, webhook URL (git-ignored) |
| `.env.example`         | Template to copy to `.env` |
| `deploy.sh`            | Idempotent AWS CLI deploy: IAM role, Lambda, HTTP API |
| `iam/`                 | IAM trust policy and SES `SendEmail` policy |

## Prerequisites

- AWS CLI configured with credentials (`aws sts get-caller-identity` works).
- An SES-verified sending identity (domain or address) in your region. If your
  SES account is still in the sandbox, also verify the destination address.
- A Twilio phone number and your account **Auth Token**.

## Setup

```bash
cp config.example.json config.json
cp .env.example .env
```

Edit `config.json`:

| Field          | Value |
|----------------|-------|
| `email_from`   | An address on your verified SES identity |
| `email_to`     | Where forwarded texts should land |
| `phone_number` | Your Twilio number in E.164 (e.g. `+12065551234`); only SMS to this number are forwarded |

Edit `.env`:

| Variable             | Value |
|----------------------|-------|
| `TWILIO_AUTH_TOKEN`  | Twilio Console → Account → API keys & tokens |
| `SES_REGION` / `AWS_REGION` | e.g. `us-west-2` |
| `FUNCTION_NAME`      | Lambda name (default `twilio-sms-to-email`) |
| `TWILIO_WEBHOOK_URL` | Leave blank — `deploy.sh` fills it in after creating the API |

## Deploy

```bash
./deploy.sh
```

It creates/updates the IAM role, packages and deploys the Lambda, creates the
HTTP API, writes the resulting URL back into `.env`, and re-syncs the Lambda env.
It prints the webhook URL. Re-run any time you change code or config.

## Point Twilio at it

Twilio Console → Phone Numbers → your number → Messaging → **"A message comes in"**:

- Type: **Webhook**
- URL: the URL printed by `deploy.sh` (paste it exactly, trailing slash included)
- Method: **HTTP POST**

## How signature validation works

Twilio signs `webhook_url + concat(sorted(param_key + param_value))` with
HMAC-SHA1 keyed by your Auth Token, base64-encoded, in the `X-Twilio-Signature`
header. The handler recomputes it from `TWILIO_WEBHOOK_URL` and compares with
`hmac.compare_digest`. The URL in `.env` must match exactly what Twilio is
configured to call (including the trailing slash), or every request returns
`403`.

## Test

Unsigned requests are rejected:

```bash
curl -s -X POST "$YOUR_WEBHOOK_URL" \
  -H "Content-Type: application/x-www-form-urlencoded" -d "Body=hi"
# -> <Response><Message>Forbidden</Message></Response>
```

Then send a real text to your Twilio number and check the destination inbox.

## License

MIT
