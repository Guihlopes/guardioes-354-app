-- Arquivo morto e controle de afastamento/desligamento de integrantes.
-- Execute este arquivo no SQL Editor do Supabase antes de usar a função no app.

create table if not exists public.club_member_archive (
  id uuid primary key default gen_random_uuid(),
  person_name text not null,
  action_type text not null check (action_type in ('Afastamento','Desligamento')),
  reason text not null,
  details text not null default '',
  action_date date not null default current_date,
  previous_member_status text,
  previous_profile_active boolean not null default true,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  restored_at timestamptz
);

create index if not exists club_member_archive_active_idx
  on public.club_member_archive (created_at desc)
  where restored_at is null;

alter table public.club_member_archive enable row level security;
revoke all on public.club_member_archive from anon, authenticated;

create or replace function public.club_can_manage_member_archive()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.member_profiles mp
    where mp.id = auth.uid()
      and mp.active = true
      and (
        lower(coalesce(mp.club_position,'')) like '%presidente%'
        or lower(coalesce(mp.club_position,'')) like '%vice-presidente%'
        or lower(coalesce(mp.club_position,'')) like '%vice presidente%'
      )
  );
$$;

revoke all on function public.club_can_manage_member_archive() from public, anon;
grant execute on function public.club_can_manage_member_archive() to authenticated;

create or replace function public.club_archive_member(
  p_person_name text,
  p_action_type text,
  p_reason text,
  p_details text default ''
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_profile_active boolean;
  v_member_status text;
  v_profile_exists boolean := false;
  v_is_founder boolean;
  v_archive_id uuid;
begin
  if not public.club_can_manage_member_archive() then
    raise exception 'Acesso restrito ao Presidente e Vice-Presidente';
  end if;
  if nullif(trim(p_person_name),'') is null then
    raise exception 'Nome do integrante obrigatório';
  end if;
  if p_action_type not in ('Afastamento','Desligamento') then
    raise exception 'Tipo de movimentação inválido';
  end if;
  if nullif(trim(p_reason),'') is null then
    raise exception 'Informe o motivo da movimentação';
  end if;

  select coalesce(bool_or(md.is_founder),false), max(md.member_status)
    into v_is_founder, v_member_status
    from public.member_directory md
    where lower(trim(md.full_name)) = lower(trim(p_person_name));
  if v_is_founder then
    raise exception 'Fundadores não podem ser arquivados por este procedimento';
  end if;

  select mp.active
    into v_profile_active
    from public.member_profiles mp
    where lower(trim(mp.full_name)) = lower(trim(p_person_name))
    order by mp.active desc
    limit 1
    for update;
  v_profile_exists := found;
  if not exists (
    select 1 from public.member_directory md
    where lower(trim(md.full_name)) = lower(trim(p_person_name))
  ) then
    raise exception 'Integrante não encontrado no diretório oficial';
  end if;
  if exists (
    select 1 from public.club_member_archive a
    where lower(trim(a.person_name)) = lower(trim(p_person_name))
      and a.restored_at is null
  ) then
    raise exception 'Este integrante já está no arquivo morto';
  end if;

  insert into public.club_member_archive
    (person_name, action_type, reason, details, previous_member_status, previous_profile_active, created_by)
  values
    (trim(p_person_name), p_action_type, trim(p_reason), coalesce(trim(p_details),''), v_member_status, coalesce(v_profile_active,false), auth.uid())
  returning id into v_archive_id;

  update public.member_profiles
    set active = false, member_status = 'Inativo'
    where lower(trim(full_name)) = lower(trim(p_person_name));

  update public.member_directory
    set member_status = 'Inativo'
    where lower(trim(full_name)) = lower(trim(p_person_name));

  return v_archive_id;
end;
$$;

create or replace function public.club_list_member_archive()
returns table (
  id uuid,
  person_name text,
  action_type text,
  reason text,
  details text,
  action_date date,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.club_can_manage_member_archive() then
    raise exception 'Acesso restrito ao Presidente e Vice-Presidente';
  end if;
  return query
    select a.id, a.person_name, a.action_type, a.reason, a.details, a.action_date, a.created_at
    from public.club_member_archive a
    where a.restored_at is null
    order by a.created_at desc;
end;
$$;

create or replace function public.club_restore_member(p_person_name text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_archive public.club_member_archive%rowtype;
begin
  if not public.club_can_manage_member_archive() then
    raise exception 'Acesso restrito ao Presidente e Vice-Presidente';
  end if;

  select * into v_archive
  from public.club_member_archive a
  where lower(trim(a.person_name)) = lower(trim(p_person_name))
    and a.action_type = 'Afastamento'
    and a.restored_at is null
  order by a.created_at desc
  limit 1
  for update;

  if not found then
    raise exception 'Afastamento ativo não encontrado. Desligamentos não podem ser reintegrados por esta ação.';
  end if;

  update public.member_profiles
    set active = v_archive.previous_profile_active,
        member_status = coalesce(v_archive.previous_member_status,'Ativo')
    where lower(trim(full_name)) = lower(trim(p_person_name));

  update public.member_directory
    set member_status = coalesce(v_archive.previous_member_status,'Ativo')
    where lower(trim(full_name)) = lower(trim(p_person_name));

  update public.club_member_archive
    set restored_at = now()
    where id = v_archive.id;
end;
$$;

revoke all on function public.club_archive_member(text,text,text,text) from public, anon;
revoke all on function public.club_list_member_archive() from public, anon;
revoke all on function public.club_restore_member(text) from public, anon;
grant execute on function public.club_archive_member(text,text,text,text) to authenticated;
grant execute on function public.club_list_member_archive() to authenticated;
grant execute on function public.club_restore_member(text) to authenticated;

notify pgrst, 'reload schema';
