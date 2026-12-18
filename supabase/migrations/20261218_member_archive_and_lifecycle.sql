-- Arquivo morto: usa member_lifecycle_records e member_directory existentes.
-- O campo is_archived separa integrantes efetivamente arquivados de registros
-- que já estavam marcados como Inativo por outros motivos.

alter table public.member_directory
  add column if not exists is_archived boolean not null default false;

alter table public.member_lifecycle_records
  alter column member_user_id drop not null,
  add column if not exists restored_at timestamptz,
  add column if not exists previous_profile_status text,
  add column if not exists previous_directory_status text,
  add column if not exists previous_profile_position text,
  add column if not exists previous_profile_role text,
  add column if not exists previous_directory_position text,
  add column if not exists previous_directory_app_role text,
  add column if not exists previous_directory_archived boolean;

create index if not exists member_lifecycle_records_active_idx
  on public.member_lifecycle_records (lifecycle_date desc, created_at desc)
  where restored_at is null;

create or replace function public.club_can_manage_member_archive()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.member_profiles p
    where p.id = auth.uid()
      and p.active is true
      and (
        lower(coalesce(p.club_position,'')) like '%presidente%'
        or exists (
          select 1
          from auth.users u
          join public.member_directory d
            on lower(trim(d.email)) = lower(trim(u.email))
          where u.id = p.id
            and lower(coalesce(d.club_position,'')) like '%presidente%'
        )
      )
  );
$$;

revoke all on function public.club_can_manage_member_archive() from public, anon, authenticated;

