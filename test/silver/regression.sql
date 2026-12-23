:ON ERROR EXIT
-- Run from the repository root using sqlcmd -b -i test/silver/regression.sql.
-- Fresh, disposable SQL Server instance only. Never run individual batches.
USE master;
GO
SET NOCOUNT ON;
SET IMPLICIT_TRANSACTIONS OFF;
SET XACT_ABORT OFF;
SET ANSI_NULL_DFLT_ON ON;
IF @@TRANCOUNT <> 0 OR DB_ID(N'DWH_Silver_QA_d014646c') IS NOT NULL
    THROW 51000, 'Use a clean connection and a fresh test instance. Database already exists or transaction active.', 1;
GO
CREATE DATABASE [DWH_Silver_QA_d014646c];
GO
USE [DWH_Silver_QA_d014646c];
GO
IF DB_NAME() <> N'DWH_Silver_QA_d014646c'
    THROW 51000, 'Wrong database.', 1;
SELECT @@VERSION AS engine_version, DB_NAME() AS test_database;
GO
CREATE SCHEMA bronze;
GO
CREATE SCHEMA silver;
GO
:r scripts/bronze/DDL
:r scripts/silver/DDL
:r test/silver/fixtures/load.original.sql
GO
-- Negative control. The old procedure should return without throwing despite
-- replacing customer data, losing the old sale and skipping the ERP load.
INSERT silver.crm_cust_info (cst_id) VALUES (99);
INSERT silver.crm_sales_details (sls_ord_num) VALUES ('OLD');
INSERT silver.erp_px_cat_g1v2 (id) VALUES ('OLD');
INSERT bronze.crm_cust_info VALUES
    (1,'C1','Old','Name','S','F','20200101'),
    (1,'C1',' Jan ',' Doe ','M','F','20240201'),
    (NULL,'X','Skip','Me','S','M','20240101');
INSERT bronze.crm_prd_info VALUES
    (10,'AC-BR-P1','Pad',NULL,'R','20230101',NULL),
    (11,'AC-BR-P1','Pad',5,'R','20240301',NULL);
INSERT bronze.crm_sales_details VALUES ('BAD','P1',1,20230229,20240301,20240302,10,2,5);
INSERT bronze.erp_cust_az12 VALUES ('NASC1',DATEADD(day,1,CONVERT(date,GETDATE())),'F');
INSERT bronze.erp_loc_a101 VALUES ('C-1','DE');
INSERT bronze.erp_px_cat_g1v2 VALUES ('AC_BR','Accessories','Pads','Yes');
EXEC silver.load_silver;
IF EXISTS (SELECT 1 FROM silver.crm_sales_details)
   OR NOT EXISTS (SELECT 1 FROM silver.crm_cust_info WHERE cst_id=1)
   OR NOT EXISTS (SELECT 1 FROM silver.erp_px_cat_g1v2 WHERE id='OLD')
    THROW 51001, 'Baseline defect not observed. Investigate the original procedure.', 1;
PRINT 'CONTROL | Original returned with a partial refresh.';
GO
:r scripts/silver/load
GO
-- The revised procedure sees the same malformed row and additional boundaries.
SET DATEFORMAT dmy;
INSERT bronze.crm_sales_details VALUES
    ('OK','P1',1,20240229,20240301,20240302,999,2,5),
    ('MIX','P1',1,20240101,20241301,20240431,10,2,5),
    ('ZERO','P1',1,0,NULL,-1234567,10,2,5),
    ('WIDTH','P1',1,2024011,202401011,2147483647,10,2,5),
    ('BOUNDS','P1',1,10000101,20000229,99991231,10,2,5),
    ('CAL','P1',1,19000229,20240001,20240200,10,2,5);
EXEC silver.load_silver;
IF @@TRANCOUNT <> 0 OR XACT_STATE() <> 0
    THROW 51002, 'R01 leaked a transaction.', 1;
