-- 123: permite tipo='merma' en inventario_movimientos
-- Causa del "No pudimos sincronizar con la nube" persistente (varios días)
-- en la cuenta a75203f2-...: el feature "Registrar salida" (merma),
-- desplegado el 22-nov (PR #26), guarda movimientos con tipo:"merma",
-- pero la restricción de la tabla nunca se actualizó para permitirlo.
-- Cada intento de sincronizar (cada 5s) tronaba con el código Postgres
-- 23514 (check_violation), confirmado en los Logs de Supabase:
--   "new row for relation "inventario_movimientos" violates check
--    constraint "inventario_movimientos_tipo_check""
-- Ya aplicado en producción (confirmado por Danna: "success").
--
-- Verificado antes de escribir esto (CLEO.jsx en main, grep de todos los
-- valores de tipo que el código genera para movimientos de inventario):
-- solo existen 'ajuste_cantidad', 'entrega', 'merma'. 'venta_directa' se
-- conserva por compatibilidad con movimientos ya guardados antes de que
-- "Anotar ventas" se renombrara a "Registrar salida" (merma).
--
-- Ampliar un CHECK (nunca lo deja más restrictivo) no puede romper
-- ninguna fila que ya exista — es seguro de aplicar sin más verificación.

alter table public.inventario_movimientos
  drop constraint inventario_movimientos_tipo_check;

alter table public.inventario_movimientos
  add constraint inventario_movimientos_tipo_check
  check (tipo = ANY (ARRAY['ajuste_cantidad'::text, 'entrega'::text, 'venta_directa'::text, 'merma'::text]));
