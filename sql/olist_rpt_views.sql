-- ===========================================================================
-- Reporting views for Power BI
-- Run once against the olist database after import_olist.py has loaded core.
-- Power BI connects to these views only, never to core or stg directly.
-- ===========================================================================

CREATE SCHEMA IF NOT EXISTS rpt;

-- ---------------------------------------------------------------------------
-- Date table. Power BI needs one continuous date column for time intelligence.
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS rpt.dim_date CASCADE;
CREATE VIEW rpt.dim_date AS
SELECT d::date                                        AS date,
       EXTRACT(year  FROM d)::int                     AS year,
       EXTRACT(month FROM d)::int                     AS month_number,
       to_char(d, 'Mon')                              AS month_short,
       to_char(d, 'YYYY-MM')                          AS year_month,
       date_trunc('month', d)::date                   AS month_start,
       'Q' || EXTRACT(quarter FROM d)::int            AS quarter
FROM generate_series(
        (SELECT date_trunc('month', min(order_purchase_timestamp)) FROM core.orders),
        (SELECT date_trunc('month', max(order_purchase_timestamp)) + interval '1 month - 1 day' FROM core.orders),
        interval '1 day') AS d;

-- ---------------------------------------------------------------------------
-- Dimensions
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS rpt.dim_customers CASCADE;
CREATE VIEW rpt.dim_customers AS
SELECT customer_id,
       customer_unique_id,
       initcap(customer_city)  AS customer_city,
       upper(customer_state)   AS customer_state
FROM core.customers;

DROP VIEW IF EXISTS rpt.dim_products CASCADE;
CREATE VIEW rpt.dim_products AS
SELECT p.product_id,
       coalesce(t.product_category_name_english,
                p.product_category_name, 'unknown')   AS category,
       p.product_weight_g,
       p.product_photos_qty
FROM core.products p
LEFT JOIN core.category_translation t
       ON t.product_category_name = p.product_category_name;

DROP VIEW IF EXISTS rpt.dim_sellers CASCADE;
CREATE VIEW rpt.dim_sellers AS
SELECT seller_id,
       initcap(seller_city) AS seller_city,
       upper(seller_state)  AS seller_state
FROM core.sellers;

-- ---------------------------------------------------------------------------
-- fact_orders: one row per order, with the flags the dashboard needs
-- already worked out, so the DAX stays simple.
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS rpt.fact_orders CASCADE;
CREATE VIEW rpt.fact_orders AS
WITH item_totals AS (
    SELECT order_id,
           count(*)                  AS item_count,
           sum(price)                AS order_revenue,
           sum(freight_value)        AS order_freight
    FROM core.order_items
    GROUP BY order_id
),
latest_review AS (
    SELECT DISTINCT ON (order_id) order_id, review_score
    FROM core.order_reviews
    ORDER BY order_id, review_answer_timestamp DESC
),
seq AS (
    SELECT o.order_id,
           row_number() OVER (PARTITION BY c.customer_unique_id
                              ORDER BY o.order_purchase_timestamp) AS customer_order_seq
    FROM core.orders o
    JOIN core.customers c ON c.customer_id = o.customer_id
    WHERE o.order_status <> 'canceled'
)
SELECT o.order_id,
       o.customer_id,
       c.customer_unique_id,
       o.order_purchase_timestamp::date                     AS order_date,
       o.order_status,
       CASE WHEN o.order_status = 'delivered' THEN 1 ELSE 0 END AS is_delivered,
       CASE WHEN o.order_status = 'canceled'  THEN 1 ELSE 0 END AS is_cancelled,
       CASE WHEN o.order_status = 'delivered'
             AND o.order_delivered_customer_date IS NOT NULL
            THEN CASE WHEN o.order_delivered_customer_date
                           <= o.order_estimated_delivery_date
                      THEN 1 ELSE 0 END
       END                                                  AS is_on_time,
       CASE WHEN o.order_status = 'delivered'
             AND o.order_delivered_customer_date IS NOT NULL
            THEN CASE WHEN o.order_delivered_customer_date
                           > o.order_estimated_delivery_date
                      THEN 'Late' ELSE 'On time' END
       END                                                  AS delivery_status,
       CASE WHEN o.order_delivered_customer_date IS NOT NULL
            THEN round(EXTRACT(epoch FROM o.order_delivered_customer_date
                                     - o.order_purchase_timestamp)::numeric / 86400, 1)
       END                                                  AS delivery_days,
       CASE WHEN o.order_delivered_customer_date IS NOT NULL
            THEN round(EXTRACT(epoch FROM o.order_delivered_customer_date
                                     - o.order_estimated_delivery_date)::numeric / 86400, 1)
       END                                                  AS days_vs_estimate,
       coalesce(i.item_count, 0)                            AS item_count,
       coalesce(i.order_revenue, 0)                         AS order_revenue,
       coalesce(i.order_freight, 0)                         AS order_freight,
       r.review_score,
       s.customer_order_seq,
       CASE WHEN s.customer_order_seq = 1 THEN 1 ELSE 0 END AS is_first_order