IF (SELECT COUNT(*) FROM silver.crm_cust_info)<>1
   OR NOT EXISTS (SELECT 1 FROM silver.crm_cust_info WHERE cst_id=1 AND cst_firstname='Jan'
        AND cst_lastname='Doe' AND cst_marital_status='Married' AND cst_gndr='Female')
   OR (SELECT COUNT(*) FROM silver.crm_prd_info)<>2
   OR NOT EXISTS (SELECT 1 FROM silver.crm_prd_info WHERE prd_id=10 AND cat_id='AC_BR'
        AND prd_key='P1' AND prd_cost=0 AND prd_line='Road' AND prd_end_dt='20240229')
   OR NOT EXISTS (SELECT 1 FROM silver.crm_prd_info WHERE prd_id=11 AND prd_end_dt IS NULL)
   OR (SELECT COUNT(*) FROM silver.erp_cust_az12)<>1
   OR NOT EXISTS (SELECT 1 FROM silver.erp_cust_az12 WHERE cid='C1' AND gen='Female' AND bdate IS NULL)
   OR (SELECT COUNT(*) FROM silver.erp_loc_a101)<>1
   OR NOT EXISTS (SELECT 1 FROM silver.erp_loc_a101 WHERE cid='C1' AND cntry='Germany')
   OR (SELECT COUNT(*) FROM silver.erp_px_cat_g1v2)<>1
   OR NOT EXISTS (SELECT 1 FROM silver.erp_px_cat_g1v2 WHERE id='AC_BR')
   OR NOT EXISTS (SELECT 1 FROM silver.crm_sales_details WHERE sls_ord_num='OK' AND sls_sales=10)
    THROW 51003, 'R01 transformation or replacement mismatch.', 1;
PRINT 'PASS R01 | Six-table refresh and existing transformations';

DECLARE @dates TABLE (ord nvarchar(50) PRIMARY KEY, ordered date, shipped date, due date);
INSERT @dates VALUES
    ('BAD',NULL,'20240301','20240302'),
    ('OK','20240229','20240301','20240302'),
    ('MIX','20240101',NULL,NULL),
    ('ZERO',NULL,NULL,NULL),
    ('WIDTH',NULL,NULL,NULL),
    ('BOUNDS','10000101','20000229','99991231'),
    ('CAL',NULL,NULL,NULL);
IF (SELECT COUNT(*) FROM silver.crm_sales_details)<>7 OR EXISTS (
    SELECT * FROM @dates EXCEPT
    SELECT sls_ord_num,sls_order_dt,sls_ship_dt,sls_due_dt FROM silver.crm_sales_details)
    THROW 51004, 'R02 date mapping or row preservation mismatch.', 1;
PRINT 'PASS R02 | Seven orders and 21 date fields under DMY';
SET DATEFORMAT mdy;
EXEC silver.load_silver;
IF (SELECT COUNT(*) FROM silver.crm_sales_details)<>7 OR EXISTS (
    SELECT * FROM @dates EXCEPT
    SELECT sls_ord_num,sls_order_dt,sls_ship_dt,sls_due_dt FROM silver.crm_sales_details)
   OR (SELECT COUNT(*) FROM silver.crm_cust_info)<>1
   OR (SELECT COUNT(*) FROM silver.crm_prd_info)<>2
   OR (SELECT COUNT(*) FROM silver.erp_cust_az12)<>1
   OR (SELECT COUNT(*) FROM silver.erp_loc_a101)<>1
   OR (SELECT COUNT(*) FROM silver.erp_px_cat_g1v2)<>1 OR @@TRANCOUNT<>0
    THROW 51005, 'R03 retry produced a different date, count or transaction state.', 1;
PRINT 'PASS R03 | Repeat load under MDY without duplicates';

