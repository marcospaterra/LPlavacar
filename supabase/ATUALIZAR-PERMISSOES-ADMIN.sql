-- LP Lava Car Express: permissões para o painel de serviços e agendamentos.
-- Execute no Supabase > SQL Editor usando o projeto já utilizado pelo site.
-- Não apaga nem altera registros existentes.

-- O login autenticado recebe privilégios SQL; o RLS abaixo continua
-- restringindo as operações administrativas à função is_admin().
grant usage on schema public to anon, authenticated;

-- Autoriza o usuario administrador informado pelo proprietario do painel.
insert into public.admins(user_id)
select id from auth.users where email = 'ivovewebstudio@gmail.com'
on conflict (user_id) do nothing;
grant select on public.services to anon, authenticated;
grant insert, update, delete on public.services to authenticated;
grant select, update, delete on public.appointments to authenticated;
grant select on public.appointment_items to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on function public.is_admin() to authenticated;

alter table public.services enable row level security;
alter table public.appointments enable row level security;
alter table public.appointment_items enable row level security;

-- Serviços ativos podem ser vistos pelos clientes; somente admin altera.
drop policy if exists svc_public on public.services;
drop policy if exists svc_admin on public.services;
create policy svc_public on public.services
  for select to anon, authenticated using (active = true);
create policy svc_admin on public.services
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Dados pessoais dos clientes e detalhes dos pedidos ficam restritos ao admin.
drop policy if exists apt_admin on public.appointments;
create policy apt_admin on public.appointments
  for all to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists itm_admin on public.appointment_items;
create policy itm_admin on public.appointment_items
  for all to authenticated using (public.is_admin()) with check (public.is_admin());
