# Homework – Chapter 02: Design Your Own Data Pipeline

**หัวข้อ:** E-commerce – คำสั่งซื้อและรายการสินค้า (Online Retail dataset)
**เครื่องมือ:** DuckDB v1.2.2 รันผ่าน Docker (`duckdb/duckdb:1.2.2`), PowerShell

## 1. โจทย์และผู้ใช้ข้อมูล (Consumer)

ข้อมูลชุดเดียวกัน แต่ผู้รับข้อมูลต้องการไม่เหมือนกัน จึงออกแบบให้ส่งได้หลาย format โดยไม่ทำให้ความหมายของข้อมูลเปลี่ยน

| Consumer | ต้องการ | Format ที่เลือก |
|---|---|---|
| ทีมรายงาน | ตารางที่เปิดอ่านและส่งต่อได้ง่าย | CSV |
| ระบบ API / แอป | ข้อมูลที่มีชื่อ field และรองรับโครงสร้างซ้อน | NDJSON (flat) และ NDJSON (nested) |
| ทีมวิเคราะห์ (Analytics) | อ่านบางคอลัมน์จากข้อมูลหลายแถว | Parquet (ZSTD) |

## 2. Dataset และ Input

- ต้นทาง: `Online_Retail.xlsx` (ร้านค้าออนไลน์ในอังกฤษ) 541,909 แถว 8 คอลัมน์ ช่วง 2010-12-01 ถึง 2011-12-09
- SHA-256 ของไฟล์ต้นทาง: `43465a06f2ccf7c8b5bd2892bc7defb52f97487934fe93b16ae4c3936424676d`
- **Excel ไม่ใช่ต้นทางของ pipeline** แปลงเป็น CSV ครั้งเดียว (`convert.sql`) แล้วทุกขั้นตอนหลังจากนั้นอ่านจาก `data/input/online_retail.csv`
- ข้อมูลตัวอย่างสำหรับ export: **เดือนธันวาคม 2010** (ตาราง `hw_source`) เพื่อให้ไฟล์ส่งงานมีขนาดเล็ก แต่ยังมี NULL แถวซ้ำ และใบยกเลิกครบ

| รายการ | ค่า |
|---|---|
| จำนวนแถว | 42,481 |
| จำนวน invoice | 2,025 |
| จำนวนประเทศ | 24 |
| `description` เป็น NULL | 125 |
| `customer_id` เป็น NULL | 15,631 |
| แถวที่ซ้ำกันทั้งแถว (ส่วนเกิน) | 500 |

## 3. Data Contract (Schema)

| Field | Type | หมายเหตุ |
|---|---|---|
| invoice_no | VARCHAR | ขึ้นต้น `C` = ใบยกเลิก, `A` = ปรับยอด จึงต้องเป็นข้อความ |
| stock_code | VARCHAR | มีตัวอักษรปน เช่น `85123A` |
| description | VARCHAR | NULL ได้ |
| quantity | INTEGER | ติดลบ = คืนสินค้า |
| invoice_date | TIMESTAMP | |
| unit_price | DOUBLE | ปอนด์ |
| customer_id | INTEGER | NULL ได้ |
| country | VARCHAR | |

- ไม่มี unique key เพราะข้อมูลมีแถวซ้ำจริงตามธรรมชาติ จึงตรวจด้วย "จำนวนครั้งที่แต่ละแถวปรากฏ" (multiplicity) แทน
- NULL ใน CSV ใช้ token `\N` เพื่อแยกจากข้อความว่าง

### ปัญหาที่เจอตอนแปลง Excel เป็น CSV

Excel เก็บวันที่เป็น serial number (เช่น `40513.3513…`) เมื่ออ่านเป็นข้อความแล้วแปลงเป็น TIMESTAMP ตรงๆ ไม่ได้เลย (สำเร็จ 0 แถวจาก 541,909) จึงแปลง serial เป็น timestamp ตอน export (นับจาก 1899-12-30) แล้วตรวจว่า:

- จำนวนแถว = 541,909
- วันที่เริ่มต้น = 2010-12-01 08:26:00
- `description` NULL = 1,454 และ `customer_id` NULL = 135,080 ตรงกับต้นฉบับ

## 4. เหตุผลการเลือก Format

- **CSV**: เหมาะกับตารางและรายงาน เป็นข้อความอ่านง่าย แต่ไม่มี schema ฝังในไฟล์ ต้องตกลง delimiter, quote, encoding และ NULL ชัดเจน ข้อมูลนี้มี `description` ที่มีจุลภาคและเครื่องหมายคำพูด (ในเดือนที่เลือกมี 418 และ 140 แถวตามลำดับ) จึงต้องพึ่งการ quote ของ CSV
- **NDJSON**: เหมาะกับ API/Event หนึ่ง object ต่อหนึ่งบรรทัด มีชื่อ field และรองรับโครงสร้างซ้อน ทำเวอร์ชัน nested โดยย้าย `quantity` และ `unit_price` ไปไว้ใน object `sale` (grain เดิม คือหนึ่งบรรทัดต่อหนึ่งรายการสินค้า)
  - ไม่ซ้อนเป็นระดับ invoice เพราะตรวจแล้วพบ 1 invoice ที่มีเวลาไม่ตรงกันในใบเดียว การยกวันที่ขึ้นไปไว้ระดับ invoice จะทำให้ค่าบางแถวเปลี่ยน
