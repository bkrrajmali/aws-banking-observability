-- Idempotent schema + seed for the branch monolith's LOCAL PostgreSQL.
CREATE SCHEMA IF NOT EXISTS branch;
SET search_path = branch;

CREATE TABLE IF NOT EXISTS info (
  branch_code text PRIMARY KEY, name text NOT NULL, city text NOT NULL, ifsc text NOT NULL);

CREATE TABLE IF NOT EXISTS atm_cassettes (
  atm_id text NOT NULL, location text NOT NULL, denomination integer NOT NULL,
  notes_loaded integer NOT NULL, notes_capacity integer NOT NULL,
  PRIMARY KEY (atm_id, denomination));

CREATE TABLE IF NOT EXISTS card_stock (
  card_type text PRIMARY KEY, units_on_hand integer NOT NULL, reorder_level integer NOT NULL);

CREATE TABLE IF NOT EXISTS accounts (
  account_no text PRIMARY KEY, holder text NOT NULL, product text NOT NULL,
  balance_inr numeric(14,2) NOT NULL, status text NOT NULL);

INSERT INTO info VALUES ('KSTL0001042','Andheri West Branch','Mumbai','KSTL0001042')
ON CONFLICT (branch_code) DO UPDATE SET name = EXCLUDED.name, city = EXCLUDED.city, ifsc = EXCLUDED.ifsc;

INSERT INTO atm_cassettes VALUES
  ('ATM-AW-01','Lobby',500,1850,2500),('ATM-AW-01','Lobby',200,1420,2500),('ATM-AW-01','Lobby',100,640,2500),
  ('ATM-AW-02','Drive-through',500,920,2500),('ATM-AW-02','Drive-through',200,2210,2500),('ATM-AW-02','Drive-through',100,300,2500)
ON CONFLICT (atm_id, denomination) DO NOTHING; -- keep cash levels changed by withdrawals and refills

INSERT INTO card_stock VALUES
  ('Debit · Classic',420,100),('Debit · Platinum',85,100),('Credit · Platinum Rewards',140,50),('Prepaid · Forex',36,40)
ON CONFLICT (card_type) DO UPDATE SET units_on_hand = EXCLUDED.units_on_hand, reorder_level = EXCLUDED.reorder_level;

INSERT INTO accounts VALUES
  ('SB-1042-000118','Meera Kulkarni','Savings Max','184250.75','ACTIVE'),
  ('CA-1042-000027','Shreeji Traders LLP','Current Account Pro','2479900.00','ACTIVE'),
  ('FD-1042-000391','Rohan D''Souza','Fixed Deposit 1Y @ 7.1%','500000.00','ACTIVE'),
  ('SB-1042-000406','Ishaan Verma','Savings Zero Balance','8420.10','KYC_REVIEW')
ON CONFLICT (account_no) DO NOTHING;

-- =========================== Dummy data ===================================
-- Deterministic (no random()): re-running gives the same rows. Fictional people.

-- 18 more ATMs (20 in total), 3 cassettes each
INSERT INTO atm_cassettes
SELECT 'ATM-AW-' || lpad(a::text, 2, '0'),
       (ARRAY['Metro station','Mall food court','Railway station','Hospital lobby','College campus','Bus depot',
              'Tech park','Airport arrivals','Market road','Petrol pump'])[1 + a % 10] || ' ' || a,
       d, 1000 + ((a * 7 + d / 100 * 13) * 97) % 1400, 2500
FROM generate_series(3, 20) AS a, (VALUES (500), (200), (100)) AS den(d)
ON CONFLICT (atm_id, denomination) DO NOTHING; -- keep cash levels changed by withdrawals and refills

-- Four more card types (8 in total)
INSERT INTO card_stock VALUES
  ('Credit · Everyday Cashback', 260, 80), ('Credit · Fuel Saver', 44, 50),
  ('Debit · Student Starter', 510, 120), ('Corporate · Travel', 18, 25)
ON CONFLICT (card_type) DO UPDATE SET units_on_hand = EXCLUDED.units_on_hand, reorder_level = EXCLUDED.reorder_level;

