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
ON CONFLICT (atm_id, denomination) DO UPDATE SET location = EXCLUDED.location,
  notes_loaded = EXCLUDED.notes_loaded, notes_capacity = EXCLUDED.notes_capacity;

INSERT INTO card_stock VALUES
  ('Debit · Classic',420,100),('Debit · Platinum',85,100),('Credit · Platinum Rewards',140,50),('Prepaid · Forex',36,40)
ON CONFLICT (card_type) DO UPDATE SET units_on_hand = EXCLUDED.units_on_hand, reorder_level = EXCLUDED.reorder_level;

INSERT INTO accounts VALUES
  ('SB-1042-000118','Meera Kulkarni','Savings Max','184250.75','ACTIVE'),
  ('CA-1042-000027','Shreeji Traders LLP','Current Account Pro','2479900.00','ACTIVE'),
  ('FD-1042-000391','Rohan D''Souza','Fixed Deposit 1Y @ 7.1%','500000.00','ACTIVE'),
  ('SB-1042-000406','Ishaan Verma','Savings Zero Balance','8420.10','KYC_REVIEW')
ON CONFLICT (account_no) DO UPDATE SET holder = EXCLUDED.holder, product = EXCLUDED.product,
  balance_inr = EXCLUDED.balance_inr, status = EXCLUDED.status;
