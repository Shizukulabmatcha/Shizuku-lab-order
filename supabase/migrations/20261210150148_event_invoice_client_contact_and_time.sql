alter table public.event_packages
  add column if not exists contact_person text not null default '',
  add column if not exists event_time text not null default '';
