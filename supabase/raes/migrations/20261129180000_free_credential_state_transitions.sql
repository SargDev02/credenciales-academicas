begin;

alter table public.credencial_eventos drop constraint credencial_eventos_tipo_evento_check;
alter table public.credencial_eventos add constraint credencial_eventos_tipo_evento_check
  check (tipo_evento in ('REGISTRADA','CORREGIDA','REVOCADA','ANULADA','REACTIVADA'));

create table public.reglas_revision_academica (
 id smallint primary key check (id = 1),
 transiciones_libres_desde timestamptz not null default now()
);
insert into public.reglas_revision_academica(id) values (1);
alter table public.reglas_revision_academica enable row level security;
revoke all on public.reglas_revision_academica from public, anon, authenticated;
grant select on public.reglas_revision_academica to service_role;

create or replace function public.corregir_credencial(
  p_integracion_id uuid,
  p_request_id varchar,
  p_idempotency_key varchar,
  p_request_hash varchar,
  p_codigo_origen varchar,
  p_motivo text,
  p_ocurrido_at timestamptz,
  p_programa_codigo_origen varchar,
  p_sede_codigo_origen varchar,
  p_tipo varchar,
  p_categoria varchar,
  p_titulo varchar,
  p_descripcion text,
  p_fecha_emision date,
  p_fecha_grado date,
  p_numero_acta varchar,
  p_numero_folio varchar,
  p_numero_libro varchar,
  p_documento_hash_sha256 varchar,
  p_payload_original jsonb
)
returns table (
  operacion_id uuid,
  credencial_id uuid,
  codigo_raes varchar,
  numero_version integer,
  estado_actual varchar,
  replayed boolean
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_institucion_id uuid;
  v_programa_id uuid;
  v_sede_id uuid;
  v_operacion public.operaciones_api%rowtype;
  v_credencial public.credenciales%rowtype;
  v_version_id uuid;
  v_nueva_version integer;
  v_replay_version integer;
begin
  if p_request_id is null or btrim(p_request_id) = '' then
    raise exception using errcode = 'P0001', message = 'RAES_REQUEST_ID_REQUIRED';
  end if;

  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then
    raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_KEY_REQUIRED';
  end if;

  if p_request_hash is null or length(p_request_hash) <> 64 then
    raise exception using errcode = 'P0001', message = 'RAES_REQUEST_HASH_INVALID';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('idem:' || p_integracion_id::text || ':' || p_idempotency_key, 0)
  );
  perform pg_advisory_xact_lock(
    hashtextextended('req:' || p_integracion_id::text || ':' || p_request_id, 0)
  );

  select ii.institucion_id
    into v_institucion_id
  from public.integraciones_institucionales ii
  where ii.id = p_integracion_id
    and ii.estado = 'ACTIVA';

  if v_institucion_id is null then
    raise exception using errcode = 'P0001', message = 'RAES_INTEGRATION_NOT_ACTIVE';
  end if;

  select oa.*
    into v_operacion
  from public.operaciones_api oa
  where oa.integracion_id = p_integracion_id
    and oa.idempotency_key = p_idempotency_key
  for update;

  if found then
    if v_operacion.request_hash <> p_request_hash then
      raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_CONFLICT';
    end if;

    if v_operacion.tipo_operacion <> 'CREDENTIAL_CORRECT' then
      raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_OPERATION_CONFLICT';
    end if;

    if v_operacion.estado = 'COMPLETADA' and v_operacion.credencial_id is not null then
      select c.*
        into v_credencial
      from public.credenciales c
      where c.id = v_operacion.credencial_id;

      if not found then
        raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_RESULT_MISSING';
      end if;

      v_replay_version := coalesce(
        nullif(v_operacion.metadata ->> 'numero_version', '')::integer,
        v_credencial.version_actual
      );

      return query
      select
        v_operacion.id,
        v_credencial.id,
        v_credencial.codigo_raes,
        v_replay_version,
        v_credencial.estado_actual,
        true;
      return;
    end if;

    raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_IN_PROGRESS';
  end if;

  if exists (
    select 1
    from public.operaciones_api oa
    where oa.integracion_id = p_integracion_id
      and oa.request_id = p_request_id
  ) then
    raise exception using errcode = 'P0001', message = 'RAES_REQUEST_ID_CONFLICT';
  end if;

  select c.*
    into v_credencial
  from public.credenciales c
  where c.institucion_id = v_institucion_id
    and c.codigo_origen = p_codigo_origen
  for update;

  if not found then
    raise exception using errcode = 'P0001', message = 'RAES_CREDENTIAL_NOT_FOUND';
  end if;


  if p_programa_codigo_origen is not null then
    select p.id
      into v_programa_id
    from public.programas p
    where p.institucion_id = v_institucion_id
      and p.codigo_origen = p_programa_codigo_origen;

    if v_programa_id is null then
      raise exception using errcode = 'P0001', message = 'RAES_PROGRAM_NOT_FOUND';
    end if;
  end if;

  if p_sede_codigo_origen is not null then
    select s.id
      into v_sede_id
    from public.sedes s
    where s.institucion_id = v_institucion_id
      and s.codigo_origen = p_sede_codigo_origen;

    if v_sede_id is null then
      raise exception using errcode = 'P0001', message = 'RAES_CAMPUS_NOT_FOUND';
    end if;
  end if;

  insert into public.operaciones_api (
    integracion_id,
    request_id,
    idempotency_key,
    tipo_operacion,
    request_hash,
    estado,
    credencial_id,
    metadata
  )
  values (
    p_integracion_id,
    p_request_id,
    p_idempotency_key,
    'CREDENTIAL_CORRECT',
    p_request_hash,
    'PROCESANDO',
    v_credencial.id,
    jsonb_build_object('codigo_origen', p_codigo_origen)
  )
  returning * into v_operacion;

  v_nueva_version := v_credencial.version_actual + 1;

  update public.credenciales
  set
    programa_id = v_programa_id,
    sede_id = v_sede_id,
    tipo = p_tipo,
    categoria = p_categoria,
    version_actual = v_nueva_version,
    updated_at = now()
  where id = v_credencial.id
  returning * into v_credencial;

  insert into public.credencial_versiones (
    credencial_id,
    numero_version,
    programa_id,
    sede_id,
    tipo,
    categoria,
    titulo,
    descripcion,
    fecha_emision,
    fecha_grado,
    estado_reportado,
    numero_acta,
    numero_folio,
    numero_libro,
    documento_hash_sha256,
    payload_original,
    payload_hash_sha256,
    registrada_por_integracion_id
  )
  values (
    v_credencial.id,
    v_nueva_version,
    v_programa_id,
    v_sede_id,
    p_tipo,
    p_categoria,
    p_titulo,
    p_descripcion,
    p_fecha_emision,
    p_fecha_grado,
    v_credencial.estado_actual,
    p_numero_acta,
    p_numero_folio,
    p_numero_libro,
    p_documento_hash_sha256,
    p_payload_original,
    p_request_hash,
    p_integracion_id
  )
  returning id into v_version_id;

  insert into public.credencial_eventos (
    credencial_id,
    version_id,
    tipo_evento,
    motivo,
    metadata,
    integracion_id,
    ocurrido_at
  )
  values (
    v_credencial.id,
    v_version_id,
    'CORREGIDA',
    p_motivo,
    jsonb_build_object(
      'request_id', p_request_id,
      'idempotency_key', p_idempotency_key
    ),
    p_integracion_id,
    p_ocurrido_at
  );

  update public.operaciones_api
  set
    estado = 'COMPLETADA',
    codigo_http = 200,
    completed_at = now(),
    metadata = metadata || jsonb_build_object(
      'numero_version', v_nueva_version,
      'codigo_raes', v_credencial.codigo_raes
    )
  where id = v_operacion.id
  returning * into v_operacion;

  return query
  select
    v_operacion.id,
    v_credencial.id,
    v_credencial.codigo_raes,
    v_nueva_version,
    v_credencial.estado_actual,
    false;
