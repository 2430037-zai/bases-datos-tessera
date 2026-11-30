-- =====================================================================
-- IAM JWT Service - Datos de prueba (SOLO DESARROLLO)
--
-- Crea un tenant demo y un usuario owner para poder probar el login.
--   Email:    owner@empresa.com
--   Password: password123
--
-- NO ejecutar en producción.
-- =====================================================================

BEGIN;

INSERT INTO tenants (id, name, slug, status)
VALUES (
  '3f2b1c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d',
  'Tenant Demo',
  'tenant-demo',
  'active'
)
ON CONFLICT (id) DO NOTHING;

INSERT INTO admin_users (tenant_id, email, full_name, role, password_hash)
VALUES (
  '3f2b1c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d',
  'owner@empresa.com',
  'Owner Demo',
  'owner',
  '$argon2id$v=19$m=65536,p=4,t=3$QLbgEaX2/BXeV3MsznYt9A$dOjsNNhx1owJ5D7vxc16HFN6G/EoeSJCO1a4XJuQPFY'
)
ON CONFLICT DO NOTHING;

COMMIT;
