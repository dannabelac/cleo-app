-- SOLO LECTURA. Si el flush de verdad dejó de funcionar en un punto, TODAS
-- las tablas de esta cuenta deberían tener su fila más reciente en el
-- mismo instante (o antes) — ninguna más nueva que 2026-11-27 02:34:57.
select 'clientes' as tabla, max(created_at) as mas_reciente from public.clientes c join public.negocios n on n.id=c.negocio_id where n.user_id='a75203f2-6ec6-45c2-8a18-951ab26a13d5'
union all
select 'cotizaciones', max(created_at) from public.cotizaciones c join public.negocios n on n.id=c.negocio_id where n.user_id='a75203f2-6ec6-45c2-8a18-951ab26a13d5'
union all
select 'oportunidades', max(fecha::timestamptz) from public.oportunidades o join public.negocios n on n.id=o.negocio_id where n.user_id='a75203f2-6ec6-45c2-8a18-951ab26a13d5'
union all
select 'pedidos', max(created_at) from public.pedidos p join public.negocios n on n.id=p.negocio_id where n.user_id='a75203f2-6ec6-45c2-8a18-951ab26a13d5'
union all
select 'eventos_inventario', max(created_at) from public.eventos_inventario e join public.negocios n on n.id=e.negocio_id where n.user_id='a75203f2-6ec6-45c2-8a18-951ab26a13d5'
union all
select 'catalogo_items', max(created_at) from public.catalogo_items ci join public.negocios n on n.id=ci.negocio_id where n.user_id='a75203f2-6ec6-45c2-8a18-951ab26a13d5'
union all
select 'recordatorios', max(fecha::timestamptz) from public.recordatorios r join public.negocios n on n.id=r.negocio_id where n.user_id='a75203f2-6ec6-45c2-8a18-951ab26a13d5'
order by 2 desc nulls last;
