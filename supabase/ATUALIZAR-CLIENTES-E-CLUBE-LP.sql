-- LP LAVA CAR EXPRESS: cadastro de clientes por telefone e Clube LP 10%
-- Execute uma única vez no SQL Editor do Supabase.

create table if not exists public.customers (
  id bigint generated always as identity primary key,
  full_name text not null,
  phone text not null unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.customer_vehicles (
  id bigint generated always as identity primary key,
  customer_id bigint not null references public.customers(id) on delete cascade,
  vehicle text not null,
  plate text,
  created_at timestamptz not null default now(),
  unique(customer_id, plate)
);
create table if not exists public.coupons (
  id bigint generated always as identity primary key,
  code text not null unique,
  customer_id bigint not null references public.customers(id) on delete cascade,
  discount_percent int not null default 10 check (discount_percent = 10),
  status text not null default 'available' check (status in ('available','used','cancelled')),
  created_at timestamptz not null default now(),
  expires_at timestamptz,
  used_at timestamptz
);
alter table public.appointments
  add column if not exists customer_id bigint references public.customers(id) on delete set null,
  add column if not exists coupon_id bigint references public.coupons(id) on delete set null,
  add column if not exists discount_cents int not null default 0 check (discount_cents >= 0);

alter table public.customers enable row level security;
alter table public.customer_vehicles enable row level security;
alter table public.coupons enable row level security;
drop policy if exists customers_admin on public.customers;
create policy customers_admin on public.customers for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists vehicles_admin on public.customer_vehicles;
create policy vehicles_admin on public.customer_vehicles for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists coupons_admin on public.coupons;
create policy coupons_admin on public.coupons for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.customers, public.customer_vehicles, public.coupons to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on function public.is_admin() to authenticated;

-- Reserva segura: grava/atualiza cliente por telefone, veículo e cupom individual.
create or replace function public.create_appointment(
  p_service_ids bigint[], p_date date, p_minute int,
  p_name text, p_phone text, p_vehicle text, p_plate text,
  p_coupon_code text default null
) returns text
language plpgsql security definer set search_path = public as $$
declare
  tz constant text := 'America/Sao_Paulo'; ids bigint[]; n int; dur int; buf int; subtotal int;
  discount int := 0; total int; s timestamptz; e timestamptz; booking_code text; aid bigint;
  ph text := regexp_replace(coalesce(p_phone,''), '\\D', '', 'g');
  cid bigint; coupon_row public.coupons%rowtype;
begin
  if length(trim(coalesce(p_name,''))) < 3 or length(ph) not between 10 and 11
     or length(trim(coalesce(p_vehicle,''))) < 2 then raise exception 'dados_invalidos'; end if;
  select array_agg(distinct x) into ids from unnest(p_service_ids) x;
  select count(*),sum(duration_min),coalesce(max(buffer_min),0),sum(price_cents)
    into n,dur,buf,subtotal from services where id=any(ids) and active;
  if ids is null or n<>cardinality(ids) then raise exception 'servico_invalido'; end if;
  perform pg_advisory_xact_lock(7001);
  if not exists(select 1 from get_available_slots(ids,p_date) g where g.slot_minute=p_minute) then raise exception 'indisponivel'; end if;

  insert into customers(full_name,phone) values(left(trim(p_name),80),ph)
    on conflict(phone) do update set full_name=excluded.full_name,updated_at=now()
    returning id into cid;
  insert into customer_vehicles(customer_id,vehicle,plate)
    values(cid,left(trim(p_vehicle),80),nullif(upper(left(trim(coalesce(p_plate,'')),8)),''))
    on conflict(customer_id,plate) do update set vehicle=excluded.vehicle;

  if nullif(trim(coalesce(p_coupon_code,'')),'') is not null then
    select * into coupon_row from coupons where upper(code)=upper(trim(p_coupon_code))
      and customer_id=cid and status='available' and (expires_at is null or expires_at>now()) for update;
    if not found then raise exception 'cupom_invalido'; end if;
    discount := floor(subtotal*coupon_row.discount_percent/100.0)::int;
  end if;
  total := greatest(0,subtotal-discount);
  s := (p_date::timestamp+make_interval(mins=>p_minute)) at time zone tz;
  e := s+make_interval(mins=>dur+buf);
  booking_code := 'LP-'||upper(substr(md5(random()::text||clock_timestamp()::text),1,5));
  insert into appointments(code,start_at,end_at,customer_name,phone,vehicle,plate,total_cents,customer_id,coupon_id,discount_cents)
    values(booking_code,s,e,left(trim(p_name),80),ph,left(trim(p_vehicle),80),nullif(upper(left(trim(coalesce(p_plate,'')),8)),''),total,cid,
      case when coupon_row.id is null then null else coupon_row.id end,discount) returning id into aid;
  insert into appointment_items(appointment_id,service_id,name_snapshot,price_cents,duration_min)
    select aid,id,name,price_cents,duration_min from services where id=any(ids);
  if coupon_row.id is not null then update coupons set status='used',used_at=now() where id=coupon_row.id; end if;
  return booking_code;
exception when exclusion_violation then raise exception 'indisponivel';
end $$;
revoke all on function public.create_appointment(bigint[],date,int,text,text,text,text,text) from public;
grant execute on function public.create_appointment(bigint[],date,int,text,text,text,text,text) to anon,authenticated;
