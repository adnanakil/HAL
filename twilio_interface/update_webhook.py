import os
from twilio.rest import Client
from dotenv import load_dotenv

load_dotenv()

account_sid = os.getenv('TWILIO_ACCOUNT_SID')
auth_token = os.getenv('TWILIO_AUTH_TOKEN')
phone_number = os.getenv('TWILIO_PHONE_NUMBER')
webhook_url = "http://localhost:5000/sms"

if not all([account_sid, auth_token, phone_number]):
    print("Missing env vars")
    exit(1)

client = Client(account_sid, auth_token)

print(f"Looking for phone number: {phone_number}")
numbers = client.incoming_phone_numbers.list(phone_number=phone_number)

if not numbers:
    print("Phone number not found in account")
    exit(1)

sid = numbers[0].sid
print(f"Found SID: {sid}")

print(f"Updating SMS URL to: {webhook_url}")
client.incoming_phone_numbers(sid).update(sms_url=webhook_url)

print("Success!")
