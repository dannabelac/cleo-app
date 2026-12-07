-- 144: IVA opcional en pedidos/cotizaciones/oportunidades + descuento+IVA en
-- ventas (Servicios), construido ESPECÍFICAMENTE sobre la definición REAL y
-- vigente de Cleo Pruebas (consultada en vivo con
-- 127-introspeccion-funciones-vigentes-cleo-pruebas.sql, solo lectura).
--
-- Renumerado de 142 a 144: 142 ya se usó para elegibilidad automática de
-- WhatsApp y 143 ya está tomado por 143-persistir-onboarding-listo-dual.sql
-- (confirmado por el propio comentario dentro de la función viva de Cleo
-- Pruebas) — ninguno de los dos vive en este repo local, así que la
-- numeración secuencial habría colisionado sin este chequeo.
--
-- Por qué un archivo separado de 126-iva-productos-servicios.sql: Cleo
-- Pruebas ya tiene en producción propia varios fixes que la rama de
-- producción todavía no tiene (vinculación segura de WhatsApp, cuotas/
-- notificaciones de eventos, fix de tipo_perfil-sin-elección, CAMBIO 29c de
-- multi-oportunidad, protección de inventario reservado 116, backfill de
-- evento_id, zona horaria, onboardingListo, etc.). Aplicar el archivo 126
-- (construido sobre la base de PRODUCCIÓN) encima de Cleo Pruebas
-- REEMPLAZARÍA esas funciones y los borraría de ahí. Este archivo en
-- cambio parte de la función REAL de Cleo Pruebas y le agrega ÚNICAMENTE
-- las columnas/campos de IVA — nada más se toca.
--
-- Verificado (confirmado, no asumido): diff línea por línea entre la
-- función tal cual se descargó de Cleo Pruebas y la función final de este
-- archivo — el único delta son las columnas de IVA/descuento añadidas
-- (más las comas de contexto alrededor). Ningún bloque de WhatsApp/cuotas/
-- onboarding/inventario-reservado se modificó.
--
-- Qué agrega (idéntico alcance que 126, mismas 4 tablas):
--   - pedidos:      subtotal, aplica_iva, tasa_iva, monto_iva
--   - cotizaciones:  aplica_iva, tasa_iva, monto_iva (en los DOS INSERT que
--                    tiene esta versión: el normal y el de respaldo ante
--                    choque de oportunidad — CAMBIO 29c, exclusivo de esta
--                    base, no existe en producción)
--   - clientes:      aplica_iva_interes, tasa_iva_interes, monto_iva_interes
--   - ventas:       descuento, tipo_descuento, subtotal, aplica_iva,
--                    tasa_iva, monto_iva — ventas no tenía NINGUNO de los
--                    dos conectado en modo dual, en ningún entorno.
--
-- Verificado con embedded-postgres (round-trip real, no solo compilación)
-- usando un esquema que reproduce las columnas específicas de esta base
-- (zona_horaria, hora en recordatorios, inv_reservado en pedidos,
-- stock_actualizado_en, negocio_acceso_vigente) además de las ya conocidas.
-- Mismos 11 casos que 126, todos PASS, incluido ventas con descuento+IVA
-- combinados.
--
-- CUÁNDO APLICAR: Danna debe confirmar explícitamente. Pensado para Cleo
-- Pruebas únicamente — nunca producción con este archivo (producción usa
-- 126-iva-productos-servicios.sql).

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

  -- 116: protección de stock contra sincronizaciones viejas
  v_conflictos_stock jsonb := '[]'::jsonb;
  v_stock_intentado   int;
  v_stock_sync_en     timestamptz;
  v_stock_aplicado    int;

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

  if not (select vigente from public.negocio_acceso_vigente(v_neg_id)) then
    return jsonb_build_object('estado','sin_acceso');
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
    v_stock_intentado := case when (v_it ->> 'inventarioActivo')::boolean
                               then nullif(v_it ->> 'stock', '')::int
                               else null end;
    v_stock_sync_en   := nullif(v_it ->> 'stockSyncEn','')::timestamptz;

    insert into public.catalogo_items
      (negocio_id, cleo_id, modo, nombre, precio, descripcion, condiciones,
       inventario_activo, stock, stock_minimo, costo_config, stock_actualizado_en)
    values (
      v_neg_id, v_it ->> 'id', 'productos',
      coalesce(v_it ->> 'nombre',''), coalesce((v_it ->> 'precio')::numeric,0),
      v_it ->> 'descripcion', v_it ->> 'condiciones',
      coalesce((v_it ->> 'inventarioActivo')::boolean, false),
      v_stock_intentado,
      nullif(v_it ->> 'stockMinimo', '')::int,
      v_it -> 'costoConfig',
      now()
    )
    -- 116: stock/stock_actualizado_en ya NO se sobrescriben a ciegas. Si el
    -- valor entrante realmente cambia el stock guardado, solo se aplica
    -- cuando el "stockSyncEn" que trae el navegador coincide con la marca
    -- real del servidor (nadie más lo cambió mientras tanto) — igual que el
    -- bloqueo optimista que ya usa el resto de esta función a nivel de fila,
    -- aplicado aquí a nivel de campo. Si no coincide, se conserva el stock
    -- del servidor y se reporta como conflicto (ver v_conflictos_stock) en
    -- vez de descartar en silencio la edición pendiente de la persona.
    on conflict (negocio_id, modo, cleo_id) do update set
      nombre            = excluded.nombre,
      precio            = excluded.precio,
      descripcion       = excluded.descripcion,
      condiciones       = excluded.condiciones,
      inventario_activo = excluded.inventario_activo,
      stock             = case
                             when excluded.stock is not distinct from catalogo_items.stock then catalogo_items.stock
                             when v_stock_sync_en is not distinct from catalogo_items.stock_actualizado_en then excluded.stock
                             else catalogo_items.stock
                           end,
      stock_actualizado_en = case
                             when excluded.stock is not distinct from catalogo_items.stock then catalogo_items.stock_actualizado_en
                             when v_stock_sync_en is not distinct from catalogo_items.stock_actualizado_en then now()
                             else catalogo_items.stock_actualizado_en
                           end,
      stock_minimo      = excluded.stock_minimo,
      costo_config      = excluded.costo_config
    returning stock into v_stock_aplicado;

    if v_stock_intentado is not null and v_stock_aplicado is distinct from v_stock_intentado then
      v_conflictos_stock := v_conflictos_stock || jsonb_build_array(jsonb_build_object(
        'catalogoId', v_it ->> 'id',
        'nombre', v_it ->> 'nombre',
        'stockQueIntentabasDejar', v_stock_intentado,
        'stockReal', v_stock_aplicado
      ));
    end if;

    -- ── CAMBIO 21b: INSERT inventario_movimientos (append-only) ────────────
    -- Hallazgo real (verificación de la migración 116): este INSERT vivía en
    -- un segundo loop INDEPENDIENTE del de arriba, así que un movimiento
    -- (p. ej. "entrega") se grababa igual aunque el cambio de stock que ese
    -- mismo movimiento describe hubiera sido RECHAZADO por stockSyncEn
    -- desactualizado — dejando una fila de auditoría que describe una
    -- transición que nunca ocurrió de verdad. Se fusiona con el loop de
    -- arriba y se omite cuando el stock de ESTE producto se intentó
    -- cambiar en este mismo flush y fue rechazado (v_stock_aplicado
    -- distinto de v_stock_intentado) , el movimiento no se pierde: el
    -- cliente lo sigue reenviando en cada flush (es append-only) hasta que
    -- su stockSyncEn se ponga al día y el movimiento entre junto con un
    -- stock ya reconciliado.
    if v_stock_intentado is null or v_stock_aplicado is not distinct from v_stock_intentado then
      select ci.id into v_ci_id
        from public.catalogo_items ci
       where ci.negocio_id = v_neg_id
         and ci.modo       = 'productos'
         and ci.cleo_id    = (v_it ->> 'id');

      if v_ci_id is not null then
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
      end if;
    end if;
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
      -- NUEVO (IVA): mismo criterio que descuento/promo_venta en pedidos --
      -- nullif para no guardar un booleano/numero "a medias".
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
        -- NUEVO (IVA): mismo criterio que pedidos.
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
        -- NUEVO (IVA): mismo criterio que pedidos.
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
          metodo_pago = COALESCE(excluded.metodo_pago, pagos.metodo_pago);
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
      -- NUEVO (IVA + descuento): ventas (Servicios) no tenía ninguno de los
      -- dos conectado en modo dual -- el cliente ya los calcula/guarda en el
      -- objeto JS de la venta (guardarVentaDirecta), solo faltaba
      -- persistirlos aquí. Mismo criterio que pedidos.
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
          metodo_pago = COALESCE(excluded.metodo_pago, pagos.metodo_pago);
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
        -- NUEVO 123: mismo criterio que promo_venta -- nullif para no guardar
        -- cadena vacia, tipo_descuento restringido a los 2 valores validos.
        -- Mismo patron ya aplicado en produccion (119-add-descuento-pedidos.sql).
        nullif(v_it ->> 'descuento','')::numeric,
        case when v_it ->> 'tipoDescuento' in ('porcentaje','monto')
             then v_it ->> 'tipoDescuento' else null end,
        -- NUEVO (IVA): subtotal se guarda tal cual (base antes de IVA, YA con
        -- descuento/promo aplicados por el cliente), mismo criterio nullif.
        nullif(v_it ->> 'subtotal','')::numeric,
        coalesce((v_it ->> 'aplicaIva')::boolean,false),
        nullif(v_it ->> 'tasaIva','')::numeric,
        nullif(v_it ->> 'montoIva','')::numeric,
        -- NUEVO 141: usa la hora real del cliente (fechaCreado) en vez de
        -- depender del DEFAULT now() -- now() es constante dentro de esta
        -- transaccion, asi que un backlog de varios pedidos insertado de
        -- golpe quedaba con la misma hora para todos. Solo se intenta el
        -- cast si el texto tiene pinta de ISO-8601 (el cliente siempre
        -- manda new Date().toISOString()) -- si no, cae a now() sin
        -- lanzar excepcion. Mismo patron ya aplicado en produccion
        -- (124-fix-hora-pedidos-created-at.sql).
        case when v_it ->> 'fechaCreado' ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}'
             then (v_it ->> 'fechaCreado')::timestamptz
             else now() end
      )
      -- 116: items/estado_pedido quedan protegidos contra este flush para
      -- pedidos con inv_reservado=true — esos campos ya sólo los escriben
      -- cleo_reservar_y_crear_pedido/cleo_transicionar_pedido/
      -- cleo_editar_items_pedido, nunca una sincronización vieja de
      -- localStorage. El resto del pedido (notas, etiqueta, fechas
      -- programadas, etc.) sigue sincronizando con normalidad.
      on conflict (negocio_id, cleo_id) do update set
        cliente_id               = excluded.cliente_id,
        cotizacion_id            = excluded.cotizacion_id,
        origen_venta             = excluded.origen_venta,
        items                    = case when pedidos.inv_reservado then pedidos.items else excluded.items end,
        productos                = excluded.productos,
        cantidad                 = excluded.cantidad,
        monto_total              = excluded.monto_total,
        notas                    = excluded.notas,
        etiqueta                 = excluded.etiqueta,
        estado_pedido            = case when pedidos.inv_reservado then pedidos.estado_pedido else excluded.estado_pedido end,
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
          metodo_pago = COALESCE(excluded.metodo_pago, pagos.metodo_pago);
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
          categoria, texto, fecha, hora,
          completado, estatus, es_personalizada, origen
        )
        values (
          v_neg_id, v_rec_cleo_id, v_uuid, v_op_r_uuid, v_op_r_uuid is not null,
          v_rec_cat,
          v_sub ->> 'nota',
          nullif(v_sub ->> 'fecha','')::date,
          nullif(v_sub ->> 'hora',''),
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
          hora                  = excluded.hora,
          completado            = excluded.completado,
          estatus               = excluded.estatus,
          es_personalizada      = excluded.es_personalizada,
          origen                = excluded.origen,
          -- Aviso 2026-11-17 (v3): si fecha u hora cambian de verdad
          -- (reprogramar), el aviso ya enviado/fallido queda obsoleto -- se
          -- rearma a 'pendiente', se invalida aviso_token (un worker viejo
          -- en vuelo con el token anterior ya no podrá registrar un
          -- resultado sobre ESTE recordatorio) y se reinicia el historial
          -- de ambigüedad (aviso_intentos_ambiguos/aviso_ultimo_clasificacion)
          -- porque es una entrega NUEVA, distinta de la anterior. Si fecha
          -- y hora NO cambiaron, todo el estado del aviso se conserva tal
          -- cual -- editar solo el texto no reenvía ni borra el historial.
          aviso_estado = case
            when recordatorios.fecha is distinct from excluded.fecha
              or recordatorios.hora  is distinct from excluded.hora
            then 'pendiente' else recordatorios.aviso_estado end,
          aviso_enviado_at = case
            when recordatorios.fecha is distinct from excluded.fecha
              or recordatorios.hora  is distinct from excluded.hora
            then null else recordatorios.aviso_enviado_at end,
          aviso_wa_msg_id = case
            when recordatorios.fecha is distinct from excluded.fecha
              or recordatorios.hora  is distinct from excluded.hora
            then null else recordatorios.aviso_wa_msg_id end,
          aviso_token = case
            when recordatorios.fecha is distinct from excluded.fecha
              or recordatorios.hora  is distinct from excluded.hora
            then null else recordatorios.aviso_token end,
          aviso_ultimo_clasificacion = case
            when recordatorios.fecha is distinct from excluded.fecha
              or recordatorios.hora  is distinct from excluded.hora
            then null else recordatorios.aviso_ultimo_clasificacion end,
          aviso_intentos_ambiguos = case
            when recordatorios.fecha is distinct from excluded.fecha
              or recordatorios.hora  is distinct from excluded.hora
            then 0 else recordatorios.aviso_intentos_ambiguos end;

        -- Etapa B: reserva de cupo de notificacion al programar un aviso
        -- con hora -- nunca al reclamarlo para enviar (para que la
        -- usuaria se entere de inmediato si no hay cupo, no se quede
        -- esperando en silencio). Idempotente -- repetir esta llamada en
        -- cada sync no reserva dos veces.
        if nullif(v_sub ->> 'hora', '') is not null then
          perform public.cleo_reservar_notificacion_recordatorio(v_neg_id, v_rec_cleo_id);
        end if;
      end;
    end loop;
  end loop;

  -- ── 12b. UPSERT RECORDATORIOS GENERALES (sin cliente) ────────────────────
  -- Mismo patron que arriba, pero a nivel negocio -- nunca se ancla a
  -- ningun cliente ni se inventa uno. cliente_id va explicitamente NULL.
  for v_sub in
    select value from jsonb_array_elements(coalesce(p_data -> 'cleo_recordatorios_generales','[]'))
  loop
    declare
      v_recg_cleo_id text;
      v_recg_cat     text;
    begin
      v_recg_cleo_id := v_sub ->> 'id';
      if v_recg_cleo_id is not null and v_recg_cleo_id = any(v_del_recordatorios) then
        continue;
      end if;

      v_recg_cat := v_sub ->> 'categoria';
      if v_recg_cat is null or
         v_recg_cat not in ('pipeline','postventa','reactivacion','manual','sin_clasificar')
      then
        v_recg_cat := 'sin_clasificar';
      end if;

      insert into public.recordatorios (
        negocio_id, cleo_id, cliente_id,
        categoria, texto, fecha, hora,
        completado, estatus, es_personalizada, origen
      )
      values (
        v_neg_id, v_recg_cleo_id, null,
        v_recg_cat,
        v_sub ->> 'nota',
        nullif(v_sub ->> 'fecha','')::date,
        nullif(v_sub ->> 'hora',''),
        coalesce((v_sub ->> 'completado')::boolean, false),
        coalesce(v_sub ->> 'estatus','pendiente'),
        coalesce((v_sub ->> 'esPersonalizada')::boolean, false),
        v_sub ->> 'origen'
      )
      on conflict (negocio_id, cleo_id)
        where cleo_id is not null
      do update set
        categoria             = excluded.categoria,
        texto                 = excluded.texto,
        fecha                 = excluded.fecha,
        hora                  = excluded.hora,
        completado            = excluded.completado,
        estatus               = excluded.estatus,
        es_personalizada      = excluded.es_personalizada,
        origen                = excluded.origen,
        -- Aviso 2026-11-17 (v3): mismo rearme que en 12, incluyendo
        -- invalidar aviso_token y reiniciar el historial de ambigüedad,
        -- para recordatorios generales.
        aviso_estado = case
          when recordatorios.fecha is distinct from excluded.fecha
            or recordatorios.hora  is distinct from excluded.hora
          then 'pendiente' else recordatorios.aviso_estado end,
        aviso_enviado_at = case
          when recordatorios.fecha is distinct from excluded.fecha
            or recordatorios.hora  is distinct from excluded.hora
          then null else recordatorios.aviso_enviado_at end,
        aviso_wa_msg_id = case
          when recordatorios.fecha is distinct from excluded.fecha
            or recordatorios.hora  is distinct from excluded.hora
          then null else recordatorios.aviso_wa_msg_id end,
        aviso_token = case
          when recordatorios.fecha is distinct from excluded.fecha
            or recordatorios.hora  is distinct from excluded.hora
          then null else recordatorios.aviso_token end,
        aviso_ultimo_clasificacion = case
          when recordatorios.fecha is distinct from excluded.fecha
            or recordatorios.hora  is distinct from excluded.hora
          then null else recordatorios.aviso_ultimo_clasificacion end,
        aviso_intentos_ambiguos = case
          when recordatorios.fecha is distinct from excluded.fecha
            or recordatorios.hora  is distinct from excluded.hora
          then 0 else recordatorios.aviso_intentos_ambiguos end;

      -- Etapa B: mismo criterio que arriba, para recordatorios generales.
      if nullif(v_sub ->> 'hora', '') is not null then
        perform public.cleo_reservar_notificacion_recordatorio(v_neg_id, v_recg_cleo_id);
      end if;
    end;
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
          -- Sin id: clave compuesta completa sobre todos los campos persistidos
          --   (tipo, fecha_hora/fecha, resultado, monto, items, resumen).
          --   Dos eventos idénticos en todos esos campos son indistinguibles; se
          --   conserva exactamente uno. Esta regla NO se usa para borrar historial
          --   existente — solo evita insertar nuevas copias en cada ciclo de sync.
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
    -- NUEVO 123: promos_rapidas dentro de datos_ui, mismo patron que ya
    -- esta vigente en produccion (114-promos-rapidas-dual.sql). Aqui no
    -- existia ningun escritor de datos_ui todavia -- alertas_cerradas/
    -- etapas_vistas/streaks que cleo_dual_read ya devuelve mas abajo
    -- quedan fuera de este fix a proposito, igual que en produccion: solo
    -- se agrega lo pedido (promociones), sin ampliar el alcance.
    --
    -- NUEVO 143: onboardingListo dentro de datos_ui, mismo patron exacto
    -- que promos_rapidas arriba. Antes NO se persistia en absoluto en modo
    -- dual -- cleo_dual_read reconstruye cleo_perfil campo por campo desde
    -- columnas de negocios (ver mas abajo) y nunca incluia onboardingListo,
    -- asi que en cuanto pullUserData sobreescribia el local con el remoto
    -- (lo normal una vez que el push ya quedo confirmado), la bandera se
    -- perdia -- un reload volvia a mostrar el onboarding (R26) aunque la
    -- persona ya hubiera terminado y vinculado WhatsApp de verdad. No es
    -- un problema de sincronizacion ni de perdida de datos reales: el
    -- vinculo, el consentimiento de avisos y las cuotas nunca dependen de
    -- esto, solo la pantalla que se muestra al volver a entrar.
    datos_ui        = coalesce(datos_ui, '{}'::jsonb) ||
                      jsonb_build_object(
                        'promos_rapidas',   coalesce(p_data -> 'cleo_promos_rapidas', '[]'::jsonb),
                        'onboardingListo',  coalesce(p_data -> 'cleo_perfil' -> 'onboardingListo', 'false'::jsonb)
                      )
  where id = v_neg_id;

  -- ── 15. SYNC MARKER ──────────────────────────────────────────────────────
  -- En modo dual las tablas relacionales son la fuente de verdad.
  -- El trigger trg_user_data_schema_ver rechaza cualquier escritura a user_data
  -- cuando schema_ver='dual', así que se usa el updated_at bloqueado en el
  -- paso 3 como marca de sincronización en vez de actualizar el blob.
  -- Cuando user_data no existe (usuarios dual sin blob previo, o después de
  -- cleo_dual_reset), se retorna null para que ultimoUpdatedAt permanezca null
  -- y cada flush siguiente también pase p_ultimo_updated_at=null, evitando
  -- el conflicto en el que user_data no existe pero se pasa un timestamp.
  v_new_updated_at := v_ud_updated_at;

  -- ── 16. RETORNAR ─────────────────────────────────────────────────────────
  return jsonb_build_object(
    'estado',              'ok',
    'updated_at',          v_new_updated_at,
    'historial_conflictos', v_hist_conflictos,
    'conflictos_stock',     v_conflictos_stock
  );

exception when others then
  raise;

end;
$function$

;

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
         n.moneda, n.productos, n.config, n.datos_ui, n.zona_horaria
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
      'direccion',           coalesce(v_neg.config ->> 'direccion',          ''),
      'zonaHoraria',         v_neg.zona_horaria,
      -- NUEVO 143: onboardingListo faltaba por completo en esta
      -- reconstruccion -- ver comentario junto al escritor en
      -- cleo_dual_flush (143-persistir-onboarding-listo-dual.sql).
      'onboardingListo',     coalesce(v_neg.datos_ui -> 'onboardingListo', 'false'::jsonb)
    ),
    'cleo_alertas_cerradas',   coalesce(v_neg.datos_ui -> 'alertas_cerradas', '[]'),
    'cleo_etapas_vistas',      coalesce(v_neg.datos_ui -> 'etapas_vistas',    '[]'),
    'cleo_streak_accion_serv', v_neg.datos_ui -> 'streak_serv',
    'cleo_streak_accion_prod', v_neg.datos_ui -> 'streak_prod',
    -- NUEVO 123: devolver promos_rapidas desde datos_ui, mismo patron que
    -- alertas_cerradas/etapas_vistas arriba y que produccion ya usa.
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
            -- 116: marca de versión del stock , sin esto, cleo_dual_flush
            -- rechazaría como "conflicto" la primerísima edición de stock
            -- de cada sesión, porque el navegador nunca sabría contra qué
            -- comparar.
            'stockSyncEn',      ci.stock_actualizado_en,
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
                    'hora',            r.hora,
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
    -- Entrega 2: recordatorios "generales" (sin cliente, ej. tareas propias
    -- del negocio) -- viven en la misma tabla con cliente_id NULL, pero no
    -- pueden anidarse bajo ningun cliente. Se exponen aparte para no
    -- perderlos en la sincronizacion.
    'cleo_recordatorios_generales',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',              r.cleo_id,
            'categoria',       r.categoria,
            'nota',            r.texto,
            'fecha',           r.fecha,
            'hora',            r.hora,
            'completado',      r.completado,
            'estatus',         r.estatus,
            'esPersonalizada', r.es_personalizada,
            'origen',          r.origen
          ) order by r.fecha)
         from public.recordatorios r
        where r.negocio_id = v_neg_id and r.cliente_id is null),
        '[]'::jsonb
      ),
    -- CAMBIO 29: oportunidades con campos multi-op
    -- CAMBIO 32: etapa mapeada snake_case → title-case (cleo_etapa_to_ui)
    'cleo_oportunidades',
      coalesce(
        (select jsonb_agg(jsonb_build_object(
            'id',              o.cleo_id,
            'clienteId',       public.cleo_id_to_json(c_o.cleo_id),
            'modo',            o.modo,
            'titulo',          o.titulo,
            'estatus',         o.estatus,
            'etapa',           public.cleo_etapa_to_ui(o.etapa),
            -- CAMBIO 29: cotizacionId — cleo_id de la cotización activa vinculada
            'cotizacionId',    (
              select ct_op.cleo_id
                from public.cotizaciones ct_op
               where ct_op.oportunidad_id = o.id
                 and ct_op.negocio_id     = o.negocio_id
                 and ct_op.estatus        in ('Pendiente','Aceptada')
               order by ct_op.created_at desc
               limit 1
            ),
            -- CAMBIO 29: fechaCreacion — fecha de creación de la oportunidad
            'fechaCreacion',   o.fecha,
            'fecha',           o.fecha,
            'fechaEtapa',      o.fecha_etapa,
            -- CAMBIO 29: ultimoContacto
            'ultimoContacto',  o.ultimo_contacto,
            'fechaCierre',     o.fecha_cierre,
            'motivoCierre',    o.motivo_cierre,
            'origenMigracion', o.origen_migracion,
            -- CAMBIO 29: recordatorios vacío en Fase 1 (viven en c.recordatorios)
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
            -- CAMBIO 56: fechaHoraCreacion nunca se devolvía , cotizaciones no
            -- tiene columna dedicada, se usa created_at como mejor aproximación.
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
            -- CAMBIO 56: fecha_hora existía en la tabla pero nunca se leía
            -- (ni se escribía, ver UPSERT VENTAS más abajo).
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
            -- CAMBIO 56: fechaCreado nunca se devolvía , pedidos no tiene columna
            -- dedicada, se usa created_at. Esto es lo que alimenta la hora de venta
            -- en "Ventas por día" de Eventos y "A qué hora vendiste" de Resumen.
            'fechaCreado',         pd.created_at,
            'configPostVenta', case
              when pd.postv_pago is not null or pd.postv_seguimiento is not null
              then jsonb_build_object('pago', pd.postv_pago,
                     'seguimiento', case when pd.postv_seguimiento='ok' then 'resuelto' else pd.postv_seguimiento end)
              else null end,
            'eventoId',        pd.evento_id,
            'promoVenta',      pd.promo_venta,
            -- 116: sin esto, invReservado se pierde en cada reload , CLEO.jsx
            -- cae de vuelta al camino local legado para entrega/cancelación
            -- de un pedido que el servidor SÍ sigue gestionando como
            -- protegido (items/estado_pedido ya no pasan por el flush),
            -- dejando el cambio local atrapado sin persistir nunca.
            'invReservado',    pd.inv_reservado,
            -- NUEVO 123: descuento/tipoDescuento, mismo patron que promoVenta
            -- arriba y que produccion ya usa (119-add-descuento-pedidos.sql).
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
    -- CAMBIO 40: eventos desde tablas relacionales (antes era blob passthrough)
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
                    -- CAMBIO 55: eventos_productos no guarda tieneInventario (no hay
                    -- columna para eso) , se deriva en vivo del catálogo actual. Antes
                    -- esta clave faltaba por completo, así que en JS !ep.tieneInventario
                    -- siempre daba true tras cualquier sync en dual, aunque el producto
                    -- sí tuviera inventario activo en el catálogo.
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
$function$

;
