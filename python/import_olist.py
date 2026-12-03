"""
Import the Olist Brazilian E-Commerce dataset into PostgreSQL.

Reads straight from archive.zip (no need to extract) or from a folder of CSVs.
Loads every file as text into the stg schema, then casts into clean, keyed
tables in the core schema.

Run with:   python import_olist.py
"""

import getpass
import io
import os
import sys
import time
import zipfile

import psycopg2

# ---------------------------------------------------------------------------
# SETTINGS - change these to match your machine
# ---------------------------------------------------------------------------
# The password is asked for when the script runs, so it is never saved in
# this file. To skip the prompt, set a PGPASSWORD environment variable first.
DB = {
    "host": "localhost",
    "port": 5432,
    "dbname": "olist",
    "user": "postgres",
}

# Either the zip file or a folder holding the CSVs. Both work.
SOURCE = r"C:\Users\rahul\Downloads\archive.zip"

# ---------------------------------------------------------------------------
# Table definitions
#   csv            : file name inside the zip / folder
#   stg_cols       : column names in load order (must match the CSV header)
#   core_ddl       : typed table
#   core_select    : how to cast each staged text column
# ---------------------------------------------------------------------------
TABLES = [
    {
        "name": "customers",
        "csv": "olist_customers_dataset.csv",
        "stg_cols": [
            "customer_id", "customer_unique_id", "customer_zip_code_prefix",
            "customer_city", "customer_state",
        ],
        "core_ddl": """
            CREATE TABLE core.customers (
                customer_id              text PRIMARY KEY,
                customer_unique_id       text NOT NULL,
                customer_zip_code_prefix text,
                customer_city            text,
                customer_state           text
            )""",
        "core_select": """
            SELECT customer_id, customer_unique_id,
                   NULLIF(customer_zip_code_prefix,''),
                   NULLIF(customer_city,''), NULLIF(customer_state,'')
            FROM stg.customers""",
    },
    {
        "name": "geolocation",
        "csv": "olist_geolocation_dataset.csv",
        "stg_cols": [
            "geolocation_zip_code_prefix", "geolocation_lat", "geolocation_lng",
            "geolocation_city", "geolocation_state",
        ],
        "core_ddl": """
            CREATE TABLE core.geolocation (
                geolocation_zip_code_prefix text,
                geolocation_lat             double precision,
                geolocation_lng             double precision,
                geolocation_city            text,
                geolocation_state           text
            )""",
        "core_select": """
            SELECT NULLIF(geolocation_zip_code_prefix,''),
                   NULLIF(geolocation_lat,'')::double precision,
                   NULLIF(geolocation_lng,'')::double precision,
                   NULLIF(geolocation_city,''), NULLIF(geolocation_state,'')
            FROM stg.geolocation""",
    },
    {
        "name": "orders",
        "csv": "olist_orders_dataset.csv",
        "stg_cols": [
            "order_id", "customer_id", "order_status", "order_purchase_timestamp",
            "order_approved_at", "order_delivered_carrier_date",
            "order_delivered_customer_date", "order_estimated_delivery_date",
        ],
        "core_ddl": """
            CREATE TABLE core.orders (
                order_id                      text PRIMARY KEY,
                customer_id                   text NOT NULL,
                order_status                  text,
                order_purchase_timestamp      timestamp,
                order_approved_at             timestamp,
                order_delivered_carrier_date  timestamp,
                order_delivered_customer_date timestamp,
                order_estimated_delivery_date timestamp
            )""",
        "core_select": """
            SELECT order_id, customer_id, NULLIF(order_status,''),
                   NULLIF(order_purchase_timestamp,'')::timestamp,
                   NULLIF(order_approved_at,'')::timestamp,
                   NULLIF(order_delivered_carrier_date,'')::timestamp,
                   NULLIF(order_delivered_customer_date,'')::timestamp,
                   NULLIF(order_estimated_delivery_date,'')::timestamp
            FROM stg.orders""",
    },
    {
        "name": "order_items",
        "csv": "olist_order_items_dataset.csv",
        "stg_cols": [
            "order_id", "order_item_id", "product_id", "seller_id",
            "shipping_limit_date", "price", "freight_value",
        ],
        "core_ddl": """
            CREATE TABLE core.order_items (
                order_id            text    NOT NULL,
                order_item_id       integer NOT NULL,
                product_id          text,
                seller_id           text,
                shipping_limit_date timestamp,
                price               numeric(10,2),
                freight_value       numeric(10,2),
                PRIMARY KEY (order_id, order_item_id)
            )""",
        "core_select": """
            SELECT order_id, order_item_id::integer, product_id, seller_id,
                   NULLIF(shipping_limit_date,'')::timestamp,
                   NULLIF(price,'')::numeric,
                   NULLIF(freight_value,'')::numeric
            FROM stg.order_items""",
    },
    {
        "name": "order_payments",
        "csv": "olist_order_payments_dataset.csv",
        "stg_cols": [
            "order_id", "payment_sequential", "payment_type",
            "payment_installments", "payment_value",
        ],
        "core_ddl": """
            CREATE TABLE core.order_payments (
                order_id             text    NOT NULL,
                payment_sequential   integer NOT NULL,
                payment_type         text,
                payment_installments integer,
                payment_value        numeric(10,2),
                PRIMARY KEY (order_id, payment_sequential)
            )""",
        "core_select": """
            SELECT order_id, payment_sequential::integer, NULLIF(payment_type,''),
                   NULLIF(payment_installments,'')::integer,
                   NULLIF(payment_value,'')::numeric
            FROM stg.order_payments""",
    },
    {
        "name": "order_reviews",
        "csv": "olist_order_reviews_dataset.csv",
        "stg_cols": [
            "review_id", "order_id", "review_score", "review_comment_title",
            "review_comment_message", "review_creation_date",
            "review_answer_timestamp",
        ],
        # review_id repeats in this dataset, so it cannot be the primary key.
        "core_ddl": """
            CREATE TABLE core.order_reviews (
                review_id               text NOT NULL,
                order_id                text NOT NULL,
                review_score            integer,
                review_comment_title    text,
                review_comment_message  text,
                review_creation_date    timestamp,
                review_answer_timestamp timestamp
            )""",
        "core_select": """
            SELECT review_id, order_id,
                   NULLIF(review_score,'')::integer,
                   NULLIF(review_comment_title,''),
                   NULLIF(review_comment_message,''),
                   NULLIF(review_creation_date,'')::timestamp,
                   NULLIF(review_answer_timestamp,'')::timestamp
            FROM stg.order_reviews""",
    },
    {
        "name": "products",
        "csv": "olist_products_dataset.csv",
        # The source file misspells "length" as "lenght" in two columns.
        "stg_cols": [
            "product_id", "product_category_name", "product_name_lenght",
            "product_description_lenght", "product_photos_qty",
            "product_weight_g", "product_length_cm", "product_height_cm",
            "product_width_cm",
        ],
        "core_ddl": """
            CREATE TABLE core.products (
                product_id                 text PRIMARY KEY,
                product_category_name      text,
                product_name_length        integer,
                product_description_length integer,
                product_photos_qty         integer,
                product_weight_g           integer,
                product_length_cm          integer,
                product_height_cm          integer,
                product_width_cm           integer
            )""",
        "core_select": """
            SELECT product_id, NULLIF(product_category_name,''),
                   NULLIF(product_name_lenght,'')::integer,
                   NULLIF(product_description_lenght,'')::integer,
                   NULLIF(product_photos_qty,'')::integer,
                   NULLIF(product_weight_g,'')::integer,
                   NULLIF(product_length_cm,'')::integer,
                   NULLIF(product_height_cm,'')::integer,
                   NULLIF(product_width_cm,'')::integer
            FROM stg.products""",
    },
    {
        "name": "sellers",
        "csv": "olist_sellers_dataset.csv",
        "stg_cols": [
            "seller_id", "seller_zip_code_prefix", "seller_city", "seller_state",
        ],
        "core_ddl": """
            CREATE TABLE core.sellers (
                seller_id              text PRIMARY KEY,
                seller_zip_code_prefix text,
                seller_city            text,
                seller_state           text
            )""",
        "core_select": """
            SELECT seller_id, NULLIF(seller_zip_code_prefix,''),
                   NULLIF(seller_city,''), NULLIF(seller_state,'')
            FROM stg.sellers""",
    },
    {
        "name": "category_translation",
        "csv": "product_category_name_translation.csv",
        "stg_cols": ["product_category_name", "product_category_name_english"],
        "core_ddl": """
            CREATE TABLE core.category_translation (
                product_category_name         text PRIMARY KEY,
                product_category_name_english text
            )""",
        "core_select": """
            SELECT product_category_name, product_category_name_english
            FROM stg.category_translation""",
    },
]