- **Parquet (ZSTD)**: เหมาะกับ Analytics เป็น binary columnar มี schema ฝังในไฟล์ อ่านเฉพาะคอลัมน์ที่ต้องใช้ได้

## 5. วิธีตรวจสอบความถูกต้อง

หลัก: **Export → Read Back → Compare** โดย Logical equality ไม่ใช่ Byte equality

1. **Schema**: อ่านกลับ CSV และ NDJSON ด้วย explicit schema, Parquet ใช้ schema ในไฟล์ แล้ว `DESCRIBE` ทุก view ตรวจแยกจากการตรวจค่า เพราะ set operation อาจแปลงชนิดให้เงียบๆ
2. **Row count**: เทียบกับ `hw_source`
3. **Values และ multiplicity**: `EXCEPT ALL` สองทิศทาง (`source EXCEPT ALL readback` และกลับกัน) ผลรวมต้องเป็น 0 ใช้ `ALL` เพื่อไม่ให้แถวซ้ำถูกตัดทิ้ง
4. **Mutation test** (ใช้ temporary table ไม่แตะไฟล์ส่งงาน) เพื่อพิสูจน์ว่า validation จับความผิดพลาดได้จริง
5. **Nested JSON**: flatten กลับเป็น 8 คอลัมน์ แล้วตรวจแบบเดียวกัน ไม่เทียบ JSON text ตรงๆ

### ผลการตรวจ (`data/output/validation_results.csv`)

| Check | Format | Expected | Actual | Status |
|---|---|---|---|---|
| row_count | csv | 42,481 | 42,481 | PASS |
| row_count | ndjson | 42,481 | 42,481 | PASS |
| row_count | parquet | 42,481 | 42,481 | PASS |
| row_count | nested_ndjson | 42,481 | 42,481 | PASS |
| difference_rows | csv | 0 | 0 | PASS |
| difference_rows | ndjson | 0 | 0 | PASS |
| difference_rows | parquet | 0 | 0 | PASS |
| difference_rows | nested_ndjson | 0 | 0 | PASS |
| mutation_value_changed_detected | parquet_copy | 2 | 2 | PASS |
| mutation_duplicate_detected | parquet_copy | 1 | 1 | PASS |
| except_without_all_misses_duplicate | parquet_copy | 0 | 0 | PASS |

อ่านผล:

- **แก้ค่า `unit_price` 1 แถว**: row count ยังเท่าเดิม (42,481) จึงตรวจด้วยการนับแถวไม่พบ แต่ `EXCEPT ALL` สองทิศทางพบ 2 แถว (แถวเดิมที่หายไป 1 + แถวใหม่ที่ค่าเพี้ยน 1)
- **เพิ่มแถวซ้ำ 1 แถว**: `EXCEPT ALL` พบ 1 แถวส่วนเกิน แต่ `EXCEPT` ธรรมดาได้ 0 เพราะตัดแถวซ้ำทิ้ง นี่คือเหตุผลที่ใช้ `EXCEPT ALL`

## 6. การวิเคราะห์ข้อมูลจาก Parquet (บทบาททีม Analytics)

รายได้สุทธิ (`SUM(quantity * unit_price)` รวมแถวคืนสินค้า) Top 5 ประเทศ:

| country | lines | revenue |
|---|---|---|
| United Kingdom | 40,125 | 676,742.62 |
| Germany | 565 | 14,562.84 |
| France | 439 | 9,575.36 |
| EIRE | 403 | 9,029.95 |
| Netherlands | 72 | 8,784.48 |

ใบยกเลิก (invoice ขึ้นต้นด้วย `C`): 326 จาก 2,025 invoices, 728 แถว, มูลค่ารวม -74,789.12

ตัวเลขชุดนี้คำนวณซ้ำจากข้อมูลต้นฉบับแล้วตรงกัน

## 7. EXPLAIN และขนาดไฟล์ (อ่านอย่างระมัดระวัง)

**EXPLAIN** (`SELECT SUM(quantity * unit_price) … WHERE country = 'Germany'`):

- Parquet: `READ_PARQUET` มี Projections 2 คอลัมน์ (`quantity`, `unit_price`) และมี Filter `country='Germany'` อยู่ใน node เดียวกัน
- CSV: `READ_CSV` อ่าน 3 คอลัมน์ (`quantity`, `unit_price`, `country`) แล้วมี node `FILTER` แยกอยู่หลังการอ่าน
- ตัวเลข `~8496 Rows`, `~18607 Rows`, `~93038 Rows` เป็นค่าประมาณของ optimizer ไม่ใช่จำนวนแถวจริง
- EXPLAIN แสดง query plan ไม่ใช่ benchmark ไม่ได้วัดเวลา และไม่ได้พิสูจน์ว่า row group ถูกข้ามจริง

