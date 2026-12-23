"""Offline regression checks. Python 3.10+, SQLite 3.25+. No SQL Server execution."""
import argparse
import csv
import hashlib
import json
import platform
import re
import sqlite3
import unittest
from collections import Counter
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIX = ROOT / 'test/silver/fixtures'
OLD = (FIX / 'load.original.sql').read_text()
NEW = (ROOT / 'scripts/silver/load').read_text()
NATIVE = (ROOT / 'test/silver/regression.sql').read_text()
MANIFEST = json.loads((FIX / 'source.json').read_text())
TABLES = ('crm_cust_info', 'crm_prd_info', 'crm_sales_details',
          'erp_cust_az12', 'erp_loc_a101', 'erp_px_cat_g1v2')
COLS = ('sls_order_dt', 'sls_ship_dt', 'sls_due_dt')


def blob(data):
    return hashlib.sha1(b'blob %d\0' % len(data) + data).hexdigest()


def clean(s):
    return re.sub(r'/\*.*?\*/|--[^\n]*', '', s, flags=re.S)


def statements(s):
    return re.findall(r'INSERT INTO silver\.(\w+)\s*\((.*?)\)\s*SELECT\s+(.*?);', clean(s), re.S)


def ddl(layer):
    return re.findall(r'CREATE TABLE \w+\.(\w+)\s*\((.*?)\);',
                      (ROOT / 'scripts' / layer / 'DDL').read_text(), re.S)


def sqlcmd_expand():
    return re.sub(r'(?m)^:r (.+)$', lambda m: (ROOT / m[1]).read_text(), NATIVE)


class SourceChecks(unittest.TestCase):
    def test_pinned_source_blobs(self):
        for path in ('scripts/silver/load','scripts/bronze/DDL','scripts/silver/DDL'):
            pinned = FIX / 'load.original.sql' if path.endswith('/load') else ROOT / path
            self.assertEqual(blob(pinned.read_bytes()), MANIFEST['blobs'][path])

    def test_six_insert_lists_match_silver_ddl(self):
        schema = dict(ddl('silver'))
        self.assertEqual([t for t, _, _ in statements(NEW)], list(TABLES))
        for t, columns, select in statements(NEW):
            self.assertEqual([x.strip() for x in columns.split(',')],
                             [x.split()[0] for x in schema[t].split(',')][:-1])
            self.assertIn('FROM bronze.'+t, select)

    def test_transaction_encloses_all_six_pairs(self):
        pattern = r'BEGIN TRY|BEGIN TRANSACTION|TRUNCATE TABLE silver\.\w+|INSERT INTO silver\.\w+|COMMIT TRANSACTION|END TRY'
        expected = ['BEGIN TRY','BEGIN TRANSACTION']
        for table in TABLES:
            expected += ['TRUNCATE TABLE silver.'+table, 'INSERT INTO silver.'+table]
        expected += ['COMMIT TRANSACTION','END TRY']
        self.assertEqual(re.findall(pattern, clean(NEW)), expected)
        self.assertNotEqual(re.findall(pattern, clean(OLD)), expected)
        self.assertLess(NEW.index('COMMIT TRANSACTION'),NEW.index('Loading Silver Layer is Completed'))

    def test_ownership_and_error_handling(self):
        self.assertRegex(clean(NEW),r'(?s)IF @@TRANCOUNT <> 0.*?RAISERROR.*?RETURN 1;.*?SET IMPLICIT_TRANSACTIONS OFF;\s+SET XACT_ABORT ON;.*?BEGIN TRY')
        self.assertRegex(clean(NEW),r'BEGIN CATCH\s+IF XACT_STATE\(\) <> 0\s+ROLLBACK TRANSACTION;\s+IF @restore_implicit = 1 SET IMPLICIT_TRANSACTIONS ON;\s+THROW;\s+END CATCH')
        self.assertEqual(clean(NEW).count('IF @restore_implicit = 1 SET IMPLICIT_TRANSACTIONS ON;'), 2)
        self.assertNotIn('THROW;', clean(OLD))

    def test_strict_date_guards_and_style(self):
        sales = statements(NEW)[2][2]
        for col in COLS:
            self.assertIn(f'CASE WHEN {col} BETWEEN 10000101 AND 99991231 THEN TRY_CONVERT(date, CONVERT(varchar(11), {col}), 112) END AS {col}', ' '.join(sales.split()))
        self.assertEqual(sales.count('TRY_CONVERT('), 3)
        self.assertNotIn('ELSE CAST(CAST(', sales)

    def test_sqlcmd_includes_and_fail_fast_order(self):
        s = sqlcmd_expand()
        self.assertTrue(s.startswith(':ON ERROR EXIT'))
        self.assertNotIn(':r ', s)
        self.assertLess(s.index('IF @@TRANCOUNT'),s.index('CREATE DATABASE'))
        self.assertLess(s.index('USE [DWH_Silver_QA_'),s.index('CREATE TABLE'))
        self.assertEqual(s.count('CREATE TABLE '),12)
        batches = re.split(r'(?m)^GO[ \t]*$',s)
        self.assertEqual([x.strip() for x in batches if 'CREATE OR ALTER PROCEDURE' in x],
                         [OLD.strip(),NEW.strip()])
        self.assertEqual(re.findall(r"PRINT 'PASS R(\d+)",s),[f'{i:02d}' for i in range(1,9)])
        self.assertLess(s.index('PASS R08'),s.index('DROP DATABASE'))


