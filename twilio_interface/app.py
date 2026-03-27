import os
from flask import Flask, request, Response
from twilio.twiml.messaging_response import MessagingResponse
from twilio.rest import Client
import google.generativeai as genai
from dotenv import load_dotenv

# Load environment variables
load_dotenv()

app = Flask(__name__)

# Configure Twilio
TWILIO_ACCOUNT_SID = os.getenv('TWILIO_ACCOUNT_SID')
TWILIO_AUTH_TOKEN = os.getenv('TWILIO_AUTH_TOKEN')
TWILIO_PHONE_NUMBER = os.getenv('TWILIO_PHONE_NUMBER')
GOOGLE_API_KEY = os.getenv('GOOGLE_API_KEY')

if not all([TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN, TWILIO_PHONE_NUMBER, GOOGLE_API_KEY]):
    print("Warning: Missing environment variables. Please check .env file.")

client = Client(TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN)
genai.configure(api_key=GOOGLE_API_KEY)

SYSTEM_PROMPT = """You are HAL, a helpful AI assistant accessible via SMS. 
Provide concise, helpful responses suitable for text messages. 
Avoid long explanations unless asked. Be direct."""

@app.route("/", methods=['GET'])
def health_check():
    return "OK", 200

@app.route("/sms", methods=['POST'])
def sms_reply():
    """Respond to incoming calls with a simple text message."""
    # Get the message the user sent our Twilio number
    incoming_msg = request.values.get('Body', '').strip()
    sender_number = request.values.get('From', '')

    print(f"Received message from {sender_number}: {incoming_msg}")

    # Start our TwiML response
    resp = MessagingResponse()

    if not incoming_msg:
        resp.message("I didn't receive any text. How can I help you?")
        return str(resp)

    try:
        # Generate response using Google Generative AI
        # Note: gemini-pro doesn't support system_instruction in the constructor in older versions
        # We'll prepend it to the prompt instead to be safe
        model = genai.GenerativeModel('gemini-pro')

        full_prompt = f"{SYSTEM_PROMPT}\n\nUser: {incoming_msg}"
        response = model.generate_content(full_prompt)
        
        reply_text = response.text
        
        # Send the response back
        resp.message(reply_text)
        print(f"Replied: {reply_text}")

    except Exception as e:
        print(f"Error generating response: {e}")
        resp.message("I'm sorry, I encountered an error processing your request.")

    return str(resp)

if __name__ == "__main__":
    # Railway provides PORT env var, default to 5000 if not set
    port = int(os.environ.get("PORT", 5000))
    # Listen on 0.0.0.0 to be accessible externally
    app.run(host='0.0.0.0', port=port)
