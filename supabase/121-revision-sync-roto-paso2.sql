-- SOLO LECTURA. Revisión de la cuenta a75203f2-... mientras se revisan
-- los Logs de Supabase en paralelo.

-- 1) Negocio y schema_ver actuales
select id as negocio_id, schema_ver, updated_at
from public.negocios
where user_id = 'a75203f2-6ec6-45c2-8a18-951ab26a13d5';

-- 2) user_data: ¿existe? ¿updated_at razonable?
select updated_at, now() - updated_at as hace_cuanto
from public.user_data
where user_id = 'a75203f2-6ec6-45c2-8a18-951ab26a13d5';

-- 3) Pedidos recientes con descuento no nulo — revisar si algún valor
-- de descuento/tipo_descuento se ve raro (coma en vez de punto, texto, etc.)
select p.cleo_id, p.descuento, p.tipo_descuento, p.monto_total, p.fecha, p.created_at
from public.pedidos p
join public.negocios n on n.id = p.negocio_id
where n.user_id = 'a75203f2-6ec6-45c2-8a18-951ab26a13d5'
order by p.created_at desc
limit 15;
