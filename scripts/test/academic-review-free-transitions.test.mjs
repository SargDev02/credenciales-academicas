import assert from 'node:assert/strict';
import test from 'node:test';
import { fixture, baseline, observation, beginDetection, submit, decision, snapshot, rpc, ids } from '../lib/academic-review-fixture.mjs';
const requestId = result => result.observaciones.find(value => value.nueva)?.id;
async function scenario(run) { const db=await fixture(); try { await run(db); } finally { await db.close(); } }
async function approveState(db, lease, obs, state, timestamp='2026-11-09T11:00:00Z') {
  obs.credenciales[0].estado=state; obs.credenciales[0].sourceUpdatedAt=timestamp;
  const result=await submit(db,obs,lease), id=requestId(result); assert.ok(id,`expected proposal for ${state}`); await decision(db,id); return id;
}
test('review approves all six state transitions and records versioned events with valid metadata',()=>scenario(async db=>{
  await baseline(db); const lease=await beginDetection(db), obs=observation();
  const steps=[['VIGENTE','REVOCADA'],['REVOCADA','VIGENTE'],['VIGENTE','ANULADA'],['ANULADA','VIGENTE'],['VIGENTE','REVOCADA'],['REVOCADA','ANULADA'],['ANULADA','REVOCADA']];
  for (const [from,to] of steps) {
    const before=(await snapshot(db)).credencial_versiones.length;
    assert.equal((await snapshot(db)).credenciales[0].estado_actual,from);
    await approveState(db,lease,obs,to);
    const state=(await db.query(`select estado_actual,revocada_at,motivo_revocacion,anulada_at,motivo_anulacion,version_actual from credenciales`)).rows[0];
    const versions=(await snapshot(db)).credencial_versiones; const latest=versions.find(version=>version.numero_version===state.version_actual);
    assert.equal(versions.length,before+1); assert.equal(latest.estado_reportado,to,JSON.stringify({from,to,actualState:state.estado_actual,latest}));
    const expectedEvent=to==='VIGENTE'?'REACTIVADA':to;
    assert.equal((await db.query('select tipo_evento from credencial_eventos order by registrado_at desc limit 1')).rows[0].tipo_evento,expectedEvent);
    if(to==='VIGENTE') assert.deepEqual([state.revocada_at,state.motivo_revocacion,state.anulada_at,state.motivo_anulacion],[null,null,null,null]);
    if(to==='REVOCADA') assert.ok(state.revocada_at && state.motivo_revocacion && !state.anulada_at && !state.motivo_anulacion);
    if(to==='ANULADA') assert.ok(state.anulada_at && state.motivo_anulacion && !state.revocada_at && !state.motivo_revocacion);
  }
  const same=await submit(db,obs,lease); assert.ok(same.observaciones.every(value=>!value.nueva));
  const args={p_integracion_id:ids.integration,p_request_id:'direct-same-state',p_idempotency_key:'direct-same-state',p_request_hash:'b'.repeat(64),p_operacion:'CREDENTIAL_REVOKE',p_codigo_origen:obs.credenciales[0].contenido.codigoOrigen,p_motivo:'Repetida',p_ocurrido_at:'2026-11-09T12:00:00Z',p_payload_original:{}};
  await assert.rejects(rpc(db,'transicionar_estado_credencial',args),/RAES_CREDENTIAL_NOT_TRANSITIONABLE/);
}));
test('correction on REVOCADA adds a version while preserving state metadata',()=>scenario(async db=>{
  await baseline(db);const lease=await beginDetection(db),obs=observation(); await approveState(db,lease,obs,'REVOCADA');
  const before=(await snapshot(db)).credencial_versiones.length, rowBefore=(await db.query('select estado_actual,revocada_at,motivo_revocacion,anulada_at,motivo_anulacion from credenciales')).rows[0];
  obs.credenciales[0].contenido.titulo='Título corregido revocada'; obs.credenciales[0].sourceUpdatedAt='2026-11-09T12:00:00Z';
  await decision(db,requestId(await submit(db,obs,lease)));
  const after=(await snapshot(db)),rowAfter=(await db.query('select estado_actual,revocada_at,motivo_revocacion,anulada_at,motivo_anulacion from credenciales')).rows[0];
  const latest=after.credencial_versiones.find(version=>version.numero_version===after.credenciales[0].version_actual);assert.equal(after.credencial_versiones.length,before+1);assert.equal(latest.titulo,'Título corregido revocada');assert.equal(latest.estado_reportado,'REVOCADA');
  assert.equal(after.credenciales[0].estado_actual,'REVOCADA');assert.deepEqual(rowAfter,rowBefore);
}));
test('content correction and reactivation from ANULADA are atomic on approval failure',()=>scenario(async db=>{
  await baseline(db);const lease=await beginDetection(db),obs=observation(); await approveState(db,lease,obs,'ANULADA');
  const before=await snapshot(db);
  obs.credenciales[0].estado='VIGENTE'; obs.credenciales[0].contenido.titulo='No debe persistir'; obs.credenciales[0].contenido.fechaEmision='fecha inválida'; obs.credenciales[0].sourceUpdatedAt='2026-11-09T12:00:00Z';
  const id=requestId(await submit(db,obs,lease)),audits=(await db.query('select count(*)::int n from auditoria')).rows[0].n; await assert.rejects(decision(db,id));
  assert.deepEqual(await snapshot(db),before);assert.equal((await db.query('select count(*)::int n from auditoria')).rows[0].n,audits);assert.equal((await db.query('select estado from solicitudes_revision_academica where id=$1',[id])).rows[0].estado,'PENDIENTE');
  obs.credenciales[0].contenido.fechaEmision='2026-11-01';obs.credenciales[0].sourceUpdatedAt='2026-11-09T13:00:00Z';const fixedId=requestId(await submit(db,obs,lease));assert.notEqual(fixedId,id);await decision(db,fixedId);
  assert.equal((await snapshot(db)).credenciales[0].estado_actual,'VIGENTE');assert.equal((await snapshot(db)).credencial_versiones.length,before.credencial_versiones.length+2);
}));
test('baseline fingerprint with canonical mismatch is proposed once then synchronized',()=>scenario(async db=>{
  const source=observation();source.credenciales[0].contenido.titulo='Fuente Valentina distinta del canónico'; await baseline(db,{observations:[source]});
  const lease=await beginDetection(db),result=await submit(db,source,lease),id=requestId(result);assert.ok(id);await decision(db,id);
  assert.equal((await submit(db,source,lease)).observaciones.every(value=>!value.nueva),true);
}));
test('synchronized source stays quiet for twenty detections after canonical approval',()=>scenario(async db=>{
  await baseline(db);const lease=await beginDetection(db),obs=observation();obs.credenciales[0].contenido.titulo='Aprobado';obs.credenciales[0].sourceUpdatedAt='2026-11-09T11:00:00Z';await decision(db,requestId(await submit(db,obs,lease)));
  for(let i=0;i<20;i++) assert.ok((await submit(db,obs,lease)).observaciones.every(value=>!value.nueva));
  assert.equal((await db.query('select count(*)::int n from solicitudes_revision_academica')).rows[0].n,1);
}));
test('rejected source before transition cutoff is proposed once; a fresh rejection is honored until source changes',()=>scenario(async db=>{
  await baseline(db); await db.query("update reglas_revision_academica set transiciones_libres_desde=now()+interval '1 hour' where id=1");
  const lease=await beginDetection(db),obs=observation();obs.credenciales[0].contenido.titulo='Rechazado antiguo';obs.credenciales[0].sourceUpdatedAt='2026-11-09T11:00:00Z';
  const oldId=requestId(await submit(db,obs,lease));await decision(db,oldId,{action:'RECHAZAR',reason:'Rechazo previo'});
  await db.query("update solicitudes_revision_academica set revisada_at=now()-interval '2 hours' where id=$1",[oldId]);
  await db.query("update reglas_revision_academica set transiciones_libres_desde=now()-interval '1 hour' where id=1");
  const reproposed=requestId(await submit(db,obs,lease));assert.ok(reproposed);await db.query("update reglas_revision_academica set transiciones_libres_desde=now()-interval '1 second' where id=1");await decision(db,reproposed,{action:'RECHAZAR',reason:'Rechazo vigente'});
  assert.ok((await submit(db,obs,lease)).observaciones.every(value=>!value.nueva));
  obs.credenciales[0].contenido.titulo='Fuente nueva';obs.credenciales[0].sourceUpdatedAt='2026-11-09T12:00:00Z';assert.ok(requestId(await submit(db,obs,lease)));
}));
test('identity mutation and non-admin approval remain blocked',()=>scenario(async db=>{
  await baseline(db);const lease=await beginDetection(db),obs=observation();obs.persona.numeroDocumento='SYNTH-OTHER';const id=requestId(await submit(db,obs,lease));
  await assert.rejects(decision(db,id),/REVIEW_IDENTITY_CHANGE_BLOCKED/);
  const next=observation();next.credenciales[0].contenido.titulo='Need admin';const other=requestId(await submit(db,next,lease));
  await assert.rejects(decision(db,other,{actor:ids.auditor}),/REVIEW_FORBIDDEN/);
}));
