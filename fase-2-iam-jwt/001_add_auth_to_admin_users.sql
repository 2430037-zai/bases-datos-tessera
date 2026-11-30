-- =====================================================================
-- Migración de Fase 2: password_hash en admin_users
--
-- Para una base creada con el DDL de Fase 1. La base nueva ya incluye
-- la columna en 000_init_schema.sql.
-- =====================================================================

BEGIN;

ALTER TABLE admin_users
  ADD COLUMN IF NOT EXISTS password_hash varchar(255);

-- IMPORTANTE: antes de aplicar SET NOT NULL, asigna un hash argon2id real
-- a las filas existentes. Ejemplo (genera el hash con el backend):
--
--   UPDATE admin_users
--      SET password_hash = '<hash argon2id generado por el backend>'
--    WHERE password_hash IS NULL;
--
-- Si la tabla está vacía, puedes continuar sin el UPDATE.

ALTER TABLE admin_users
  ALTER COLUMN password_hash SET NOT NULL;

ALTER TABLE admin_users
  DROP CONSTRAINT IF EXISTS ck_admin_users_password_hash_len;

ALTER TABLE admin_users
  ADD CONSTRAINT ck_admin_users_password_hash_len
  CHECK (char_length(password_hash) >= 20);

-- Unicidad sin distinguir mayúsculas/minúsculas para el login por email.
-- Si la base ya tiene correos duplicados que solo difieren en mayúsculas,
-- este índice fallará: normalízalos antes con
--   UPDATE admin_users SET email = lower(email);
CREATE UNIQUE INDEX IF NOT EXISTS uq_admin_users_email_lower
  ON admin_users (lower(email));

COMMENT ON COLUMN admin_users.password_hash
  IS 'Hash argon2id de la contraseña (IAM). Nunca texto plano.';

COMMIT;
