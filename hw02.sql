-- STEP 1: load source CSV with explicit schema (the data contract)
CREATE OR REPLACE TABLE retail_raw AS
SELECT * FROM read_csv('data/input/online_retail.csv', header=true, nullstr='\N',
  columns={'invoice_no':'VARCHAR','stock_code':'VARCHAR','description':'VARCHAR',
           'quantity':'INTEGER','invoice_date':'TIMESTAMP','unit_price':'DOUBLE',
           'customer_id':'INTEGER','country':'VARCHAR'});

-- STEP 2: homework sample = December 2010
CREATE OR REPLACE TABLE hw_source AS
SELECT * FROM retail_raw
WHERE invoice_date >= TIMESTAMP '2010-12-01' AND invoice_date < TIMESTAMP '2011-01-01';

-- STEP 3: export to 3 formats
COPY (SELECT * FROM hw_source ORDER BY invoice_date, invoice_no, stock_code)
TO 'data/export/retail.csv' (FORMAT CSV, HEADER true, DELIMITER ',', NULL '\N');
COPY (SELECT * FROM hw_source ORDER BY invoice_date, invoice_no, stock_code)
TO 'data/export/retail.ndjson' (FORMAT JSON, ARRAY false);
COPY (SELECT * FROM hw_source ORDER BY invoice_date, invoice_no, stock_code)
TO 'data/export/retail.parquet' (FORMAT PARQUET, COMPRESSION ZSTD);

-- STEP 4: nested NDJSON for the new API consumer (same grain)
COPY (
  SELECT invoice_no, stock_code, description, invoice_date, customer_id, country,
         struct_pack(quantity := quantity, unit_price := unit_price) AS sale
  FROM hw_source ORDER BY invoice_date, invoice_no, stock_code
) TO 'data/export/retail_nested.ndjson' (FORMAT JSON, ARRAY false);

-- STEP 5: read everything back with explicit schema
CREATE OR REPLACE VIEW csv_back AS
SELECT * FROM read_csv('data/export/retail.csv', header=true, delim=',', nullstr='\N',
  columns={'invoice_no':'VARCHAR','stock_code':'VARCHAR','description':'VARCHAR',
           'quantity':'INTEGER','invoice_date':'TIMESTAMP','unit_price':'DOUBLE',
           'customer_id':'INTEGER','country':'VARCHAR'});
CREATE OR REPLACE VIEW json_back AS
SELECT * FROM read_json('data/export/retail.ndjson', format='newline_delimited',
  columns={'invoice_no':'VARCHAR','stock_code':'VARCHAR','description':'VARCHAR',
           'quantity':'INTEGER','invoice_date':'TIMESTAMP','unit_price':'DOUBLE',
           'customer_id':'INTEGER','country':'VARCHAR'});
CREATE OR REPLACE VIEW parquet_back AS
SELECT * FROM read_parquet('data/export/retail.parquet');
CREATE OR REPLACE VIEW nested_flat AS
SELECT invoice_no, stock_code, description, sale.quantity AS quantity, invoice_date,
       sale.unit_price AS unit_price, customer_id, country
FROM read_json('data/export/retail_nested.ndjson', format='newline_delimited',
  columns={'invoice_no':'VARCHAR','stock_code':'VARCHAR','description':'VARCHAR',
           'invoice_date':'TIMESTAMP','customer_id':'INTEGER','country':'VARCHAR',
           'sale':'STRUCT(quantity INTEGER, unit_price DOUBLE)'});

-- STEP 6: schema evidence (checked separately from values)
DESCRIBE csv_back;
DESCRIBE json_back;
DESCRIBE parquet_back;
DESCRIBE nested_flat;

-- STEP 7: mutation tests on temp tables (inputs and exports are untouched)
CREATE OR REPLACE TEMP TABLE mutated AS SELECT * FROM parquet_back;
UPDATE mutated SET unit_price = unit_price + 1.0 WHERE rowid = 0;
CREATE OR REPLACE TEMP TABLE duplicated AS SELECT * FROM parquet_back;
INSERT INTO duplicated SELECT * FROM duplicated LIMIT 1;

