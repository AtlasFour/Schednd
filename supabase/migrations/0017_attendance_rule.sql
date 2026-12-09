-- =============================================================================
-- Schednd · 0017 · Organizzazione del gruppo: "flessibile" o "tutti presenti"
-- Da eseguire nel SQL Editor di Supabase dopo 0016_reminder_hour.sql.
--
-- - flessibile (come prima): si gioca anche se manca qualcuno, con un minimo
--   di presenti facoltativo.
-- - tutti presenti: il minimo è sempre il numero dei membri; se un membro
--   risponde "non ci sono" l'incontro salta in automatico, e torna in
--   programma se nessun membro ha più risposto "non ci sono".
-- =============================================================================

alter table public.groups
  add column if not exists attendance_rule text not null default 'flexible'
  check (attendance_rule in ('flexible', 'all'));

-- Incontro saltato in automatico per la regola "tutti presenti" (si può
-- ripristinare in automatico; un salto deciso dall'owner invece no).
alter table public.occurrences
  add column if not exists auto_skipped boolean not null default false;

-- -----------------------------------------------------------------------------
-- Con "tutti presenti" il minimo è il numero dei membri.
-- -----------------------------------------------------------------------------
create or replace function public.group_rule_minimum()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.attendance_rule = 'all' then
    new.min_attendees := greatest(1, (select count(*) from public.memberships where group_id = new.id));
  end if;
  return new;
end;
$$;

drop trigger if exists groups_rule_minimum on public.groups;
create trigger groups_rule_minimum
  before insert or update of attendance_rule, min_attendees on public.groups
  for each row execute function public.group_rule_minimum();

create or replace function public.membership_rule_minimum()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_group uuid := coalesce(new.group_id, old.group_id);
begin
  update public.groups
  set min_attendees = greatest(1, (select count(*) from public.memberships where group_id = v_group))
  where id = v_group and attendance_rule = 'all';
  return null;
end;
$$;

drop trigger if exists memberships_rule_minimum on public.memberships;
create trigger memberships_rule_minimum
  after insert or delete on public.memberships
  for each row execute function public.membership_rule_minimum();

-- -----------------------------------------------------------------------------
-- Salto / ripristino automatico in base alle risposte dei membri.
-- -----------------------------------------------------------------------------
create or replace function public.apply_attendance_rule()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_occ public.occurrences;
  v_group public.groups;
  v_someone_out boolean;
begin
  select * into v_occ from public.occurrences
  where id = coalesce(new.occurrence_id, old.occurrence_id);
  if not found then
    return null;
  end if;
  select * into v_group from public.groups where id = v_occ.group_id;
  if v_group.attendance_rule <> 'all'
     or v_occ.start_date < (now() at time zone v_group.timezone)::date then
    return null;
  end if;

  select exists (
    select 1 from public.attendances a
    join public.memberships m on m.user_id = a.user_id and m.group_id = v_occ.group_id
    where a.occurrence_id = v_occ.id and a.status = 'no'
  ) into v_someone_out;

  perform set_config('schednd.auto_skip', 'on', true);
  if v_someone_out and v_occ.status = 'scheduled' then
    update public.occurrences set status = 'skipped', auto_skipped = true where id = v_occ.id;
  elsif not v_someone_out and v_occ.status = 'skipped' and v_occ.auto_skipped then
    update public.occurrences set status = 'scheduled', auto_skipped = false where id = v_occ.id;
  end if;
  perform set_config('schednd.auto_skip', 'off', true);
  return null;
end;
$$;

drop trigger if exists attendances_attendance_rule on public.attendances;
create trigger attendances_attendance_rule
  after insert or update of status or delete on public.attendances
  for each row execute function public.apply_attendance_rule();

-- Se lo stato cambia per una decisione dell'owner (o una proposta), non è più
-- un salto automatico.
create or replace function public.occurrence_manual_status()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status is distinct from old.status
     and coalesce(current_setting('schednd.auto_skip', true), 'off') <> 'on' then
    new.auto_skipped := false;
  end if;
  return new;
end;
$$;

drop trigger if exists occurrences_manual_status on public.occurrences;
create trigger occurrences_manual_status
  before update of status on public.occurrences
  for each row execute function public.occurrence_manual_status();

revoke execute on function
  public.group_rule_minimum(),
  public.membership_rule_minimum(),
  public.apply_attendance_rule(),
  public.occurrence_manual_status()
from public, anon, authenticated;
