-- Einladen per Link (29.12.): Link antippen → App laden → anmelden → der Einladende bekommt sofort die Anfrage.
-- Die Einladungsseite meldet den Klick (mit der IP aus der Anfrage); die App fragt nach der ersten Anmeldung, ob
-- von derselben IP in den letzten 2 Stunden ein Klick kam, und schickt dann die Freundschaftsanfrage. Ohne SDK von
-- Drittanbietern (deferred deep link). Klappt das nicht (z. B. iCloud Private Relay in Safari), liest die App den
-- Link aus der Zwischenablage, den die Seite dort ablegt.

create table if not exists public.invite_clicks (
  id          bigserial primary key,
  inviter     uuid not null references public.profiles(id) on delete cascade,
  ip          text not null,
  platform    text,
  created_at  timestamptz not null default now(),
  claimed_by  uuid references public.profiles(id) on delete set null
);
create index if not exists invite_clicks_ip on public.invite_clicks (ip, created_at desc);
alter table public.invite_clicks enable row level security;   -- nur über die Funktionen unten

-- IP des Aufrufers, wie das Supabase-Gateway sie weitergibt
create or replace function public.request_ip()
returns text
language sql stable set search_path = ''
as $$
  select nullif(trim(coalesce(
    current_setting('request.headers', true)::json ->> 'cf-connecting-ip',
    split_part(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ',', 1),
    current_setting('request.headers', true)::json ->> 'x-real-ip', '')), '');
$$;

-- Von der Einladungsseite (ohne Anmeldung): Klick auf den Link von @handle
create or replace function public.register_invite_click(inviter_handle text, platform text default null)
returns boolean
language plpgsql security definer set search_path = ''
as $$
declare
  who uuid;
  ip  text := public.request_ip();
begin
  if ip is null then return false; end if;
  select id into who from public.profiles where handle = lower(trim(inviter_handle));
  if who is null then return false; end if;
  -- Mehrfaches Antippen nicht doppelt speichern; Altes aufräumen
  delete from public.invite_clicks where created_at < now() - interval '7 days';
  if exists (select 1 from public.invite_clicks c
             where c.ip = register_invite_click.ip and c.inviter = who and c.created_at > now() - interval '10 minutes') then
    return true;
  end if;
  insert into public.invite_clicks (inviter, ip, platform) values (who, ip, left(platform, 20));
  return true;
end;
$$;

-- Nach der ersten Anmeldung: Klick von derselben IP in den letzten 2 Stunden → Anfrage an den Einladenden.
-- Nur für neue Konten (höchstens 2 Stunden alt), damit Bestehende im selben Netz nichts auslösen.
-- Gibt den Einladenden zurück (für die Push-Nachricht), sonst nichts.
create or replace function public.claim_invite()
returns table(inviter uuid, handle text)
language plpgsql security definer set search_path = ''
as $$
declare
  me    uuid := auth.uid();
  ip    text := public.request_ip();
  click public.invite_clicks%rowtype;
begin
  if me is null or ip is null then return; end if;
  if not exists (select 1 from public.profiles p where p.id = me and p.created_at > now() - interval '2 hours') then
    return;
  end if;
  select * into click from public.invite_clicks c
  where c.ip = claim_invite.ip and c.claimed_by is null and c.inviter <> me
    and c.created_at > now() - interval '2 hours'
  order by c.created_at desc limit 1;
  if click.id is null then return; end if;
  update public.invite_clicks set claimed_by = me where id = click.id;
  if not exists (select 1 from public.friendships f
                 where least(f.requester, f.addressee) = least(me, click.inviter)
                   and greatest(f.requester, f.addressee) = greatest(me, click.inviter)) then
    insert into public.friendships (requester, addressee) values (me, click.inviter);
  end if;
  return query select p.id, p.handle from public.profiles p where p.id = click.inviter;
end;
$$;

revoke all on function public.request_ip() from public, anon, authenticated;
revoke all on function public.register_invite_click(text, text) from public;
revoke all on function public.claim_invite() from public, anon;
grant execute on function public.register_invite_click(text, text) to anon, authenticated;
grant execute on function public.claim_invite() to authenticated;
