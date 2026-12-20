"""Idempotent RDS bootstrap: schemas, per-service IAM-auth roles, tables, seed data.

Safe to run any number of times (CREATE ... IF NOT EXISTS, ON CONFLICT DO UPDATE,
advisory lock against concurrent runs).

AWS mode   : master credentials from the RDS-managed Secrets Manager secret
             (RDS_SECRET_ARN), roles get `GRANT rds_iam` (password login disabled).
Local mode : BOOTSTRAP_MODE=local, MASTER_USER/MASTER_PASSWORD env, roles get a
             password (LOCAL_ROLE_PASSWORD) instead of rds_iam.
"""
from __future__ import annotations

import json
import os
import sys
import time

import psycopg2

WRITE_GRANTS = {"orders": "SELECT, INSERT, UPDATE", "inventory": "SELECT, INSERT, UPDATE, DELETE"}
SERVICES = {"orders": "svc_orders", "customers": "svc_customers", "catalog": "svc_catalog", "inventory": "svc_inventory"}


def log(msg: str, **kw):
    print(json.dumps({"service": "db-bootstrap", "message": msg, **kw}), flush=True)


def master_credentials() -> tuple[str, str]:
    if os.environ.get("BOOTSTRAP_MODE") == "local":
        return os.environ["MASTER_USER"], os.environ["MASTER_PASSWORD"]
    import boto3

    sm = boto3.client("secretsmanager", region_name=os.environ.get("AWS_REGION", "ap-south-1"))
    secret = json.loads(sm.get_secret_value(SecretId=os.environ["RDS_SECRET_ARN"])["SecretString"])
    return secret["username"], secret["password"]


DDL = """
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

CREATE SCHEMA IF NOT EXISTS orders;
CREATE SCHEMA IF NOT EXISTS customers;
CREATE SCHEMA IF NOT EXISTS catalog;
CREATE SCHEMA IF NOT EXISTS inventory;
REVOKE ALL ON SCHEMA public FROM PUBLIC;

CREATE TABLE IF NOT EXISTS customers.account_holders (
  customer_id        text PRIMARY KEY,
  full_name          text NOT NULL,
  email              text NOT NULL,
  segment            text NOT NULL,
  kyc_status         text NOT NULL,
  city               text NOT NULL,
  relationship_since date NOT NULL,
  credit_score       integer NOT NULL
);

CREATE TABLE IF NOT EXISTS catalog.card_products (
  sku         text PRIMARY KEY,
  name        text NOT NULL,
  network     text NOT NULL,
  tier        text NOT NULL,
  annual_fee  numeric(10,2) NOT NULL,
  currency    char(3) NOT NULL DEFAULT 'INR',
  reward_rate numeric(4,2) NOT NULL,
  features    jsonb NOT NULL DEFAULT '[]'
);

CREATE TABLE IF NOT EXISTS inventory.card_stock (
  sku             text PRIMARY KEY,
  issuance_center text NOT NULL,
  available_units integer NOT NULL CHECK (available_units >= 0),
  reserved_units  integer NOT NULL DEFAULT 0,
  updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS orders.card_orders (
  order_id    text PRIMARY KEY,
  customer_id text NOT NULL,
  sku         text NOT NULL,
  quantity    integer NOT NULL DEFAULT 1,
  channel     text NOT NULL,
  status      text NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);

-- ---- write path (card issuance) ----
ALTER TABLE orders.card_orders ADD COLUMN IF NOT EXISTS issued_at timestamptz;

CREATE TABLE IF NOT EXISTS orders.payments (
  payment_id  bigserial PRIMARY KEY,
  order_id    text NOT NULL UNIQUE REFERENCES orders.card_orders (order_id),
  customer_id text NOT NULL,
  sku         text NOT NULL,
  annual_fee  numeric(12,2) NOT NULL,
  gst         numeric(12,2) NOT NULL,
  total_due   numeric(12,2) NOT NULL,
  currency    char(3) NOT NULL DEFAULT 'INR',
  request_id  text,
  created_at  timestamptz NOT NULL DEFAULT now()
);
SELECT setval('orders.payments_payment_id_seq', 700000, false) WHERE NOT EXISTS (SELECT 1 FROM orders.payments);

CREATE TABLE IF NOT EXISTS inventory.reservations (
  order_id    text PRIMARY KEY,
  sku         text NOT NULL REFERENCES inventory.card_stock (sku),
  quantity    integer NOT NULL CHECK (quantity > 0),
  created_at  timestamptz NOT NULL DEFAULT now()
);
"""

