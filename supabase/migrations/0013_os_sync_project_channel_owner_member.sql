-- 0013_os_sync_project_channel_owner_member.sql
-- أمر سند ٢٠٢٧-٠١-٠٢ ١١:٤٦ص · مطبّق على قاعدة الإنتاج (akmcnqthsloivdyqdcfn) ١١:٥١ص القاهرة.
--
-- المشكلة: os_sync_project_channel كان بيعمل *نقل* عضوية على قناة المشروع:
--   لما بند يتنقل من لينة، وبعد ما يبقى مفيش بند مفتوح على اللينة القديمة،
--   كان بيشيل عضويتها — وكان ده بيشمل المالك (بودي) لو كان هو اللينة القديمة.
--   النتيجة: المالك بيتشال من قناة المشروع ويبقى أعمى عن البنود اللي بتتنقل،
--   وهي بالظبط اللي محتاجة عينه.
--
-- الإصلاح:
--   ١) المالك عضو دايم في قناة المشروع: إضافة بس، ومفيش أي مسار في الدالة بيشيله.
--   ٢) المالك = role_key='ceo' OR kind='owner' — بودي في perm_people عنده
--      kind='human' و role_key='ceo'، فشرط kind='owner' لوحده مش بيمسك حاجة.
--   ٣) الإضافة بتحصل على البنود الحية بس (مش مقفول/مؤرشف/ملغي).
--   ٤) النقل يشيل اللينة القديمة بس، وأبدًا مش بيشيل حد من نوع مالك.
--
-- الرجوع (rollback): التعريف السابق محفوظ في نهاية الملف كتعليق، ولسه هو
-- اللي شغال على الإنتاج قبل ١١:٥١ص ٢ يناير ٢٠٢٧.

CREATE OR REPLACE FUNCTION public.os_sync_project_channel()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_ch uuid; v_uid uuid; v_name text; v_left int;
begin
  if new.project_id is null then return new; end if;
  select id into v_ch from os_channels where project_id = new.project_id limit 1;
  if v_ch is null then return new; end if;

  /* (أمر سند ٢٠٢٧-٠١-٠٢ ١١:٤٦ص) المالك دايم عضو في قناة البند الحيّ: إضافة بس،
     ومفيش مسار في الدالة دي بيشيله. المالك = role_key='ceo' أو kind='owner'.
     البنود المقفولة/المؤرشفة/الملغية مبتضيفش حد (أمر سند ١١:٤٩ص). */
  if new.closed_at is null
     and new.archived_at is null
     and coalesce(new.status_type,'') not in ('completed','canceled') then
    insert into os_channel_members(channel_id, member_uid, member_name, joined_at)
    select v_ch, pp.auth_uid, pp.display_name, now()
      from perm_people pp
     where (pp.role_key = 'ceo' or pp.kind = 'owner')
       and coalesce(pp.active, true)
       and not exists (select 1 from os_channel_members m where m.channel_id = v_ch and m.member_uid = pp.auth_uid);
  end if;

  if new.assignee_ref is not null and length(btrim(new.assignee_ref)) > 0 then
    select uid, nm into v_uid, v_name from os_person_for_ref(new.assignee_ref);
    if v_uid is not null and not exists (select 1 from os_channel_members m where m.channel_id = v_ch and m.member_uid = v_uid) then
      insert into os_channel_members(channel_id, member_uid, member_name, joined_at) values (v_ch, v_uid, v_name, now());
    end if;
  end if;

  if tg_op = 'UPDATE' and old.assignee_ref is not null and old.assignee_ref is distinct from new.assignee_ref then
    select count(*) into v_left from pgos_issues
     where project_id = new.project_id and assignee_ref = old.assignee_ref and status_type not in ('completed','canceled');
    if v_left = 0 then
      select uid into v_uid from os_person_for_ref(old.assignee_ref);
      /* (أمر سند ٢٠٢٧-٠١-٠٢ ١١:٤٦ص) النقل يشيل اللينة القديمة بس — المالك مايتشالش أبدًا. */
      if v_uid is not null
         and not exists (select 1 from perm_people pp
                          where pp.auth_uid = v_uid and (pp.role_key = 'ceo' or pp.kind = 'owner'))
      then
        delete from os_channel_members where channel_id = v_ch and member_uid = v_uid;
      end if;
    end if;
  end if;
  return new;
end $function$;

-- ===== التعريف السابق (للرجوع) — كان شغال على الإنتاج قبل ٢٠٢٧-٠١-٠٢ ١١:٥١ص =====
-- CREATE OR REPLACE FUNCTION public.os_sync_project_channel()
--  RETURNS trigger
--  LANGUAGE plpgsql
--  SECURITY DEFINER
--  SET search_path TO 'public'
-- AS $function$
-- declare v_ch uuid; v_uid uuid; v_name text; v_left int;
-- begin
--   if new.project_id is null then return new; end if;
--   select id into v_ch from os_channels where project_id = new.project_id limit 1;
--   if v_ch is null then return new; end if;
--
--   if new.assignee_ref is not null and length(btrim(new.assignee_ref)) > 0 then
--     select uid, nm into v_uid, v_name from os_person_for_ref(new.assignee_ref);
--     if v_uid is not null and not exists (select 1 from os_channel_members m where m.channel_id = v_ch and m.member_uid = v_uid) then
--       insert into os_channel_members(channel_id, member_uid, member_name, joined_at) values (v_ch, v_uid, v_name, now());
--     end if;
--   end if;
--
--   if tg_op = 'UPDATE' and old.assignee_ref is not null and old.assignee_ref is distinct from new.assignee_ref then
--     select count(*) into v_left from pgos_issues
--      where project_id = new.project_id and assignee_ref = old.assignee_ref and status_type not in ('completed','canceled');
--     if v_left = 0 then
--       select uid into v_uid from os_person_for_ref(old.assignee_ref);
--       if v_uid is not null then
--         delete from os_channel_members where channel_id = v_ch and member_uid = v_uid;
--       end if;
--     end if;
--   end if;
--   return new;
-- end $function$;
