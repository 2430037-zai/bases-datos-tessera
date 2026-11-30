-- =====================================================================
-- IAM JWT Service - Esquema relacional (Fase 1 + seguridad Fase 2)
-- PostgreSQL 15+
--
-- Este servicio es dueño únicamente de las tablas de identidad:
--   * tenants
--   * admin_users
--
-- Cambios de Fase 2 incluidos aquí:
--   * admin_users.password_hash (hash argon2id, nunca texto plano)
--   * función auth_find_admin(email) usada por POST /api/auth/login
--   * políticas RLS basadas en app.tenant_id
--
-- El resto de las 23 tablas de la plataforma se definen en el DDL de la
-- Fase 1. Este servicio no las crea ni las modifica.
--
-- Es idempotente para una base nueva: puede ejecutarse varias veces sin
-- romper el esquema. Para una base creada con el DDL de Fase 1, aplicar
-- primero la migración 001_add_auth_to_admin_users.sql.
--
-- Ejecutar como el rol dueño del esquema (en desarrollo: el usuario de
-- DATABASE_URL; en producción: un rol iam_owner sin login).
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 1. Tenants (organizaciones / instituciones)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS tenants (
  id         uuid         NOT NULL DEFAULT gen_random_uuid(),
  name       varchar(120) NOT NULL,
  slug       varchar(60)  NOT NULL,
  status     varchar(15)  NOT NULL DEFAULT 'active',
  created_at timestamptz  NOT NULL DEFAULT now(),

  CONSTRAINT pk_tenants PRIMARY KEY (id),
  CONSTRAINT uq_tenants_slug UNIQUE (slug),
  CONSTRAINT ck_tenants_slug_formato
    CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  CONSTRAINT ck_tenants_status
    CHECK (status IN ('active', 'suspended', 'closed'))
);

COMMENT ON TABLE  tenants      IS 'Organizaciones/instituciones dueñas de los datos (multi-tenant).';
COMMENT ON COLUMN tenants.slug IS 'Identificador corto único para URLs; solo minúsculas, dígitos y guiones.';

