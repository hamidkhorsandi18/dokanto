-- An example migration: applied once, on the next deploy. Rename, change or delete this file
-- before you push if you do not want the table. Add new changes as new files (later names run later).
create table if not exists public.notes (
  id bigint generated always as identity primary key,
  body text not null,
  created_at timestamptz not null default now()
);

alter table public.notes enable row level security;