-- Every saved fixture row is unique. Count plus set difference catches
-- missing rows, substitutions and duplicates, including audit timestamps.
SELECT * INTO #cust FROM silver.crm_cust_info;
SELECT * INTO #prd FROM silver.crm_prd_info;
SELECT * INTO #sales FROM silver.crm_sales_details;
SELECT * INTO #az FROM silver.erp_cust_az12;
SELECT * INTO #loc FROM silver.erp_loc_a101;
SELECT * INTO #cat FROM silver.erp_px_cat_g1v2;
UPDATE bronze.crm_cust_info SET cst_firstname='Changed';
UPDATE bronze.crm_prd_info SET prd_nm='Changed';
UPDATE bronze.crm_sales_details SET sls_quantity=3;
UPDATE bronze.erp_cust_az12 SET gen='M';
UPDATE bronze.erp_loc_a101 SET cntry='US';
UPDATE bronze.erp_px_cat_g1v2 SET id='REJECT';
ALTER TABLE silver.erp_px_cat_g1v2 ADD CONSTRAINT CK_QA_LastTable CHECK (id <> 'REJECT');
DECLARE @err int, @msg nvarchar(4000), @proc nvarchar(256);
BEGIN TRY
    EXEC silver.load_silver;
END TRY
BEGIN CATCH
    SELECT @err=ERROR_NUMBER(), @msg=ERROR_MESSAGE(), @proc=ERROR_PROCEDURE();
END CATCH;
IF ISNULL(@err,0)<>547 OR ISNULL(@msg,'') NOT LIKE '%CK_QA_LastTable%'
    OR ISNULL(PARSENAME(@proc,1),'')<>'load_silver'
    THROW 51006, 'R04 expected original constraint error 547 from load_silver.', 1;
IF XACT_STATE()<>0 OR @@TRANCOUNT<>0
    THROW 51007, 'R04 failure leaked a transaction.', 1;
