import os
from twilio.rest import Client
from dotenv import load_dotenv

load_dotenv()

account_sid = os.getenv('TWILIO_ACCOUNT_SID')
auth_token = os.getenv('TWILIO_AUTH_TOKEN')

if not account_sid or not auth_token:
    print("Missing env vars")
    exit(1)

client = Client(account_sid, auth_token)

print("Listing all incoming phone numbers:")
incoming_phone_numbers = client.incoming_phone_numbers.list(limit=20)

found = False
target_number = os.getenv('TWILIO_PHONE_NUMBER', '')

for record in incoming_phone_numbers:
    print(f"- {record.phone_number} (SID: {record.sid}) - Friendly Name: {record.friendly_name}")
    if record.phone_number == target_number:
        found = True

if found:
    print(f"\n✅ Found target number: {target_number}")
else:
    print(f"\n❌ Could not find target number: {target_number}")
