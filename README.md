# bases-datos-tessera

Repositorio de consulta con los **DDL separados** de las dos bases relacionales del proyecto integrador Tessera.
Cada carpeta es una base de datos distinta: no se deben mezclar sus scripts.

## Estructura

```text
bases-datos-tessera/
├── fase-1-tessera/
│   └── Tessera.sql                 # 23 tablas + vistas + auth_find_admin (Fase 1)
└── fase-2-iam-jwt/
    ├── 000_init_schema.sql         # Esquema completo del servicio IAM (tenants + admin_users + RLS)
    ├── 001_add_auth_to_admin_users.sql  # Migración para bases creadas con el DDL de Fase 1
    └── 003_seed_dev.sql            # Datos de prueba (solo desarrollo)
```

## Base 1 — `fase-1-tessera` (Fase 1)

- Gestor: PostgreSQL 15+ (Neon, DBaaS serverless).
- Base sugerida: `microcredenciales_equipo`.
- Contenido: 23 tablas de la plataforma PaaS de microcredenciales verificables
  (tenants, admin_users, learners, emisores, llaves, medios, cursos, exámenes,
  cmi5, credenciales Open Badges, bitácora, etc.).
- Vistas derivadas: `v_attempt_item_results`, `v_assessment_attempt_results`.
- Incluye `auth_find_admin` como función `SECURITY DEFINER` para el login.
- `xapi_statements` (LRS) **no** está aquí: vive en MongoDB (Fase 2).

Ejecución:

```bash
createdb microcredenciales_equipo
psql -d microcredenciales_equipo -f fase-1-tessera/Tessera.sql
```

## Base 2 — `fase-2-iam-jwt` (Fase 2)

- Gestor: PostgreSQL 15+ (docker-compose del repo `iam-jwt-service`).
- Base sugerida: `iam_db`.
- Contenido: esquema de identidad y acceso del servicio IAM JWT:
  `tenants`, `admin_users`, `password_hash` argon2id, `auth_find_admin`,
  Row Level Security por `app.tenant_id`.
- El código del servicio está en <https://github.com/2430037-zai/iam-jwt-service>.

Ejecución (base nueva):

```bash
psql -d iam_db -f fase-2-iam-jwt/000_init_schema.sql
psql -d iam_db -f fase-2-iam-jwt/003_seed_dev.sql   # opcional, solo dev
```

Si la base ya venía del DDL de Fase 1, aplicar en su lugar:

```bash
psql -d iam_db -f fase-2-iam-jwt/001_add_auth_to_admin_users.sql
```

> Nota: en PostgreSQL el dueño de la tabla y los superusuarios no están sujetos a RLS.
> Para que las políticas se apliquen, la aplicación debe conectarse con un rol no dueño
> (por ejemplo `iam_app`). Ver la nota de seguridad al final de `000_init_schema.sql`.

## Relación entre ambas

Ambas bases comparten el concepto `tenant` y la tabla `admin_users`, pero son
**independientes y desplegables por separado**. La Fase 1 provee el modelo de
negocio de la plataforma; la Fase 2 provee autenticación/autorización (JWT EdDSA,
RBAC, argon2id y RLS) para el servicio `iam-jwt-service`.
