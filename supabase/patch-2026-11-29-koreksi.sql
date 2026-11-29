-- ============================================================
-- Patch 2026-11-29: fitur "Perlu dikoreksi"
--   * Soal salah/kosong dari sesi umum yang sudah dikumpulkan masuk daftar koreksi peserta itu;
--     sesi umum terbaru belum dihitung (jatuh tempo setelah sesi baru berikutnya selesai).
--   * Tabel review_done, fungsi _review_pending, RPC app_review_list dan app_review_check.
-- Bersifat tambahan. Aman dijalankan ulang. Tidak mengubah fungsi lain.
-- ============================================================
begin;

-- ---------- Koreksi: soal yang salah/kosong muncul lagi setelah sesi baru ----------
create table if not exists review_done (
  profile_id  uuid not null references profiles(id) on delete cascade,
  question_id uuid not null references questions(id) on delete cascade,
  done_at     timestamptz not null default now(),
  primary key (profile_id, question_id)
);
alter table review_done enable row level security;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on table review_done from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on table review_done from authenticated';
  end if;
end $$;

-- Soal "perlu dikoreksi" milik satu peserta = salah/kosong di sesi umum yang sudah dikumpulkan,
-- KECUALI sesi umum terbaru (baru jatuh tempo setelah peserta menyelesaikan sesi umum berikutnya).
-- Keluar dari daftar bila sudah dikoreksi benar setelah sesi itu, atau bila di sesi/latihan yang lebih baru dijawab benar.
-- Latihan pribadi (kind = 'latihan') tidak dihitung sebagai sumber maupun sebagai "sesi terbaru".
create or replace function _review_pending(p_profile uuid)
returns table (qid uuid, mine text, session_title text, submitted_at timestamptz)
language sql stable security definer set search_path = public, extensions as $$
  select distinct on (q.id) q.id, coalesce(a.answers ->> (q.id::text), '-'), s.title, a.submitted_at
  from attempts a
  join sessions s on s.id = a.session_id and s.owner is null and s.kind = 'sesi'
  cross join lateral unnest(s.question_ids) as u(qid)
  join questions q on q.id = u.qid and q.active
  join question_keys k on k.question_id = q.id
  where a.profile_id = p_profile
    and a.submitted_at is not null
    and a.session_id <> (select a0.session_id
                         from attempts a0 join sessions s0 on s0.id = a0.session_id and s0.owner is null and s0.kind = 'sesi'
                         where a0.profile_id = p_profile and a0.submitted_at is not null
                         order by a0.submitted_at desc limit 1)
    and (a.answers ->> (q.id::text)) is distinct from k.answer
    and not exists (select 1 from review_done d
                    where d.profile_id = p_profile and d.question_id = q.id and d.done_at > a.submitted_at)
    and not exists (select 1 from attempts a2 join sessions s2 on s2.id = a2.session_id
                    where a2.profile_id = p_profile and a2.submitted_at > a.submitted_at
                      and q.id = any (s2.question_ids) and (a2.answers ->> (q.id::text)) = k.answer)
  order by q.id, a.submitted_at desc
$$;
revoke execute on function _review_pending(uuid) from public, anon, authenticated;

-- Daftar koreksi peserta (tanpa kunci)
create or replace function app_review_list(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r profiles; v jsonb;
begin
  r := _me(p_token);
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', q.id, 'bank', b.name, 'stem', q.stem, 'image', q.image, 'options', q.options,
           'mine', p.mine, 'session', p.session_title) order by p.submitted_at, q.num, q.id), '[]'::jsonb) into v
  from _review_pending(r.id) p
  join questions q on q.id = p.qid
  join banks b on b.id = q.bank_id;
  return v;
end $$;

-- Cek jawaban koreksi: kunci dibuka hanya untuk soal yang memang ada di daftar koreksi peserta ini
create or replace function app_review_check(p_token uuid, p_qid uuid, p_answer text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r profiles; k text;
begin
  r := _me(p_token);
  if p_answer is null or p_answer !~ '^[A-E]$' then raise exception 'Jawaban tidak valid.'; end if;
  if p_qid is null or not exists (select 1 from _review_pending(r.id) where qid = p_qid) then
    raise exception 'Soal ini tidak ada di daftar koreksi.';
  end if;
  select answer into k from question_keys where question_id = p_qid;
  if p_answer = k then
    insert into review_done (profile_id, question_id) values (r.id, p_qid)
    on conflict (profile_id, question_id) do update set done_at = now();
  end if;
  return jsonb_build_object('key', k, 'ok', p_answer = k);
end $$;

-- ---------- Buka fungsi ke aplikasi (kunci anon) ----------
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and (p.proname like 'app\_%' or p.proname like 'adm\_%')
  loop
    execute format('revoke all on function %s from public', f.sig);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('grant execute on function %s to anon', f.sig);
    end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

notify pgrst, 'reload schema';
commit;
