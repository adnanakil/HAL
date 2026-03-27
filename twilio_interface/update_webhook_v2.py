import os
import sys
from twilio.rest import Client
from dotenv import load_dotenv

load_dotenv()

account_sid = os.getenv('TWILIO_ACCOUNT_SID')
auth_token = os.getenv('TWILIO_AUTH_TOKEN')
phone_number = os.getenv('TWILIO_PHONE_NUMBER')

# Accept webhook URL as CLI argument, fall back to default
if len(sys.argv) > 1:
    webhook_url = sys.argv[1]
else:
    webhook_url = "http://localhost:5000/sms"
    print(f"No URL argument provided, using default: {webhook_url}")

if not all([account_sid, auth_token, phone_number]):
    print("Missing env vars (TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN, TWILIO_PHONE_NUMBER)")
    exit(1)

client = Client(account_sid, auth_token)

print(f"Updating webhook for number: {phone_number}...")

# Find the specific number by filtering
incoming_phone_numbers = client.incoming_phone_numbers.list(phone_number=phone_number)

if not incoming_phone_numbers:
    print(f"Error: Could not find number {phone_number} in your Twilio account.")
    exit(1)

sid = incoming_phone_numbers[0].sid
print(f"Found SID: {sid}")

print(f"Setting SMS URL to: {webhook_url}")
client.incoming_phone_numbers(sid).update(sms_url=webhook_url)

print(f"Success! Webhook updated to: {webhook_url}")