def iso(value, strict=False):
    # Calendar oracle for SQLite's UDFs. SQL Server conversion is tested separately.
    if value is None:
        return None
    try:
        s = str(value)
        if not re.fullmatch('[0-9]{8}', s):
            raise ValueError(s)
        return date(int(s[:4]),int(s[4:6]),int(s[6:])).isoformat()
    except ValueError:
        if strict:
            raise
        return None


def translate(query):
    # Narrow adapter for the two pinned SELECT variants, not a T-SQL parser.
    query = re.sub(r'CAST\(CAST\((\w+) AS VARCHAR\) AS DATE\)',r'strict112(\1)',query)
    query = re.sub(r'TRY_CONVERT\(date, CONVERT\(varchar\(11\), (\w+)\), 112\)',r'try112(\1)',query)
    query = query.replace('ISNULL(', 'IFNULL(').replace('GETDATE()', "date('now')")
    query = query.replace('SUBSTRING(', 'substr(').replace('LEN(', 'length(')
    query = query.replace('CAST(prd_start_dt AS DATE)', 'date(prd_start_dt)')
    lead = 'LEAD(prd_start_dt) OVER (PARTITION BY prd_key ORDER BY prd_start_dt)'
    for expr in [r'CAST\(\s*('+re.escape(lead)+r')\s*- 1\s*AS DATE\s*\)',
                 r'DATEADD\(day, -1, CAST\(\s*('+re.escape(lead)+r')\s*AS date\s*\)\)']:
        query = re.sub(expr, r"date(\1, '-1 day')", query)
    return query


def connect():
    db = sqlite3.connect(':memory:',isolation_level=None)
    db.create_function('try112',1,iso)
    db.create_function('strict112',1,lambda x: iso(x,True))
    for layer in ('bronze','silver'):
        db.execute(f"ATTACH ':memory:' AS {layer}")
        for table,definition in ddl(layer):
            definition = definition.replace('DATETIME2 DEFAULT GETDATE()', 'TEXT DEFAULT CURRENT_TIMESTAMP')
            db.execute(f'CREATE TABLE {layer}.{table} ({definition})')
    return db


def refresh(db, script=NEW):
    # Python models the transaction boundary. DELETE stands in for TRUNCATE.
    # Never use this function to infer SQL Server rollback or error numbers.
    tx = 'BEGIN TRANSACTION;' in clean(script)
    if tx:
        db.execute('BEGIN')
    try:
        for t, columns, projection in statements(script):
            db.execute('DELETE FROM silver.'+t)
            db.execute(f'INSERT INTO silver.{t} ({columns}) SELECT '+translate(projection))
        if tx:
            db.execute('COMMIT')
    except sqlite3.Error:
        if db.in_transaction:
            db.execute('ROLLBACK')
        raise


def snapshot(db, audit=True):
    return {t:Counter(row if audit else row[:-1] for row in db.execute('SELECT * FROM silver.'+t))
            for t in TABLES}


