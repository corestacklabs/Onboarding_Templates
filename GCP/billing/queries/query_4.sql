DECLARE bucket_name STRING DEFAULT '__BUCKET__';
DECLARE current_date DATE DEFAULT CURRENT_DATE('US/Pacific');

-- Backfill
DECLARE start_date TIMESTAMP DEFAULT TIMESTAMP(DATE_TRUNC(DATE_SUB(current_date, INTERVAL 2 MONTH), MONTH), 'US/Pacific');
DECLARE end_date TIMESTAMP DEFAULT TIMESTAMP(DATE_TRUNC(DATE_ADD(EXTRACT(DATE FROM start_date), INTERVAL 1 MONTH), MONTH), 'US/Pacific');
DECLARE bucket_path STRING DEFAULT CONCAT('gs://', bucket_name, '/', FORMAT_TIMESTAMP('%Y-%m', start_date), '_backfill/*.snappy.parquet');

EXPORT DATA OPTIONS (uri=(bucket_path), compression='Snappy', format='Parquet', overwrite=TRUE) AS

WITH
  table_with_group_key AS (
    SELECT
      *,
      DATE(usage_start_time, 'US/Pacific') AS usage_date,
      TO_JSON_STRING(
        STRUCT(
          DATE(usage_start_time, 'US/Pacific') AS d,
          billing_account_id,
          service,
          sku,
          project,
          location,
          consumption_model,
          price,
          resource,
          labels,
          system_labels,
          tags,
          currency,
          cost_type,
          invoice,
          adjustment_info,
          seller_name,
          transaction_type,
          subscription)) AS group_key
    FROM
      `__TABLE_ID__`
    WHERE
      usage_start_time >= start_date
      AND usage_start_time < end_date
      AND _PARTITIONTIME >= TIMESTAMP(EXTRACT(DATE FROM start_date))
      AND _PARTITIONTIME < TIMESTAMP(
        DATE_ADD(EXTRACT(DATE FROM end_date), INTERVAL 4 DAY))
  ),

  aggregated_daily AS (
    SELECT
      group_key,
      ANY_VALUE(usage_date) AS usage_date,
      ANY_VALUE(billing_account_id) AS billing_account_id,
      ANY_VALUE(service) AS service,
      ANY_VALUE(sku) AS sku,
      ANY_VALUE(project) AS project,
      ANY_VALUE(location) AS location,
      ANY_VALUE(consumption_model) AS consumption_model,
      ANY_VALUE(price) AS price,
      ANY_VALUE(resource) AS resource,
      ANY_VALUE(labels) AS labels,
      ANY_VALUE(system_labels) AS system_labels,
      ANY_VALUE(tags) AS tags,
      ANY_VALUE(currency) AS currency,
      ANY_VALUE(currency_conversion_rate) AS currency_conversion_rate,
      ANY_VALUE(cost_type) AS cost_type,
      ANY_VALUE(invoice) AS invoice,
      ANY_VALUE(adjustment_info) AS adjustment_info,
      ANY_VALUE(seller_name) AS seller_name,
      ANY_VALUE(transaction_type) AS transaction_type,
      ANY_VALUE(subscription) AS subscription,
      STRUCT(
        SUM(usage.amount) AS amount,
        ANY_VALUE(usage.unit) AS unit,
        SUM(usage.amount_in_pricing_units) AS amount_in_pricing_units,
        ANY_VALUE(usage.pricing_unit) AS pricing_unit) AS usage,
      SUM(cost) AS cost,
      SUM(cost_at_list) AS cost_at_list,
      SUM(cost_at_effective_price_default) AS cost_at_effective_price_default,
      SUM(cost_at_list_consumption_model) AS cost_at_list_consumption_model,
      MIN(usage_start_time) AS usage_start_time,
      MAX(usage_end_time) AS usage_end_time,
      MAX(export_time) AS export_time
    FROM table_with_group_key
    GROUP BY group_key
  ),

  aggregated_credits AS (
    SELECT
      group_key,
      ARRAY_AGG(STRUCT(id, full_name, type, name, amount)) AS credits
    FROM
      (
        SELECT
          group_key,
          c.id,
          c.full_name,
          c.type,
          c.name,
          SUM(c.amount) AS amount
        FROM table_with_group_key, UNNEST(credits) AS c
        GROUP BY group_key, c.id, c.full_name, c.type, c.name
      )
    GROUP BY group_key
  )

SELECT
  A.* EXCEPT (group_key),
  IFNULL(
    AC.credits,
    ARRAY<
      STRUCT<
        id STRING,
        full_name STRING,
        type STRING,
        name STRING,
        amount FLOAT64>>[]) AS credits
FROM aggregated_daily A
LEFT JOIN aggregated_credits AC USING (group_key)
LIMIT 9223372036854775807;
