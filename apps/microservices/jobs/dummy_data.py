"""Deterministic dummy data for the EKS card-checkout databases.

Same seed -> same rows on every run, so the bootstrap Job stays idempotent.
The hand-written rows (CUST-001..004, ORD-1001..1004, the first 4 cards) are
left untouched: the checkout canary validates ORD-1001 / CUST-001 / CARD-PLAT-RWD.
All people, emails and products are fictional.
"""
from __future__ import annotations

import random
from datetime import date, datetime, timedelta, timezone

FIRST = ["Aarav", "Vivaan", "Aditya", "Vihaan", "Arjun", "Sai", "Reyansh", "Ayaan", "Krishna", "Ishaan",
         "Diya", "Ananya", "Aadhya", "Saanvi", "Pari", "Anika", "Navya", "Myra", "Sara", "Ira",
         "Rohan", "Kabir", "Meera", "Nikhil", "Pooja", "Rahul", "Sneha", "Tanvi", "Varun", "Zoya"]
LAST = ["Sharma", "Iyer", "Mehta", "Rao", "Patel", "Reddy", "Nair", "Gupta", "Kulkarni", "Das",
        "Menon", "Joshi", "Bose", "Chopra", "Pillai", "Kapoor", "Banerjee", "Shetty", "Malhotra", "Verma"]
CITIES = ["Mumbai", "Bengaluru", "Pune", "Hyderabad", "Chennai", "Delhi", "Kolkata", "Ahmedabad", "Jaipur", "Kochi"]
SEGMENTS = ["Private Banking", "Salaried Premium", "Business", "Young Professional", "Retail", "Student"]
CHANNELS = ["mobile-app", "net-banking", "relationship-manager", "branch", "partner-portal"]

# Extra fictional card products (the first 4 are in the hand-written seed).
EXTRA_PRODUCTS = [
    ("CARD-CASH-EVR", "Everyday Cashback Card", "RuPay", "Classic", 499.00, 1.50, ["1.5% cashback everywhere", "UPI on credit", "No joining fee"]),
    ("CARD-FUEL-SVR", "Fuel Saver Card", "Visa", "Gold", 999.00, 2.00, ["4% back on fuel", "Fuel surcharge waiver", "Toll tags"]),
    ("CARD-STU-DBT", "Student Starter Debit", "RuPay", "Starter", 0.00, 0.50, ["Zero annual fee", "Campus offers", "Spend insights"]),
    ("CARD-CORP-TRV", "Corporate Travel Card", "Mastercard", "Corporate", 1999.00, 2.50, ["Expense sync", "Per-diem limits", "Lounge access"]),
    ("CARD-SHOP-PLS", "ShopPlus Rewards Card", "Visa", "Gold", 1499.00, 3.00, ["10x points online", "EMI on purchases", "Movie offers"]),
    ("CARD-SENR-CAR", "Senior Care Card", "RuPay", "Classic", 0.00, 1.00, ["Pharmacy cashback", "Health check-up", "No annual fee"]),
    ("CARD-FX-PREP", "Forex Prepaid Card", "Mastercard", "Prepaid", 299.00, 0.00, ["16 currencies", "Locked rates", "Emergency cash"]),
    ("CARD-AGRI-KSN", "Agri Kisan Card", "RuPay", "Rural", 0.00, 0.75, ["Crop-cycle repayment", "Input dealer offers", "Insurance cover"]),
]
EXTRA_STOCK = {"CARD-CASH-EVR": ("Pune Card Vault", 5200, 140), "CARD-FUEL-SVR": ("Mumbai BKC Issuance Hub", 860, 25),
               "CARD-STU-DBT": ("Bengaluru Card Vault", 3100, 60), "CARD-CORP-TRV": ("Mumbai BKC Issuance Hub", 12, 12),
               "CARD-SHOP-PLS": ("Hyderabad Card Vault", 2400, 90), "CARD-SENR-CAR": ("Chennai Card Vault", 640, 20),
               "CARD-FX-PREP": ("Mumbai BKC Issuance Hub", 420, 35), "CARD-AGRI-KSN": ("Pune Card Vault", 1800, 40)}
