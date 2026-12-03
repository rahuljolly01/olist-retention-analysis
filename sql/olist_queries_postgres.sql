-- ===========================================================================
-- Olist analysis queries - PostgreSQL
-- Run against the core schema created by import_olist.py
-- Every query here was run against a real PostgreSQL 16 load of this dataset.
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- 1. Row-count sanity check
-- ---------------------------------------------------------------------------
SELECT 'orders' AS tbl, count(*) AS n FROM core.orders
UNION ALL SELECT 'order_items',    count(*) FROM core.order_items
UNION ALL SELECT 'order_payments', count(*) FROM core.order_payments
UNION ALL SELECT 'order_reviews',  count(*) FROM core.order_reviews
UNION ALL SELECT 'customers',      count(*) FROM core.customers
ORDER BY tbl;


-- ---------------------------------------------------------------------------
-- 2. Monthly orders, revenue and average order value (delivered orders)
--    Aggregates items to one row per order first, so the join cannot
--    multiply the order count.
-- ---------------------------------------------------------------------------
WITH order_rev AS (
    SELECT order_id, sum(price) AS revenue
    FROM core.order_items
    GROUP BY order_id
)
SELECT date_trunc('month', o.order_purchase_timestamp)::date AS month_start,
       count(*)                                  AS orders,
       round(sum(r.revenue), 2)                  AS revenue,
       round(avg(r.revenue), 2)                  AS avg_order_value
FROM core.orders o
JOIN order_rev r ON r.order_id = o.order_id
WHERE o.order_status = 'delivered'
GROUP BY 1
ORDER BY 1;


-- ---------------------------------------------------------------------------
-- 3. Cancellation rate by month
-- ---------------------------------------------------------------------------
SELECT date_trunc('month', order_purchase_timestamp)::date AS month_start,
       count(*)                                                   AS orders,
       count(*) FILTER (WHERE order_status = 'canceled')          AS cancelled,
       round(100.0 * count(*) FILTER (WHERE order_status = 'canceled')
             / count(*), 2)                                       AS cancel_pct
FROM core.orders
GROUP BY 1
ORDER BY 1;


-- ---------------------------------------------------------------------------
-- 4. Repeat-customer rate
--    customer_id changes on every order, so customer_unique_id is the person.
-- ---------------------------------------------------------------------------
WITH per_customer AS (
    SELECT cu.customer_unique_id,
           count(DISTINCT o.order_id) AS n_orders
    FROM core.orders o
    JOIN core.customers cu ON cu.customer_id = o.customer_id
    WHERE o.order_status <> 'canceled'
    GROUP BY 1
)
SELECT count(*)                                        AS customers,
       count(*) FILTER (WHERE n_orders > 1)            AS repeat_customers,
       round(100.0 * count(*) FILTER (WHERE n_orders > 1)
             / count(*), 2)                            AS repeat_pct
FROM per_customer;


-- ---------------------------------------------------------------------------
-- 5. Monthly cohort retention
--    Read as: of the customers who first ordered in month X,
--    how many ordered again N months later.
-- ---------------------------------------------------------------------------
WITH cust_months AS (
    SELECT DISTINCT cu.customer_unique_id,
           date_trunc('month', o.order_purchase_timestamp)::date AS order_month
    FROM core.orders o
    JOIN core.customers cu ON cu.customer_id = o.customer_id
    WHERE o.order_status <> 'canceled'
),
first_month AS (
    SELECT customer_unique_id, min(order_month) AS cohort_month
    FROM cust_months
    GROUP BY 1
)
SELECT f.cohort_month,
       (date_part('year',  age(c.order_month, f.cohort_month)) * 12
      + date_part('month', age(c.order_month, f.cohort_month)))::int
                                               AS months_since_first,
       count(DISTINCT c.customer_unique_id)    AS active_customers
FROM first_month f
JOIN cust_months c ON c.customer_unique_id = f.customer_unique_id
GROUP BY 1, 2
ORDER BY 1, 2;