create or replace function public.club_archive_member(
  p_person_name text,
  p_action_type text,
  p_reason text,
  p_details text default ''
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor public.member_profiles%rowtype;
  v_target public.member_profiles%rowtype;
  v_directory public.member_directory%rowtype;
  v_profile_count integer;
  v_directory_count integer;
begin
  select * into v_actor
  from public.member_profiles
  where id = auth.uid()
  limit 1;

  if v_actor.id is null or v_actor.active is not true
     or not public.club_can_manage_member_archive() then
    raise exception 'Arquivo restrito ao presidente e vice-presidente.';
  end if;

  if p_action_type not in ('Afastamento','Desligamento') then
    raise exception 'Tipo de movimentação inválido.';
  end if;

  if nullif(trim(p_person_name),'') is null
     or nullif(trim(p_reason),'') is null then
    raise exception 'Informe o integrante e o motivo da movimentação.';
  end if;

  select count(*) into v_directory_count
  from public.member_directory
  where lower(trim(full_name)) = lower(trim(p_person_name));

  if v_directory_count = 0 then
    raise exception 'Não foi encontrado integrante com esse nome no diretório.';
  elsif v_directory_count > 1 then
    raise exception 'Há mais de um integrante com esse nome no diretório. Corrija a duplicidade antes de continuar.';
  end if;

  select * into v_directory
  from public.member_directory
  where lower(trim(full_name)) = lower(trim(p_person_name))
  limit 1;

  select count(*) into v_profile_count
  from public.member_profiles
  where lower(trim(full_name)) = lower(trim(p_person_name));

  if v_profile_count > 1 then
    raise exception 'Há mais de um perfil de acesso com esse nome. Identifique a conta correta antes de continuar.';
  elsif v_profile_count = 1 then
    select * into v_target
    from public.member_profiles
    where lower(trim(full_name)) = lower(trim(p_person_name))
    limit 1;
  end if;

  if coalesce(v_directory.is_founder,false)
     or lower(trim(p_person_name)) in ('guilherme henrique lopes','welton santana silva')
     or (v_profile_count = 1 and v_target.club_position in ('Fundador','Fundador/Vice-Presidente')) then
    raise exception 'Fundadores são permanentes e não podem ser desligados por este fluxo.';
  end if;

  if v_directory.is_archived then
    raise exception 'Este integrante já está no arquivo morto.';
  end if;

  if v_profile_count = 1 and v_target.active is not true then
    raise exception 'Este integrante já está com acesso inativo.';
  end if;

  insert into public.member_lifecycle_records
    (member_user_id, member_name, lifecycle_type, lifecycle_reason,
     lifecycle_date, lifecycle_details, created_by,
     previous_profile_status, previous_directory_status,
     previous_profile_position, previous_profile_role,
     previous_directory_position, previous_directory_app_role,
     previous_directory_archived)
  values
    (case when v_profile_count = 1 then v_target.id else null end,
     v_directory.full_name, p_action_type, trim(p_reason), current_date,
     coalesce(trim(p_details),''), auth.uid(),
     case when v_profile_count = 1 then v_target.member_status else null end,
     v_directory.member_status,
     case when v_profile_count = 1 then v_target.club_position else null end,
     case when v_profile_count = 1 then v_target.role else null end,
     v_directory.club_position, v_directory.app_role, v_directory.is_archived);

  if v_profile_count = 1 then
    update public.member_profiles
    set active = false,
        member_status = 'Prospect',
        club_position = 'Membro',
        role = 'member'
    where id = v_target.id;
  end if;

  update public.member_directory
  set member_status = 'Inativo',
      club_position = 'Membro',
      app_role = 'member',
      is_archived = true
  where id = v_directory.id;
end;
$$;

create or replace function public.club_list_member_archive()
returns table (
  id uuid,
  member_user_id uuid,
  person_name text,
  action_type text,
  reason text,
  action_date date,
  details text,
  created_at timestamptz
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.club_can_manage_member_archive() then
    raise exception 'Arquivo restrito ao presidente e vice-presidente.';
  end if;

  return query
  select r.id, r.member_user_id, r.member_name, r.lifecycle_type,
         r.lifecycle_reason, r.lifecycle_date, r.lifecycle_details, r.created_at
  from public.member_lifecycle_records r
  where r.restored_at is null
  order by r.lifecycle_date desc, r.created_at desc;
end;
$$;

create or replace function public.club_restore_member(p_person_name text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_record public.member_lifecycle_records%rowtype;
begin
  if not public.club_can_manage_member_archive() then
    raise exception 'Reintegração restrita ao presidente e vice-presidente.';
  end if;

  select * into v_record
  from public.member_lifecycle_records
  where lower(trim(member_name)) = lower(trim(p_person_name))
    and restored_at is null
  order by lifecycle_date desc, created_at desc
  limit 1;

  if v_record.id is null then
    raise exception 'Não foi encontrado registro ativo no arquivo morto.';
  end if;

  if v_record.lifecycle_type <> 'Afastamento' then
    raise exception 'Somente integrantes afastados podem ser reintegrados por este fluxo.';
  end if;

  if v_record.member_user_id is not null then
    update public.member_profiles
    set active = true,
        member_status = coalesce(v_record.previous_profile_status,'Ativo'),
        club_position = coalesce(v_record.previous_profile_position,'Membro'),
        role = coalesce(v_record.previous_profile_role,'member')
    where id = v_record.member_user_id;
  end if;

  update public.member_directory
  set member_status = coalesce(v_record.previous_directory_status,'Ativo'),
      club_position = coalesce(v_record.previous_directory_position,'Membro'),
      app_role = coalesce(v_record.previous_directory_app_role,'member'),
      is_archived = coalesce(v_record.previous_directory_archived,false)
  where lower(trim(full_name)) = lower(trim(p_person_name));

  update public.member_lifecycle_records
  set restored_at = now(),
      lifecycle_details = concat_ws(E'\\n', nullif(lifecycle_details,''),
        'Reintegrado em ' || to_char(now(),'DD/MM/YYYY HH24:MI'))
  where id = v_record.id;
end;
$$;

revoke all on function public.club_archive_member(text,text,text,text) from public, anon;
revoke all on function public.club_list_member_archive() from public, anon;
revoke all on function public.club_restore_member(text) from public, anon;

grant execute on function public.club_archive_member(text,text,text,text) to authenticated;
grant execute on function public.club_list_member_archive() to authenticated;
grant execute on function public.club_restore_member(text) to authenticated;

notify pgrst, 'reload schema';
