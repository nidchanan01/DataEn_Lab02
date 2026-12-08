INSTALL excel;
LOAD excel;
COPY (
  SELECT InvoiceNo AS invoice_no, StockCode AS stock_code, Description AS description,
         CAST(Quantity AS INTEGER) AS quantity,
         TIMESTAMP '1899-12-30 00:00:00'
           + INTERVAL (CAST(round(CAST(InvoiceDate AS DOUBLE) * 86400) AS BIGINT)) SECOND AS invoice_date,
         CAST(UnitPrice AS DOUBLE) AS unit_price,
         CAST(CustomerID AS INTEGER) AS customer_id,
         Country AS country
  FROM read_xlsx('data/input/Online_Retail.xlsx', all_varchar=true)
) TO 'data/input/online_retail.csv' (FORMAT CSV, HEADER true, DELIMITER ',', NULL '\N');