-- ---------------------------------------------------------------------------
-- 6. On-time delivery rate by month
-- ---------------------------------------------------------------------------
SELECT date_trunc('month', order_purchase_timestamp)::date AS month_start,
       count(*) AS delivered_orders,
       round(100.0 * count(*) FILTER (
                 WHERE order_delivered_customer_date
                       <= order_estimated_delivery_date)
             / count(*), 2) AS on_time_pct
FROM core.orders
WHERE order_status = 'delivered'
  AND order_delivered_customer_date IS NOT NULL
GROUP BY 1
ORDER BY 1;


-- ---------------------------------------------------------------------------
-- 7. Late delivery vs review score
--    547 orders carry more than one review, so keep the latest per order.
-- ---------------------------------------------------------------------------
WITH latest_review AS (
    SELECT order_id, review_score,
           row_number() OVER (PARTITION BY order_id
                              ORDER BY review_answer_timestamp DESC) AS rn
    FROM core.order_reviews
)
SELECT CASE WHEN o.order_delivered_customer_date
                 <= o.order_estimated_delivery_date
            THEN 'On time' ELSE 'Late' END AS delivery_status,
       count(*)                            AS orders,
       round(avg(r.review_score), 2)       AS avg_review_score
FROM core.orders o
JOIN latest_review r ON r.order_id = o.order_id AND r.rn = 1
WHERE o.order_status = 'delivered'
  AND o.order_delivered_customer_date IS NOT NULL
GROUP BY 1;


-- ---------------------------------------------------------------------------
-- 8. Average delivery days by customer state
-- ---------------------------------------------------------------------------
SELECT cu.customer_state,
       count(*) AS orders,
       round(avg(EXTRACT(epoch FROM o.order_delivered_customer_date
                              - o.order_purchase_timestamp) / 86400)::numeric,
             1) AS avg_delivery_days
FROM core.orders o
JOIN core.customers cu ON cu.customer_id = o.customer_id
WHERE o.order_status = 'delivered'
  AND o.order_delivered_customer_date IS NOT NULL
GROUP BY 1
ORDER BY avg_delivery_days DESC;


-- ---------------------------------------------------------------------------
-- 9. Top categories by revenue, with share of total
-- ---------------------------------------------------------------------------
SELECT coalesce(t.product_category_name_english,
                p.product_category_name, 'unknown')        AS category,
       round(sum(oi.price), 2)                             AS revenue,
       round(100.0 * sum(oi.price) / sum(sum(oi.price)) OVER (), 2)
                                                           AS pct_of_total
FROM core.order_items oi
JOIN core.orders   o ON o.order_id = oi.order_id AND o.order_status = 'delivered'
JOIN core.products p ON p.product_id = oi.product_id
LEFT JOIN core.category_translation t
       ON t.product_category_name = p.product_category_name
GROUP BY 1
ORDER BY revenue DESC
LIMIT 15;


-- ---------------------------------------------------------------------------
-- 10. Top 3 sellers per state by revenue
-- ---------------------------------------------------------------------------
WITH seller_rev AS (
    SELECT s.seller_state, s.seller_id, sum(oi.price) AS revenue
    FROM core.order_items oi
    JOIN core.sellers s ON s.seller_id = oi.seller_id
    GROUP BY 1, 2
),
ranked AS (
    SELECT *, row_number() OVER (PARTITION BY seller_state
                                 ORDER BY revenue DESC) AS rn
    FROM seller_rev
)
SELECT seller_state, seller_id, round(revenue, 2) AS revenue, rn
FROM ranked
WHERE rn <= 3
ORDER BY seller_state, rn;


-- ---------------------------------------------------------------------------
-- 11. Payment type mix
-- ---------------------------------------------------------------------------
SELECT payment_type,
       count(DISTINCT order_id)      AS orders,
       round(sum(payment_value), 2)  AS total_paid
FROM core.order_payments
GROUP BY 1
ORDER BY orders DESC;