end;
$$;

create or replace function public.transicionar_estado_credencial(
  p_integracion_id uuid,
  p_request_id varchar,
  p_idempotency_key varchar,
  p_request_hash varchar,
  p_operacion varchar,
  p_codigo_origen varchar,
  p_motivo text,
  p_ocurrido_at timestamptz,
  p_payload_original jsonb
)
returns table (
  operacion_id uuid,
  credencial_id uuid,
  codigo_raes varchar,
  numero_version integer,
  estado_actual varchar,
  replayed boolean
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_institucion_id uuid;
  v_operacion public.operaciones_api%rowtype;
  v_credencial public.credenciales%rowtype;
  v_version_actual public.credencial_versiones%rowtype;
  v_version_id uuid;
  v_nueva_version integer;
  v_estado_destino varchar;
  v_tipo_evento varchar;
  v_replay_version integer;
begin
  if p_request_id is null or btrim(p_request_id) = '' then
    raise exception using errcode = 'P0001', message = 'RAES_REQUEST_ID_REQUIRED';
  end if;

  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then
    raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_KEY_REQUIRED';
  end if;

  if p_request_hash is null or length(p_request_hash) <> 64 then
    raise exception using errcode = 'P0001', message = 'RAES_REQUEST_HASH_INVALID';
  end if;

  if p_operacion = 'CREDENTIAL_REVOKE' then
    v_estado_destino := 'REVOCADA';
    v_tipo_evento := 'REVOCADA';
  elsif p_operacion = 'CREDENTIAL_ANNUL' then
    v_estado_destino := 'ANULADA';
    v_tipo_evento := 'ANULADA';
  elsif p_operacion = 'CREDENTIAL_REACTIVATE' then
    v_estado_destino := 'VIGENTE';
    v_tipo_evento := 'REACTIVADA';
  else
    raise exception using errcode = 'P0001', message = 'RAES_INVALID_STATE_OPERATION';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('idem:' || p_integracion_id::text || ':' || p_idempotency_key, 0)
  );
  perform pg_advisory_xact_lock(
    hashtextextended('req:' || p_integracion_id::text || ':' || p_request_id, 0)
  );

  select ii.institucion_id
    into v_institucion_id
  from public.integraciones_institucionales ii
  where ii.id = p_integracion_id
    and ii.estado = 'ACTIVA';

  if v_institucion_id is null then
    raise exception using errcode = 'P0001', message = 'RAES_INTEGRATION_NOT_ACTIVE';
  end if;

  select oa.*
    into v_operacion
  from public.operaciones_api oa
  where oa.integracion_id = p_integracion_id
    and oa.idempotency_key = p_idempotency_key
  for update;

  if found then
    if v_operacion.request_hash <> p_request_hash then
      raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_CONFLICT';
    end if;

    if v_operacion.tipo_operacion <> p_operacion then
      raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_OPERATION_CONFLICT';
    end if;

    if v_operacion.estado = 'COMPLETADA' and v_operacion.credencial_id is not null then
      select c.*
        into v_credencial
      from public.credenciales c
      where c.id = v_operacion.credencial_id;

      if not found then
        raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_RESULT_MISSING';
      end if;

      v_replay_version := coalesce(
        nullif(v_operacion.metadata ->> 'numero_version', '')::integer,
        v_credencial.version_actual
      );

      return query
      select
        v_operacion.id,
        v_credencial.id,
        v_credencial.codigo_raes,
        v_replay_version,
        v_estado_destino,
        true;
      return;
    end if;

    raise exception using errcode = 'P0001', message = 'RAES_IDEMPOTENCY_IN_PROGRESS';
  end if;

  if exists (
    select 1
    from public.operaciones_api oa
    where oa.integracion_id = p_integracion_id
      and oa.request_id = p_request_id
  ) then
    raise exception using errcode = 'P0001', message = 'RAES_REQUEST_ID_CONFLICT';
  end if;

  select c.*
    into v_credencial
  from public.credenciales c
  where c.institucion_id = v_institucion_id
    and c.codigo_origen = p_codigo_origen
  for update;

  if not found then
    raise exception using errcode = 'P0001', message = 'RAES_CREDENTIAL_NOT_FOUND';
  end if;

  if v_credencial.estado_actual = v_estado_destino then
    raise exception using errcode = 'P0001', message = 'RAES_CREDENTIAL_NOT_TRANSITIONABLE';
  end if;

  select cv.*
    into v_version_actual
  from public.credencial_versiones cv
  where cv.credencial_id = v_credencial.id
    and cv.numero_version = v_credencial.version_actual;

  if not found then
    raise exception using errcode = 'P0001', message = 'RAES_CURRENT_VERSION_NOT_FOUND';
  end if;

  insert into public.operaciones_api (
    integracion_id,
    request_id,
    idempotency_key,
    tipo_operacion,
    request_hash,
    estado,
    credencial_id,
    metadata
  )
  values (
    p_integracion_id,
    p_request_id,
    p_idempotency_key,
    p_operacion,
    p_request_hash,
    'PROCESANDO',
    v_credencial.id,
    jsonb_build_object('codigo_origen', p_codigo_origen)
  )
  returning * into v_operacion;

  v_nueva_version := v_credencial.version_actual + 1;

  if v_estado_destino = 'REVOCADA' then
    update public.credenciales set estado_actual='REVOCADA', version_actual=v_nueva_version,
      revocada_at=p_ocurrido_at, motivo_revocacion=p_motivo, anulada_at=null, motivo_anulacion=null, updated_at=now()
    where id=v_credencial.id returning * into v_credencial;
  elsif v_estado_destino = 'ANULADA' then
    update public.credenciales set estado_actual='ANULADA', version_actual=v_nueva_version,
      revocada_at=null, motivo_revocacion=null, anulada_at=p_ocurrido_at, motivo_anulacion=p_motivo, updated_at=now()
    where id=v_credencial.id returning * into v_credencial;
  else
    update public.credenciales set estado_actual='VIGENTE', version_actual=v_nueva_version,
      revocada_at=null, motivo_revocacion=null, anulada_at=null, motivo_anulacion=null, updated_at=now()
    where id=v_credencial.id returning * into v_credencial;
  end if;

  insert into public.credencial_versiones (
    credencial_id,
    numero_version,
    programa_id,
    sede_id,
    tipo,
    categoria,
    titulo,
    descripcion,
    fecha_emision,
    fecha_grado,
    estado_reportado,
    numero_acta,
    numero_folio,
    numero_libro,
    documento_path,
    documento_hash_sha256,
    payload_original,
    payload_hash_sha256,
    registrada_por_integracion_id
  )
  values (
    v_credencial.id,
    v_nueva_version,
    v_version_actual.programa_id,
    v_version_actual.sede_id,
    v_version_actual.tipo,
    v_version_actual.categoria,
    v_version_actual.titulo,
    v_version_actual.descripcion,
    v_version_actual.fecha_emision,
    v_version_actual.fecha_grado,
    v_estado_destino,
    v_version_actual.numero_acta,
    v_version_actual.numero_folio,
    v_version_actual.numero_libro,
    v_version_actual.documento_path,
    v_version_actual.documento_hash_sha256,
    p_payload_original,
    p_request_hash,
    p_integracion_id
  )
  returning id into v_version_id;

  insert into public.credencial_eventos (
    credencial_id,
    version_id,
    tipo_evento,
    motivo,
    metadata,
    integracion_id,
    ocurrido_at
  )
  values (
    v_credencial.id,
    v_version_id,
    v_tipo_evento,
    p_motivo,
    jsonb_build_object(
      'request_id', p_request_id,
      'idempotency_key', p_idempotency_key
    ),
    p_integracion_id,
    p_ocurrido_at
  );

  update public.operaciones_api
  set
    estado = 'COMPLETADA',
    codigo_http = 200,
    completed_at = now(),
    metadata = metadata || jsonb_build_object(
      'numero_version', v_nueva_version,
      'codigo_raes', v_credencial.codigo_raes,
      'estado', v_estado_destino
    )
  where id = v_operacion.id
  returning * into v_operacion;

  return query
  select
    v_operacion.id,
    v_credencial.id,
    v_credencial.codigo_raes,
    v_nueva_version,
    v_credencial.estado_actual,
    false;
