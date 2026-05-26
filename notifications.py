import psycopg2
import time
import os
from dotenv import load_dotenv

load_dotenv()

conn = psycopg2.connect(
    host=os.getenv("DB_HOST"),
    database=os.getenv("DB_NAME"),
    user=os.getenv("DB_USER"),
    password=os.getenv("DB_PASSWORD"),
    port=os.getenv("DB_PORT", 5432)
)

conn.autocommit = True
cursor = conn.cursor()

def send_email(account_id, message):
    print(f"[EMAIL SENT] Account: {account_id} | Message: {message}")

while True:
    cursor.execute("""
        SELECT notification_id, account_id, message
        FROM notification_queue
        WHERE processed = false
        ORDER BY created_at
    """)
    
    rows = cursor.fetchall()

    for notification_id, account_id, message in rows:
        send_email(account_id, message)

        cursor.execute("""
            UPDATE notification_queue
            SET processed = true
            WHERE notification_id = %s
        """, (notification_id,))

    time.sleep(5)