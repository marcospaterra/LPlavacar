-- LP Lava Car Express | esquema do banco (Supabase / PostgreSQL)
-- Cole tudo no SQL Editor do Supabase e clique em Run.
create extension if not exists btree_gist;

create table public.admins(user_id uuid primary key references auth.users on delete cascade);
create table public.services(
  id bigint generated always as identity primary key,
  name text not null, description text,
  price_cents int not null check (price_cents > 0),
  duration_min int not null check (duration_min >= 10),
  buffer_min int not null default 0 check (buffer_min >= 0),
  active boolean not null default true, sort_order int not null default 0);
create table public.business_hours(
  weekday int primary key check (weekday between 0 and 6),
  active boolean not null default true,
  open_min int, close_min int, break_start int, break_end int,
  check (not active or (open_min is not null and close_min is not null and close_min > open_min)));
create table public.settings(
  id int primary key default 1 check (id = 1),
  min_notice_min int not null default 120, max_days int not null default 30, step_min int not null default 30);
create table public.schedule_blocks(
  id bigint generated always as identity primary key,
  start_at timestamptz not null, end_at timestamptz not null check (end_at > start_at), reason text);
create table public.appointments(
  id bigint generated always as identity primary key,
  code text not null unique,
  start_at timestamptz not null, end_at timestamptz not null,
  status text not null default 'pending' check (status in ('pending','confirmed','in_progress','done','cancelled','no_show')),
  customer_name text not null, phone text not null, vehicle text not null, plate text,
  total_cents int not null, created_at timestamptz not null default now(),
  constraint no_overlap exclude using gist (tstzrange(start_at, end_at, '[)') with &&)
    where (status in ('pending','confirmed','in_progress')));
create table public.appointment_items(
  id bigint generated always as identity primary key,
  appointment_id bigint not null references public.appointments on delete cascade,
  service_id bigint references public.services on delete set null,
  name_snapshot text not null, price_cents int not null, duration_min int not null);

insert into settings(id) values (1);
insert into business_hours(weekday,active,open_min,close_min,break_start,break_end) values
 (0,false,null,null,null,null),(1,true,480,1080,720,780),(2,true,480,1080,720,780),
 (3,true,480,1080,720,780),(4,true,480,1080,720,780),(5,true,480,1080,720,780),
 (6,true,480,840,null,null);  -- horarios de exemplo: ajuste no painel

create function public.is_admin() returns boolean language sql security definer stable set search_path = public
as $$ select exists(select 1 from admins where user_id = auth.uid()) $$;

alter table admins enable row level security;
alter table services enable row level security;
alter table business_hours enable row level security;
alter table settings enable row level security;
alter table schedule_blocks enable row level security;
alter table appointments enable row level security;
alter table appointment_items enable row level security;

create policy svc_public on services for select using (active);
create policy svc_admin on services for all using (is_admin()) with check (is_admin());
create policy bh_public on business_hours for select using (true);
create policy bh_admin on business_hours for all using (is_admin()) with check (is_admin());
create policy set_admin on settings for all using (is_admin()) with check (is_admin());
create policy blk_admin on schedule_blocks for all using (is_admin()) with check (is_admin());
create policy apt_admin on appointments for all using (is_admin()) with check (is_admin());
create policy itm_admin on appointment_items for all using (is_admin()) with check (is_admin());

-- Horarios livres (minutos desde 00:00, fuso America/Sao_Paulo)
create function public.get_available_slots(p_service_ids bigint[], p_date date)
returns table(slot_minute int) language plpgsql security definer set search_path = public as $$
declare tz constant text := 'America/Sao_Paulo'; dur int; buf int; bh business_hours%rowtype; st settings%rowtype;
        m int; s timestamptz; e timestamptz; today date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  select * into st from settings where id = 1;
  select coalesce(sum(duration_min),0), coalesce(max(buffer_min),0) into dur, buf
    from services where id = any(p_service_ids) and active;
  if dur = 0 or p_date < today or p_date > today + st.max_days then return; end if;
  select * into bh from business_hours where weekday = extract(dow from p_date)::int and active;
  if not found then return; end if;
  dur := dur + buf; m := bh.open_min;
  while m + dur <= bh.close_min loop
    if not (bh.break_start is not null and m < bh.break_end and m + dur > bh.break_start) then
      s := (p_date::timestamp + make_interval(mins => m)) at time zone tz;
      e := s + make_interval(mins => dur);
      if s >= now() + make_interval(mins => st.min_notice_min)
         and not exists(select 1 from appointments a where a.status in ('pending','confirmed','in_progress')
                        and tstzrange(a.start_at, a.end_at, '[)') && tstzrange(s, e, '[)'))
         and not exists(select 1 from schedule_blocks b where tstzrange(b.start_at, b.end_at, '[)') && tstzrange(s, e, '[)'))
      then slot_minute := m; return next; end if;
    end if;
    m := m + st.step_min;
  end loop;
end $$;

-- Reserva atomica: revalida no servidor, calcula o preco no servidor, devolve o codigo
create function public.create_appointment(p_service_ids bigint[], p_date date, p_minute int,
  p_name text, p_phone text, p_vehicle text, p_plate text)
returns text language plpgsql security definer set search_path = public as $$
declare tz constant text := 'America/Sao_Paulo'; ids bigint[]; n int; dur int; buf int; tot int;
        s timestamptz; e timestamptz; code text; aid bigint;
        ph text := regexp_replace(coalesce(p_phone,''), '\D', '', 'g');
begin
  if length(trim(coalesce(p_name,''))) < 3 or length(ph) not between 10 and 11
     or length(trim(coalesce(p_vehicle,''))) < 2 then raise exception 'dados_invalidos'; end if;
  select array_agg(distinct x) into ids from unnest(p_service_ids) x;
  select count(*), sum(duration_min), coalesce(max(buffer_min),0), sum(price_cents) into n, dur, buf, tot
    from services where id = any(ids) and active;
  if ids is null or n <> cardinality(ids) then raise exception 'servico_invalido'; end if;
  perform pg_advisory_xact_lock(7001);
  if not exists(select 1 from get_available_slots(ids, p_date) g where g.slot_minute = p_minute) then
    raise exception 'indisponivel'; end if;
  s := (p_date::timestamp + make_interval(mins => p_minute)) at time zone tz;
  e := s + make_interval(mins => dur + buf);
  code := 'LP-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 5));
  insert into appointments(code, start_at, end_at, customer_name, phone, vehicle, plate, total_cents)
    values (code, s, e, left(trim(p_name),80), ph, left(trim(p_vehicle),80), nullif(upper(left(trim(coalesce(p_plate,'')),8)),''), tot)
    returning id into aid;
  insert into appointment_items(appointment_id, service_id, name_snapshot, price_cents, duration_min)
    select aid, id, name, price_cents, duration_min from services where id = any(ids);
  return code;
exception when exclusion_violation then raise exception 'indisponivel';
end $$;

revoke all on function public.get_available_slots(bigint[], date) from public;
revoke all on function public.create_appointment(bigint[], date, int, text, text, text, text) from public;
revoke all on function public.is_admin() from public;
grant execute on function public.get_available_slots(bigint[], date) to anon, authenticated;
grant execute on function public.create_appointment(bigint[], date, int, text, text, text, text) to anon, authenticated;
grant execute on function public.is_admin() to authenticated;

-- DEPOIS de criar seu usuario em Authentication > Users, rode (troque o e-mail):
-- insert into admins(user_id) select id from auth.users where email = 'SEU_EMAIL_AQUI';
