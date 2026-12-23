# Silver refresh regression tests

[Bug report](../../docs/qa/DWH-001.md) · [Procedure](../../scripts/silver/load) · [Captured local results](../../docs/qa/local-run.txt)

Run all commands from the repository root. The tests use synthetic data for calendar failures and a constraint violation on the sixth table. The CSV comparison uses the six repository datasets separately.

## SQL Server integration

Use SQL Server 2017+ on a **disposable test instance** with sqlcmd and permission to create and remove a test database. Never point this suite at a live warehouse. Run the entire file with fail-fast behavior. The included repository DDL has DROP statements.

```sh
sqlcmd -S localhost -E -d master -b -i test/silver/regression.sql
```

The suite refuses a pre-existing database named `DWH_Silver_QA_d014646c`. It creates a fresh database and installs both revisions in sequence. The original fixture must return after a partial refresh and print the conversion error. This is the negative control. The revised procedure must pass R01–R08. A complete run ends with the database cleanup message and exit code 0. On failure inspect the output before discarding the test instance.

## Offline checks

Use Python 3.10+ with SQLite 3.25+. No external packages are required. For the CSV comparison keep the original Git line endings.

```sh
python3 test/silver/check_local.py
python3 test/silver/check_local.py --repo .
```

The script verifies [source identities](fixtures/source.json), checks the procedure structure and adapts the INSERT projections to SQLite. Python manages transactions and date conversion. DELETE represents TRUNCATE. The comparison treats blank fields as NULL and preserves duplicate counts. Only generated audit timestamps are excluded. This model cannot verify SQL Server compilation, transaction behavior or error metadata.

## Operating assumptions

Run the loader only after all Bronze tables are ready and stable. A valid empty source replaces the corresponding target with an empty table. Review the data quality queries after each refresh. Measure lock duration and transaction log usage before deploying at scale.
