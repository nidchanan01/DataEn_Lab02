import os

from flask import Flask, render_template, request
import duckdb

app = Flask(__name__)

DATA = os.getenv("DATA_DIR", "/data")
EXPORT = f"{DATA}/export"
INPUT = f"{DATA}/input/online_retail.csv"

COLS = ("{'invoice_no':'VARCHAR','stock_code':'VARCHAR','description':'VARCHAR',"
        "'quantity':'INTEGER','invoice_date':'TIMESTAMP','unit_price':'DOUBLE',"
        "'customer_id':'INTEGER','country':'VARCHAR'}")
NESTED_COLS = ("{'invoice_no':'VARCHAR','stock_code':'VARCHAR','description':'VARCHAR',"
               "'invoice_date':'TIMESTAMP','customer_id':'INTEGER','country':'VARCHAR',"
               "'sale':'STRUCT(quantity INTEGER, unit_price DOUBLE)'}")

# View ที่ใช้อ่านต้นทางและไฟล์ที่ export (สร้างใหม่ทุกครั้งที่กดรัน)
SETUP_SQL = [
    rf"""CREATE VIEW source AS
SELECT * FROM read_csv('{INPUT}', header=true, nullstr='\N', columns={COLS})
WHERE invoice_date >= TIMESTAMP '2010-12-01' AND invoice_date < TIMESTAMP '2011-01-01'""",
    rf"""CREATE VIEW csv_back AS
SELECT * FROM read_csv('{EXPORT}/retail.csv', header=true, delim=',', nullstr='\N', columns={COLS})""",
    f"""CREATE VIEW json_back AS
SELECT * FROM read_json('{EXPORT}/retail.ndjson', format='newline_delimited', columns={COLS})""",
    f"""CREATE VIEW parquet_back AS
SELECT * FROM read_parquet('{EXPORT}/retail.parquet')""",
    f"""CREATE VIEW nested_flat AS
SELECT invoice_no, stock_code, description, sale.quantity AS quantity, invoice_date,
       sale.unit_price AS unit_price, customer_id, country
FROM read_json('{EXPORT}/retail_nested.ndjson', format='newline_delimited', columns={NESTED_COLS})""",
]

VIEW = {"csv": "csv_back", "ndjson": "json_back", "parquet": "parquet_back"}
FILES = ["retail.parquet", "retail.csv", "retail.ndjson", "retail_nested.ndjson"]


def diff_select(name, view):
    return f"""SELECT '{name}' AS format,
       (SELECT COUNT(*) FROM source) AS expected_rows,
       (SELECT COUNT(*) FROM {view}) AS actual_rows,
       (SELECT COUNT(*) FROM (
          (SELECT * FROM source EXCEPT ALL SELECT * FROM {view})
          UNION ALL
          (SELECT * FROM {view} EXCEPT ALL SELECT * FROM source))) AS difference_rows"""


# Query 1: ตรวจความถูกต้อง (EXCEPT ALL สองทิศทาง)
SQL_Q1 = ("SELECT *, CASE WHEN actual_rows = expected_rows AND difference_rows = 0\n"
          "            THEN 'PASS' ELSE 'FAIL' END AS status\nFROM (\n"
          + "\nUNION ALL\n".join(diff_select(n, v) for n, v in [
              ("csv", "csv_back"), ("ndjson", "json_back"),
              ("parquet", "parquet_back"), ("nested ndjson (flatten)", "nested_flat")])
          + "\n)")


def build_q2(fmt, n):
    return (f"SELECT country, COUNT(*) AS lines,\n"
            f"       ROUND(SUM(quantity * unit_price), 2) AS revenue\n"
            f"FROM {VIEW[fmt]}\nGROUP BY country\nORDER BY revenue DESC\nLIMIT {n}")


def build_q3(fmt):
    v = VIEW[fmt]
    return (f"SELECT COUNT(DISTINCT invoice_no) AS all_invoices,\n"
            f"       COUNT(DISTINCT invoice_no) FILTER (WHERE invoice_no LIKE 'C%') AS cancel_invoices,\n"
            f"       COUNT(*) FILTER (WHERE invoice_no LIKE 'C%') AS cancel_lines,\n"
            f"       ROUND(SUM(quantity * unit_price) FILTER (WHERE invoice_no LIKE 'C%'), 2) AS cancel_value\n"
            f"FROM {v}")


