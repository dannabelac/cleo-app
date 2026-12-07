-- 126: IVA opcional en pedidos, cotizaciones y oportunidades (modo dual)
--
-- Renumerado de 125 a 126: ese número ya lo tomaron
-- 125-backup-pre-aplicacion.sql y 125-fix-tipo-perfil-sin-eleccion.sql
-- (esta última, de otra rama ya fusionada a main, también toca
-- cleo_dual_flush — su cambio queda INCORPORADO aquí, ver abajo).
--
-- Preparado como parte de la mejora integrada "Agregar unidades" +
-- "Explora tus ventas" + "Agregar IVA (16%)" (rama
-- feat/inventario-ventas-iva, integrando feat/inventario-agregar-unidades
-- + feat/iva-productos-servicios sobre main actualizado). NO APLICADO EN
-- PRODUCCIÓN TODAVÍA. Pensado para aplicarse primero en CLEO Pruebas
-- (ver instrucciones de aplicación al final de este archivo).
--
-- Qué agrega:
--   - pedidos:      subtotal numeric, aplica_iva boolean, tasa_iva numeric,
--                    monto_iva numeric (pedidos no tenía columna subtotal
--                    propia hasta ahora).
--   - cotizaciones:  aplica_iva boolean, tasa_iva numeric, monto_iva numeric
--                    (subtotal ya existía).
--   - clientes:      aplica_iva_interes boolean, tasa_iva_interes numeric,
--                    monto_iva_interes numeric — mismo patrón que
--                    precio_interes/cantidad_interes, para que la elección
--                    de IVA del modal "¿Qué le interesa?" de Oportunidades
--                    sobreviva una recarga y se traslade correctamente al
--                    convertir a cotización/pedido.
--   - ventas:       descuento numeric, tipo_descuento text, subtotal numeric,
--                    aplica_iva boolean, tasa_iva numeric, monto_iva numeric.
--                    ventas (el equivalente de pedidos para Servicios) no
--                    tenía NINGUNO de los dos conectado en modo dual — ya
--                    se calculaban y guardaban en el objeto JS de la venta
--                    (guardarVentaDirecta), pero nunca se persistían en las
--                    tablas relacionales, así que se perdían al recargar
--                    desde la nube en otro dispositivo. Encontrado durante
--                    la validación de esta misma mejora y corregido aquí
--                    (no quedó como pendiente aparte).
--
-- Se guarda la TASA (no solo un booleano) en las 3 tablas, por operación.
--
-- CREATE OR REPLACE de cleo_dual_flush/cleo_dual_read: mismo patrón exacto
-- ya usado para descuento/tipo_descuento (119) y promo_venta (59) — cada
-- campo nuevo se agrega al INSERT/ON CONFLICT y al SELECT, column por
-- columna.
--
-- Base usada (confirmado, no asumido): se partió de
-- supabase/119-add-descuento-pedidos.sql (cleo_dual_read, sin cambios de
-- lectura desde entonces) y supabase/124-fix-hora-pedidos-created-at.sql
-- (cleo_dual_flush, incluye el fix de hora de pedidos ya aplicado en
-- producción) — y se INCORPORÓ encima, verificado línea por línea vía
-- diff, el cambio de supabase/125-fix-tipo-perfil-sin-eleccion.sql (ya en
-- main, PROPUESTA AÚN NO APLICADA en producción): el guard
-- "if p_tipo_perfil is null or p_tipo_perfil = '' then return
-- jsonb_build_object('estado','sin_perfil'); end if;" y el cambio de
-- `coalesce(nullif(p_tipo_perfil,''), 'servicios')` a `p_tipo_perfil` en
-- el INSERT de negocios. El diff final contra esa base solo contiene las
-- columnas de IVA — confirmado, no asumido.
--
-- Verificado antes de escribir esto:
--   - Ambas funciones completas (con las 3 fuentes combinadas: hora de
--     pedidos + tipo_perfil + IVA) compilan sin errores contra un
--     Postgres real desechable (embedded-postgres).
--   - El patrón de cast boolean/nullif numérico ya tiene precedente EXACTO
--     en esta misma función (anticipoConservado, descuento).
--   - La fórmula de negocio (subtotal→descuento→IVA→total, sin duplicar al
--     convertir, redondeo a centavos, pagos parciales) se verificó aparte
--     con una simulación aislada (16 casos, todos PASS).
--   - Round-trip real (no solo compilación) de escritura→lectura de IVA en
--     oportunidades/cotizaciones/pedidos, incluida la corrección de
--     tipo_perfil (negocio ya existente, p_tipo_perfil no vacío) — ver
--     reporte de esta tarea para los casos exactos probados.
--
-- CUÁNDO APLICAR: Danna debe confirmar explícitamente. Pensado primero
-- para CLEO Pruebas (para poder probar el formulario con datos reales
-- sincronizados), nunca en producción sin instrucción aparte.

-- ── 1. NUEVAS COLUMNAS ───────────────────────────────────────────────────
alter table public.pedidos add column if not exists subtotal numeric;
alter table public.pedidos add column if not exists aplica_iva boolean;
alter table public.pedidos add column if not exists tasa_iva numeric;
alter table public.pedidos add column if not exists monto_iva numeric;

alter table public.cotizaciones add column if not exists aplica_iva boolean;
alter table public.cotizaciones add column if not exists tasa_iva numeric;
alter table public.cotizaciones add column if not exists monto_iva numeric;

alter table public.clientes add column if not exists aplica_iva_interes boolean;
alter table public.clientes add column if not exists tasa_iva_interes numeric;
alter table public.clientes add column if not exists monto_iva_interes numeric;

alter table public.ventas add column if not exists descuento numeric;
alter table public.ventas add column if not exists tipo_descuento text;
alter table public.ventas add column if not exists subtotal numeric;
alter table public.ventas add column if not exists aplica_iva boolean;
alter table public.ventas add column if not exists tasa_iva numeric;
alter table public.ventas add column if not exists monto_iva numeric;