class SQLiteModel(unittest.TestCase):
    def setUp(self):
        self.db = connect()
        self.addCleanup(self.db.close)
        # Use the native test's INSERTs verbatim (including all seven orders).
        for stmt in re.findall(r'INSERT (?:bronze|silver)\.[^;]+;',NATIVE.split('SET DATEFORMAT mdy;')[0]):
            stmt = stmt.replace('DATEADD(day,1,CONVERT(date,GETDATE()))', "strftime('%Y%m%d','now','+1 day')")
            self.db.execute(stmt.replace('INSERT ', 'INSERT INTO ',1))
        for table,cols in [('crm_cust_info',['cst_create_date']),('crm_prd_info',['prd_start_dt']),
                           ('erp_cust_az12',['bdate'])]:
            for col in cols:
                self.db.execute(f'UPDATE bronze.{table} SET {col}=try112({col})')

    def test_original_invalid_date_exposes_partial_refresh_model(self):
        with self.assertRaises(sqlite3.OperationalError) as err:
            refresh(self.db,OLD)
        self.assertIn('user-defined function',str(err.exception))
        self.assertEqual(self.db.execute('SELECT cst_id FROM silver.crm_cust_info').fetchall(),[(1,)])
        self.assertEqual(self.db.execute('SELECT * FROM silver.crm_sales_details').fetchall(),[])
        self.assertEqual(self.db.execute('SELECT id FROM silver.erp_px_cat_g1v2').fetchall(),[('OLD',)])

    def test_dates_preserved_or_null_in_the_correct_column(self):
        refresh(self.db)
        rows=self.db.execute('SELECT sls_ord_num,sls_order_dt,sls_ship_dt,sls_due_dt FROM silver.crm_sales_details').fetchall()
        self.assertCountEqual(rows, [('BAD',None,'2024-03-01','2024-03-02'),
            ('OK','2024-02-29','2024-03-01','2024-03-02'),('MIX','2024-01-01',None,None),
            ('BOUNDS','1000-01-01','2000-02-29','9999-12-31'),
            ('ZERO',None,None,None),('WIDTH',None,None,None),('CAL',None,None,None)])

    def test_success_and_repeatability(self):
        refresh(self.db)
        first=snapshot(self.db,False)
        self.assertEqual([sum(x.values()) for x in first.values()],[1,2,7,1,1,1])
        self.assertIn((1,'C1','Jan','Doe','Married','Female','2024-02-01'),first[TABLES[0]])
        self.assertIn((10,'AC_BR','P1','Pad',0,'Road','2023-01-01','2024-02-29'),first[TABLES[1]])
        self.assertIn(('C1',None,'Female'),first[TABLES[3]])
        self.assertIn(('C1','Germany'),first[TABLES[4]])
        refresh(self.db)
        self.assertEqual(first,snapshot(self.db,False))
        self.assertFalse(self.db.in_transaction)

    def test_failure_at_each_insert_and_retry(self):
        db=self.db
        refresh(db)
        before=snapshot(db)
        for stmt in re.findall(r'UPDATE bronze\.[^;]+;',NATIVE.split('ALTER TABLE')[0]):
            db.execute(stmt)
        for t in TABLES:
            with self.subTest(target=t):
                db.execute(f"""CREATE TRIGGER silver.inject BEFORE INSERT ON {t}
                               BEGIN SELECT RAISE(ABORT,'injected failure'); END""")
                with self.assertRaisesRegex(sqlite3.IntegrityError,'injected failure'):
                    refresh(db)
                self.assertFalse(db.in_transaction)
                self.assertEqual(before,snapshot(db))
                db.execute('DROP TRIGGER silver.inject')
        refresh(db)
        self.assertEqual(db.execute('SELECT id FROM silver.erp_px_cat_g1v2').fetchone(),('REJECT',))
        self.assertEqual(db.execute("SELECT sls_sales FROM silver.crm_sales_details WHERE sls_ord_num='OK'").fetchone(),(15,))


def dataset_check(repo):
    db=connect()
    try:
        for table,filename in zip(TABLES,['crm/cust_info.csv','crm/prd_info.csv','crm/sales_details.csv',
                                          'erp/CUST_AZ12.csv','erp/LOC_A101.csv','erp/PX_CAT_G1V2.csv']):
            key='datasets/'+filename
            p=repo/key
            if blob(p.read_bytes())!=MANIFEST['blobs'][key]:
                raise ValueError(f'Git blob mismatch for {p}. Supply the pinned raw file with original line endings.')
            with p.open(encoding='utf-8-sig',newline='') as f:
                reader=csv.reader(f)
                header=next(reader)
                cols=[r[1].lower() for r in db.execute(f'PRAGMA bronze.table_info({table})')]
                if [c.lower() for c in header]!=cols:
                    raise ValueError((header,cols))
                db.executemany(f"INSERT INTO bronze.{table} VALUES ({','.join('?'*len(cols))})",
                               ([field or None for field in row] for row in reader))
        print('All six CSV Git blob IDs match',MANIFEST['commit'])
        for col in COLS:
            invalid=Counter(x for x, in db.execute(f'SELECT {col} FROM bronze.crm_sales_details')
                            if iso(x) is None)
            print(f'{col}: {sum(invalid.values())} missing or invalid, {dict(invalid)}')
        refresh(db,OLD)
        old=snapshot(db,False)
        refresh(db)
        new=snapshot(db,False)
        for t in TABLES:
            n=db.execute('SELECT COUNT(*) FROM bronze.'+t).fetchone()[0]
            print(f'{t:20} Bronze {n:5} | Silver {sum(new[t].values()):5} | added {sum((new[t]-old[t]).values())} | removed {sum((old[t]-new[t]).values())}')
        if old!=new:
            raise AssertionError('Business data changed in SQLite comparison')
        print('PASS | SQLite old/new multiset comparison, all business columns, audit timestamps excluded.')
    finally:
        db.close()


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--repo',type=Path,help='Optional repository root containing the six original CSV files')
    args=parser.parse_args()
    print('Python',platform.python_version(),'| SQLite',sqlite3.sqlite_version,'| SQL Server NOT run',flush=True)
    print('Candidate SHA-256',hashlib.sha256((ROOT/'scripts/silver/load').read_bytes()).hexdigest(),flush=True)
    result=unittest.main(argv=['check_local'],verbosity=2,exit=False).result
    if not result.wasSuccessful():
        raise SystemExit(1)
    if args.repo:
        dataset_check(args.repo)
