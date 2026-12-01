terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
      version = "4.51.0"
    }
  }
}
locals {
  bucket_name = "corestack-${var.project_id}"
  api = ["compute.googleapis.com","cloudresourcemanager.googleapis.com", "cloudbilling.googleapis.com", "recommender.googleapis.com","serviceusage.googleapis.com","billingbudgets.googleapis.com"]
}
resource "google_service_account" "service_account" {
  account_id   = "corestack-auth"
  display_name = "corestack-auth"
  project = var.project_id
}

resource "google_project_iam_custom_role" "my_custom_proj_role" {
  role_id     = "corestackAuthRole"
  project     = var.project_id 
  title       = "Corestack-gcp-custom-role-for-billing"
  description = "Custom role for the corestack gcp module to fetch Billing access"
  permissions = ["storage.objects.list", "storage.objects.get", "storage.buckets.list", "storage.buckets.get", "compute.regions.get", "compute.regions.list", "compute.zones.get", "compute.zones.list", "resourcemanager.projects.get"]
}
resource "google_project_iam_binding" "role-binding" {
  project = var.project_id
  role    = "projects/${var.project_id}/roles/${google_project_iam_custom_role.my_custom_proj_role.role_id}"
  members = ["serviceAccount:${google_service_account.service_account.email}"]
}

resource "google_storage_bucket" "bucket" {
  name          = local.bucket_name
  location      = var.bucket_location
  project =  var.project_id
  uniform_bucket_level_access = true
}

# Resource for Query1
resource "google_bigquery_data_transfer_config" "query_config_1" {
  display_name   = "corestack-daily-query-${var.project_id}"
  project        = var.project_id
  location       = "${var.bucket_location}"
  data_source_id = "scheduled_query"
  schedule       = "every 24 hours"

  params = {
    query = <<-EOF
DECLARE bucket_name STRING DEFAULT '${local.bucket_name}';
DECLARE current_date DATE DEFAULT CURRENT_DATE('US/Pacific');

-- Daily
DECLARE start_date TIMESTAMP DEFAULT TIMESTAMP(DATE_TRUNC(current_date, MONTH), 'US/Pacific');
DECLARE end_date TIMESTAMP DEFAULT TIMESTAMP(DATE_TRUNC(DATE_ADD(current_date, INTERVAL 1 MONTH), MONTH), 'US/Pacific');
DECLARE bucket_path STRING DEFAULT CONCAT('gs://', bucket_name, '/', FORMAT_DATE('%Y-%m', current_date), '/', FORMAT_DATE('%F', current_date), '/*.snappy.parquet');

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
      `${var.table_id}`
    WHERE
      usage_start_time >= start_date
      AND usage_start_time < end_date
      AND _PARTITIONTIME >= TIMESTAMP(EXTRACT(DATE FROM start_date))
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
    EOF
  }
}

# Resource for Query2
resource "google_bigquery_data_transfer_config" "query_config_2" {
  display_name   = "corestack-monthly-query-${var.project_id}"
  project        = var.project_id
  location       = "${var.bucket_location}"
  data_source_id = "scheduled_query"
  schedule       = "1,2,3,5 of month 00:00"

  params = {
    query = <<-EOF
DECLARE bucket_name STRING DEFAULT '${local.bucket_name}';
DECLARE current_date DATE DEFAULT CURRENT_DATE('US/Pacific');

-- Backfill
DECLARE start_date TIMESTAMP DEFAULT TIMESTAMP(DATE_TRUNC(DATE_SUB(current_date, INTERVAL 1 MONTH), MONTH), 'US/Pacific');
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
      `${var.table_id}`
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
    EOF
  }
}

# Resource for Query3
resource "google_bigquery_data_transfer_config" "query_config_3" {
  display_name   = "corestack-on-demand-1-${var.project_id}"
  project        = var.project_id
  location       = "${var.bucket_location}"
  data_source_id = "scheduled_query"
  schedule       = "None"

  params = {
    query = <<-EOF
DECLARE bucket_name STRING DEFAULT '${local.bucket_name}';
DECLARE current_date DATE DEFAULT CURRENT_DATE('US/Pacific');

-- Backfill
DECLARE start_date TIMESTAMP DEFAULT TIMESTAMP(DATE_TRUNC(DATE_SUB(current_date, INTERVAL 1 MONTH), MONTH), 'US/Pacific');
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
      `${var.table_id}`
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
    EOF
  }
}

# Resource for Query4
resource "google_bigquery_data_transfer_config" "query_config_4" {
  display_name   = "corestack-on-demand-2-${var.project_id}"
  project        = var.project_id
  location       = "${var.bucket_location}"
  data_source_id = "scheduled_query"
  schedule       = "None"

  params = {
    query = <<-EOF
DECLARE bucket_name STRING DEFAULT '${local.bucket_name}';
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
      `${var.table_id}`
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
    EOF
  }
}

# Resource for Query5
resource "google_bigquery_data_transfer_config" "query_config_5" {
  display_name   = "corestack-on-demand-3-${var.project_id}"
  project        = var.project_id
  location       = "${var.bucket_location}"
  data_source_id = "scheduled_query"
  schedule       = "None"

  params = {
    query = <<-EOF
DECLARE bucket_name STRING DEFAULT '${local.bucket_name}';
DECLARE current_date DATE DEFAULT CURRENT_DATE('US/Pacific');

-- Backfill
DECLARE start_date TIMESTAMP DEFAULT TIMESTAMP(DATE_TRUNC(DATE_SUB(current_date, INTERVAL 3 MONTH), MONTH), 'US/Pacific');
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
      `${var.table_id}`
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
    EOF
  }
}


resource "google_project_service" "api_proj_enabler" {
    project = var.project_id
    for_each = var.api
    service = each.value
}
