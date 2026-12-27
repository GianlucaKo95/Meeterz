-- Gezielter Pull: auch die Abos, deren Ladepunkte keinen Betreiber tragen (26.12.: 6 Abos mit ~3 800 Punkten,
-- darunter der Ladepark Duisburg). Sie passten nie zu einem Routen-Betreiber und wurden darum nie abgefragt.
create or replace function public.mobilithek_subscriptions_for_operators(p_operator_keys text[])
returns table(subscription_id text)
language sql
stable
set search_path to ''
as $function$
  select distinct m.subscription_id
  from public.mobilithek_subscription_points as m
  left join public.charge_site_static as s on s.site_id = m.site_id
  where m.publication_type = 'DYNAMIC_STATUS'
    and (
      public.charge_network_key(m.operator) = any(coalesce(p_operator_keys, '{}'::text[]))
      or public.charge_network_key(s.operator) = any(coalesce(p_operator_keys, '{}'::text[]))
      or (cardinality(p_operator_keys) > 0
          and public.charge_network_key(m.operator) = '' and public.charge_network_key(s.operator) = '')
    );
$function$;
