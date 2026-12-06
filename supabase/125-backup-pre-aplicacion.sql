-- ══════════════════════════════════════════════════════════════════════════════
-- 125-backup-pre-aplicacion.sql
--
-- SOLO LECTURA. Correr esto en producción INMEDIATAMENTE ANTES de aplicar
-- 125-fix-tipo-perfil-sin-eleccion.sql, y guardar el resultado -- captura
-- la definición + permisos exactos de cleo_dual_flush tal como estén en
-- ese momento (debe incluir el fix de horarios de 124-fix-hora-pedidos-
-- created-at.sql si esa rama ya se integró), para poder revertir con un
-- CREATE OR REPLACE si hiciera falta (mismo patrón que
-- 140-backup-pre-aplicacion-139.sql en cleo-pruebas).
-- ══════════════════════════════════════════════════════════════════════════════

select pg_get_functiondef(oid) as definicion_actual, proacl as permisos_actuales
from pg_proc
where proname = 'cleo_dual_flush';
