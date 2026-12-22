-- Im Auto (CarPlay / Android Auto verbunden): keine Pushes aufs Handy für das, was das Auto selbst zeigt
-- (Nachrichten, losgefahren, Einladungen, Zusagen). Läuft nach 15 Min. ab, falls die App das Trennen nicht mehr meldet;
-- die App erneuert es alle 10 Min., solange das Auto verbunden ist.

alter table public.device_tokens add column if not exists in_car_until timestamptz;

create or replace function public.set_in_car(device_token text, in_car boolean)
returns void
language sql security definer set search_path = ''
as $$
  update public.device_tokens
     set in_car_until = case when in_car then now() + interval '15 minutes' else null end
   where token = device_token and user_id = auth.uid();
$$;

revoke execute on function public.set_in_car(text, boolean) from public, anon;
grant execute on function public.set_in_car(text, boolean) to authenticated;
