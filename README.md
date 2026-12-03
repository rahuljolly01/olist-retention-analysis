# Olist Marketplace Retention Analysis

Why do almost no customers come back to this marketplace, and does delivery
performance have anything to do with it?

**PostgreSQL · SQL · Power BI**  ·  Independent project, public dataset

---

## The question

Only about 3% of customers on this marketplace ever place a second order. That
is low enough to cap growth entirely — the business runs on acquisition. This
project asks what is driving it, and whether delivery performance is part of
the story.

## The data

- Olist Brazilian E-Commerce Public Dataset (Kaggle), 9 CSV files, ~1.4M rows
- 99,441 orders placed between 4 September 2016 and 17 October 2018
- Licence: CC BY-NC-SA 4.0 (non-commercial, share-alike), credit to Olist

**This is Brazilian data that ends in 2018. It is not current and not Indian.**
I am not affiliated with Olist.

## Method

1. **Load** — a Python script reads all 9 CSVs straight from the source zip and
   bulk-loads them into PostgreSQL staging tables as raw text, so a single bad
   value cannot break the load.
2. **Model** — staged text is cast into typed `core` tables with primary keys,
   6 foreign keys and 7 indexes.
3. **Analyse** — 15 SQL queries covering retention, cohorts, delivery
   performance, review scores and seller concentration.
4. **Report** — an `rpt` schema of 8 views feeds a Power BI star-schema model
   with 6 DAX measures and a one-page dashboard.

```
python/import_olist.py            load CSVs -> PostgreSQL
sql/olist_rpt_views.sql           8 reporting views for Power BI
sql/olist_queries_postgres.sql    15 analysis queries
powerbi/olist_theme.json          reusable report theme
screenshots/                      dashboard images
```

The `.pbix` itself is not committed. It is 22 MB, it is a binary that diffs
badly, and nobody reviewing this will open it. The screenshots and the SQL
behind the model are the parts worth reading.

Doing the aggregation in SQL views keeps the Power BI model simple, which also
means fewer moving parts to explain.

## The dashboard

![Olist dashboard overview](screenshots/01-dashboard-overview.png)

The two findings that matter, side by side:

![Delivery performance against reviews and repeat rate](screenshots/02-delivery-and-retention.png)

## Findings

**1. Almost nobody comes back.**
Just **3.12%** of customers placed more than one order. The business runs almost
entirely on first-time buyers.

**2. Late delivery destroys satisfaction.**
Orders arriving after the estimated date averaged **2.57 / 5** on reviews
against **4.29 / 5** for on-time orders — a gap of **1.72 points**.

**3. A late first delivery is linked to fewer repeat customers.**
Customers whose first delivery arrived late came back at **2.68%**, against
**3.16%** for customers whose first delivery was on time — roughly a sixth lower
in relative terms.

**4. Revenue is concentrated in very few sellers.**
The top 10% of sellers account for **67.6%** of revenue, so delivery quality
among a small group carries most of the risk.

## Recommendation

Treat on-time delivery as a retention metric, not just an operations one:

- Tighten delivery-date estimates on the routes and sellers that miss most
  often, rather than quoting optimistic dates and missing them.
- Prioritise first orders. A late first delivery costs a customer who has not
  yet formed a habit.
- Track **on-time rate alongside 30-day repeat rate**, not review score alone.
  Review score is the symptom; the repeat rate is the cost.

## Definitions, because they decide the numbers

- **Repeat Customer %** — of customers whose first order was delivered (93,350
  customers), the share who placed more than one non-cancelled order. Measured
  on `customer_unique_id`, not `customer_id`. In this dataset `customer_id` is
  regenerated for every order, so using it would report a repeat rate of zero.
- **On time / Late** — delivered date compared with the estimated delivery date
  shown to the customer at purchase, not with any internal SLA.

## Limitations

- **Association, not causation.** Finding 3 shows late first deliveries are
  *linked* to lower repeat rates. Proving cause would need an experiment, or at
  minimum controls for region, category and seller, which this data does not
  support well.
- Old data (2016–18), one marketplace, one country.
- No cost data, so nothing here speaks to margin.
- `geolocation` is deliberately excluded: ~1M rows, heavily duplicated, and
  nothing in this question needs it.

## Data issues handled

`customer_id` regenerating per order · duplicate `review_id` rows · 775 orders
with no line items · a byte-order mark in one file · one misspelled column name.