end;
$$;

create or replace function public.academic_review_record(p_integration uuid, p_entity text, p_key text, p_person text, p_code text, p_payload jsonb, p_updated timestamptz)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
 v_inst uuid; v_head public.origenes_revision_academica%rowtype; v_old public.solicitudes_revision_academica%rowtype;
 v_current jsonb; v_fp text; v_cfp text; v_id uuid:=gen_random_uuid(); v_seq bigint; v_type text;
begin
 select institucion_id into strict v_inst from public.integraciones_institucionales where id=p_integration and estado='ACTIVA';
 perform public.academic_review_lock(v_inst);
 if not exists(select 1 from public.cortes_revision_academica where institucion_id=v_inst) then raise exception 'REVIEW_BASELINE_REQUIRED'; end if;
 v_fp:=public.academic_review_fingerprint(v_inst,p_entity,p_key,p_payload);
 v_current:=public.academic_review_current(v_inst,p_entity,case when p_entity='CREDENCIAL' then p_code else p_key end,p_person);
 if p_entity='CREDENCIAL' and v_current <> '{}' then v_current:=jsonb_set(v_current,'{identificadorOrigen}',to_jsonb(p_key)); end if;
 v_cfp:=public.academic_review_fingerprint(v_inst,p_entity,p_key,v_current);
 select * into v_head from public.origenes_revision_academica where institucion_id=v_inst and entidad_tipo=p_entity and identificador_origen=p_key for update;
 if p_entity='CREDENCIAL' and v_head.recurso_raes_id is not null and not exists(select 1 from public.credenciales where id=v_head.recurso_raes_id and institucion_id=v_inst and codigo_origen=p_code) then raise exception 'REVIEW_SOURCE_IDENTITY_CONFLICT'; end if;
 if v_head.solicitud_actual_id is not null then select * into v_old from public.solicitudes_revision_academica where id=v_head.solicitud_actual_id for update; end if;
 if v_head.source_updated_at is not null and p_updated is not null and p_updated<v_head.source_updated_at then raise exception 'REVIEW_SOURCE_STALE'; end if;
 if v_head.fingerprint=v_fp then
   if v_old.estado='PENDIENTE' then
     if v_old.fingerprint_canonico=v_cfp then
       update public.origenes_revision_academica set source_updated_at=greatest(source_updated_at,p_updated) where institucion_id=v_inst and entidad_tipo=p_entity and identificador_origen=p_key;
       return jsonb_build_object('id',v_old.id,'estado',v_old.estado,'nueva',false);
     end if;
   elsif public.academic_review_content(v_current)=public.academic_review_content(p_payload)
      or (v_old.estado='RECHAZADA' and v_old.fingerprint=v_fp and v_old.revisada_at>=(select transiciones_libres_desde from public.reglas_revision_academica where id=1)) then
     update public.origenes_revision_academica set source_updated_at=greatest(source_updated_at,p_updated) where institucion_id=v_inst and entidad_tipo=p_entity and identificador_origen=p_key;
     return jsonb_build_object('id',v_old.id,'estado',v_old.estado,'nueva',false);
   end if;
 end if;
 v_seq:=coalesce(v_head.secuencia,0)+1;
 v_type:=case when p_entity='ESTUDIANTE' then case when v_current='{}' then 'NUEVO_ESTUDIANTE' else 'ACTUALIZACION_ESTUDIANTE' end else case when v_current='{}' then 'NUEVA_CREDENCIAL' else 'ACTUALIZACION_CREDENCIAL' end end;
 if v_old.estado='PENDIENTE' then
   update public.solicitudes_revision_academica set estado='SUPERSEDIDA',superseded_by_id=v_id where id=v_old.id;
   insert into public.auditoria(actor_tipo,actor_id,accion,recurso_tipo,recurso_id,metadata) values('INTEGRACION',p_integration,'ACADEMIC_REVIEW_SUPERSEDED','REVISION_ACADEMICA',v_old.id,jsonb_build_object('sucesora',v_id));
 end if;
 insert into public.solicitudes_revision_academica(id,institucion_id,integracion_id,tipo,entidad_tipo,identificador_origen,persona_identificador_origen,credencial_codigo_origen,fingerprint,fingerprint_canonico,secuencia,source_updated_at,payload_propuesto,cambios_detectados,supersedes_id)
 values(v_id,v_inst,p_integration,v_type,p_entity,p_key,p_person,p_code,v_fp,v_cfp,v_seq,p_updated,p_payload,public.academic_review_changes(v_current,p_payload),case when v_old.estado='PENDIENTE' then v_old.id else null end);
 insert into public.origenes_revision_academica(institucion_id,entidad_tipo,identificador_origen,fingerprint,source_updated_at,secuencia,solicitud_actual_id)
 values(v_inst,p_entity,p_key,v_fp,p_updated,v_seq,v_id)
 on conflict (institucion_id,entidad_tipo,identificador_origen) do update set fingerprint=excluded.fingerprint,source_updated_at=excluded.source_updated_at,secuencia=excluded.secuencia,solicitud_actual_id=excluded.solicitud_actual_id;
 insert into public.auditoria(actor_tipo,actor_id,accion,recurso_tipo,recurso_id,metadata) values('INTEGRACION',p_integration,'ACADEMIC_REVIEW_SUBMITTED','REVISION_ACADEMICA',v_id,jsonb_build_object('tipo',v_type,'secuencia',v_seq));
 return jsonb_build_object('id',v_id,'estado','PENDIENTE','nueva',true);
