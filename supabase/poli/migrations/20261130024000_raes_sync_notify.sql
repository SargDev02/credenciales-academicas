-- Notify the raes-sync Edge Function after academic rows change. Detection only
-- submits proposals; RAES Admin still approves. The key never leaves this project.
create extension if not exists pg_net;

do $$ begin
  if not exists (select 1 from vault.secrets where name = 'raes_sync_trigger_key') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'raes_sync_trigger_key');
  end if;
end $$;

create or replace function public.raes_sync_key_matches(p_key text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from vault.decrypted_secrets s
    where s.name = 'raes_sync_trigger_key'
      and extensions.digest(s.decrypted_secret, 'sha256') = extensions.digest(p_key, 'sha256')
  );
$$;
revoke all on function public.raes_sync_key_matches(text) from public, anon, authenticated;
grant execute on function public.raes_sync_key_matches(text) to service_role;

create or replace function public.raes_sync_notify() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform net.http_post(
    url := 'https://fswppckzhvpcbybslnop.supabase.co/functions/v1/raes-sync',
    body := jsonb_build_object('table', tg_table_name),
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-raes-sync-key', (select decrypted_secret from vault.decrypted_secrets where name = 'raes_sync_trigger_key')
    ),
    timeout_milliseconds := 10000
  );
  return null;
exception when others then
  -- A notification failure must never block the institution's own edit.
  raise warning 'raes_sync_notify: aviso no enviado (%)', sqlstate;
  return null;
end $$;
revoke all on function public.raes_sync_notify() from public, anon, authenticated, service_role;

create or replace trigger raes_sync_estudiantes after insert or update on public.estudiantes
  for each statement execute function public.raes_sync_notify();
create or replace trigger raes_sync_matriculas after insert or update on public.matriculas
  for each statement execute function public.raes_sync_notify();
create or replace trigger raes_sync_credenciales after insert or update on public.credenciales
  for each statement execute function public.raes_sync_notify();
create or replace trigger raes_sync_programas after insert or update on public.programas
  for each statement execute function public.raes_sync_notify();
create or replace trigger raes_sync_sedes after insert or update on public.sedes
  for each statement execute function public.raes_sync_notify();
create or replace trigger raes_sync_programa_sede after insert or update on public.programa_sede
  for each statement execute function public.raes_sync_notify();
