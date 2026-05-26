
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- -----------------------------
-- CLEAN START
-- -----------------------------
DROP TABLE IF EXISTS transactions;
DROP TABLE IF EXISTS accounts;
DROP TABLE IF EXISTS customers;

-- -----------------------------
-- CUSTOMERS
-- -----------------------------
CREATE TABLE customers (
    customer_id UUID PRIMARY KEY,
    full_name TEXT NOT NULL,
    email TEXT UNIQUE NOT NULL,
    created_at TIMESTAMP DEFAULT now()
);

-- Insert deterministic customers
INSERT INTO customers (customer_id, full_name, email)
SELECT
    gen_random_uuid(),
    name,
    email
FROM (
    VALUES
    ('Rahul Sharma','rahul.sharma@bankdemo.com'),
    ('Ananya Gupta','ananya.gupta@bankdemo.com'),
    ('David Wilson','david.wilson@bankdemo.com'),
    ('Priya Mehta','priya.mehta@bankdemo.com'),
    ('Rohit Verma','rohit.verma@bankdemo.com'),
    ('Neha Kapoor','neha.kapoor@bankdemo.com'),
    ('Amit Singh','amit.singh@bankdemo.com'),
    ('Sneha Iyer','sneha.iyer@bankdemo.com'),
    ('Karan Malhotra','karan.malhotra@bankdemo.com'),
    ('Pooja Nair','pooja.nair@bankdemo.com'),
    ('Suresh Rao','suresh.rao@bankdemo.com'),
    ('Meera Joshi','meera.joshi@bankdemo.com'), -- Fixed incomplete email
    ('Vikram Patel','vikram.patel@bankdemo.com'),
    ('Kavita Kulkarni','kavita.kulkarni@bankdemo.com'),
    ('Arjun Khanna','arjun.khanna@bankdemo.com'),
    ('Nikhil Bansal','nikhil.bansal@bankdemo.com'),
    ('Riya Choudhary','riya.choudhary@bankdemo.com'),
    ('Manish Agarwal','manish.agarwal@bankdemo.com'),
    ('Shalini Deshpande','shalini.deshpande@bankdemo.com'),
    ('Siddharth Jain','siddharth.jain@bankdemo.com'),
    ('Deepak Mishra','deepak.mishra@bankdemo.com'),
    ('Ayesha Khan','ayesha.khan@bankdemo.com'),
    ('Tarun Saxena','tarun.saxena@bankdemo.com'),
    ('Bhavya Arora','bhavya.arora@bankdemo.com'),
    ('Nitin Srivastava','nitin.srivastava@bankdemo.com') -- Removed trailing comma
) AS t(name, email);


-- -----------------------------
-- ACCOUNTS
-- -----------------------------
CREATE TABLE accounts (
    account_id UUID PRIMARY KEY,
    customer_id UUID REFERENCES customers(customer_id),
    account_status TEXT CHECK (account_status IN ('ACTIVE','FROZEN','RESTRICTED')),
    risk_score INT DEFAULT 0,
    daily_txn_limit NUMERIC(12,2),
    created_at TIMESTAMP DEFAULT now()
);

-- Controlled account limits
INSERT INTO accounts (account_id, customer_id, account_status, daily_txn_limit)
SELECT
    gen_random_uuid(),
    customer_id,
    'ACTIVE',
    CASE
        WHEN row_number() OVER () <= 5 THEN 5000
        WHEN row_number() OVER () <= 10 THEN 10000
        WHEN row_number() OVER () <= 20 THEN 25000
        ELSE 50000
    END
FROM customers;

-- -----------------------------
-- TRANSACTIONS
-- -----------------------------
CREATE TABLE transactions (
    txn_id UUID PRIMARY KEY,
    account_id UUID REFERENCES accounts(account_id),
    amount NUMERIC(12,2) NOT NULL,
    txn_type TEXT CHECK (txn_type IN ('ATM','POS','ONLINE','TRANSFER')),
    merchant_country TEXT,
    device_id TEXT,
    txn_timestamp TIMESTAMP NOT NULL
);

-- Generate realistic transactions (4 per account)
INSERT INTO transactions (
    txn_id,
    account_id,
    amount,
    txn_type,
    merchant_country,
    device_id,
    txn_timestamp
)
SELECT
    gen_random_uuid(),
    a.account_id,
    CASE
        WHEN c.full_name LIKE 'Rahul%' THEN 1200
        WHEN c.full_name LIKE 'Ananya%' THEN 800
        WHEN c.full_name LIKE 'David%' THEN 300
        WHEN c.full_name LIKE 'Priya%' THEN 1500
        ELSE 600
    END + (gs % 3) * 50,
    CASE (gs % 4)
        WHEN 0 THEN 'ATM'
        WHEN 1 THEN 'POS'
        WHEN 2 THEN 'ONLINE'
        ELSE 'TRANSFER'
    END,
    'IN',
    'device_' || substr(a.account_id::text,1,6),
    now() - (gs || ' hours')::interval