end $$;

create or replace function public.academic_review_apply_credential(p_request public.solicitudes_revision_academica, p_credential jsonb) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
 v_input jsonb:=p_credential->'contenido'; v_program jsonb:=p_credential->'programa'; v_campus jsonb:=p_credential->'sede'; v_relation jsonb:=p_credential->'relacion';
 v_old jsonb; v_current public.credenciales%rowtype; v_person uuid; v_program_id uuid; v_campus_id uuid; v_key text; v_hash text; v_reason text; v_result record;
begin
 select persona_id into v_person from public.persona_fuentes where institucion_id=p_request.institucion_id and identificador_origen=v_input->>'personaIdentificadorOrigen';
 if v_person is null then raise exception 'REVIEW_PERSON_REQUIRED'; end if;
 select * into v_current from public.credenciales where institucion_id=p_request.institucion_id and codigo_origen=v_input->>'codigoOrigen' for update;
 v_old:=public.academic_review_current(p_request.institucion_id,'CREDENCIAL',v_input->>'codigoOrigen',v_input->>'personaIdentificadorOrigen');
 if v_current.id is not null then
  if v_current.persona_id<>v_person then raise exception 'REVIEW_IDENTITY_CHANGE_BLOCKED'; end if;
 end if;
 insert into public.programas(institucion_id,codigo_origen,codigo_snies,nombre,nivel_formacion,modalidad,facultad,estado)
 values(p_request.institucion_id,v_program->>'codigoOrigen',v_program->>'codigoSnies',v_program->>'nombre',v_program->>'nivelFormacion',v_program->>'modalidad',v_program->>'facultad',v_program->>'estado')
 on conflict (institucion_id,codigo_origen) do update set codigo_snies=excluded.codigo_snies,nombre=excluded.nombre,nivel_formacion=excluded.nivel_formacion,modalidad=excluded.modalidad,facultad=excluded.facultad,estado=excluded.estado
 where (programas.codigo_snies,programas.nombre,programas.nivel_formacion,programas.modalidad,programas.facultad,programas.estado) is distinct from (excluded.codigo_snies,excluded.nombre,excluded.nivel_formacion,excluded.modalidad,excluded.facultad,excluded.estado) returning id into v_program_id;
 if v_program_id is null then select id into strict v_program_id from public.programas where institucion_id=p_request.institucion_id and codigo_origen=v_program->>'codigoOrigen'; end if;
 insert into public.sedes(institucion_id,codigo_origen,nombre,departamento,municipio,direccion,estado)
 values(p_request.institucion_id,v_campus->>'codigoOrigen',v_campus->>'nombre',v_campus->>'departamento',v_campus->>'municipio',v_campus->>'direccion',v_campus->>'estado')
 on conflict (institucion_id,codigo_origen) do update set nombre=excluded.nombre,departamento=excluded.departamento,municipio=excluded.municipio,direccion=excluded.direccion,estado=excluded.estado
 where (sedes.nombre,sedes.departamento,sedes.municipio,sedes.direccion,sedes.estado) is distinct from (excluded.nombre,excluded.departamento,excluded.municipio,excluded.direccion,excluded.estado) returning id into v_campus_id;
 if v_campus_id is null then select id into strict v_campus_id from public.sedes where institucion_id=p_request.institucion_id and codigo_origen=v_campus->>'codigoOrigen'; end if;
 insert into public.programa_sede(programa_id,sede_id,jornada,modalidad,estado) values(v_program_id,v_campus_id,v_relation->>'jornada',v_relation->>'modalidad',v_relation->>'estado')
 on conflict (programa_id,sede_id) do update set jornada=excluded.jornada,modalidad=excluded.modalidad,estado=excluded.estado
 where (programa_sede.jornada,programa_sede.modalidad,programa_sede.estado) is distinct from (excluded.jornada,excluded.modalidad,excluded.estado);
 v_hash:=encode(sha256(convert_to(public.academic_review_canonical(p_credential),'UTF8')),'hex');
 v_key:='review:'||p_request.id::text||':'||encode(sha256(convert_to(p_credential->>'identificadorOrigen','UTF8')),'hex');
 v_reason:=p_request.motivo_decision;
 if v_current.id is null then
  select * into v_result from public.registrar_credencial_inicial(p_request.integracion_id, (v_key||':new')::varchar,(v_key||':new')::varchar,v_hash::varchar,
   (v_input->>'personaIdentificadorOrigen')::varchar,(v_input->>'programaCodigoOrigen')::varchar,(v_input->>'sedeCodigoOrigen')::varchar,(v_input->>'codigoOrigen')::varchar,
   (v_input->>'tipo')::varchar,(v_input->>'categoria')::varchar,(v_input->>'titulo')::varchar,v_input->>'descripcion',(v_input->>'fechaEmision')::date,(v_input->>'fechaGrado')::date,(v_input->>'numeroActa')::varchar,(v_input->>'numeroFolio')::varchar,(v_input->>'numeroLibro')::varchar,(v_input->>'documentoHashSha256')::varchar,p_credential||jsonb_build_object('revisionId',p_request.id));
  select * into strict v_current from public.credenciales where id=v_result.credencial_id;
 elsif (v_old->'contenido') is distinct from v_input or v_old->'programa' is distinct from v_program or v_old->'sede' is distinct from v_campus or v_old->'relacion' is distinct from v_relation then
  perform public.corregir_credencial(p_request.integracion_id,(v_key||':edit')::varchar,(v_key||':edit')::varchar,v_hash::varchar,(v_input->>'codigoOrigen')::varchar,v_reason,now(),
   (v_input->>'programaCodigoOrigen')::varchar,(v_input->>'sedeCodigoOrigen')::varchar,(v_input->>'tipo')::varchar,(v_input->>'categoria')::varchar,(v_input->>'titulo')::varchar,v_input->>'descripcion',(v_input->>'fechaEmision')::date,(v_input->>'fechaGrado')::date,(v_input->>'numeroActa')::varchar,(v_input->>'numeroFolio')::varchar,(v_input->>'numeroLibro')::varchar,(v_input->>'documentoHashSha256')::varchar,p_credential||jsonb_build_object('revisionId',p_request.id));
 end if;
 if p_credential->>'estado' is distinct from v_current.estado_actual then
  perform public.transicionar_estado_credencial(p_request.integracion_id,(v_key||':state')::varchar,(v_key||':state')::varchar,v_hash::varchar,
   (case p_credential->>'estado' when 'REVOCADA' then 'CREDENTIAL_REVOKE' when 'ANULADA' then 'CREDENTIAL_ANNUL' else 'CREDENTIAL_REACTIVATE' end)::varchar,(v_input->>'codigoOrigen')::varchar,v_reason,now(),jsonb_build_object('revisionId',p_request.id,'estado',p_credential->>'estado'));
 end if;
 return v_current.id;