-- ---------------------------------------------------------------------------
-- 12. Month-over-month revenue growth
-- ---------------------------------------------------------------------------
WITH m AS (
    SELECT date_trunc('month', o.order_purchase_timestamp)::date AS month_start,
           sum(oi.price) AS revenue
    FROM core.orders o
    JOIN core.order_items oi ON oi.order_id = o.order_id
    WHERE o.order_status = 'delivered'
    GROUP BY 1
)
SELECT month_start,
       round(revenue, 2)                                   AS revenue,
       round(lag(revenue) OVER (ORDER BY month_start), 2)  AS prev_revenue,
       round(100.0 * (revenue - lag(revenue) OVER (ORDER BY month_start))
             / nullif(lag(revenue) OVER (ORDER BY month_start), 0), 2)
                                                           AS mom_growth_pct
FROM m
ORDER BY month_start;


-- ---------------------------------------------------------------------------
-- 13. Running total of revenue
-- ---------------------------------------------------------------------------
WITH m AS (
    SELECT date_trunc('month', o.order_purchase_timestamp)::date AS month_start,
           sum(oi.price) AS revenue
    FROM core.orders o
    JOIN core.order_items oi ON oi.order_id = o.order_id
    WHERE o.order_status = 'delivered'
    GROUP BY 1
)
SELECT month_start,
       round(revenue, 2) AS revenue,
       round(sum(revenue) OVER (ORDER BY month_start
                                ROWS UNBOUNDED PRECEDING), 2)
                         AS cumulative_revenue
FROM m
ORDER BY month_start;


-- ---------------------------------------------------------------------------
-- 14. Seller concentration: revenue share by decile
-- ---------------------------------------------------------------------------
WITH seller_rev AS (
    SELECT seller_id, sum(price) AS revenue
    FROM core.order_items
    GROUP BY 1
),
bucketed AS (
    SELECT *, ntile(10) OVER (ORDER BY revenue DESC) AS decile
    FROM seller_rev
)
SELECT decile,
       count(*)                 AS sellers,
       round(sum(revenue), 2)   AS revenue,
       round(100.0 * sum(revenue) / sum(sum(revenue)) OVER (), 2)
                                AS pct_of_revenue
FROM bucketed
GROUP BY decile
ORDER BY decile;


-- ---------------------------------------------------------------------------
-- 15. Delivery delay vs repeat purchase
--    Replaces the marketing-funnel query, because the funnel files are
--    a separate Kaggle download and are not in archive.zip.
--    Did a customer's first delivery being late change whether they returned?
-- ---------------------------------------------------------------------------
WITH first_order AS (
    SELECT DISTINCT ON (cu.customer_unique_id)
           cu.customer_unique_id,
           o.order_id,
           o.order_delivered_customer_date > o.order_estimated_delivery_date
                                                       AS first_was_late
    FROM core.orders o
    JOIN core.customers cu ON cu.customer_id = o.customer_id
    WHERE o.order_status = 'delivered'
      AND o.order_delivered_customer_date IS NOT NULL
    ORDER BY cu.customer_unique_id, o.order_purchase_timestamp
),
order_counts AS (
    SELECT cu.customer_unique_id, count(DISTINCT o.order_id) AS n_orders
    FROM core.orders o
    JOIN core.customers cu ON cu.customer_id = o.customer_id
    WHERE o.order_status <> 'canceled'
    GROUP BY 1
)
SELECT CASE WHEN f.first_was_late THEN 'First delivery late'
            ELSE 'First delivery on time' END       AS first_experience,
       count(*)                                     AS customers,
       count(*) FILTER (WHERE c.n_orders > 1)       AS came_back,
       round(100.0 * count(*) FILTER (WHERE c.n_orders > 1)
             / count(*), 2)                         AS repeat_pct
FROM first_order f
JOIN order_counts c ON c.customer_unique_id = f.customer_unique_id
GROUP BY 1;


-- ---------------------------------------------------------------------------
-- Fan-out check: run this before trusting any revenue number.
-- The two totals should be close but not identical, because payments
-- include freight and vouchers. A large gap means a join multiplied rows.
-- ---------------------------------------------------------------------------
SELECT (SELECT round(sum(price + freight_value), 2) FROM core.order_items)
           AS items_total,
       (SELECT round(sum(payment_value), 2)         FROM core.order_payments)
           AS payments_total;
