# ER diagram

All tables that are linked by keys, with every column, drawn from the DDL in `sql/ddl/`
(also in the appendix of `report.pdf`).

![Full ER diagram](er_diagram.png)

A bar means "one", a circle means "can be zero", and a fork means "many". `PK FK` on one column means that it is
the primary key (or a part of it) and also points to another table.

The two parts are shown in more detail below, with the name of each relation and the allowed values of the columns.

## Reference model, schema `ref` (3NF) — `sql/ddl/02_ref.sql`

![Reference model with the allowed values of each column](er_reference.png)

## Pipeline tables — `sql/ddl/01_raw.sql`, `03_silver_dq.sql`, `04_mob.sql`

The raw tables have no foreign keys on purpose: they must accept every record as received.

![Pipeline tables with the allowed values of each column](er_pipeline.png)

Not drawn, because they have no foreign keys: `raw.load_audit` (one row per micro-batch; `raw.position.batch_id`
holds its `batch_id`), `raw.sim_status` (one row per `/status` poll, the source of `silver.run`), and
`raw.plan_csv`, `raw.bus_csv`, `raw.bus_api` (staging tables of the reference data).
