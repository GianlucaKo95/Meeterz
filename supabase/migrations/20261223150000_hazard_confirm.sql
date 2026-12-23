-- Meeterz – „Noch da?“ bei gemeldeten Gefahren (wie Waze)
-- Wer an einer Meldung vorbeigefahren ist, wird einmal gefragt. „Ja“ verlängert sie um 30 Min. (höchstens 4 h nach
-- der Meldung), zwei „Weg“ beenden sie. Eine Stimme je Nutzer und Meldung; eigene Meldungen zählen nicht.

create table if not exists public.hazard_votes (
  hazard_id  uuid not null references public.hazards (id) on delete cascade,
  user_id    uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  still      boolean not null,
  created_at timestamptz not null default now(),
  primary key (hazard_id, user_id)
);

alter table public.hazard_votes enable row level security;   -- keine Policies: nur über confirm_hazard()

create or replace function public.confirm_hazard(hazard_id uuid, still boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if not exists (select 1 from public.hazards h where h.id = confirm_hazard.hazard_id
                 and h.user_id <> auth.uid() and h.expires_at > now()) then
    return;
  end if;
  insert into public.hazard_votes (hazard_id, user_id, still)
  values (confirm_hazard.hazard_id, auth.uid(), confirm_hazard.still)
  on conflict do nothing;
  if not found then return; end if;
  if confirm_hazard.still then
    update public.hazards h
       set expires_at = least(greatest(h.expires_at, now() + interval '30 minutes'), h.created_at + interval '4 hours')
     where h.id = confirm_hazard.hazard_id;
  elsif (select count(*) from public.hazard_votes v where v.hazard_id = confirm_hazard.hazard_id and not v.still) >= 2 then
    update public.hazards h set expires_at = now() where h.id = confirm_hazard.hazard_id;
  end if;
end;
$$;

revoke all on function public.confirm_hazard(uuid, boolean) from public, anon;
grant execute on function public.confirm_hazard(uuid, boolean) to authenticated;