-- 236 more branch accounts (240 in total)
INSERT INTO accounts
SELECT (ARRAY['SB','CA','FD','RD'])[1 + n % 4] || '-1042-' || lpad((1000 + n)::text, 6, '0'),
       (ARRAY['Aarav','Diya','Kabir','Meera','Rohan','Sneha','Ishaan','Tanvi','Varun','Zoya','Nikhil','Pooja'])[1 + n % 12]
         || ' ' || (ARRAY['Sharma','Iyer','Mehta','Rao','Patel','Nair','Gupta','Kulkarni','Das','Joshi','Shetty'])[1 + (n * 7) % 11],
       (ARRAY['Savings Max','Current Account Pro','Fixed Deposit 1Y @ 7.1%','Recurring Deposit 2Y'])[1 + n % 4],
       round(((n * 7919) % 2500000 + 500)::numeric * (CASE WHEN n % 4 = 1 THEN 4 ELSE 1 END), 2),
       CASE WHEN n % 17 = 0 THEN 'KYC_REVIEW' WHEN n % 29 = 0 THEN 'DORMANT' ELSE 'ACTIVE' END
FROM generate_series(1, 236) AS n
ON CONFLICT (account_no) DO NOTHING; -- keep balances changed by teller transactions

-- Teller transactions: 2,500 over the last 30 days
CREATE TABLE IF NOT EXISTS transactions (
  txn_id     bigint PRIMARY KEY,
  account_no text NOT NULL REFERENCES accounts (account_no),
  txn_type   text NOT NULL,
  amount_inr numeric(14,2) NOT NULL,
  channel    text NOT NULL,
  created_at timestamptz NOT NULL
);
CREATE INDEX IF NOT EXISTS transactions_created_at ON transactions (created_at DESC);

INSERT INTO transactions
SELECT n,
       (SELECT account_no FROM accounts ORDER BY account_no OFFSET (n * 31) % (SELECT count(*) FROM accounts) LIMIT 1),
       (ARRAY['CASH_DEPOSIT','CASH_WITHDRAWAL','CHEQUE_DEPOSIT','NEFT_OUT','DD_ISSUE'])[1 + n % 5],
       round((((n * 104729) % 199000) + 500)::numeric, 2),
       (ARRAY['teller','atm','teller','branch-kiosk'])[1 + n % 4],
       date_trunc('day', now()) - make_interval(mins => (n * 29) % (30 * 24 * 60))
FROM generate_series(1, 2500) AS n
ON CONFLICT (txn_id) DO NOTHING;

-- New teller transactions get ids from 100001 up
CREATE SEQUENCE IF NOT EXISTS txn_id_seq START 100001;
ALTER TABLE transactions ALTER COLUMN txn_id SET DEFAULT nextval('txn_id_seq');
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS balance_after_inr numeric(14,2);

-- ======================= ATM cash simulation ===============================
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS atm_id text;

CREATE TABLE IF NOT EXISTS atm_events (
  event_id    bigserial PRIMARY KEY,
  atm_id      text NOT NULL,
  event_type  text NOT NULL,           -- WITHDRAWAL | DECLINED | REFILL
  amount_inr  numeric(14,2) NOT NULL,
  notes       jsonb,                   -- notes dispensed or added per denomination
  account_no  text,
  reason      text,
  source      text NOT NULL,           -- customer | simulated | operator | cash-van
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS atm_events_created_at ON atm_events (created_at DESC);
CREATE INDEX IF NOT EXISTS atm_events_atm ON atm_events (atm_id, created_at DESC);

CREATE TABLE IF NOT EXISTS settings (key text PRIMARY KEY, value text NOT NULL);
INSERT INTO settings VALUES
  ('atm_traffic_enabled', 'true'),     -- simulated customers withdrawing cash
  ('atm_traffic_per_minute', '60'),
  ('atm_auto_refill', 'false')         -- true = a cash van refills empty ATMs automatically
ON CONFLICT (key) DO NOTHING;