-- ── 2. cleo_dual_flush ───────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.cleo_dual_flush(p_data jsonb, p_tipo_perfil text, p_ultimo_updated_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid     uuid := auth.uid();
  v_neg_id  uuid;
  v_sv      text;
  v_ud_updated_at  timestamptz;
  v_ud_exists      boolean := false;
  v_new_updated_at timestamptz;

  v_del_clientes       text[] := '{}';
  v_del_oportunidades  text[] := '{}';
  v_del_cotizaciones   text[] := '{}';
  v_del_ventas         text[] := '{}';
  v_del_pedidos        text[] := '{}';
  v_del_recordatorios  text[] := '{}';
  v_del_adjuntos       text[] := '{}';
  v_del_eventos        text[] := '{}';   -- CAMBIO 40

  v_it      jsonb;
  v_sub     jsonb;
  v_uuid    uuid;
  v_uuid2   uuid;
  v_ci_id   uuid;
  v_ev_id   uuid;                        -- CAMBIO 40

  v_hist_conflictos jsonb := '[]'::jsonb;
  v_hist_existente  record;
  v_n int;

  -- CAMBIO 29a: mapa cotizacionId (cleo_id) → oportunidad cleo_id
  v_cot_to_op jsonb := '{}'::jsonb;
begin

  -- ── 0. AUTH ───────────────────────────────────────────────────────────────
  if v_uid is null then
    return jsonb_build_object('estado','error','codigo','no_autenticado');
  end if;

  -- ── 1. NEGOCIO + SCHEMA_VER ───────────────────────────────────────────────
  select n.id, n.schema_ver into v_neg_id, v_sv
    from public.negocios n
   where n.user_id = v_uid;

  if v_neg_id is null then
    if p_tipo_perfil is null or p_tipo_perfil = '' then
      -- Sin eleccion explicita todavia (primer sync automatico al montar
      -- la sesion, antes del onboarding) -- nunca se adivina el perfil.
      return jsonb_build_object('estado','sin_perfil');
    end if;
    -- Nuevo usuario: auto-crear negocio con schema_ver='dual'.
    -- Seguro porque cleo_dual_flush corre SECURITY DEFINER → current_user=postgres
    -- → el trigger cleo_guard_negocios_reserved (que bloquea 'authenticated')
    -- no aplica aquí.
    insert into public.negocios (user_id, tipo_perfil, schema_ver)
    values (v_uid, p_tipo_perfil, 'dual')
    returning id into v_neg_id;
    v_sv := 'dual';
  end if;

  if v_sv <> 'dual' then
    return jsonb_build_object(
      'estado','error',
      'codigo', case when v_sv = 'blob' then 'schema_no_dual' else 'schema_ya_relacional' end,
      'schema_ver', v_sv
    );
  end if;

  -- ── 2. FORMATO ────────────────────────────────────────────────────────────
  if p_data -> 'cleo_oportunidades' is null then
    return jsonb_build_object(
      'estado','error','codigo','formato_antiguo',
      'mensaje','Falta cleo_oportunidades. Actualiza la aplicación antes de guardar en modo dual.'
    );
  end if;
  if p_data -> 'cleo_tombstones' is null then
    return jsonb_build_object(
      'estado','error','codigo','formato_antiguo',
      'mensaje','Falta cleo_tombstones. Actualiza la aplicación antes de guardar en modo dual.'
    );
  end if;

  -- ── 3. BLOQUEO OPTIMISTA ──────────────────────────────────────────────────
  select ud.updated_at, true
    into v_ud_updated_at, v_ud_exists
    from public.user_data ud
   where ud.user_id = v_uid
     for update;

  if not found then
    if p_ultimo_updated_at is not null then
      return jsonb_build_object('estado','conflicto');
    end if;
    v_ud_exists := false;
  else
    if p_ultimo_updated_at is null then
      return jsonb_build_object('estado','conflicto');
    end if;
    if v_ud_updated_at is distinct from p_ultimo_updated_at then
      return jsonb_build_object('estado','conflicto');
    end if;
  end if;

  -- ── 4. RECOPILAR TOMBSTONES ───────────────────────────────────────────────
  select
    coalesce(array_agg(t ->> 'cleoId')      filter (where t ->> 'tipo' = 'cliente'),      '{}'),
    coalesce(array_agg(t ->> 'cleoId')      filter (where t ->> 'tipo' = 'oportunidad'),  '{}'),
    coalesce(array_agg(t ->> 'cleoId')      filter (where t ->> 'tipo' = 'cotizacion'),   '{}'),
    coalesce(array_agg(t ->> 'cleoId')      filter (where t ->> 'tipo' = 'venta'),        '{}'),
    coalesce(array_agg(t ->> 'cleoId')      filter (where t ->> 'tipo' = 'pedido'),       '{}'),
    coalesce(array_agg(t ->> 'cleoId')      filter (where t ->> 'tipo' = 'recordatorio'),'{}'),
    coalesce(array_agg(t ->> 'storagePath') filter (where t ->> 'tipo' = 'adjunto'),      '{}'),
    coalesce(array_agg(t ->> 'cleoId')      filter (where t ->> 'tipo' = 'evento'),       '{}')  -- CAMBIO 40
  into
    v_del_clientes, v_del_oportunidades, v_del_cotizaciones,
    v_del_ventas, v_del_pedidos, v_del_recordatorios, v_del_adjuntos,
    v_del_eventos
  from jsonb_array_elements(coalesce(p_data -> 'cleo_tombstones', '[]')) t;

  -- ── 5. PROCESAR BORRADOS ──────────────────────────────────────────────────
  perform set_config('cleo.procesando_tombstones', 'true', true);

  if array_length(v_del_adjuntos, 1) > 0 then
    delete from public.archivo_adjuntos
     where negocio_id   = v_neg_id
       and storage_path = any(v_del_adjuntos);
  end if;

  if array_length(v_del_recordatorios, 1) > 0 then
    delete from public.recordatorios
     where negocio_id = v_neg_id
       and cleo_id    = any(v_del_recordatorios);
  end if;

  if array_length(v_del_oportunidades, 1) > 0 then
    delete from public.oportunidades
     where negocio_id = v_neg_id
       and cleo_id    = any(v_del_oportunidades);
  end if;

  -- CAMBIO 57: se quitó el "update ... set oportunidad_id = null" que iba
  -- aquí antes del delete — innecesario (borrar la fila no requiere limpiar
  -- su propia FK de salida primero) y causaba que el trigger de guarda
  -- bloqueara TODO el flush cuando la oportunidad vinculada seguía activa.
  if array_length(v_del_cotizaciones, 1) > 0 then
    delete from public.cotizaciones
     where negocio_id = v_neg_id
       and cleo_id    = any(v_del_cotizaciones);
  end if;

  if array_length(v_del_ventas, 1) > 0 then
    delete from public.ventas
     where negocio_id = v_neg_id
       and cleo_id    = any(v_del_ventas);
  end if;

  if array_length(v_del_pedidos, 1) > 0 then
    delete from public.pedidos
     where negocio_id = v_neg_id
       and cleo_id    = any(v_del_pedidos);
  end if;

  if array_length(v_del_clientes, 1) > 0 then
    delete from public.clientes
     where negocio_id = v_neg_id
       and cleo_id    = any(v_del_clientes);
  end if;

  -- CAMBIO 40: borrar eventos eliminados (cascada a productos y gastos)
  if array_length(v_del_eventos, 1) > 0 then
    delete from public.eventos_inventario
     where negocio_id = v_neg_id
       and cleo_id    = any(v_del_eventos);
  end if;

  -- ── 5b. FIX 50: BORRAR ITEMS DE CATÁLOGO ELIMINADOS ──────────────────────
  -- El catálogo usa REPLACE (no tombstones): si un item ya no aparece en el
  -- arreglo entrante, se borra de la tabla. ON DELETE CASCADE elimina también
  -- sus inventario_movimientos.
  -- La guarda `is not null` evita borrar todo si la clave está ausente del payload.
  if (p_data -> 'cleo_servicios') is not null then
    delete from public.catalogo_items
     where negocio_id = v_neg_id
       and modo       = 'servicios'
       and cleo_id not in (
         select value ->> 'id'
           from jsonb_array_elements(p_data -> 'cleo_servicios')
          where (value ->> 'id') is not null
       );
  end if;

  if (p_data -> 'cleo_productos_cat') is not null then
    delete from public.catalogo_items
     where negocio_id = v_neg_id
       and modo       = 'productos'
       and cleo_id not in (
         select value ->> 'id'
           from jsonb_array_elements(p_data -> 'cleo_productos_cat')
          where (value ->> 'id') is not null
       );
  end if;

  -- ── 6. UPSERT CATÁLOGO SERVICIOS ─────────────────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_servicios', '[]'))
  loop
    insert into public.catalogo_items
      (negocio_id, cleo_id, modo, nombre, precio, descripcion, condiciones)
    values (
      v_neg_id, v_it ->> 'id', 'servicios',
      coalesce(v_it ->> 'nombre',''), coalesce((v_it ->> 'precio')::numeric,0),
      v_it ->> 'descripcion', v_it ->> 'condiciones'
    )
    on conflict (negocio_id, modo, cleo_id) do update set
      nombre      = excluded.nombre,
      precio      = excluded.precio,
      descripcion = excluded.descripcion,
      condiciones = excluded.condiciones;
  end loop;

  -- ── CAMBIO 21: UPSERT CATÁLOGO PRODUCTOS con inventario ──────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_productos_cat', '[]'))
  loop
    insert into public.catalogo_items
      (negocio_id, cleo_id, modo, nombre, precio, descripcion, condiciones,
       inventario_activo, stock, stock_minimo, costo_config)
    values (
      v_neg_id, v_it ->> 'id', 'productos',
      coalesce(v_it ->> 'nombre',''), coalesce((v_it ->> 'precio')::numeric,0),
      v_it ->> 'descripcion', v_it ->> 'condiciones',
      coalesce((v_it ->> 'inventarioActivo')::boolean, false),
      case when (v_it ->> 'inventarioActivo')::boolean
           then nullif(v_it ->> 'stock', '')::int
           else null end,
      nullif(v_it ->> 'stockMinimo', '')::int,
      v_it -> 'costoConfig'
    )
    on conflict (negocio_id, modo, cleo_id) do update set
      nombre            = excluded.nombre,
      precio            = excluded.precio,
      descripcion       = excluded.descripcion,
      condiciones       = excluded.condiciones,
      inventario_activo = excluded.inventario_activo,
      stock             = excluded.stock,
      stock_minimo      = excluded.stock_minimo,
      costo_config      = excluded.costo_config;
  end loop;

  -- ── CAMBIO 21b: INSERT inventario_movimientos (append-only) ──────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_productos_cat', '[]'))
  loop
    select ci.id into v_ci_id
      from public.catalogo_items ci
     where ci.negocio_id = v_neg_id
       and ci.modo       = 'productos'
       and ci.cleo_id    = (v_it ->> 'id');

    if v_ci_id is null then continue; end if;

    for v_sub in
      select value from jsonb_array_elements(coalesce(v_it -> 'movimientos', '[]'))
    loop
      if (v_sub ->> 'id') is null then continue; end if;

      insert into public.inventario_movimientos (
        negocio_id, catalogo_item_id, cleo_id,
        fecha, tipo, nota, cant_antes, cant_despues
      )
      values (
        v_neg_id, v_ci_id, v_sub ->> 'id',
        nullif(v_sub ->> 'fecha', '')::date,
        v_sub ->> 'tipo',
        v_sub ->> 'nota',
        nullif(v_sub ->> 'cantAntes', '')::int,
        nullif(v_sub ->> 'cantDespues', '')::int
      )
      on conflict (negocio_id, cleo_id)
        where cleo_id is not null
      do nothing;
    end loop;
  end loop;

  -- ── 6c. UPSERT EVENTOS INVENTARIO + PRODUCTOS + GASTOS ──────────── CAMBIO 40
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_eventos_inventario', '[]'))
  loop
    if (v_it ->> 'id') = any(v_del_eventos) then continue; end if;

    insert into public.eventos_inventario (
      negocio_id, cleo_id, nombre, fecha, fecha_fin,
      estado, fecha_cierre, pedidos_ids, movimientos
    )
    values (
      v_neg_id,
      v_it ->> 'id',
      coalesce(v_it ->> 'nombre', ''),
      nullif(v_it ->> 'fecha', '')::date,
      nullif(v_it ->> 'fechaFin', '')::date,
      coalesce(v_it ->> 'estado', 'abierto'),
      nullif(v_it ->> 'fechaCierre', '')::date,
      coalesce(v_it -> 'pedidosIds', '[]'),
      coalesce(v_it -> 'movimientos', '[]')
    )
    on conflict (negocio_id, cleo_id) do update set
      nombre       = excluded.nombre,
      fecha        = excluded.fecha,
      fecha_fin    = excluded.fecha_fin,
      estado       = excluded.estado,
      fecha_cierre = excluded.fecha_cierre,
      pedidos_ids  = excluded.pedidos_ids,
      movimientos  = excluded.movimientos
    returning id into v_ev_id;

    delete from public.eventos_productos
     where negocio_id = v_neg_id and evento_id = v_ev_id;

    for v_sub in
      select value from jsonb_array_elements(coalesce(v_it -> 'productos', '[]'))
    loop
      if (v_sub ->> 'catalogoId') is null then continue; end if;
      insert into public.eventos_productos (
        negocio_id, evento_id, catalogo_id,
        nombre, precio, cantidad, cantidad_vendida, reserva
      )
      values (
        v_neg_id, v_ev_id,
        v_sub ->> 'catalogoId',
        coalesce(v_sub ->> 'nombre', ''),
        coalesce((v_sub ->> 'precio')::numeric, 0),
        coalesce((v_sub ->> 'cantidadLlevada')::int, (v_sub ->> 'cantidad')::int, 0),
        coalesce((v_sub ->> 'cantidadVendida')::int, 0),
        nullif(v_sub ->> 'reserva', '')::int
      );
    end loop;

    -- CAMBIO 54: borrar gastos eliminados antes de reinsertar, mismo patrón
    -- que eventos_productos arriba. Sin esto, un gasto borrado localmente
    -- nunca se borraba de la tabla y reaparecía en el siguiente cleo_dual_read.
    delete from public.eventos_gastos
     where negocio_id = v_neg_id and evento_id = v_ev_id;

    for v_sub in
      select value from jsonb_array_elements(coalesce(v_it -> 'gastos', '[]'))
    loop
      if (v_sub ->> 'id') is null then continue; end if;
      insert into public.eventos_gastos (
        negocio_id, evento_id, cleo_id,
        concepto, monto, fecha, fecha_registro
      )
      values (
        v_neg_id, v_ev_id,
        v_sub ->> 'id',
        coalesce(v_sub ->> 'concepto', ''),
        coalesce((v_sub ->> 'monto')::numeric, 0),
        nullif(v_sub ->> 'fecha', '')::date,
        nullif(v_sub ->> 'fechaRegistro', '')::timestamptz
      )
      on conflict (negocio_id, cleo_id) do update set
        evento_id      = excluded.evento_id,
        concepto       = excluded.concepto,
        monto          = excluded.monto,
        fecha          = excluded.fecha,
        fecha_registro = excluded.fecha_registro;
    end loop;
  end loop;

  -- ── FIN CAMBIO 40 ─────────────────────────────────────────────────────────

  -- ── 7. UPSERT CLIENTES ────────────────────────────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_clientes', '[]'))
  loop
    if (v_it ->> 'id') = any(v_del_clientes) then continue; end if;

    insert into public.clientes (
      negocio_id, cleo_id,
      nombre, empresa, telefono, email, instagram, messenger, canal,
      origen, etapa, fecha_etapa, estado_prospecto,
      motivo_perdida, razon_cierre, ultimo_contacto,
      notas, etiqueta, nota_recontacto,
      fecha_pedido, producto_interes, precio_interes, cantidad_interes, servicio_interes, items_interes,
      aplica_iva_interes, tasa_iva_interes, monto_iva_interes,
      mensaje_seguimiento, seguimiento_custom,
      seguimiento_fecha, mensaje_seguimiento_postventa,
      created_at
    )
    values (
      v_neg_id, v_it ->> 'id',
      coalesce(v_it ->> 'nombre',''), v_it ->> 'negocio',
      v_it ->> 'contacto', v_it ->> 'email',
      v_it ->> 'instagram', v_it ->> 'messenger',
      v_it ->> 'canalPrincipal',
      v_it ->> 'origen', v_it ->> 'etapa',
      nullif(v_it ->> 'fechaEtapa','')::date,
      v_it ->> 'estadoProspecto',
      v_it ->> 'motivoPerdida',
      case when v_it -> 'razonCierre' is not null and v_it -> 'razonCierre' <> 'null'::jsonb
           then array(select jsonb_array_elements_text(v_it -> 'razonCierre'))
           else null end,
      nullif(v_it ->> 'ultimoContacto','')::date,
      v_it ->> 'notas', v_it ->> 'etiqueta',
      v_it ->> 'notaRecontacto',
      nullif(v_it ->> 'fechaPedido','')::date,
      nullif(v_it ->> 'productoInteres',''),
      nullif(v_it ->> 'precioInteres',''),
      nullif(v_it ->> 'cantidadInteres',''),
      v_it ->> 'servicioInteres', v_it -> 'items',
      coalesce((v_it ->> 'aplicaIvaInteres')::boolean,false),
      nullif(v_it ->> 'tasaIvaInteres','')::numeric,
      nullif(v_it ->> 'montoIvaInteres','')::numeric,
      v_it ->> 'mensajeSeguimiento',
      coalesce((v_it ->> 'seguimientoCustom')::boolean, false),
      nullif(v_it ->> 'seguimientoFecha','')::date,
      v_it ->> 'mensajeSeguimientoPostVenta',
      coalesce(nullif(v_it ->> 'fecha','')::timestamptz, now())
    )
    on conflict (negocio_id, cleo_id) do update set
      nombre                        = excluded.nombre,
      empresa                       = excluded.empresa,
      telefono                      = excluded.telefono,
      email                         = excluded.email,
      instagram                     = excluded.instagram,
      messenger                     = excluded.messenger,
      canal                         = excluded.canal,
      origen                        = excluded.origen,
      etapa                         = excluded.etapa,
      fecha_etapa                   = excluded.fecha_etapa,
      estado_prospecto              = excluded.estado_prospecto,
      motivo_perdida                = excluded.motivo_perdida,
      razon_cierre                  = excluded.razon_cierre,
      ultimo_contacto               = excluded.ultimo_contacto,
      notas                         = excluded.notas,
      etiqueta                      = excluded.etiqueta,
      nota_recontacto               = excluded.nota_recontacto,
      fecha_pedido                  = excluded.fecha_pedido,
      producto_interes              = excluded.producto_interes,
      precio_interes                = excluded.precio_interes,
      cantidad_interes              = excluded.cantidad_interes,
      servicio_interes              = excluded.servicio_interes,
      items_interes                 = excluded.items_interes,
      aplica_iva_interes            = excluded.aplica_iva_interes,
      tasa_iva_interes              = excluded.tasa_iva_interes,
      monto_iva_interes             = excluded.monto_iva_interes,
      mensaje_seguimiento           = excluded.mensaje_seguimiento,
      seguimiento_custom            = excluded.seguimiento_custom,
      seguimiento_fecha             = excluded.seguimiento_fecha,
      mensaje_seguimiento_postventa = excluded.mensaje_seguimiento_postventa;
  end loop;

  -- ── 8. UPSERT OPORTUNIDADES ───────────────────────────────────────────────
  -- CAMBIO 32: cleo_etapa_to_db normaliza title-case UI → snake_case DB
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_oportunidades', '[]'))
  loop
    if (v_it ->> 'id') = any(v_del_oportunidades) then continue; end if;

    select c.id into v_uuid
      from public.clientes c
     where c.negocio_id = v_neg_id
       and c.cleo_id    = (v_it ->> 'clienteId');

    if v_uuid is null then
      raise notice 'OPORTUNIDADES: cliente cleo_id=% no encontrado, saltando op %.',
        v_it ->> 'clienteId', v_it ->> 'id';
      continue;
    end if;

    insert into public.oportunidades (
      negocio_id, cleo_id, cliente_id, modo,
      titulo, estatus, etapa,
      precio_interes, motivo_cierre,
      fecha, fecha_etapa, ultimo_contacto, fecha_cierre,
      origen_migracion
    )
    values (
      v_neg_id, v_it ->> 'id', v_uuid,
      coalesce(v_it ->> 'modo', 'servicios'),
      coalesce(v_it ->> 'titulo',''),
      coalesce(v_it ->> 'estatus','activa'),
      public.cleo_etapa_to_db(v_it ->> 'etapa'),
      nullif(v_it ->> 'precioInteres','')::numeric,
      v_it ->> 'motivoCierre',
      coalesce(nullif(v_it ->> 'fecha','')::date, current_date),
      nullif(v_it ->> 'fechaEtapa','')::date,
      nullif(v_it ->> 'ultimoContacto','')::date,
      nullif(v_it ->> 'fechaCierre','')::date,
      coalesce(v_it ->> 'origenMigracion','nueva')
    )
    on conflict (negocio_id, cleo_id) do update set
      titulo          = excluded.titulo,
      estatus         = excluded.estatus,
      etapa           = excluded.etapa,
      precio_interes  = excluded.precio_interes,
      motivo_cierre   = excluded.motivo_cierre,
      fecha_etapa     = excluded.fecha_etapa,
      ultimo_contacto = excluded.ultimo_contacto,
      fecha_cierre    = excluded.fecha_cierre;
  end loop;

  -- CAMBIO 29b: construir mapa cotizacionId → oportunidad cleo_id
  v_cot_to_op := '{}'::jsonb;
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_oportunidades', '[]'))
  loop
    if (v_it ->> 'cotizacionId') is not null then
      v_cot_to_op := v_cot_to_op || jsonb_build_object(
        v_it ->> 'cotizacionId', v_it ->> 'id'
      );
    end if;
  end loop;

  -- ── 9. UPSERT COTIZACIONES + PAGOS ───────────────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_cots', '[]'))
  loop
    if (v_it ->> 'id') = any(v_del_cotizaciones) then continue; end if;
    if (v_it ->> 'clienteId') = any(v_del_clientes) then continue; end if;

    select c.id into v_uuid
      from public.clientes c
     where c.negocio_id = v_neg_id and c.cleo_id = (v_it ->> 'clienteId');

    v_uuid2 := null;
    declare
      v_es_indep boolean;
      v_op_cleo  text;
    begin
      -- CAMBIO 29c: lookup multi-op primero; fallback heredado para oportunidades migradas
      v_op_cleo := v_cot_to_op ->> (v_it ->> 'id');
      if v_op_cleo is null then
        v_es_indep := (v_it ->> 'vinculadaOportunidadActual') = 'false'
                      or (v_it -> 'vinculadaOportunidadActual') = 'false'::jsonb;
        v_op_cleo  := case when v_es_indep
                        then 'op_cotindep_' || (v_it ->> 'id')
                        else 'op_cli_'      || (v_it ->> 'clienteId')
                      end;
      end if;
      select o.id into v_uuid2
        from public.oportunidades o
       where o.negocio_id = v_neg_id and o.cleo_id = v_op_cleo;
    end;

    begin
      insert into public.cotizaciones (
        negocio_id, cleo_id, cliente_id, oportunidad_id, oportunidad_vinculada,
        items, subtotal, monto, descuento, tipo_descuento,
        aplica_iva, tasa_iva, monto_iva,
        anticipo, fecha_anticipo, vigencia, vigencia_dias, tipo_pago,
        sv_condiciones, sv_condiciones_html, notas, etiqueta,
        estatus, fecha, fecha_envio, fecha_cierre, fecha_hora_cierre,
        fecha_rechazo, fecha_hora_rechazo,
        items_aceptacion, monto_aceptacion,
        postv_pago, postv_seguimiento,
        seguimiento_fecha, motivo_perdida, entregado, fecha_entrega
      )
      values (
        v_neg_id, v_it ->> 'id', v_uuid, v_uuid2, v_uuid2 is not null,
        coalesce(v_it -> 'items','[]'), coalesce((v_it ->> 'subtotal')::numeric,0),
        coalesce((v_it ->> 'monto')::numeric,0),
        coalesce(nullif(v_it ->> 'descuento','')::numeric,0),
        case when v_it ->> 'tipoDescuento' in ('porcentaje','monto')
             then v_it ->> 'tipoDescuento' else null end,
        coalesce((v_it ->> 'aplicaIva')::boolean,false),
        nullif(v_it ->> 'tasaIva','')::numeric,
        nullif(v_it ->> 'montoIva','')::numeric,
        coalesce(nullif(v_it ->> 'anticipo','')::numeric,0),
        nullif(v_it ->> 'fechaAnticipo','')::date,
        nullif(v_it ->> 'vigencia',''),
        nullif(v_it ->> 'vigenciaDias','')::int,
        v_it ->> 'tipoPago',
        nullif(v_it ->> 'svCondiciones',''), nullif(v_it ->> 'svCondicionesHtml',''),
        v_it ->> 'notas', v_it ->> 'etiqueta',
        coalesce(v_it ->> 'estatus','Pendiente'),
        nullif(v_it ->> 'fecha','')::date,
        nullif(v_it ->> 'fechaEnvio','')::date,
        nullif(v_it ->> 'fechaCierre','')::date,
        nullif(v_it ->> 'fechaHoraCierre','')::timestamptz,
        nullif(v_it ->> 'fechaRechazo','')::date,
        nullif(v_it ->> 'fechaHoraRechazo','')::timestamptz,
        v_it -> 'itemsAceptacion', (v_it ->> 'montoAceptacion')::numeric,
        case when (v_it -> 'configPostVenta') ->> 'pago' in ('pendiente','resuelto')
             then (v_it -> 'configPostVenta') ->> 'pago' else null end,
        case when (v_it -> 'configPostVenta') ->> 'seguimiento' = 'pendiente' then 'pendiente'
             when (v_it -> 'configPostVenta') ->> 'seguimiento' in ('ok','resuelto') then 'ok'
             else null end,
        nullif(v_it ->> 'seguimientoFecha','')::date,
        v_it ->> 'motivoPerdida',
        coalesce((v_it ->> 'entregado')::boolean, false),
        nullif(v_it ->> 'fechaEntrega','')::date
      )
      on conflict (negocio_id, cleo_id) do update set
        cliente_id          = excluded.cliente_id,
        items               = excluded.items,
        subtotal            = excluded.subtotal,
        monto               = excluded.monto,
        descuento           = excluded.descuento,
        tipo_descuento      = excluded.tipo_descuento,
        aplica_iva          = excluded.aplica_iva,
        tasa_iva            = excluded.tasa_iva,
        monto_iva           = excluded.monto_iva,
        anticipo            = excluded.anticipo,
        fecha_anticipo      = excluded.fecha_anticipo,
        vigencia            = excluded.vigencia,
        vigencia_dias       = excluded.vigencia_dias,
        tipo_pago           = excluded.tipo_pago,
        sv_condiciones      = excluded.sv_condiciones,
        sv_condiciones_html = excluded.sv_condiciones_html,
        notas               = excluded.notas,
        etiqueta            = excluded.etiqueta,
        estatus             = excluded.estatus,
        fecha               = excluded.fecha,
        fecha_envio         = excluded.fecha_envio,
        fecha_cierre        = excluded.fecha_cierre,
        fecha_hora_cierre   = excluded.fecha_hora_cierre,
        fecha_rechazo       = excluded.fecha_rechazo,
        fecha_hora_rechazo  = excluded.fecha_hora_rechazo,
        postv_pago          = excluded.postv_pago,
        postv_seguimiento   = excluded.postv_seguimiento,
        seguimiento_fecha   = excluded.seguimiento_fecha,
        motivo_perdida      = excluded.motivo_perdida,
        entregado           = excluded.entregado,
        fecha_entrega       = excluded.fecha_entrega;

    exception when unique_violation then
      raise notice 'COTIZACION %: oportunidad % ya vinculada, guardada sin oportunidad_id.',
        v_it ->> 'id', v_uuid2;
      insert into public.cotizaciones (
        negocio_id, cleo_id, cliente_id, oportunidad_id, oportunidad_vinculada,
        items, subtotal, monto, descuento, tipo_descuento,
        aplica_iva, tasa_iva, monto_iva,
        anticipo, fecha_anticipo, vigencia, vigencia_dias, tipo_pago,
        sv_condiciones, sv_condiciones_html, notas, etiqueta,
        estatus, fecha, fecha_envio, fecha_cierre, fecha_hora_cierre,
        fecha_rechazo, fecha_hora_rechazo,
        items_aceptacion, monto_aceptacion,
        postv_pago, postv_seguimiento,
        seguimiento_fecha, motivo_perdida, entregado, fecha_entrega
      )
      values (
        v_neg_id, v_it ->> 'id', v_uuid, null, false,
        coalesce(v_it -> 'items','[]'), coalesce((v_it ->> 'subtotal')::numeric,0),
        coalesce((v_it ->> 'monto')::numeric,0),
        coalesce(nullif(v_it ->> 'descuento','')::numeric,0),
        case when v_it ->> 'tipoDescuento' in ('porcentaje','monto')
             then v_it ->> 'tipoDescuento' else null end,
        coalesce((v_it ->> 'aplicaIva')::boolean,false),
        nullif(v_it ->> 'tasaIva','')::numeric,
        nullif(v_it ->> 'montoIva','')::numeric,
        coalesce(nullif(v_it ->> 'anticipo','')::numeric,0),
        nullif(v_it ->> 'fechaAnticipo','')::date,
        nullif(v_it ->> 'vigencia',''),
        nullif(v_it ->> 'vigenciaDias','')::int,
        v_it ->> 'tipoPago',
        nullif(v_it ->> 'svCondiciones',''), nullif(v_it ->> 'svCondicionesHtml',''),
        v_it ->> 'notas', v_it ->> 'etiqueta',
        coalesce(v_it ->> 'estatus','Pendiente'),
        nullif(v_it ->> 'fecha','')::date,
        nullif(v_it ->> 'fechaEnvio','')::date,
        nullif(v_it ->> 'fechaCierre','')::date,
        nullif(v_it ->> 'fechaHoraCierre','')::timestamptz,
        nullif(v_it ->> 'fechaRechazo','')::date,
        nullif(v_it ->> 'fechaHoraRechazo','')::timestamptz,
        v_it -> 'itemsAceptacion', (v_it ->> 'montoAceptacion')::numeric,
        case when (v_it -> 'configPostVenta') ->> 'pago' in ('pendiente','resuelto')
             then (v_it -> 'configPostVenta') ->> 'pago' else null end,
        case when (v_it -> 'configPostVenta') ->> 'seguimiento' = 'pendiente' then 'pendiente'
             when (v_it -> 'configPostVenta') ->> 'seguimiento' in ('ok','resuelto') then 'ok'
             else null end,
        nullif(v_it ->> 'seguimientoFecha','')::date,
        v_it ->> 'motivoPerdida',
        coalesce((v_it ->> 'entregado')::boolean, false),
        nullif(v_it ->> 'fechaEntrega','')::date
      )
      on conflict (negocio_id, cleo_id) do nothing;
    end;

    select ct.id into v_uuid
      from public.cotizaciones ct
     where ct.negocio_id = v_neg_id and ct.cleo_id = (v_it ->> 'id');

    if v_uuid is not null then
      for v_sub in select value from jsonb_array_elements(coalesce(v_it -> 'pagos','[]'))
      loop
        if (v_sub ->> 'id') is null then continue; end if;
        insert into public.pagos (negocio_id, cleo_id, cotizacion_id, monto, fecha, concepto, metodo_pago)
        values (
          v_neg_id, v_sub ->> 'id', v_uuid,
          coalesce((v_sub ->> 'monto')::numeric,0),
          nullif(v_sub ->> 'fecha','')::date,
          v_sub ->> 'concepto',
          nullif(v_sub ->> 'metodoPago','')
        )
        on conflict (negocio_id, cleo_id) do update set
          monto       = excluded.monto,
          fecha       = excluded.fecha,
          concepto    = excluded.concepto,
          metodo_pago = excluded.metodo_pago;
      end loop;
    end if;
  end loop;

  -- ── 10. UPSERT VENTAS + PAGOS ─────────────────────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_ventas', '[]'))
  loop
    if (v_it ->> 'id') = any(v_del_ventas) then continue; end if;

    select c.id into v_uuid
      from public.clientes c
     where c.negocio_id = v_neg_id and c.cleo_id = (v_it ->> 'clienteId');

    insert into public.ventas (
      negocio_id, cleo_id, cliente_id,
      concepto, items, monto, tipo, notas, etiqueta, fecha, fecha_hora,
      tipo_pago, entregado, fecha_entrega,
      postv_pago, postv_seguimiento,
      descuento, tipo_descuento,
      subtotal, aplica_iva, tasa_iva, monto_iva
    )
    values (
      v_neg_id, v_it ->> 'id', v_uuid,
      v_it ->> 'concepto', coalesce(v_it -> 'items','[]'),
      coalesce((v_it ->> 'monto')::numeric,0),
      case when v_it ->> 'tipo' = 'especifico' then 'normal' else 'rapida' end,
      v_it ->> 'notas', v_it ->> 'etiqueta',
      nullif(v_it ->> 'fecha','')::date,
      -- CAMBIO 56: fecha_hora nunca se guardaba (columna existía, sin usar) , se
      -- fija solo al insertar (no en el "do update set", es inmutable como
      -- created_at) para preservar la hora real de creación.
      nullif(v_it ->> 'fechaHoraCreacion','')::timestamptz,
      v_it ->> 'tipoPago',
      coalesce((v_it ->> 'entregado')::boolean, false),
      nullif(v_it ->> 'fechaEntrega','')::date,
      case when (v_it -> 'configPostVenta') ->> 'pago' in ('pendiente','resuelto')
           then (v_it -> 'configPostVenta') ->> 'pago' else null end,
      case when (v_it -> 'configPostVenta') ->> 'seguimiento' = 'pendiente' then 'pendiente'
           when (v_it -> 'configPostVenta') ->> 'seguimiento' in ('ok','resuelto') then 'ok'
           else null end,
      -- NUEVO (IVA + descuento): ventas (Servicios) no tenía descuento
      -- conectado en modo dual -- se agrega aquí con el mismo criterio que
      -- pedidos (119/126): nullif para no guardar cadena vacía,
      -- tipo_descuento restringido a los 2 valores válidos. El cliente ya
      -- calcula/guarda estos campos en el objeto JS de la venta (ver
      -- guardarVentaDirecta); solo faltaba persistirlos en modo dual.
      nullif(v_it ->> 'descuento','')::numeric,
      case when v_it ->> 'tipoDescuento' in ('porcentaje','monto')
           then v_it ->> 'tipoDescuento' else null end,
      nullif(v_it ->> 'subtotal','')::numeric,
      coalesce((v_it ->> 'aplicaIva')::boolean,false),
      nullif(v_it ->> 'tasaIva','')::numeric,
      nullif(v_it ->> 'montoIva','')::numeric
    )
    on conflict (negocio_id, cleo_id) do update set
      cliente_id        = excluded.cliente_id,
      concepto          = excluded.concepto,
      items             = excluded.items,
      monto             = excluded.monto,
      tipo              = excluded.tipo,
      notas             = excluded.notas,
      etiqueta          = excluded.etiqueta,
      fecha             = excluded.fecha,
      tipo_pago         = excluded.tipo_pago,
      entregado         = excluded.entregado,
      fecha_entrega     = excluded.fecha_entrega,
      postv_pago        = excluded.postv_pago,
      postv_seguimiento = excluded.postv_seguimiento,
      descuento         = excluded.descuento,
      tipo_descuento    = excluded.tipo_descuento,
      subtotal          = excluded.subtotal,
      aplica_iva        = excluded.aplica_iva,
      tasa_iva          = excluded.tasa_iva,
      monto_iva         = excluded.monto_iva;

    select vt.id into v_uuid
      from public.ventas vt
     where vt.negocio_id = v_neg_id and vt.cleo_id = (v_it ->> 'id');

    if v_uuid is not null then
      for v_sub in select value from jsonb_array_elements(coalesce(v_it -> 'pagos','[]'))
      loop
        if (v_sub ->> 'id') is null then continue; end if;
        insert into public.pagos (negocio_id, cleo_id, venta_id, monto, fecha, concepto, metodo_pago)
        values (
          v_neg_id, v_sub ->> 'id', v_uuid,
          coalesce((v_sub ->> 'monto')::numeric,0),
          nullif(v_sub ->> 'fecha','')::date,
          v_sub ->> 'concepto',
          nullif(v_sub ->> 'metodoPago','')
        )
        on conflict (negocio_id, cleo_id) do update set
          monto       = excluded.monto,
          fecha       = excluded.fecha,
          concepto    = excluded.concepto,
          metodo_pago = excluded.metodo_pago;
      end loop;
    end if;
  end loop;

  -- ── 11. UPSERT PEDIDOS + PAGOS ────────────────────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_pedidos', '[]'))
  loop
    if (v_it ->> 'id') = any(v_del_pedidos) then continue; end if;
    if (v_it ->> 'clienteId') = any(v_del_clientes) then continue; end if;

    declare
      v_cli_id  uuid;
      v_cot_id  uuid;
      v_op_id   uuid;
    begin
      select c.id into v_cli_id from public.clientes c
       where c.negocio_id = v_neg_id and c.cleo_id = (v_it ->> 'clienteId');
      select ct.id into v_cot_id from public.cotizaciones ct
       where ct.negocio_id = v_neg_id and ct.cleo_id = (v_it ->> 'cotizacionId');
      select o.id into v_op_id from public.oportunidades o
       where o.negocio_id = v_neg_id and o.cleo_id = 'op_cli_' || (v_it ->> 'clienteId');

      insert into public.pedidos (
        negocio_id, cleo_id, cliente_id, cotizacion_id, oportunidad_id,
        origen_venta, items, productos, cantidad, monto_total,
        notas, etiqueta, estado_pedido, fecha, fecha_entrega, fecha_cancelacion,
        anticipo_conservado, motivo_cancelacion, motivo_cancelacion_lado,
        items_confirmacion, monto_confirmacion,
        postv_pago, postv_seguimiento,
        evento_id, promo_venta,
        descuento, tipo_descuento,
        subtotal, aplica_iva, tasa_iva, monto_iva,
        created_at
      )
      values (
        v_neg_id, v_it ->> 'id', v_cli_id, v_cot_id, v_op_id,
        coalesce(v_it ->> 'origenVenta','registro_manual'),
        coalesce(v_it -> 'items','[]'), v_it ->> 'productos',
        coalesce((v_it ->> 'cantidad')::int,0),
        coalesce((v_it ->> 'total')::numeric,0),
        v_it ->> 'notas', v_it ->> 'etiqueta',
        coalesce(v_it ->> 'estadoPedido','preparando'),
        nullif(v_it ->> 'fecha','')::date,
        nullif(v_it ->> 'fechaEntrega','')::date,
        nullif(v_it ->> 'fechaCancelacion','')::date,
        (v_it ->> 'anticipoConservado')::boolean,
        v_it ->> 'motivoCancelacion',
        case when v_it ->> 'motivoCancelacionLado' in ('cliente','negocio')
             then v_it ->> 'motivoCancelacionLado' else null end,
        v_it -> 'itemsConfirmacion',
        (v_it ->> 'montoConfirmacion')::numeric,
        case when (v_it -> 'configPostVenta') ->> 'pago' in ('pendiente','resuelto')
             then (v_it -> 'configPostVenta') ->> 'pago' else null end,
        case when (v_it -> 'configPostVenta') ->> 'seguimiento' = 'pendiente' then 'pendiente'
             when (v_it -> 'configPostVenta') ->> 'seguimiento' in ('ok','resuelto') then 'ok'
             else null end,
        nullif(v_it ->> 'eventoId',''),
        nullif(v_it ->> 'promoVenta',''),
        -- NUEVO 119: mismo criterio que promo_venta — nullif para no guardar
        -- cadena vacía, tipo_descuento restringido a los 2 valores válidos.
        nullif(v_it ->> 'descuento','')::numeric,
        case when v_it ->> 'tipoDescuento' in ('porcentaje','monto')
             then v_it ->> 'tipoDescuento' else null end,
        -- NUEVO (IVA): subtotal se guarda tal cual (base antes de IVA, YA
        -- con descuento/promo aplicados por el cliente) para que el
        -- comprobante pueda reconstruir Subtotal→Descuento→IVA→Total sin
        -- adivinar. aplica_iva/tasa_iva/monto_iva , mismo criterio nullif
        -- que descuento: nunca se guarda un booleano "a medias".
        nullif(v_it ->> 'subtotal','')::numeric,
        coalesce((v_it ->> 'aplicaIva')::boolean,false),
        nullif(v_it ->> 'tasaIva','')::numeric,
        nullif(v_it ->> 'montoIva','')::numeric,
        -- NUEVO 124: usa la hora real del cliente (fechaCreado) en vez de
        -- depender del DEFAULT now() — now() es constante dentro de esta
        -- transacción, así que un backlog de varios pedidos insertado de
        -- golpe quedaba con la misma hora para todos. Solo se intenta el
        -- cast si el texto tiene pinta de ISO-8601 (el cliente siempre
        -- manda new Date().toISOString()) — si no, cae a now() sin
        -- lanzar excepción, para que un valor inesperado en un pedido no
        -- tumbe el flush completo del usuario (mismo riesgo que ya vivimos
        -- con el CHECK de merma).
        case when v_it ->> 'fechaCreado' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
             then (v_it ->> 'fechaCreado')::timestamptz
             else now() end
      )
      on conflict (negocio_id, cleo_id) do update set
        cliente_id               = excluded.cliente_id,
        cotizacion_id            = excluded.cotizacion_id,
        origen_venta             = excluded.origen_venta,
        items                    = excluded.items,
        productos                = excluded.productos,
        cantidad                 = excluded.cantidad,
        monto_total              = excluded.monto_total,
        notas                    = excluded.notas,
        etiqueta                 = excluded.etiqueta,
        estado_pedido            = excluded.estado_pedido,
        fecha                    = excluded.fecha,
        fecha_entrega            = excluded.fecha_entrega,
        fecha_cancelacion        = excluded.fecha_cancelacion,
        anticipo_conservado      = excluded.anticipo_conservado,
        motivo_cancelacion       = excluded.motivo_cancelacion,
        motivo_cancelacion_lado  = excluded.motivo_cancelacion_lado,
        postv_pago               = excluded.postv_pago,
        postv_seguimiento        = excluded.postv_seguimiento,
        evento_id                = excluded.evento_id,
        promo_venta              = excluded.promo_venta,
        descuento                = excluded.descuento,
        tipo_descuento           = excluded.tipo_descuento,
        subtotal                 = excluded.subtotal,
        aplica_iva               = excluded.aplica_iva,
        tasa_iva                 = excluded.tasa_iva,
        monto_iva                = excluded.monto_iva;
    end;

    select pd.id into v_uuid
      from public.pedidos pd
     where pd.negocio_id = v_neg_id and pd.cleo_id = (v_it ->> 'id');

    if v_uuid is not null then
      for v_sub in select value from jsonb_array_elements(coalesce(v_it -> 'pagos','[]'))
      loop
        if (v_sub ->> 'id') is null then continue; end if;
        insert into public.pagos (negocio_id, cleo_id, pedido_id, monto, fecha, concepto, metodo_pago)
        values (
          v_neg_id, v_sub ->> 'id', v_uuid,
          coalesce((v_sub ->> 'monto')::numeric,0),
          nullif(v_sub ->> 'fecha','')::date,
          v_sub ->> 'concepto',
          nullif(v_sub ->> 'metodoPago','')
        )
        on conflict (negocio_id, cleo_id) do update set
          monto       = excluded.monto,
          fecha       = excluded.fecha,
          concepto    = excluded.concepto,
          metodo_pago = excluded.metodo_pago;
      end loop;
    end if;
  end loop;

  -- ── 11b. BACKFILL evento_id EN PEDIDOS ────────────────────────────────────
  -- Pedidos creados antes de que la app escribiera eventoId quedan sin
  -- evento_id aunque el evento los lista en pedidos_ids. Este UPDATE los vincula.
  -- Corre DESPUÉS del upsert de pedidos (paso 11) para que los rows ya existan.
  update public.pedidos pd
     set evento_id = ei.cleo_id
    from public.eventos_inventario ei,
         jsonb_array_elements_text(coalesce(ei.pedidos_ids, '[]'::jsonb)) pid
   where ei.negocio_id = pd.negocio_id
     and pid           = pd.cleo_id
     and pd.evento_id  is null
     and ei.negocio_id = v_neg_id;

  -- ── 12. UPSERT RECORDATORIOS ──────────────────────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_clientes','[]'))
  loop
    if (v_it ->> 'id') = any(v_del_clientes) then continue; end if;

    select c.id into v_uuid
      from public.clientes c
     where c.negocio_id = v_neg_id and c.cleo_id = (v_it ->> 'id');

    if v_uuid is null then continue; end if;

    for v_sub in
      select value from jsonb_array_elements(coalesce(v_it -> 'recordatorios','[]'))
    loop
      declare
        v_rec_cleo_id text;
        v_rec_cat     text;
        v_op_r_uuid   uuid;
      begin
        v_rec_cleo_id := v_sub ->> 'id';
        if v_rec_cleo_id is not null and v_rec_cleo_id = any(v_del_recordatorios) then
          continue;
        end if;

        v_rec_cat := v_sub ->> 'categoria';
        if v_rec_cat is null or
           v_rec_cat not in ('pipeline','postventa','reactivacion','manual','sin_clasificar')
        then
          v_rec_cat := 'sin_clasificar';
        end if;

        v_op_r_uuid := null;
        if (v_sub ->> 'oportunidadId') is not null then
          select o.id into v_op_r_uuid
            from public.oportunidades o
           where o.negocio_id = v_neg_id and o.cleo_id = (v_sub ->> 'oportunidadId');
        end if;

        insert into public.recordatorios (
          negocio_id, cleo_id, cliente_id, oportunidad_id, oportunidad_vinculada,
          categoria, texto, fecha,
          completado, estatus, es_personalizada, origen
        )
        values (
          v_neg_id, v_rec_cleo_id, v_uuid, v_op_r_uuid, v_op_r_uuid is not null,
          v_rec_cat,
          v_sub ->> 'nota',
          nullif(v_sub ->> 'fecha','')::date,
          coalesce((v_sub ->> 'completado')::boolean, false),
          coalesce(v_sub ->> 'estatus','pendiente'),
          coalesce((v_sub ->> 'esPersonalizada')::boolean, false),
          v_sub ->> 'origen'
        )
        on conflict (negocio_id, cleo_id)
          where cleo_id is not null
        do update set
          oportunidad_id        = excluded.oportunidad_id,
          oportunidad_vinculada = excluded.oportunidad_vinculada,
          categoria             = excluded.categoria,
          texto                 = excluded.texto,
          fecha                 = excluded.fecha,
          completado            = excluded.completado,
          estatus               = excluded.estatus,
          es_personalizada      = excluded.es_personalizada,
          origen                = excluded.origen;
      end;
    end loop;
  end loop;

  -- ── 13. INSERT HISTORIAL CONTACTOS (inmutable) ────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_clientes','[]'))
  loop
    if (v_it ->> 'id') = any(v_del_clientes) then continue; end if;

    select c.id into v_uuid
      from public.clientes c
     where c.negocio_id = v_neg_id and c.cleo_id = (v_it ->> 'id');

    if v_uuid is null then continue; end if;

    for v_sub in
      select value from jsonb_array_elements(coalesce(v_it -> 'historialContactos','[]'))
    loop
      declare
        v_h_cleo_id    text;
        v_h_tipo       text;
        v_h_fecha_hora timestamptz;
        v_h_fecha      date;
        v_h_resultado  text;
      begin
        v_h_cleo_id    := v_sub ->> 'id';
        v_h_tipo       := v_sub ->> 'tipo';
        v_h_fecha_hora := nullif(v_sub ->> 'fechaHora', '')::timestamptz;
        v_h_fecha      := nullif(v_sub ->> 'fecha', '')::date;
        v_h_resultado  := v_sub ->> 'resultado';

        if v_h_cleo_id is null then
          if v_h_fecha_hora is not null then
            if exists (
              select 1 from public.historial_contactos h2
               where h2.negocio_id = v_neg_id
                 and h2.cliente_id = v_uuid
                 and h2.cleo_id    is null
                 and h2.tipo       = v_h_tipo
                 and h2.fecha_hora = v_h_fecha_hora
                 and h2.resultado  is not distinct from v_h_resultado
                 and h2.monto      is not distinct from (v_sub ->> 'monto')::numeric
                 and h2.items      is not distinct from (v_sub -> 'items')
                 and h2.resumen    is not distinct from (v_sub ->> 'resumen')
            ) then
              continue;
            end if;
          else
            if exists (
              select 1 from public.historial_contactos h2
               where h2.negocio_id = v_neg_id
                 and h2.cliente_id = v_uuid
                 and h2.cleo_id    is null
                 and h2.tipo       = v_h_tipo
                 and h2.fecha      = v_h_fecha
                 and h2.fecha_hora is null
                 and h2.resultado  is not distinct from v_h_resultado
                 and h2.monto      is not distinct from (v_sub ->> 'monto')::numeric
                 and h2.items      is not distinct from (v_sub -> 'items')
                 and h2.resumen    is not distinct from (v_sub ->> 'resumen')
            ) then
              continue;
            end if;
          end if;
          insert into public.historial_contactos (
            negocio_id, cliente_id, cleo_id, tipo, fecha, fecha_hora,
            resultado, items, monto, resumen
          )
          values (
            v_neg_id, v_uuid, null, v_h_tipo,
            v_h_fecha, v_h_fecha_hora,
            v_h_resultado, v_sub -> 'items',
            (v_sub ->> 'monto')::numeric, v_sub ->> 'resumen'
          );
          continue;
        end if;

        select h.tipo, h.resultado, h.monto into v_hist_existente
          from public.historial_contactos h
         where h.negocio_id = v_neg_id
           and h.cleo_id    = v_h_cleo_id
         limit 1;

        if not found then
          insert into public.historial_contactos (
            negocio_id, cliente_id, cleo_id, tipo, fecha, fecha_hora,
            resultado, items, monto, resumen
          )
          values (
            v_neg_id, v_uuid, v_h_cleo_id, v_h_tipo,
            nullif(v_sub ->> 'fecha','')::date,
            nullif(v_sub ->> 'fechaHora','')::timestamptz,
            v_sub ->> 'resultado', v_sub -> 'items',
            (v_sub ->> 'monto')::numeric, v_sub ->> 'resumen'
          );
        else
          if v_hist_existente.tipo      is distinct from v_h_tipo
          or v_hist_existente.resultado is distinct from (v_sub ->> 'resultado')
          or v_hist_existente.monto     is distinct from (v_sub ->> 'monto')::numeric
          then
            v_hist_conflictos := v_hist_conflictos || jsonb_build_array(
              jsonb_build_object(
                'cleo_id',       v_h_cleo_id,
                'tipo_nuevo',    v_h_tipo,
                'tipo_guardado', v_hist_existente.tipo,
                'mensaje', 'historial_contactos inmutable: contenido distinto para el mismo id'
              )
            );
          end if;
        end if;
      end;
    end loop;
  end loop;

  -- ── 14. UPSERT ARCHIVO_ADJUNTOS ───────────────────────────────────────────
  for v_it in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_cots','[]'))
  loop
    if (v_it ->> 'id') = any(v_del_cotizaciones) then continue; end if;
    declare v_adj jsonb; begin
      v_adj := v_it -> 'archivoAdjunto';
      if v_adj is null or v_adj = 'null'::jsonb then continue; end if;
      if coalesce(v_adj ->> 'storagePath', v_adj ->> 'path','') = '' then continue; end if;
      if (coalesce(v_adj ->> 'storagePath', v_adj ->> 'path')) = any(v_del_adjuntos) then continue; end if;

      select ct.id into v_uuid from public.cotizaciones ct
       where ct.negocio_id = v_neg_id and ct.cleo_id = (v_it ->> 'id');
      if v_uuid is null then continue; end if;

      insert into public.archivo_adjuntos (
        negocio_id, cotizacion_id, storage_path, nombre_original, mime_type, size_bytes, version
      )
      select v_neg_id, v_uuid,
        coalesce(v_adj ->> 'storagePath', v_adj ->> 'path'),
        v_adj ->> 'nombreOriginal', v_adj ->> 'mimeType',
        coalesce((v_adj ->> 'sizeBytes')::int,(v_adj ->> 'size')::int),
        coalesce((v_adj ->> 'version')::int, 1)
      where not exists (
        select 1 from public.archivo_adjuntos aa
         where aa.negocio_id    = v_neg_id
           and aa.cotizacion_id = v_uuid
           and aa.storage_path  = coalesce(v_adj ->> 'storagePath', v_adj ->> 'path')
      );
    end;
  end loop;

  -- ── 14b. ACTUALIZAR PERFIL EN NEGOCIOS ───────────────────────────────────
  update public.negocios set
    nombre          = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'nombre', ''),           nombre),
    nombre_contacto = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'tuNombre', ''),         nombre_contacto),
    telefono        = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'telefono', ''),         telefono),
    email           = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'email', ''),            email),
    color           = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'color', ''),            color),
    color_sec       = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'colorSecundario', ''),  color_sec),
    banco           = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'banco', ''),            banco),
    cuenta          = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'bancoaccount', ''),     cuenta),
    clabe           = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'bancoclabe', ''),       clabe),
    titular         = coalesce(nullif(p_data -> 'cleo_perfil' ->> 'bancotitular', ''),     titular),
    config          = coalesce(config, '{}'::jsonb) ||
                      jsonb_strip_nulls(jsonb_build_object(
                        'colorTexto',         nullif(p_data -> 'cleo_perfil' ->> 'colorTexto', ''),
                        'logo',               nullif(p_data -> 'cleo_perfil' ->> 'logo', ''),
                        'mensaje',            nullif(p_data -> 'cleo_perfil' ->> 'mensaje', ''),
                        'condicionesPago',    nullif(p_data -> 'cleo_perfil' ->> 'condicionesPago', ''),
                        'redesTT',            nullif(p_data -> 'cleo_perfil' ->> 'redesTT', ''),
                        'redesIG',            nullif(p_data -> 'cleo_perfil' ->> 'redesIG', ''),
                        'redesFB',            nullif(p_data -> 'cleo_perfil' ->> 'redesFB', ''),
                        'bancotarjeta',       nullif(p_data -> 'cleo_perfil' ->> 'bancotarjeta', ''),
                        'bancoinstrucciones', nullif(p_data -> 'cleo_perfil' ->> 'bancoinstrucciones', ''),
                        'direccion',          nullif(p_data -> 'cleo_perfil' ->> 'direccion', '')
                      )),
    datos_ui        = coalesce(datos_ui, '{}'::jsonb) ||
                      jsonb_build_object(
                        'promos_rapidas', coalesce(p_data -> 'cleo_promos_rapidas', '[]'::jsonb)
                      )
  where id = v_neg_id;

  -- ── 15. SYNC MARKER ──────────────────────────────────────────────────────
  v_new_updated_at := v_ud_updated_at;

  -- ── 16. RETORNAR ─────────────────────────────────────────────────────────
  return jsonb_build_object(
    'estado',              'ok',
    'updated_at',          v_new_updated_at,
    'historial_conflictos', v_hist_conflictos
  );