-- STEP 8: validation evidence table
CREATE OR REPLACE TABLE validation_results AS
WITH checks AS (
  SELECT 'row_count' AS check_name, 'csv' AS format,
         (SELECT COUNT(*) FROM csv_back) AS actual, (SELECT COUNT(*) FROM hw_source) AS expected
  UNION ALL SELECT 'row_count', 'ndjson', (SELECT COUNT(*) FROM json_back), (SELECT COUNT(*) FROM hw_source)
  UNION ALL SELECT 'row_count', 'parquet', (SELECT COUNT(*) FROM parquet_back), (SELECT COUNT(*) FROM hw_source)
  UNION ALL SELECT 'row_count', 'nested_ndjson', (SELECT COUNT(*) FROM nested_flat), (SELECT COUNT(*) FROM hw_source)
  UNION ALL SELECT 'difference_rows', 'csv', COUNT(*), 0 FROM (
    (SELECT * FROM hw_source EXCEPT ALL SELECT * FROM csv_back)
    UNION ALL (SELECT * FROM csv_back EXCEPT ALL SELECT * FROM hw_source))
  UNION ALL SELECT 'difference_rows', 'ndjson', COUNT(*), 0 FROM (
    (SELECT * FROM hw_source EXCEPT ALL SELECT * FROM json_back)
    UNION ALL (SELECT * FROM json_back EXCEPT ALL SELECT * FROM hw_source))
  UNION ALL SELECT 'difference_rows', 'parquet', COUNT(*), 0 FROM (
    (SELECT * FROM hw_source EXCEPT ALL SELECT * FROM parquet_back)
    UNION ALL (SELECT * FROM parquet_back EXCEPT ALL SELECT * FROM hw_source))
  UNION ALL SELECT 'difference_rows', 'nested_ndjson', COUNT(*), 0 FROM (
    (SELECT * FROM hw_source EXCEPT ALL SELECT * FROM nested_flat)
    UNION ALL (SELECT * FROM nested_flat EXCEPT ALL SELECT * FROM hw_source))
  UNION ALL SELECT 'mutation_value_changed_detected', 'parquet_copy', COUNT(*), 2 FROM (
    (SELECT * FROM hw_source EXCEPT ALL SELECT * FROM mutated)
    UNION ALL (SELECT * FROM mutated EXCEPT ALL SELECT * FROM hw_source))
  UNION ALL SELECT 'mutation_duplicate_detected', 'parquet_copy', COUNT(*), 1 FROM (
    (SELECT * FROM hw_source EXCEPT ALL SELECT * FROM duplicated)
    UNION ALL (SELECT * FROM duplicated EXCEPT ALL SELECT * FROM hw_source))
  UNION ALL SELECT 'except_without_all_misses_duplicate', 'parquet_copy', COUNT(*), 0 FROM (
    SELECT * FROM duplicated EXCEPT SELECT * FROM hw_source)
)
SELECT check_name, format, expected, actual,
       CASE WHEN actual = expected THEN 'PASS' ELSE 'FAIL' END AS status
FROM checks;

SELECT * FROM validation_results;
COPY validation_results TO 'data/output/validation_results.csv' (FORMAT CSV, HEADER true);

-- STEP 9: analytics queries on Parquet
SELECT country, COUNT(*) AS lines, ROUND(SUM(quantity * unit_price), 2) AS revenue
FROM parquet_back GROUP BY country ORDER BY revenue DESC LIMIT 5;

SELECT COUNT(DISTINCT invoice_no) AS all_invoices,
       COUNT(DISTINCT invoice_no) FILTER (WHERE invoice_no LIKE 'C%') AS cancel_invoices,
       COUNT(*) FILTER (WHERE invoice_no LIKE 'C%') AS cancel_lines,
       ROUND(SUM(quantity * unit_price) FILTER (WHERE invoice_no LIKE 'C%'), 2) AS cancel_value
FROM parquet_back;

-- STEP 10: query plans (plan only, not a benchmark)
EXPLAIN SELECT SUM(quantity * unit_price) FROM parquet_back WHERE country = 'Germany';
EXPLAIN SELECT SUM(quantity * unit_price) FROM csv_back WHERE country = 'Germany';