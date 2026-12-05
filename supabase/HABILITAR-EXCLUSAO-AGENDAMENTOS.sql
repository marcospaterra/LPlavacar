-- LP LAVACAR | habilitar exclusao administrativa de agendamentos
-- Execute uma unica vez no Supabase SQL Editor do projeto ja conectado ao app.
-- A exclusao e restrita a usuarios administradores pela policy apt_admin existente.
-- appointment_items sao removidos automaticamente pela FK ON DELETE CASCADE.

grant delete on public.appointments to authenticated;

-- Reforca a policy administrativa sem ampliar acesso de clientes anonimos.
drop policy if exists apt_admin on public.appointments;
create policy apt_admin on public.appointments
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());