end $$;

create or replace function public.obtener_revision_academica(p_admin_id uuid, p_solicitud_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_r public.solicitudes_revision_academica%rowtype; v_actual jsonb; v_blocks jsonb:='[]'; v_name text; v_result jsonb;
begin
 perform 1 from public.perfiles_admin where id=p_admin_id and estado='ACTIVO' and rol in ('ADMIN','SUPERADMIN','AUDITOR') for share;
 if not found then raise exception 'REVIEW_FORBIDDEN'; end if;
 select * into v_r from public.solicitudes_revision_academica where id=p_solicitud_id;
 if not found then raise exception 'REVIEW_NOT_FOUND'; end if;
 select nombre into v_name from public.instituciones where id=v_r.institucion_id;
 v_actual:=public.academic_review_current(v_r.institucion_id,v_r.entidad_tipo,case when v_r.entidad_tipo='CREDENCIAL' then v_r.credencial_codigo_origen else v_r.identificador_origen end,v_r.persona_identificador_origen);
 if v_r.entidad_tipo='CREDENCIAL' and v_actual<>'{}' then v_actual:=jsonb_set(v_actual,'{identificadorOrigen}',to_jsonb(v_r.identificador_origen)); end if;
 if v_r.entidad_tipo='ESTUDIANTE' and v_actual<>'{}' and (v_actual#>>'{persona,tipoDocumento}' is distinct from v_r.payload_propuesto#>>'{persona,tipoDocumento}' or v_actual#>>'{persona,numeroDocumento}' is distinct from v_r.payload_propuesto#>>'{persona,numeroDocumento}') then v_blocks:=v_blocks||'"CAMBIO_IDENTIDAD"'::jsonb; end if;
 if v_r.estado='PENDIENTE' and public.academic_review_fingerprint(v_r.institucion_id,v_r.entidad_tipo,v_r.identificador_origen,v_actual)<>v_r.fingerprint_canonico then v_blocks:=v_blocks||'"CANONICO_MODIFICADO"'::jsonb; end if;
 v_result:=jsonb_build_object('data',jsonb_build_object('id',v_r.id,'institucion',jsonb_build_object('id',v_r.institucion_id,'nombre',v_name),'tipo',v_r.tipo,'estado',v_r.estado,'identificadorOrigen',v_r.identificador_origen,'personaIdentificadorOrigen',v_r.persona_identificador_origen,'credencialCodigoOrigen',v_r.credencial_codigo_origen,'detectadaAt',v_r.detectada_at,'revisadaAt',v_r.revisada_at,'motivoDecision',v_r.motivo_decision,'actual',v_actual,'propuesto',v_r.payload_propuesto,'cambios',public.academic_review_changes(v_actual,v_r.payload_propuesto),'bloqueos',v_blocks));
 insert into public.auditoria(actor_tipo,actor_id,accion,recurso_tipo,recurso_id,metadata) values('ADMIN',p_admin_id,'ACADEMIC_REVIEW_READ','REVISION_ACADEMICA',v_r.id,jsonb_build_object('operacion','DETAIL'));
 return v_result;
end $$;

-- Reassert the effective privilege boundary after replacing function bodies.
revoke all on function public.corregir_credencial(uuid,varchar,varchar,varchar,varchar,text,timestamptz,varchar,varchar,varchar,varchar,varchar,text,date,date,varchar,varchar,varchar,varchar,jsonb) from public,anon,authenticated,service_role;
revoke all on function public.transicionar_estado_credencial(uuid,varchar,varchar,varchar,varchar,varchar,text,timestamptz,jsonb) from public,anon,authenticated,service_role;
revoke all on function public.academic_review_record(uuid,text,text,text,text,jsonb,timestamptz) from public,anon,authenticated,service_role;
revoke all on function public.academic_review_apply_credential(public.solicitudes_revision_academica,jsonb) from public,anon,authenticated,service_role;
revoke all on function public.obtener_revision_academica(uuid,uuid) from public,anon,authenticated;
grant execute on function public.obtener_revision_academica(uuid,uuid) to service_role;

commit;