**ขนาดไฟล์** (`data/output/format_sizes.csv`, 42,481 แถวเท่ากัน):

| ไฟล์ | Bytes | เทียบกับ Parquet |
|---|---|---|
| retail.parquet (ZSTD) | 350,952 | 1.0x |
| retail.csv | 3,721,534 | ประมาณ 10.6x |
| retail.ndjson | 8,636,908 | ประมาณ 24.6x |
| retail_nested.ndjson | 9,019,237 | ประมาณ 25.7x |

ในชุดทดลองนี้ Parquet มีขนาดเล็กที่สุด แต่ขนาดไฟล์ขึ้นกับข้อมูล จำนวนแถว compression (CSV/NDJSON ไม่บีบอัด ส่วน Parquet ใช้ ZSTD) และ writer settings จึงไม่สรุปว่าไฟล์เล็กกว่าเท่ากับเร็วกว่า

## 8. วิธีรันซ้ำ

ต้องเปิด Docker Desktop และรอให้ Engine running ก่อน

```powershell
# (ทำครั้งเดียว) แปลง Excel เป็น CSV – ต้องต่ออินเทอร์เน็ตเพื่อติดตั้ง extension excel
docker run --rm -v "${PWD}:/workspace" -w /workspace duckdb/duckdb:1.2.2 duckdb -bail -c ".read convert.sql"

# pipeline ทั้งหมด รันใน session ใหม่ ไม่พึ่งตารางที่สร้างค้างไว้
docker run --rm -v "${PWD}:/workspace" -w /workspace duckdb/duckdb:1.2.2 duckdb -bail -c ".read hw02.sql"

# รายงานขนาดไฟล์
Get-Item data/export/retail.csv, data/export/retail.ndjson, data/export/retail.parquet, data/export/retail_nested.ndjson |
  Select-Object Name, Length |
  Export-Csv data/output/format_sizes.csv -NoTypeInformation -Encoding UTF8
```

ใช้ image `duckdb/duckdb:1.2.2` เพราะ image `latest` เปิดไม่ขึ้นบนเครื่องที่ใช้ทำงาน

### รันเว็บสำหรับพรีเซนต์ (Flask + DuckDB บน Docker)

```powershell
docker compose up --build
```

เปิด http://localhost:5000 เป็นหน้าเดียวที่มีการ์ดให้กดรัน (Run) แล้วแสดงตารางผล พร้อมลิงก์ "ดู SQL" ในแต่ละการ์ด:

1. ตรวจความถูกต้อง (`EXCEPT ALL` สองทิศทาง) ของ CSV, NDJSON, Parquet และ nested NDJSON
2. Top N ประเทศตามรายได้สุทธิ (เลือก format ที่อ่านได้)
3. สัดส่วนใบยกเลิก
4. Mutation test (แก้ราคา 1 แถว หรือเพิ่มแถวซ้ำ 1 แถว ทำบนสำเนาใน memory)
5. EXPLAIN (แผน query ไม่ใช่ benchmark)
6. ขนาดไฟล์ที่ export

เว็บอ่านไฟล์ในโฟลเดอร์ `data/` แบบอ่านอย่างเดียว (`:ro`) ไม่แก้ไฟล์ต้นทางหรือไฟล์ export ถ้าพอร์ต 5000 ถูกใช้อยู่ ให้เปลี่ยน `"5000:5000"` เป็น `"5001:5000"` ใน `docker-compose.yml` แล้วเปิด http://localhost:5001 หมายเหตุ: การ์ดตรวจความถูกต้องอ่านไฟล์ทั้งหมดจึงอาจใช้เวลาสักครู่

## 9. ไฟล์ที่ส่ง

- `convert.sql` (Excel → CSV), `hw02.sql` (pipeline, validation, analytics), `README.md`
- `docker-compose.yml` และโฟลเดอร์ `web/` (`app.py`, `templates/index.html`, `Dockerfile`, `requirements.txt`) สำหรับเว็บ
- `data/input/online_retail.csv` (ข้อมูลต้นทางที่ใช้ใน pipeline)
- `data/export/retail.csv`, `retail.ndjson`, `retail.parquet`, `retail_nested.ndjson`
- `data/output/validation_results.csv`, `format_sizes.csv`

## 10. ข้อจำกัด

- ใช้ข้อมูลเดือนธันวาคม 2010 เป็นตัวอย่าง (42,481 จาก 541,909 แถว) ผลขนาดไฟล์และ EXPLAIN จึงใช้สรุปได้เฉพาะชุดทดลองนี้
- การเทียบข้อมูลเป็นแบบ logical equality ตามค่าและจำนวนครั้ง ไม่ได้เทียบ byte หรือลำดับแถว
- การแปลงวันที่จาก serial number ปัดเป็นวินาที (ในเดือนที่เลือก ไม่พบค่าวินาทีที่ไม่ใช่ศูนย์)
