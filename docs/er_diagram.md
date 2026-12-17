# ER diagram

All tables that are linked by keys, with every column, drawn from the DDL in `sql/ddl/`
(also in the appendix of `report.pdf`).

![Full ER diagram](er_diagram.png)

A bar means "one", a circle means "can be zero", and a fork means "many". `PK FK` on one column means that it is
the primary key (or a part of it) and also points to another table.

The same diagram as Mermaid text, with the allowed values of the columns, is below. GitHub shows only a part of a
large Mermaid diagram at a time: open a section and use the arrows to move. Mermaid names cannot contain a dot, so
`raw.position` is written `raw_position`.

## Reference model, schema `ref` (3NF) — `sql/ddl/02_ref.sql`

<details>
<summary>Mermaid diagram</summary>

```mermaid
erDiagram
    company        ||--o{ office    : "has"
    company        ||--o{ bus       : "operates (service company)"
    office         ||--o{ plan      : "files"
    plan_type      ||--o{ plan      : "is the type of"
    transport_type ||--o{ plan      : "is the trip pattern of"
    plan           ||--o{ plan_zone : "visits"
    zone           ||--o{ plan_zone : "plays a role in"
    carrier        ||--o{ bus       : "owns"
    bus            ||--o| bus_plan  : "is assigned by"
    plan           ||--o{ bus_plan  : "uses"

    company {
        smallint company_id PK
        text     company_name UK
    }
    office {
        smallint office_id PK
        smallint company_id FK "UK with office_number"
        text     office_number "digits only"
    }
    carrier {
        smallint carrier_id PK
        text     carrier_code UK
        text     carrier_name UK
    }
    plan_type {
        smallint plan_type_id PK
        text     plan_type_name UK
    }
    transport_type {
        smallint transport_type_id PK
        text     transport_type_name UK
    }
    plan {
        uuid      plan_id PK
        smallint  office_id FK
        smallint  plan_type_id FK
        smallint  transport_type_id FK
        text      phase
        integer   number_of_buses "> 0"
        integer   allocated_haj ">= 0"
        text      pickup_camp
        text      dropoff_camp
        time      start_time
        smallint  start_hijri_day "1-30"
        time      end_time
        smallint  end_hijri_day "1-30"
        geometry  approved_path "LineString 4326"
        geometry  internal_path "LineString 4326"
        timestamp updated_at
    }
    plan_zone {
        uuid    plan_id PK, FK
        text    role PK "get_parking, pickup, entrance, dropoff, set_parking"
        integer zone_id FK
    }
    zone {
        integer  zone_id PK
        text     zone_kind "parking, pickup, entrance, dropoff"
        text     zone_name
        geometry area "Polygon 4326, NULL for pickup"
        geometry key_point "Point 4326, where buses stop"
        geometry key_point_utm "generated, 32637"
        geometry geom_utm "generated, 32637: area + 50 m disc"
    }
    bus {
        bigint   b_id PK
        text     plate UK
        text     category
        smallint seats "1-100"
        smallint carrier_id FK
        smallint company_id FK
    }
    bus_plan {
        bigint   b_id PK, FK
        uuid     plan_id FK "UK with bus_index"
        smallint bus_index
    }
```

</details>

## Pipeline tables — `sql/ddl/01_raw.sql`, `03_silver_dq.sql`, `04_mob.sql`

The raw tables have no foreign keys on purpose: they must accept every record as received.

<details>
<summary>Mermaid diagram</summary>

```mermaid
erDiagram
    raw_position         ||--o| silver_position      : "accepted as"
    raw_position         ||--o| dq_rejected_position : "rejected as"
    silver_run           ||--o{ silver_position      : "contains"
    ref_bus              ||--o{ silver_position      : "reports"
    ref_bus              ||--o{ mob_bus_run          : "drives"
    silver_run           ||--o{ mob_bus_run          : "contains"
    mob_bus_run          ||--o{ mob_zone_visit       : "has"
    ref_zone             ||--o{ mob_zone_visit       : "is visited in"

    raw_position {
        bigserial position_id PK
        bigint    b_id
        bigint    st "server time, epoch ms"
        bigint    dt "device time, epoch ms"
        float     lt
        float     ln
        real      sp
        smallint  ang
        integer   run_no
        jsonb     payload "original record"
        bigint    batch_id
        timestamptz ingested_at
    }
    silver_run {
        integer run_no PK
        bigint  window_start_ms UK
        float   speed_factor
    }
    silver_position {
        bigint      position_id PK, FK
        bigint      b_id FK "UK with run_no, sim_ts"
        integer     run_no FK
        bigint      st "server time, epoch ms"
        bigint      dt "device time, epoch ms"
        timestamptz sim_ts "simulated time"
        float       lt "20.5-22.5"
        float       ln "38.5-41.5"
        real        sp "0-250"
        smallint    ang "0-359"
        geometry    geom "Point 4326"
    }
    dq_rejected_position {
        bigint position_id PK, FK
        text   reason "one of 11 rules"
        text   detail
    }
    mob_bus_run {
        bigint     b_id PK, FK
        integer    run_no PK, FK
        tgeompoint traj "32637, simulated time"
    }
    mob_zone_visit {
        bigint      b_id PK, FK
        integer     run_no PK, FK
        integer     zone_id PK, FK
        integer     visit_no PK
        timestamptz enter_ts
        timestamptz exit_ts
        interval    dwell "generated"
    }
    ref_bus {
        bigint b_id PK
    }
    ref_zone {
        integer zone_id PK
    }
```

</details>

Not drawn, because they have no foreign keys: `raw.load_audit` (one row per micro-batch; `raw.position.batch_id`
holds its `batch_id`), `raw.sim_status` (one row per `/status` poll, the source of `silver.run`), and
`raw.plan_csv`, `raw.bus_csv`, `raw.bus_api` (staging tables of the reference data).