FROM core.orders o
JOIN core.customers c   ON c.customer_id = o.customer_id
LEFT JOIN item_totals i ON i.order_id = o.order_id
LEFT JOIN latest_review r ON r.order_id = o.order_id
LEFT JOIN seq s          ON s.order_id = o.order_id;

-- ---------------------------------------------------------------------------
-- fact_order_items: item grain, for category and seller analysis
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS rpt.fact_order_items CASCADE;
CREATE VIEW rpt.fact_order_items AS
SELECT oi.order_id,
       oi.order_item_id,
       oi.product_id,
       oi.seller_id,
       o.order_purchase_timestamp::date AS order_date,
       o.order_status,
       oi.price,
       oi.freight_value
FROM core.order_items oi
JOIN core.orders o ON o.order_id = oi.order_id;

-- ---------------------------------------------------------------------------
-- customer_first_experience: did a late first delivery change whether
-- the customer ever came back?
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS rpt.customer_first_experience CASCADE;
CREATE VIEW rpt.customer_first_experience AS
WITH first_delivered AS (
    SELECT DISTINCT ON (c.customer_unique_id)
           c.customer_unique_id,
           CASE WHEN o.order_delivered_customer_date
                     > o.order_estimated_delivery_date
                THEN 'First delivery late' ELSE 'First delivery on time' END
                                                        AS first_experience
    FROM core.orders o
    JOIN core.customers c ON c.customer_id = o.customer_id
    WHERE o.order_status = 'delivered'
      AND o.order_delivered_customer_date IS NOT NULL
    ORDER BY c.customer_unique_id, o.order_purchase_timestamp
),
totals AS (
    SELECT c.customer_unique_id, count(DISTINCT o.order_id) AS n_orders
    FROM core.orders o
    JOIN core.customers c ON c.customer_id = o.customer_id
    WHERE o.order_status <> 'canceled'
    GROUP BY c.customer_unique_id
)
SELECT f.customer_unique_id,
       f.first_experience,
       t.n_orders,
       CASE WHEN t.n_orders > 1 THEN 1 ELSE 0 END AS came_back
FROM first_delivered f
JOIN totals t ON t.customer_unique_id = f.customer_unique_id;

-- ---------------------------------------------------------------------------
-- cohort_retention: for a retention matrix
-- ---------------------------------------------------------------------------
DROP VIEW IF EXISTS rpt.cohort_retention CASCADE;
CREATE VIEW rpt.cohort_retention AS
WITH cust_months AS (
    SELECT DISTINCT c.customer_unique_id,
           date_trunc('month', o.order_purchase_timestamp)::date AS order_month
    FROM core.orders o
    JOIN core.customers c ON c.customer_id = o.customer_id
    WHERE o.order_status <> 'canceled'
),
first_month AS (
    SELECT customer_unique_id, min(order_month) AS cohort_month
    FROM cust_months GROUP BY customer_unique_id
)
SELECT f.cohort_month,
       ((date_part('year',  age(m.order_month, f.cohort_month)) * 12)
      +  date_part('month', age(m.order_month, f.cohort_month)))::int
                                             AS months_since_first,
       count(DISTINCT m.customer_unique_id)  AS customers
FROM first_month f
JOIN cust_months m ON m.customer_unique_id = f.customer_unique_id
GROUP BY 1, 2;