PRINT 'PASS R04 | Original last-table constraint error propagated to caller';
IF (SELECT COUNT(*) FROM silver.crm_cust_info)<>1
    OR EXISTS (SELECT * FROM #cust EXCEPT SELECT * FROM silver.crm_cust_info)
    OR (SELECT COUNT(*) FROM silver.crm_prd_info)<>2
    OR EXISTS (SELECT * FROM #prd EXCEPT SELECT * FROM silver.crm_prd_info)
    OR (SELECT COUNT(*) FROM silver.crm_sales_details)<>7
    OR EXISTS (SELECT * FROM #sales EXCEPT SELECT * FROM silver.crm_sales_details)
    OR (SELECT COUNT(*) FROM silver.erp_cust_az12)<>1
    OR EXISTS (SELECT * FROM #az EXCEPT SELECT * FROM silver.erp_cust_az12)
    OR (SELECT COUNT(*) FROM silver.erp_loc_a101)<>1
    OR EXISTS (SELECT * FROM #loc EXCEPT SELECT * FROM silver.erp_loc_a101)
    OR (SELECT COUNT(*) FROM silver.erp_px_cat_g1v2)<>1
    OR EXISTS (SELECT * FROM #cat EXCEPT SELECT * FROM silver.erp_px_cat_g1v2)
    THROW 51008, 'R05 one or more committed tables changed after failure.', 1;
PRINT 'PASS R05 | All six snapshots restored, including audit columns';
ALTER TABLE silver.erp_px_cat_g1v2 DROP CONSTRAINT CK_QA_LastTable;
UPDATE bronze.erp_px_cat_g1v2 SET id='RETRY';
EXEC silver.load_silver;
-- Sample the session state outside a table-reading statement. SQL Server
-- can open a statement transaction while evaluating an EXISTS predicate.
DECLARE @retry_depth int = @@TRANCOUNT, @retry_state int = XACT_STATE();
SELECT @retry_depth AS retry_trancount, @retry_state AS retry_xact_state;
IF @retry_depth<>0 OR @retry_state<>0
    THROW 51009, 'R06 transaction leaked after retry.', 1;
IF NOT EXISTS (SELECT 1 FROM silver.erp_px_cat_g1v2 WHERE id='RETRY')
    THROW 51013, 'R06 corrected category missing.', 1;
IF NOT EXISTS (SELECT 1 FROM silver.crm_cust_info WHERE cst_id=1 AND cst_firstname='Changed')
    THROW 51014, 'R06 customer not refreshed.', 1;
IF NOT EXISTS (SELECT 1 FROM silver.crm_sales_details WHERE sls_ord_num='OK'
               AND sls_sales=15 AND sls_quantity=3 AND sls_price=5)
    THROW 51015, 'R06 sale not recomputed from quantity 3 and price 5.', 1;
IF (SELECT COUNT(*) FROM silver.crm_prd_info WHERE prd_nm='Changed')<>2
    THROW 51016, 'R06 product updates missing.', 1;
IF NOT EXISTS (SELECT 1 FROM silver.erp_cust_az12 WHERE cid='C1' AND gen='Male')
    THROW 51017, 'R06 ERP customer not refreshed.', 1;
IF NOT EXISTS (SELECT 1 FROM silver.erp_loc_a101 WHERE cid='C1' AND cntry='United States')
    THROW 51018, 'R06 ERP location not refreshed.', 1;
PRINT 'PASS R06 | Corrected input committed on retry';
GO
SET XACT_ABORT ON;
DECLARE @outer int, @why nvarchar(4000);
BEGIN TRANSACTION;
INSERT bronze.erp_loc_a101 VALUES ('CALLER','DE');
BEGIN TRY
    EXEC silver.load_silver;
END TRY
BEGIN CATCH
    SELECT @outer=ERROR_NUMBER(), @why=ERROR_MESSAGE();
END CATCH;
DECLARE @outer_depth int = @@TRANCOUNT, @outer_state int = XACT_STATE();
SELECT @outer AS guard_error, @why AS guard_message,
       @outer_depth AS outer_depth, @outer_state AS outer_state;
IF ISNULL(@outer,0)<>50000 OR ISNULL(@why,'') NOT LIKE '%requires no active transaction%'
    THROW 51010, 'R07 expected the standalone execution guard.', 1;
IF @outer_depth<>1 OR @outer_state<>1
    THROW 51019, 'R07 caller transaction was closed or uncommittable.', 1;
IF NOT EXISTS (SELECT 1 FROM bronze.erp_loc_a101 WHERE cid='CALLER')
    THROW 51020, 'R07 caller work was lost.', 1;
IF EXISTS (SELECT 1 FROM silver.erp_loc_a101 WHERE cid='CALLER')
    THROW 51021, 'R07 loader changed Silver inside a caller transaction.', 1;
IF (@@OPTIONS & 16384)<>16384
    THROW 51022, 'R07 XACT_ABORT was not restored.', 1;
ROLLBACK TRANSACTION;
PRINT 'PASS R07 | Caller transaction rejected and left committable';
SET XACT_ABORT OFF;
SET IMPLICIT_TRANSACTIONS ON;
EXEC silver.load_silver;
-- Capture depth and mode immediately. Turning implicit mode off does not
-- commit an open transaction. Check XACT_STATE separately in explicit mode
-- so the probe cannot start an implicit transaction of its own.
DECLARE @implicit_depth int = @@TRANCOUNT, @implicit_option int = @@OPTIONS & 2;
SET IMPLICIT_TRANSACTIONS OFF;
DECLARE @after_depth int = @@TRANCOUNT, @after_state int = XACT_STATE();
SELECT @implicit_depth AS implicit_depth, @implicit_option AS implicit_option,
       @after_depth AS after_depth, @after_state AS after_state;
IF @implicit_depth<>0 OR @after_depth<>0 OR @after_state<>0
    THROW 51011, 'R08 transaction leaked during implicit mode.', 1;
IF @implicit_option<>2
    THROW 51023, 'R08 implicit mode was not restored.', 1;
PRINT 'PASS R08 | Session mode restored with no open transaction';
GO
-- Run the warehouse diagnostics against the same deliberately dirty dates.
:r test/silver_quality_check
GO
-- A missing marker must never permit the final drop.
IF DB_NAME() <> N'DWH_Silver_QA_d014646c' OR OBJECT_ID('tempdb..#cust') IS NULL
    THROW 51012, 'Missing test session or unexpected database.', 1;
GO
USE master;
GO
DROP DATABASE [DWH_Silver_QA_d014646c];
GO
PRINT 'SQL Server regression completed and disposable database removed.';
