-- SOLO LECTURA. No modifica nada. Sirve para obtener la definición REAL y
-- vigente de cleo_dual_flush/cleo_dual_read en Cleo Pruebas, porque ese
-- entorno tiene fixes (WhatsApp, cuotas/notificaciones, onboarding) que
-- producción todavía no tiene -- no se puede asumir que la base sea 124+125.
--
-- Uso: node tests/ejecutar-sql.cjs supabase/127-introspeccion-funciones-vigentes-cleo-pruebas.sql
-- Pide la contraseña de Cleo Pruebas de forma interactiva (eco apagado).

select pg_get_functiondef('public.cleo_dual_flush'::regproc) as cleo_dual_flush;
select pg_get_functiondef('public.cleo_dual_read'::regproc) as cleo_dual_read;