ALL_SKUS = ["CARD-PLAT-RWD", "CARD-SIG-TRV", "CARD-BIZ-DBT", "CARD-METAL-ELT"] + [p[0] for p in EXTRA_PRODUCTS]


def generate(customers: int = 500, orders: int = 5000, seed: int = 42):
    rnd = random.Random(seed)
    today = date(2026, 12, 1)
    cust_rows = []
    for i in range(5, customers + 1):
        first, last = rnd.choice(FIRST), rnd.choice(LAST)
        cid = f"CUST-{i:03d}"
        kyc = rnd.choices(["VERIFIED", "PENDING", "REVIEW"], weights=[88, 8, 4])[0]
        cust_rows.append((
            cid, f"{first} {last}", f"{first.lower()}.{last.lower()}{i}@example.com",
            rnd.choice(SEGMENTS), kyc, rnd.choice(CITIES),
            today - timedelta(days=rnd.randint(30, 4000)), rnd.randint(620, 845),
        ))
    product_rows = [(sku, name, net, tier, fee, "INR", rate, feats) for sku, name, net, tier, fee, rate, feats in EXTRA_PRODUCTS]
    stock_rows = [(sku, *EXTRA_STOCK[sku]) for sku, *_ in EXTRA_PRODUCTS]

    all_customers = [f"CUST-{i:03d}" for i in range(1, customers + 1)]
    now = datetime(2026, 12, 1, tzinfo=timezone.utc)
    order_rows = []
    for n in range(1005, 1005 + max(0, orders - 4)):
        sku = rnd.choices(ALL_SKUS, weights=[18, 10, 8, 3, 20, 10, 8, 5, 9, 4, 3, 2])[0]
        qty = rnd.randint(1, 5) if sku in ("CARD-BIZ-DBT", "CARD-CORP-TRV") else 1
        order_rows.append((
            f"ORD-{n}", rnd.choice(all_customers), sku, qty, rnd.choice(CHANNELS), "AWAITING_CHECKOUT",
            now - timedelta(minutes=rnd.randint(0, 60 * 24 * 30)),
        ))
    return cust_rows, product_rows, stock_rows, order_rows


def load(cur, customers: int, orders: int) -> dict:
    from psycopg2.extras import Json, execute_values

    c, p, s, o = generate(customers, orders)
    execute_values(cur, """
        INSERT INTO customers.account_holders (customer_id, full_name, email, segment, kyc_status, city, relationship_since, credit_score)
        VALUES %s ON CONFLICT (customer_id) DO UPDATE SET full_name = EXCLUDED.full_name, email = EXCLUDED.email,
          segment = EXCLUDED.segment, kyc_status = EXCLUDED.kyc_status, city = EXCLUDED.city,
          relationship_since = EXCLUDED.relationship_since, credit_score = EXCLUDED.credit_score""", c, page_size=500)
    execute_values(cur, """
        INSERT INTO catalog.card_products (sku, name, network, tier, annual_fee, currency, reward_rate, features)
        VALUES %s ON CONFLICT (sku) DO UPDATE SET name = EXCLUDED.name, network = EXCLUDED.network, tier = EXCLUDED.tier,
          annual_fee = EXCLUDED.annual_fee, reward_rate = EXCLUDED.reward_rate, features = EXCLUDED.features""",
        [(*row[:7], Json(row[7])) for row in p])
    execute_values(cur, """
        INSERT INTO inventory.card_stock (sku, issuance_center, available_units, reserved_units)
        VALUES %s ON CONFLICT (sku) DO UPDATE SET issuance_center = EXCLUDED.issuance_center,
          available_units = EXCLUDED.available_units, reserved_units = EXCLUDED.reserved_units, updated_at = now()""", s)
    execute_values(cur, """
        INSERT INTO orders.card_orders (order_id, customer_id, sku, quantity, channel, status, created_at)
        VALUES %s ON CONFLICT (order_id) DO UPDATE SET customer_id = EXCLUDED.customer_id, sku = EXCLUDED.sku,
          quantity = EXCLUDED.quantity, channel = EXCLUDED.channel, status = EXCLUDED.status, created_at = EXCLUDED.created_at""",
        o, page_size=500)
    return {"dummy_customers": len(c), "dummy_products": len(p), "dummy_orders": len(o)}