# Expected row counts, checked at the end
EXPECTED = {
    "customers": 99441, "geolocation": 1000163, "orders": 99441,
    "order_items": 112650, "order_payments": 103886, "order_reviews": 99224,
    "products": 32951, "sellers": 3095, "category_translation": 71,
}


def open_csv(source, filename):
    """Return a text file object for one CSV, from a zip or a folder.

    utf-8-sig is used because the category translation file starts with a
    byte order mark, which would otherwise corrupt its first column name.
    """
    if zipfile.is_zipfile(source):
        zf = zipfile.ZipFile(source)
        names = {os.path.basename(n): n for n in zf.namelist()
                 if not n.endswith("/")}
        if filename not in names:
            raise FileNotFoundError(f"{filename} not found inside {source}")
        return io.TextIOWrapper(zf.open(names[filename]), encoding="utf-8-sig",
                                newline="")
    path = os.path.join(source, filename)
    return open(path, encoding="utf-8-sig", newline="")


def main():
    if not os.path.exists(SOURCE):
        sys.exit(f"Source not found: {SOURCE}")

    password = os.environ.get("PGPASSWORD")
    if password is None:
        password = getpass.getpass(
            f"Password for PostgreSQL user '{DB['user']}': ")

    started = time.time()
    conn = psycopg2.connect(password=password, **DB)
    conn.autocommit = False
    cur = conn.cursor()

    print("Creating schemas...")
    cur.execute("CREATE SCHEMA IF NOT EXISTS stg")
    cur.execute("CREATE SCHEMA IF NOT EXISTS core")
    conn.commit()

    # ---- Stage: load everything as text -----------------------------------
    for t in TABLES:
        name, cols = t["name"], t["stg_cols"]
        cur.execute(f"DROP TABLE IF EXISTS stg.{name} CASCADE")
        cur.execute(
            f"CREATE TABLE stg.{name} (" +
            ", ".join(f"{c} text" for c in cols) + ")"
        )
        t0 = time.time()
        with open_csv(SOURCE, t["csv"]) as fh:
            cur.copy_expert(
                f"COPY stg.{name} ({', '.join(cols)}) "
                f"FROM STDIN WITH (FORMAT csv, HEADER true)",
                fh,
            )
        cur.execute(f"SELECT count(*) FROM stg.{name}")
        n = cur.fetchone()[0]
        conn.commit()
        print(f"  staged {name:<22} {n:>9,} rows  ({time.time()-t0:.1f}s)")

    # ---- Core: cast into typed, keyed tables ------------------------------
    print("Building core tables...")
    for t in TABLES:
        name = t["name"]
        cur.execute(f"DROP TABLE IF EXISTS core.{name} CASCADE")
        cur.execute(t["core_ddl"])
        cur.execute(f"INSERT INTO core.{name} {t['core_select']}")
        conn.commit()
        print(f"  built  core.{name}")

    # ---- Keys and indexes --------------------------------------------------
    print("Adding foreign keys and indexes...")
    for stmt in [
        "ALTER TABLE core.orders ADD CONSTRAINT fk_orders_customer "
        "FOREIGN KEY (customer_id) REFERENCES core.customers(customer_id)",
        "ALTER TABLE core.order_items ADD CONSTRAINT fk_items_order "
        "FOREIGN KEY (order_id) REFERENCES core.orders(order_id)",
        "ALTER TABLE core.order_items ADD CONSTRAINT fk_items_product "
        "FOREIGN KEY (product_id) REFERENCES core.products(product_id)",
        "ALTER TABLE core.order_items ADD CONSTRAINT fk_items_seller "
        "FOREIGN KEY (seller_id) REFERENCES core.sellers(seller_id)",
        "ALTER TABLE core.order_payments ADD CONSTRAINT fk_pay_order "
        "FOREIGN KEY (order_id) REFERENCES core.orders(order_id)",
        "ALTER TABLE core.order_reviews ADD CONSTRAINT fk_rev_order "
        "FOREIGN KEY (order_id) REFERENCES core.orders(order_id)",
        "CREATE INDEX ix_orders_customer   ON core.orders(customer_id)",
        "CREATE INDEX ix_orders_purchase   ON core.orders(order_purchase_timestamp)",
        "CREATE INDEX ix_orders_status     ON core.orders(order_status)",
        "CREATE INDEX ix_items_product     ON core.order_items(product_id)",
        "CREATE INDEX ix_items_seller      ON core.order_items(seller_id)",
        "CREATE INDEX ix_reviews_order     ON core.order_reviews(order_id)",
        "CREATE INDEX ix_cust_unique       ON core.customers(customer_unique_id)",
    ]:
        try:
            cur.execute(stmt)
            conn.commit()
        except psycopg2.Error as exc:
            conn.rollback()
            print(f"  SKIPPED: {str(exc).strip().splitlines()[0]}")

    cur.execute("ANALYZE")
    conn.commit()

    # ---- Validation --------------------------------------------------------
    print("\nRow counts")
    print(f"  {'table':<24}{'loaded':>10}{'expected':>10}  status")
    all_ok = True
    for t in TABLES:
        name = t["name"]
        cur.execute(f"SELECT count(*) FROM core.{name}")
        got = cur.fetchone()[0]
        exp = EXPECTED[name]
        ok = got == exp
        all_ok &= ok
        print(f"  {name:<24}{got:>10,}{exp:>10,}  {'OK' if ok else 'MISMATCH'}")

    cur.execute("""
        SELECT (SELECT round(sum(price + freight_value),2) FROM core.order_items),
               (SELECT round(sum(payment_value),2)         FROM core.order_payments)
    """)
    items_total, payments_total = cur.fetchone()
    print(f"\nFan-out check (these should be close, not identical)")
    print(f"  order items total: {items_total:,}")
    print(f"  payments total:    {payments_total:,}")

    cur.close()
    conn.close()
    print(f"\n{'Done' if all_ok else 'Finished with mismatches'} "
          f"in {time.time()-started:.1f}s")


if __name__ == "__main__":
    main()