def build_q4(fmt):
    return f"EXPLAIN SELECT SUM(quantity * unit_price) FROM {VIEW[fmt]} WHERE country = 'Germany'"


MUTATIONS = {
    "value": "UPDATE mutated SET unit_price = unit_price + 1.0 WHERE rowid = 0",
    "duplicate": "INSERT INTO mutated SELECT * FROM mutated LIMIT 1",
}


def build_q6(kind):
    return [
        "CREATE TEMP TABLE mutated AS SELECT * FROM parquet_back",
        MUTATIONS[kind],
        """SELECT (SELECT COUNT(*) FROM mutated) AS row_count,
       (SELECT COUNT(*) FROM (
          (SELECT * FROM source EXCEPT ALL SELECT * FROM mutated)
          UNION ALL
          (SELECT * FROM mutated EXCEPT ALL SELECT * FROM source))) AS diff_except_all,
       (SELECT COUNT(*) FROM (
          (SELECT * FROM source EXCEPT SELECT * FROM mutated)
          UNION ALL
          (SELECT * FROM mutated EXCEPT SELECT * FROM source))) AS diff_except_plain""",
    ]


def connect(materialize=()):
    con = duckdb.connect()
    for s in SETUP_SQL:
        con.execute(s)
    # view ที่ถูกอ่านซ้ำหลายรอบใน query เดียว ให้โหลดเข้า memory ครั้งเดียวก่อน (เร็วขึ้นมาก)
    for name in materialize:
        con.execute(f"CREATE TEMP TABLE {name}_m AS SELECT * FROM {name}")
        con.execute(f"DROP VIEW {name}")
        con.execute(f"ALTER TABLE {name}_m RENAME TO {name}")
    return con


def run(con, sql):
    cur = con.execute(sql)
    cols = [d[0] for d in cur.description]
    return cols, cur.fetchall()


def file_sizes():
    rows = []
    base = None
    for f in FILES:
        size = os.path.getsize(f"{EXPORT}/{f}")
        if base is None:
            base = size
        rows.append((f, f"{size:,}", f"{size / base:.1f}x"))
    return ["file", "size_bytes", "vs_parquet"], rows


@app.route("/", methods=["GET", "POST"])
def index():
    result = {}
    error = None
    form = {"fmt2": "parquet", "top_n": 5, "fmt3": "parquet",
            "fmt4": "parquet", "kind": "value"}

    if request.method == "POST":
        which = request.form.get("which")
        for k in ("fmt2", "fmt3", "fmt4", "kind"):
            if request.form.get(k):
                form[k] = request.form.get(k)
        try:
            heavy = {"q1": ["source", "csv_back", "json_back", "parquet_back", "nested_flat"],
                     "q6": ["source"]}
            con = connect(heavy.get(which, []))
            if which == "q1":
                result["q1"] = run(con, SQL_Q1)
            elif which == "q2":
                form["top_n"] = max(1, min(int(request.form.get("top_n", 5)), 20))
                result["q2"] = run(con, build_q2(form["fmt2"], form["top_n"]))
            elif which == "q3":
                result["q3"] = run(con, build_q3(form["fmt3"]))
            elif which == "q4":
                result["q4"] = run(con, build_q4(form["fmt4"]))
            elif which == "q5":
                result["q5"] = file_sizes()
            elif which == "q6":
                stmts = build_q6(form["kind"])
                con.execute(stmts[0])
                con.execute(stmts[1])
                result["q6"] = run(con, stmts[2])
        except (duckdb.Error, ValueError, KeyError, OSError) as exc:
            error = str(exc)

    return render_template(
        "index.html", result=result, error=error, form=form,
        setup_sql=";\n\n".join(SETUP_SQL) + ";",
        sql_q1=SQL_Q1,
        sql_q2=build_q2(form["fmt2"], form["top_n"]),
        sql_q3=build_q3(form["fmt3"]),
        sql_q4=build_q4(form["fmt4"]),
        sql_q6=";\n".join(build_q6(form["kind"])[:2]) + ";\n\n" + build_q6(form["kind"])[2],
    )


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=True)
