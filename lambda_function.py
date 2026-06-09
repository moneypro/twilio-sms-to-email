"""Twilio inbound SMS -> Lambda Function URL -> SES email.

Non-secret settings (emails, phone number) are read from the bundled
``config.json``. Secrets and deploy-time values (Twilio auth token, the
exact webhook URL, SES region) are read from Lambda environment variables,
which the deploy script populates from ``.env``.
"""

import base64
import hashlib
import hmac
import json
import os
from functools import lru_cache
from pathlib import Path
from urllib.parse import parse_qs

import boto3

# --- Secret / deploy-time settings: Lambda environment variables ---
SES_REGION = os.environ["SES_REGION"]
TWILIO_AUTH_TOKEN = os.environ["TWILIO_AUTH_TOKEN"]
TWILIO_WEBHOOK_URL = os.environ["TWILIO_WEBHOOK_URL"]

ses = boto3.client("ses", region_name=SES_REGION)


@lru_cache(maxsize=1)
def load_config() -> dict:
    """Load the bundled, non-secret configuration file."""
    config_path = Path(__file__).with_name("config.json")
    with config_path.open(encoding="utf-8") as fh:
        return json.load(fh)


def get_header(headers: dict, name: str) -> str:
    """Read an HTTP header case-insensitively."""
    target = name.lower()
    for key, value in (headers or {}).items():
        if key.lower() == target:
            return value
    return ""


def validate_twilio_signature(url: str, params: dict, signature: str) -> bool:
    """Validate Twilio's X-Twilio-Signature header.

    Twilio signs the exact configured webhook URL concatenated with each
    POST parameter (key + value), sorted alphabetically by key, then takes
    an HMAC-SHA1 keyed with the account auth token, base64-encoded.
    """
    payload = url + "".join(
        key + value for key, value in sorted(params.items())
    )

    expected = base64.b64encode(
        hmac.new(
            TWILIO_AUTH_TOKEN.encode("utf-8"),
            payload.encode("utf-8"),
            hashlib.sha1,
        ).digest()
    ).decode("utf-8")

    return hmac.compare_digest(expected, signature)


def xml_response(status_code: int, body: str = "<Response></Response>") -> dict:
    return {
        "statusCode": status_code,
        "headers": {"Content-Type": "application/xml"},
        "body": body,
    }


def lambda_handler(event, context):
    config = load_config()

    raw_body = event.get("body", "") or ""
    if event.get("isBase64Encoded"):
        raw_body = base64.b64decode(raw_body).decode("utf-8")

    parsed = parse_qs(raw_body, keep_blank_values=True)
    params = {key: values[0] for key, values in parsed.items()}

    # 1. Authenticate the request actually came from Twilio.
    signature = get_header(event.get("headers", {}), "X-Twilio-Signature")
    if not signature or not validate_twilio_signature(
        TWILIO_WEBHOOK_URL, params, signature
    ):
        return xml_response(403, "<Response><Message>Forbidden</Message></Response>")

    sender = params.get("From", "unknown sender")
    recipient = params.get("To", "unknown recipient")
    message = params.get("Body", "")
    message_sid = params.get("MessageSid", "unknown")

    # 2. Only forward messages addressed to our configured number.
    expected_number = config.get("phone_number", "").strip()
    if expected_number and recipient != expected_number:
        return xml_response(200)  # ignore, but don't reveal anything to caller

    subject = f"SMS received from {sender}"
    email_body = (
        f"SMS received on {recipient}.\n\n"
        f"From: {sender}\n"
        f"To: {recipient}\n"
        f"Message SID: {message_sid}\n\n"
        f"Message:\n{message}\n"
    )

    ses.send_email(
        Source=config["email_from"],
        Destination={"ToAddresses": [config["email_to"]]},
        Message={
            "Subject": {"Data": subject, "Charset": "UTF-8"},
            "Body": {"Text": {"Data": email_body, "Charset": "UTF-8"}},
        },
    )

    # Empty TwiML => Twilio sends no automatic SMS reply.
    return xml_response(200)