FROM accounts a
JOIN customers c ON a.customer_id = c.customer_id
JOIN generate_series(1,4) gs ON true;


-- 1. Create Logging Tables
CREATE TABLE IF NOT EXISTS fraud_alerts (
    alert_id SERIAL PRIMARY KEY,
    account_id UUID REFERENCES accounts(account_id),
    rule_name TEXT NOT NULL,
    alert_message TEXT NOT NULL,
    created_at TIMESTAMP DEFAULT now()
);

CREATE TABLE IF NOT EXISTS notification_queue (
    notification_id SERIAL PRIMARY KEY,
    account_id UUID REFERENCES accounts(account_id),
    event_type TEXT NOT NULL,
    message TEXT NOT NULL,
    processed BOOLEAN DEFAULT FALSE,
    created_at TIMESTAMP DEFAULT now()
);

-- 2. Create the Validation Function
CREATE OR REPLACE FUNCTION validate_transaction()
RETURNS TRIGGER AS $$
DECLARE
    v_account_status TEXT;
    v_daily_limit NUMERIC;
    v_daily_spent NUMERIC;
BEGIN
    -- Rule 1: Reject negative or zero amounts
    IF NEW.amount <= 0 THEN
        RAISE EXCEPTION 'Transaction amount must be greater than zero.';
    END IF;

    -- Fetch account details
    SELECT account_status, daily_txn_limit 
    INTO v_account_status, v_daily_limit
    FROM accounts WHERE account_id = NEW.account_id;

    -- Rule 2: Block transactions on FROZEN accounts
    IF v_account_status = 'FROZEN' THEN
        RAISE EXCEPTION 'Account % is FROZEN. Transaction denied.', NEW.account_id;
    END IF;

    -- Rule 3: Enforce Daily Transaction Limit
    SELECT COALESCE(SUM(amount), 0) INTO v_daily_spent
    FROM transactions
    WHERE account_id = NEW.account_id 
      AND txn_timestamp >= CURRENT_DATE;

    IF (v_daily_spent + NEW.amount) > v_daily_limit THEN
        RAISE EXCEPTION 'Daily transaction limit exceeded for account %.', NEW.account_id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 3. Attach the Validation Trigger
DROP TRIGGER IF EXISTS trg_validate_transaction ON transactions;
CREATE TRIGGER trg_validate_transaction
BEFORE INSERT ON transactions
FOR EACH ROW EXECUTE FUNCTION validate_transaction();


-- 4. Create the Risk Assessment Function
CREATE OR REPLACE FUNCTION assess_fraud_risk()
RETURNS TRIGGER AS $$
DECLARE
    v_recent_txns INT;
    v_current_risk INT;
BEGIN
    -- Rule 4: Velocity Fraud Detection (e.g., > 3 txns in 5 minutes)
    SELECT COUNT(*) INTO v_recent_txns
    FROM transactions
    WHERE account_id = NEW.account_id
      AND txn_timestamp >= NOW() - INTERVAL '5 minutes';

    IF v_recent_txns > 3 THEN
        -- Log the alert
        INSERT INTO fraud_alerts (account_id, rule_name, alert_message)
        VALUES (NEW.account_id, 'High Velocity', 'More than 3 transactions in 5 minutes detected.');
        
        -- Emit a notification event
        INSERT INTO notification_queue (account_id, event_type, message)
        VALUES (NEW.account_id, 'VELOCITY_ALERT', 'High transaction velocity detected.');

        -- Increase the risk score
        UPDATE accounts 
        SET risk_score = risk_score + 25 
        WHERE account_id = NEW.account_id
        RETURNING risk_score INTO v_current_risk;

        -- Rule 5: Risk-Based Auto Freeze (Threshold: 60)
        IF v_current_risk >= 60 THEN
            UPDATE accounts SET account_status = 'FROZEN' WHERE account_id = NEW.account_id;
            
            INSERT INTO fraud_alerts (account_id, rule_name, alert_message)
            VALUES (NEW.account_id, 'Auto-Freeze', 'Account frozen due to high risk score.');
            
            INSERT INTO notification_queue (account_id, event_type, message)
            VALUES (NEW.account_id, 'ACCOUNT_FROZEN', 'Account has been automatically frozen.');
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- 5. Attach the Risk Trigger
DROP TRIGGER IF EXISTS trg_assess_fraud_risk ON transactions;
CREATE TRIGGER trg_assess_fraud_risk
AFTER INSERT ON transactions
FOR EACH ROW EXECUTE FUNCTION assess_fraud_risk();