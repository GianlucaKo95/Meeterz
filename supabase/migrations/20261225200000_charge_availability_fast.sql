-- Meeterz – charge_availability schneller: als SQL-Funktion lief sie mit einem allgemeinen Plan ~2,5 s (dieselbe Abfrage
-- direkt: ~0,2 s) und lief bei langen Routen ins Statement-Timeout („canceling statement due to statement timeout“,
-- 25.12.). PL/pgSQL plant die Abfrage mit den echten Werten. Ergebnis und Rechte unverändert.
create or replace function public.charge_availability(lats double precision[], lngs double precision[], radius_m double precision default 3000)
returns table(site_id text, lat double precision, lng double precision, operator text, max_kw double precision,
              free integer, occupied integer, out_of_service integer, price_kwh double precision, updated_at timestamptz)
language plpgsql stable security definer set search_path = ''
as $$
begin
  return query
  with route as (
    select t.lat, t.lng from unnest(lats[1:400], lngs[1:400]) as t(lat, lng)
  ),
  sites as (
    select distinct s.site_id, s.lat, s.lng, s.operator, s.max_kw from public.charge_site_static s
    join route r on s.lat between r.lat - radius_m / 111000 and r.lat + radius_m / 111000
                and s.lng between r.lng - radius_m / (111000 * cos(radians(r.lat))) and r.lng + radius_m / (111000 * cos(radians(r.lat)))
  ),
  points as (
    select s.site_id, ps.status, ps.price_kwh, ps.received_at
    from sites s
    join public.charge_point_static p on p.site_id = s.site_id
    join public.charge_point_status ps on ps.point_id = p.point_id
    where ps.received_at > now() - interval '2 hours'
    union all
    -- Betreiber, die den Standort in der dynamischen Meldung mitschicken (ohne statische Ladepunkte)
    select s.site_id, ps.status, ps.price_kwh, ps.received_at
    from sites s
    join public.charge_point_status ps on ps.site_id = s.site_id
    where ps.received_at > now() - interval '2 hours'
      and not exists (select 1 from public.charge_point_static p where p.point_id = ps.point_id)
  )
  select s.site_id, s.lat, s.lng, s.operator, s.max_kw,
    (count(*) filter (where p.status = 'available'))::int,
    (count(*) filter (where p.status in ('charging', 'occupied', 'reserved', 'blocked', 'suspendedEV', 'suspendedEVSE', 'finishing', 'preparing')))::int,
    (count(*) filter (where p.status in ('faulted', 'outOfOrder', 'inoperative', 'unavailable', 'outOfService', 'notInOperation', 'closed', 'removed')))::int,
    min(p.price_kwh),
    max(p.received_at)
  from sites s join points p on p.site_id = s.site_id
  group by s.site_id, s.lat, s.lng, s.operator, s.max_kw;
end;
$$;

revoke all on function public.charge_availability(double precision[], double precision[], double precision) from public, anon;
grant execute on function public.charge_availability(double precision[], double precision[], double precision) to authenticated;