exception when others then
  raise;

end;
$function$;

-- ── 3. cleo_dual_read ────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.cleo_dual_read()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid         uuid := auth.uid();
  v_neg_id      uuid;
  v_sv          text;
  v_updated_at  timestamptz;
  v_blob        jsonb;
  v_neg         record;
  v_ud_data     jsonb;
begin
  if v_uid is null then
    return jsonb_build_object('estado','error','codigo','no_autenticado');
  end if;

  select n.id, n.schema_ver, n.nombre, n.nombre_contacto, n.tipo_perfil,
         n.telefono, n.email, n.color, n.color_sec,
         n.banco, n.cuenta, n.clabe, n.titular,
         n.moneda, n.productos, n.config, n.datos_ui
    into v_neg
    from public.negocios n
   where n.user_id = v_uid;

  if v_neg.id is null then
    return jsonb_build_object('estado','negocio_nuevo');
  end if;
  v_neg_id := v_neg.id;
  v_sv     := v_neg.schema_ver;

  if v_sv <> 'dual' then
    return jsonb_build_object('estado','error','codigo',
      case when v_sv = 'blob' then 'schema_no_dual' else 'schema_ya_relacional' end,
      'schema_ver', v_sv);
  end if;

  select ud.updated_at, ud.data
    into v_updated_at, v_ud_data
    from public.user_data ud where ud.user_id = v_uid;

  select jsonb_build_object(
    'cleo_tipo_perfil',        v_neg.tipo_perfil,
    'cleo_perfil', jsonb_build_object(
      'nombre',              coalesce(v_neg.nombre,          ''),
      'tuNombre',            v_neg.nombre_contacto,
      'tipoPerfil',          v_neg.tipo_perfil,
      'telefono',            v_neg.telefono,
      'email',               v_neg.email,
      'color',               v_neg.color,
      'colorSecundario',     v_neg.color_sec,
      'banco',               v_neg.banco,
      'bancoaccount',        v_neg.cuenta,
      'bancoclabe',          v_neg.clabe,
      'bancotitular',        v_neg.titular,
      'logo',                coalesce(v_neg.config ->> 'logo',               ''),
      'mensaje',             coalesce(v_neg.config ->> 'mensaje',            ''),
      'condicionesPago',     coalesce(v_neg.config ->> 'condicionesPago',    ''),
      'redesTT',             coalesce(v_neg.config ->> 'redesTT',            ''),
      'redesIG',             coalesce(v_neg.config ->> 'redesIG',            ''),
      'redesFB',             coalesce(v_neg.config ->> 'redesFB',            ''),
      'colorTexto',          coalesce(v_neg.config ->> 'colorTexto',         ''),
      'bancotarjeta',        coalesce(v_neg.config ->> 'bancotarjeta',       ''),
      'bancoinstrucciones',  coalesce(v_neg.config ->> 'bancoinstrucciones', ''),
      'direccion',           coalesce(v_neg.config ->> 'direccion',          '')
    ),
    'cleo_alertas_cerradas',   coalesce(v_neg.datos_ui -> 'alertas_cerradas', '[]'),
    'cleo_etapas_vistas',      coalesce(v_neg.datos_ui -> 'etapas_vistas',    '[]'),
    'cleo_streak_accion_serv', v_neg.datos_ui -> 'streak_serv',
    'cleo_streak_accion_prod', v_neg.datos_ui -> 'streak_prod',
    'cleo_promos_rapidas',     coalesce(v_neg.datos_ui -> 'promos_rapidas', '[]'),
    'cleo_productos',
      coalesce(
        (select jsonb_agg(p) from unnest(v_neg.productos) p),
        '[]'::jsonb
      ),
    'cleo_servicios',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',          public.cleo_id_to_json(ci.cleo_id),
            'nombre',      ci.nombre,
            'precio',      ci.precio,
            'descripcion', ci.descripcion,
            'condiciones', ci.condiciones
          ) order by ci.created_at)
         from public.catalogo_items ci
        where ci.negocio_id = v_neg_id and ci.modo = 'servicios'),
        '[]'::jsonb
      ),
    'cleo_productos_cat',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',               public.cleo_id_to_json(ci.cleo_id),
            'nombre',           ci.nombre,
            'precio',           ci.precio,
            'descripcion',      ci.descripcion,
            'condiciones',      ci.condiciones,
            'inventarioActivo', ci.inventario_activo,
            'stock',            ci.stock,
            'stockMinimo',      ci.stock_minimo,
            'costoConfig',      ci.costo_config,
            'movimientos',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'id',          mv.cleo_id,
                    'fecha',       mv.fecha,
                    'tipo',        mv.tipo,
                    'nota',        mv.nota,
                    'cantAntes',   mv.cant_antes,
                    'cantDespues', mv.cant_despues
                  ) order by mv.created_at)
                 from public.inventario_movimientos mv
                where mv.catalogo_item_id = ci.id
                  and mv.negocio_id       = ci.negocio_id),
                '[]'::jsonb
              )
          ) order by ci.created_at)
         from public.catalogo_items ci
        where ci.negocio_id = v_neg_id and ci.modo = 'productos'),
        '[]'::jsonb
      ),
    'cleo_clientes',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',                            public.cleo_id_to_json(c.cleo_id),
            'nombre',                        c.nombre,
            'negocio',                       c.empresa,
            'contacto',                      c.telefono,
            'email',                         c.email,
            'instagram',                     c.instagram,
            'messenger',                     c.messenger,
            'canalPrincipal',                c.canal,
            'origen',                        c.origen,
            'etapa',                         c.etapa,
            'fechaEtapa',                    c.fecha_etapa,
            'estadoProspecto',               c.estado_prospecto,
            'motivoPerdida',                 c.motivo_perdida,
            'razonCierre',                   c.razon_cierre,
            'ultimoContacto',                c.ultimo_contacto,
            'notas',                         c.notas,
            'etiqueta',                      c.etiqueta,
            'notaRecontacto',                c.nota_recontacto,
            'fechaPedido',                   c.fecha_pedido,
            'productoInteres',               c.producto_interes,
            'precioInteres',                 c.precio_interes,
            'cantidadInteres',               c.cantidad_interes,
            'servicioInteres',               c.servicio_interes,
            'items',                         c.items_interes,
            'aplicaIvaInteres',              c.aplica_iva_interes,
            'tasaIvaInteres',                c.tasa_iva_interes,
            'montoIvaInteres',               c.monto_iva_interes,
            'mensajeSeguimiento',            c.mensaje_seguimiento,
            'seguimientoCustom',             c.seguimiento_custom,
            'seguimientoFecha',              c.seguimiento_fecha,
            'mensajeSeguimientoPostVenta',   c.mensaje_seguimiento_postventa,
            'fecha',                         c.created_at::date,
            'recordatorios',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'id',              r.cleo_id,
                    'oportunidadId',   op_r.cleo_id,
                    'categoria',       r.categoria,
                    'nota',            r.texto,
                    'fecha',           r.fecha,
                    'completado',      r.completado,
                    'estatus',         r.estatus,
                    'esPersonalizada', r.es_personalizada,
                    'origen',          r.origen
                  ) order by r.fecha)
                 from public.recordatorios r
                 left join public.oportunidades op_r
                        on op_r.id = r.oportunidad_id and op_r.negocio_id = r.negocio_id
                where r.cliente_id = c.id and r.negocio_id = c.negocio_id),
                '[]'::jsonb
              ),
            'historialContactos',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'id',        h.cleo_id,
                    'tipo',      h.tipo,
                    'fecha',     h.fecha::date,
                    'fechaHora', h.fecha_hora,
                    'resultado', h.resultado,
                    'items',     h.items,
                    'monto',     h.monto,
                    'resumen',   h.resumen
                  ) order by h.fecha_hora)
                 from public.historial_contactos h
                where h.cliente_id = c.id and h.negocio_id = c.negocio_id),
                '[]'::jsonb
              )
          ) order by c.created_at)
         from public.clientes c
        where c.negocio_id = v_neg_id),
        '[]'::jsonb
      ),
    'cleo_oportunidades',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',              o.cleo_id,
            'clienteId',       public.cleo_id_to_json(c_o.cleo_id),
            'modo',            o.modo,
            'titulo',          o.titulo,
            'estatus',         o.estatus,
            'etapa',           public.cleo_etapa_to_ui(o.etapa),
            'cotizacionId',    (
              select ct_op.cleo_id
                from public.cotizaciones ct_op
               where ct_op.oportunidad_id = o.id
                 and ct_op.negocio_id     = o.negocio_id
                 and ct_op.estatus        in ('Pendiente','Aceptada')
               order by ct_op.created_at desc
               limit 1
            ),
            'fechaCreacion',   o.fecha,
            'fecha',           o.fecha,
            'fechaEtapa',      o.fecha_etapa,
            'ultimoContacto',  o.ultimo_contacto,
            'fechaCierre',     o.fecha_cierre,
            'motivoCierre',    o.motivo_cierre,
            'origenMigracion', o.origen_migracion,
            'recordatorios',   '[]'::jsonb
          ) order by o.fecha)
         from public.oportunidades o
         join public.clientes c_o on c_o.id = o.cliente_id
        where o.negocio_id = v_neg_id),
        '[]'::jsonb
      ),
    'cleo_cots',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',                     ct.cleo_id,
            'clienteId',              public.cleo_id_to_json(c_ct.cleo_id),
            'items',                  ct.items,
            'subtotal',               ct.subtotal,
            'monto',                  ct.monto,
            'descuento',              ct.descuento,
            'tipoDescuento',          ct.tipo_descuento,
            'aplicaIva',              ct.aplica_iva,
            'tasaIva',                ct.tasa_iva,
            'montoIva',               ct.monto_iva,
            'anticipo',               ct.anticipo,
            'fechaAnticipo',          ct.fecha_anticipo,
            'vigencia',               ct.vigencia,
            'vigenciaDias',           ct.vigencia_dias,
            'tipoPago',               ct.tipo_pago,
            'svCondiciones',          ct.sv_condiciones,
            'svCondicionesHtml',      ct.sv_condiciones_html,
            'notas',                  ct.notas,
            'etiqueta',               ct.etiqueta,
            'estatus',                ct.estatus,
            'fecha',                  ct.fecha,
            'fechaEnvio',             ct.fecha_envio,
            'fechaCierre',            ct.fecha_cierre,
            'fechaHoraCierre',        ct.fecha_hora_cierre,
            'fechaRechazo',           ct.fecha_rechazo,
            'fechaHoraRechazo',       ct.fecha_hora_rechazo,
            'itemsAceptacion',        ct.items_aceptacion,
            'montoAceptacion',        ct.monto_aceptacion,
            'configPostVenta',        case
              when ct.postv_pago is not null or ct.postv_seguimiento is not null
              then jsonb_build_object('pago', ct.postv_pago,
                     'seguimiento', case when ct.postv_seguimiento='ok' then 'resuelto' else ct.postv_seguimiento end)
              else null end,
            'seguimientoFecha',       ct.seguimiento_fecha,
            'motivoPerdida',          ct.motivo_perdida,
            'entregado',              ct.entregado,
            'fechaEntrega',           ct.fecha_entrega,
            'vinculadaOportunidadActual', ct.oportunidad_vinculada,
            'fechaHoraCreacion',      ct.created_at,
            'pagos',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'id',         pg.cleo_id,
                    'monto',      pg.monto,
                    'fecha',      pg.fecha,
                    'concepto',   pg.concepto,
                    'metodoPago', pg.metodo_pago
                  ) order by pg.fecha)
                 from public.pagos pg
                where pg.cotizacion_id = ct.id and pg.negocio_id = ct.negocio_id),
                '[]'::jsonb
              )
          ) order by ct.fecha desc nulls last, ct.created_at desc)
         from public.cotizaciones ct
         left join public.clientes c_ct on c_ct.id = ct.cliente_id
        where ct.negocio_id = v_neg_id),
        '[]'::jsonb
      ),
    'cleo_ventas',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',          vt.cleo_id,
            'clienteId',   public.cleo_id_to_json(c_vt.cleo_id),
            'concepto',    vt.concepto,
            'items',       vt.items,
            'monto',       vt.monto,
            'tipo',        case when vt.tipo = 'normal' then 'especifico' else 'dia' end,
            'notas',       vt.notas,
            'etiqueta',    vt.etiqueta,
            'fecha',       vt.fecha,
            'tipoPago',    vt.tipo_pago,
            'entregado',   vt.entregado,
            'fechaEntrega',vt.fecha_entrega,
            'fechaHoraCreacion', vt.fecha_hora,
            'descuento',   vt.descuento,
            'tipoDescuento', vt.tipo_descuento,
            'subtotal',    vt.subtotal,
            'aplicaIva',   vt.aplica_iva,
            'tasaIva',     vt.tasa_iva,
            'montoIva',    vt.monto_iva,
            'configPostVenta', case
              when vt.postv_pago is not null or vt.postv_seguimiento is not null
              then jsonb_build_object('pago', vt.postv_pago,
                     'seguimiento', case when vt.postv_seguimiento='ok' then 'resuelto' else vt.postv_seguimiento end)
              else null end,
            'pagos',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'id',pg.cleo_id,'concepto',pg.concepto,'monto',pg.monto,'fecha',pg.fecha,
                    'metodoPago',pg.metodo_pago
                  ) order by pg.fecha)
                 from public.pagos pg
                where pg.venta_id = vt.id and pg.negocio_id = vt.negocio_id),
                '[]'::jsonb
              )
          ) order by vt.fecha desc nulls last, vt.created_at desc)
         from public.ventas vt
         left join public.clientes c_vt on c_vt.id = vt.cliente_id
        where vt.negocio_id = v_neg_id),
        '[]'::jsonb
      ),
    'cleo_pedidos',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',                  pd.cleo_id,
            'clienteId',           public.cleo_id_to_json(c_pd.cleo_id),
            'cotizacionId',        ct_pd.cleo_id,
            'origenVenta',         pd.origen_venta,
            'items',               pd.items,
            'productos',           pd.productos,
            'cantidad',            pd.cantidad,
            'total',               pd.monto_total,
            'notas',               pd.notas,
            'etiqueta',            pd.etiqueta,
            'estadoPedido',        pd.estado_pedido,
            'fecha',               pd.fecha,
            'fechaEntrega',        pd.fecha_entrega,
            'fechaCancelacion',    pd.fecha_cancelacion,
            'anticipoConservado',  pd.anticipo_conservado,
            'motivoCancelacion',   pd.motivo_cancelacion,
            'motivoCancelacionLado', pd.motivo_cancelacion_lado,
            'fechaCreado',         pd.created_at,
            'configPostVenta', case
              when pd.postv_pago is not null or pd.postv_seguimiento is not null
              then jsonb_build_object('pago', pd.postv_pago,
                     'seguimiento', case when pd.postv_seguimiento='ok' then 'resuelto' else pd.postv_seguimiento end)
              else null end,
            'eventoId',        pd.evento_id,
            'promoVenta',      pd.promo_venta,
            -- NUEVO 119: descuento/tipoDescuento, mismo patrón que promoVenta arriba.
            'descuento',       pd.descuento,
            'tipoDescuento',   pd.tipo_descuento,
            'subtotal',        pd.subtotal,
            'aplicaIva',       pd.aplica_iva,
            'tasaIva',         pd.tasa_iva,
            'montoIva',        pd.monto_iva,
            'pagos',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'id',pg.cleo_id,'monto',pg.monto,'fecha',pg.fecha,'concepto',pg.concepto,
                    'metodoPago',pg.metodo_pago
                  ) order by pg.fecha)
                 from public.pagos pg
                where pg.pedido_id = pd.id and pg.negocio_id = pd.negocio_id),
                '[]'::jsonb
              )
          ) order by pd.fecha desc nulls last, pd.created_at desc)
         from public.pedidos pd
         left join public.clientes   c_pd  on c_pd.id  = pd.cliente_id
         left join public.cotizaciones ct_pd on ct_pd.id = pd.cotizacion_id
        where pd.negocio_id = v_neg_id),
        '[]'::jsonb
      ),
    'cleo_tombstones', '[]'::jsonb,
    'cleo_eventos_inventario',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',          public.cleo_id_to_json(ei.cleo_id),
            'nombre',      ei.nombre,
            'fecha',       ei.fecha,
            'fechaFin',    ei.fecha_fin,
            'estado',      ei.estado,
            'fechaCierre', ei.fecha_cierre,
            'pedidosIds',  ei.pedidos_ids,
            'movimientos', ei.movimientos,
            'productos',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'catalogoId',      public.cleo_id_to_json(ep.catalogo_id),
                    'nombre',          ep.nombre,
                    'precio',          ep.precio,
                    'cantidadLlevada', ep.cantidad,
                    'cantidadVendida', ep.cantidad_vendida,
                    'reserva',         ep.reserva,
                    'tieneInventario', coalesce(ci.inventario_activo, false)
                  ) order by ep.created_at)
                 from public.eventos_productos ep
                 left join public.catalogo_items ci
                        on ci.negocio_id = v_neg_id
                       and ci.modo       = 'productos'
                       and ci.cleo_id    = ep.catalogo_id
                where ep.evento_id = ei.id),
                '[]'::jsonb
              ),
            'gastos',
              coalesce(
                (select jsonb_agg(jsonb_build_object(
                    'id',            public.cleo_id_to_json(eg.cleo_id),
                    'eventoId',      public.cleo_id_to_json(ei.cleo_id),
                    'concepto',      eg.concepto,
                    'monto',         eg.monto,
                    'fecha',         eg.fecha,
                    'fechaRegistro', eg.fecha_registro
                  ) order by eg.fecha)
                 from public.eventos_gastos eg
                where eg.evento_id = ei.id),
                '[]'::jsonb
              )
          ) order by ei.fecha desc)
         from public.eventos_inventario ei
        where ei.negocio_id = v_neg_id),
        '[]'::jsonb
      ),
    'cleo_multiop_enabled', v_ud_data -> 'cleo_multiop_enabled'
  )
  into v_blob;

  return jsonb_build_object(
    'estado',     'ok',
    'data',       v_blob,
    'updated_at', v_updated_at
  );
end;
$function$;