-- ---------------------------------------------------------------------
-- 2. Usuarios administrativos (IAM)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS admin_users (
  id            uuid         NOT NULL DEFAULT gen_random_uuid(),
  tenant_id     uuid         NOT NULL,
  email         varchar(120) NOT NULL,
  full_name     varchar(120) NOT NULL,
  role          varchar(15)  NOT NULL DEFAULT 'admin',
  status        varchar(15)  NOT NULL DEFAULT 'active',
  password_hash varchar(255) NOT NULL,
  created_at    timestamptz  NOT NULL DEFAULT now(),

  CONSTRAINT pk_admin_users PRIMARY KEY (id),
  CONSTRAINT uq_admin_users_email UNIQUE (email),
  CONSTRAINT ck_admin_users_email_formato
    CHECK (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  CONSTRAINT ck_admin_users_role
    CHECK (role IN ('owner', 'admin', 'editor')),
  CONSTRAINT ck_admin_users_status
    CHECK (status IN ('active', 'disabled')),
  CONSTRAINT ck_admin_users_password_hash_len
    CHECK (char_length(password_hash) >= 20),
  CONSTRAINT fk_admin_users_tenant FOREIGN KEY (tenant_id)
    REFERENCES tenants (id)
    ON DELETE RESTRICT ON UPDATE CASCADE
);

-- El login se hace solo con email (sin tenant). Además de la restricción
-- oficial uq_admin_users_email, se añade un índice funcional para que dos
-- correos que solo difieran en mayúsculas tampoco puedan coexistir.
CREATE UNIQUE INDEX IF NOT EXISTS uq_admin_users_email_lower
  ON admin_users (lower(email));

CREATE INDEX IF NOT EXISTS idx_admin_users_tenant_id
  ON admin_users (tenant_id);

COMMENT ON TABLE  admin_users               IS 'Usuarios administrativos del IAM, aislados por tenant.';
COMMENT ON COLUMN admin_users.password_hash IS 'Hash argon2id de la contraseña (IAM). Nunca texto plano.';
COMMENT ON COLUMN admin_users.role          IS 'owner | admin | editor.';
COMMENT ON COLUMN admin_users.status        IS 'active | disabled.';

-- ---------------------------------------------------------------------
-- 3. Función de login
--
-- El login ocurre antes de tener un tenant en el JWT, por lo que no hay
-- app.tenant_id disponible. Esta función es SECURITY DEFINER para poder
-- localizar al usuario sin depender del contexto RLS.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION auth_find_admin(p_email text)
RETURNS TABLE (
  id            uuid,
  tenant_id     uuid,
  email         varchar(120),
  role          varchar(15),
  status        varchar(15),
  tenant_status varchar(15),
  password_hash varchar(255)
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  SELECT
    a.id,
    a.tenant_id,
    a.email,
    a.role,
    a.status,
    t.status AS tenant_status,
    a.password_hash
  FROM admin_users a
  JOIN tenants t ON t.id = a.tenant_id
  WHERE lower(a.email) = lower(p_email)
  LIMIT 1;
$$;

COMMENT ON FUNCTION auth_find_admin(text)
  IS 'Busca un admin por email para el login. SECURITY DEFINER para operar sin contexto RLS.';

REVOKE ALL ON FUNCTION auth_find_admin(text) FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 4. Row Level Security
--
-- app.tenant_id se inyecta por transacción desde withTenant():
--   SELECT set_config('app.tenant_id', $1, true);
-- Si no hay contexto, current_setting(..., true) devuelve NULL y la
-- política no deja ver ninguna fila (denegación por defecto).
-- ---------------------------------------------------------------------
ALTER TABLE tenants     ENABLE ROW LEVEL SECURITY;
ALTER TABLE admin_users ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS tenants_tenant_isolation ON tenants;
CREATE POLICY tenants_tenant_isolation ON tenants
  FOR ALL
  USING (
    id = nullif(current_setting('app.tenant_id', true), '')::uuid
  )
  WITH CHECK (
    id = nullif(current_setting('app.tenant_id', true), '')::uuid
  );

DROP POLICY IF EXISTS admin_users_tenant_isolation ON admin_users;
CREATE POLICY admin_users_tenant_isolation ON admin_users
  FOR ALL
  USING (
    tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid
  )
  WITH CHECK (
    tenant_id = nullif(current_setting('app.tenant_id', true), '')::uuid
  );

COMMIT;

-- =====================================================================
-- NOTA DE SEGURIDAD (importante para el informe)
--
-- En PostgreSQL, el dueño de una tabla y los superusuarios NO están
-- sujetos a RLS salvo que se use FORCE ROW LEVEL SECURITY. En el
-- docker-compose actual la aplicación se conecta como `user`, que es
-- dueño de las tablas (y superusuario), por lo que RLS no filtra nada.
--
-- Para que RLS se aplique de verdad en producción:
--   1. Crear un rol sin privilegios para la aplicación, por ejemplo:
--
--      CREATE ROLE iam_app LOGIN PASSWORD 'cambiar-en-produccion';
--      GRANT CONNECT ON DATABASE iam_db TO iam_app;
--      GRANT USAGE ON SCHEMA public TO iam_app;
--      GRANT SELECT, INSERT, UPDATE, DELETE ON tenants, admin_users TO iam_app;
--      REVOKE ALL ON FUNCTION auth_find_admin(text) FROM PUBLIC;
--      GRANT EXECUTE ON FUNCTION auth_find_admin(text) TO iam_app;
--
--   2. Cambiar DATABASE_URL para que use iam_app (no `user`).
--
-- Con ese modelo:
--   * iam_app es un rol no-dueño -> RLS sí se aplica.
--   * auth_find_admin es SECURITY DEFINER y su dueño es el rol dueño de
--     las tablas -> puede leer durante el login sin contexto de tenant.
-- =====================================================================