SEED = """
INSERT INTO customers.account_holders VALUES
  ('CUST-001','Aarav Sharma','aarav.sharma@example.com','Private Banking','VERIFIED','Mumbai','2016-04-11',812),
  ('CUST-002','Diya Iyer','diya.iyer@example.com','Salaried Premium','VERIFIED','Bengaluru','2019-09-02',774),
  ('CUST-003','Kabir Mehta','kabir.mehta@example.com','Business','VERIFIED','Pune','2021-01-19',741),
  ('CUST-004','Ananya Rao','ananya.rao@example.com','Young Professional','VERIFIED','Hyderabad','2023-06-30',705)
ON CONFLICT (customer_id) DO UPDATE SET full_name = EXCLUDED.full_name, email = EXCLUDED.email, segment = EXCLUDED.segment,
  kyc_status = EXCLUDED.kyc_status, city = EXCLUDED.city, relationship_since = EXCLUDED.relationship_since, credit_score = EXCLUDED.credit_score;

INSERT INTO catalog.card_products VALUES
  ('CARD-PLAT-RWD','Platinum Rewards Credit Card','Visa','Platinum',2999.00,'INR',2.50,'["5x points on travel","Airport lounge 8/yr","Fuel surcharge waiver"]'),
  ('CARD-SIG-TRV','Signature Travel Card','Mastercard','Signature',4999.00,'INR',3.00,'["Zero forex markup","Unlimited lounge","Travel insurance"]'),
  ('CARD-BIZ-DBT','Business Debit Card','RuPay','Business',499.00,'INR',1.00,'["GST invoices","Bulk payouts","Expense tags"]'),
  ('CARD-METAL-ELT','Metal Elite Card','Visa','Infinite',12500.00,'INR',4.00,'["Concierge 24x7","Golf access","Metal card"]')
ON CONFLICT (sku) DO UPDATE SET name = EXCLUDED.name, network = EXCLUDED.network, tier = EXCLUDED.tier, annual_fee = EXCLUDED.annual_fee,
  currency = EXCLUDED.currency, reward_rate = EXCLUDED.reward_rate, features = EXCLUDED.features;

INSERT INTO inventory.card_stock (sku, issuance_center, available_units, reserved_units) VALUES
  ('CARD-PLAT-RWD','Mumbai BKC Issuance Hub',1240,40),
  ('CARD-SIG-TRV','Mumbai BKC Issuance Hub',380,12),
  ('CARD-BIZ-DBT','Pune Card Vault',2100,75),
  ('CARD-METAL-ELT','Mumbai BKC Issuance Hub',0,0)
ON CONFLICT (sku) DO NOTHING; -- keep reservations made by card issuance

INSERT INTO orders.card_orders (order_id, customer_id, sku, quantity, channel, status) VALUES
  ('ORD-1001','CUST-001','CARD-PLAT-RWD',1,'mobile-app','AWAITING_CHECKOUT'),
  ('ORD-1002','CUST-002','CARD-SIG-TRV',1,'net-banking','AWAITING_CHECKOUT'),
  ('ORD-1003','CUST-003','CARD-BIZ-DBT',3,'relationship-manager','AWAITING_CHECKOUT'),
  ('ORD-1004','CUST-004','CARD-METAL-ELT',1,'mobile-app','AWAITING_CHECKOUT')
ON CONFLICT (order_id) DO NOTHING; -- keep the status of orders you have issued
"""


def role_sql(local: bool, password: str) -> list[str]:
    stmts = []
    for schema, role in SERVICES.items():
        stmts.append(
            f"DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '{role}') "
            f"THEN CREATE ROLE {role} LOGIN CONNECTION LIMIT 30; END IF; END $$;"
        )
        if local:
            stmts.append(f"ALTER ROLE {role} PASSWORD '{password}';")
        else:
            stmts.append(f"GRANT rds_iam TO {role};")
        stmts += [
            f"ALTER ROLE {role} SET search_path = {schema};",
            f"ALTER ROLE {role} SET statement_timeout = '5s';",  # > 2.5 s Drill 2 delay
            f"REVOKE ALL ON SCHEMA {schema} FROM PUBLIC;",
            f"GRANT USAGE ON SCHEMA {schema} TO {role};",
            # orders and inventory own the write path; customers and catalog stay read-only
            f"GRANT {WRITE_GRANTS.get(schema, 'SELECT')} ON ALL TABLES IN SCHEMA {schema} TO {role};",
            f"GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA {schema} TO {role};",
            f"ALTER DEFAULT PRIVILEGES IN SCHEMA {schema} GRANT {WRITE_GRANTS.get(schema, 'SELECT')} ON TABLES TO {role};",
        ]
    return stmts


def main() -> int:
    local = os.environ.get("BOOTSTRAP_MODE") == "local"
    user, password = master_credentials()
    kwargs = dict(
        host=os.environ["DB_HOST"],
        port=int(os.environ.get("DB_PORT", "5432")),
        dbname=os.environ.get("DB_NAME", "bankdb"),
        user=user,
        password=password,
        connect_timeout=10,
        application_name="db-bootstrap",
        sslmode=os.environ.get("DB_SSLMODE", "prefer" if local else "verify-full"),
        sslrootcert=os.environ.get("DB_SSLROOTCERT"),
    )
    for attempt in range(1, 31):
        try:
            conn = psycopg2.connect(**kwargs)
            break
        except psycopg2.OperationalError as exc:
            log("waiting for database", attempt=attempt, error=str(exc).strip()[:160])
            time.sleep(5)
    else:
        log("database never became reachable")
        return 1

    conn.autocommit = True
    with conn.cursor() as cur:
        cur.execute("SELECT pg_advisory_lock(424242)")
        try:
            cur.execute(DDL)
            for stmt in role_sql(local, os.environ.get("LOCAL_ROLE_PASSWORD", "local-dev-only")):
                cur.execute(stmt)
            cur.execute(SEED)
            dummy = {}
            if os.environ.get("SEED_DUMMY_DATA", "true").lower() == "true":
                from jobs.dummy_data import load

                dummy = load(cur, int(os.environ.get("SEED_CUSTOMERS", "500")), int(os.environ.get("SEED_ORDERS", "5000")))
            cur.execute(
                "SELECT (SELECT count(*) FROM orders.card_orders), (SELECT count(*) FROM customers.account_holders), "
                "(SELECT count(*) FROM catalog.card_products), (SELECT count(*) FROM inventory.card_stock)"
            )
            o, c, p, s = cur.fetchone()
        finally:
            cur.execute("SELECT pg_advisory_unlock(424242)")
    conn.close()
    log("bootstrap complete", orders=o, customers=c, products=p, stock_rows=s, mode="local" if local else "rds-iam", **dummy)
    return 0


if __name__ == "__main__":
    sys.exit(main())
