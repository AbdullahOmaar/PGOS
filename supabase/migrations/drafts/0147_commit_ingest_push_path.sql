-- OS-4 — مسار دفع الكومتات لأوس (بدل السحب من GitHub)
--
-- المشكلة اللي اتحلّت هنا:
--   `os_commit_sync_cycle` بتسحب من GitHub بتوكن في الخزنة (`github_commit_index`).
--   التوكن بيكهّل، والدورة بتفضل تفتح طلب ومحدش بيرد — من ١٩ ديسمبر ٢٠٢٦
--   صفر صف `processed`، وآخر كوميت اتسجل ١٨ ديسمبر. والكشف جاء متأخر ٥ أيام.
--
-- الحل: الريبو نفسه يدفع الكوميت لأوس من GitHub Action.
--   التوكن اللي في الـAction هو توكن الريبو المدمج (بيتجدد لوحده) — مفيش سر بيكهّل عندنا.
--
-- الدالة دي هي الباب الوحيد: توكن + ريبو مسموح + شكل لينك مطابق، وبعدها بتنادي
-- الدالة الموجودة أصلًا `os_commit_code_ref` اللي بتستخرج OS-nnnn / 3A-nnn من رسالة
-- الكوميت، بتسجل الصف في `os_commit_links`، وبتكتب `code_ref` على البند.

create or replace function public.os_commit_ingest(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare
  v_token text := nullif(btrim(coalesce(p->>'token','')), '');
  v_repo  text := nullif(btrim(coalesce(p->>'repo','')), '');
  v_sha   text := nullif(btrim(coalesce(p->>'sha','')), '');
  v_url   text := nullif(btrim(coalesce(p->>'url','')), '');
  v_msg   text := coalesce(p->>'message','');
  v_trusted boolean;
  v_actor text;
  v_allowed constant text[] := array[
    'AbdullahOmaar/family-expenses',
    'AbdullahOmaar/teacher-app',
    'AbdullahOmaar/pgos-site',
    'AbdullahOmaar/PGOS'
  ];
begin
  if v_token is null then
    return jsonb_build_object('ok', false, 'error', 'token_required');
  end if;

  -- توكن كتابة معروف. بيرجع trusted/actor_name — لو مش موثوق، مفيش إدخال.
  select w.trusted, w.actor_name into v_trusted, v_actor from public.os_system_write(v_token) w;
  if not coalesce(v_trusted, false) then
    return jsonb_build_object('ok', false, 'error', 'token_invalid');
  end if;

  -- مفيش إدخال من أي ريبو بره القايمة — الباب العام مايبقاش باب مفتوح.
  if v_repo is null or not (v_repo = any (v_allowed)) then
    return jsonb_build_object('ok', false, 'error', 'repo_not_allowed', 'repo', v_repo);
  end if;

  if v_sha is null or v_url is null then
    return jsonb_build_object('ok', false, 'error', 'sha_and_url_required');
  end if;

  -- اللينك لازم يكون كوميت فعلي في نفس الريبو — مش أي URL.
  if v_url <> 'https://github.com/' || v_repo || '/commit/' || v_sha then
    return jsonb_build_object('ok', false, 'error', 'url_mismatch', 'url', v_url);
  end if;

  return public.os_commit_code_ref(jsonb_build_object(
    'sha', v_sha,
    'url', v_url,
    'message', v_msg,
    'repo', v_repo
  ));
end
$fn$;

revoke all on function public.os_commit_ingest(jsonb) from public;
grant execute on function public.os_commit_ingest(jsonb) to anon, authenticated;

-- الدورة الاحتياطية (سحب) تفضل شغالة كشبكة أمان لحد ما الـAction يثبت،
-- وبتتوسّع تشمل family-expenses وفرع إنتاج teacher-app اللي مكانوش مرصودين خالص.
select cron.alter_job(
  (select jobid from cron.job where jobname = 'os_commit_sync'),
  command => $cmd$
    select set_config('os.agent_ref','agent:system:os_commit_sync',true);
    select public.os_commit_sync_cycle(
      '[{"repo":"AbdullahOmaar/teacher-app","branch":"AbdullahOmaar-patch-5"},
        {"repo":"AbdullahOmaar/pgos-site","branch":"main"},
        {"repo":"AbdullahOmaar/family-expenses","branch":"main"}]'::jsonb);
  $cmd$
);


-- المراقبة: لو آخر كوميت مسجل أقدم من ٦ ساعات، إشعار للمالك.
-- (kind لازم يكون من القايمة المسموحة في os_notifications_kind_check، وrecipient_uid إلزامي
--  — الاتنين اتكشفوا بالتشغيل مش بالقراية.)
create or replace function public.os_commit_freshness_check()
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $fn$
declare
  v_last timestamptz;
  v_age  interval;
  v_owner uuid;
begin
  select max(seen_at) into v_last from public.os_commit_links;
  v_age := now() - coalesce(v_last, 'epoch'::timestamptz);
  if v_age < interval '6 hours' then
    return jsonb_build_object('ok', true, 'stale', false, 'last', v_last);
  end if;
  select p.auth_uid into v_owner
    from public.perm_people p
   where p.kind = 'human' and p.is_admin and p.active and p.auth_uid is not null
   order by p.auth_uid
   limit 1;
  if v_owner is null then
    return jsonb_build_object('ok', false, 'stale', true, 'error', 'no_recipient', 'last', v_last);
  end if;
  insert into public.os_notifications(id, kind, recipient_uid, actor_name, body, created_at)
  values (gen_random_uuid(), 'critical', v_owner, 'اوس — مزامنة الكومتات',
          format('آخر كوميت مسجل في اوس عمره %s (آخر واحد: %s). يعني فيه push ومحدش وصّل.', v_age, coalesce(v_last::text,'—')),
          now());
  return jsonb_build_object('ok', true, 'stale', true, 'last', v_last, 'age', v_age::text);
end
$fn$;

select cron.schedule('os_commit_freshness', '17 * * * *',
  $$select public.os_commit_freshness_check();$$);
