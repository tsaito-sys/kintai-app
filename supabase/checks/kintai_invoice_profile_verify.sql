-- ============================================================
-- 20261207_kintai_invoice_profile.sql（請求書の設定を DB に移す）の実行後の確認 SQL
--
-- 使い方:
--   Supabase Dashboard > SQL Editor に、このファイル全体を貼って 1 回実行する
--   （DROP → CREATE TEMP → DO → SELECT の 4 文で 1 組。最後の SELECT の結果が表で出る）。
--   期待値: 判定の列がすべて OK（先頭の「まとめ」行は NG の件数 0）
--
-- 本番のデータを残さないための作り（kintai_closing_verify.sql と同じ）:
--   ・動作テスト（Q5・Q6）は 1 件ずつ、DO ブロックの中の BEGIN〜EXCEPTION のブロックで動かし、
--     ブロックの最後で必ずエラーを出してそのブロックを取り消す
--   ・テストの人は auth.users の一番古いユーザー（本人）と 2 番目に古いユーザー（管理者役）。
--     本人の profiles の行は、ブロックの中で消して作り直してから試す（取り消すので残らない）
--   ・本人・管理者として動かすときは、request.jwt.claims を入れて SET LOCAL ROLE authenticated にする
--   ・最後に Q0 として、本人・管理者役の profiles の行が実行前と同じであることを確かめる
--
-- 結果の見方:
--   42501:*      … 権限がない（期待が「番号:*」の項目は、エラーの番号だけを比べる）
--   23514:*      … CHECK 制約の違反
--   22P02:*      … 型に合わない値（整数の列に 8.5 など）
--   （結果なし） … 0 行（RLS で対象の行が見えない）
--
-- 確認する項目:
--   Q1  列（型・NULL 可・既定値・説明）と CHECK 制約
--   Q2  権限：authenticated は列ごとの INSERT・UPDATE（源泉徴収の 3 列は書けない）。anon は何もできない
--   Q3  profiles のポリシーは前のまま 3 つ。profiles にトリガーはない
--   Q4  源泉徴収の関数：SECURITY DEFINER・search_path・実行できる人
--   Q5  本人として動かす：請求書の設定を書ける。源泉徴収は読めるが書けない。CHECK で止まる
--   Q6  管理者として動かす：関数で源泉徴収を書ける（日時・人も入る）。直接は書けない
--   Q0  本人・管理者役の profiles の行が実行前と同じ
-- ============================================================

DROP TABLE IF EXISTS pg_temp.invoice_profile_result;
CREATE TEMP TABLE invoice_profile_result (
  seq    integer,
  item   text,
  label  text,
  expect text,
  got    text
);

DO $$
DECLARE
  v_uid         uuid;
  v_admin       uuid;
  v_uid_before  text;
  v_adm_before  text;
  v_got         text;
  v_steps       text[];
  v_n           integer;
  v_seq         integer := 0;
  v_case        record;

  -- よく使う手順（{uid} = 本人、{admin} = 管理者 に置き換えて実行する）
  c_prof_del    constant text := $q$DELETE FROM public.profiles WHERE id = '{uid}'$q$;
  c_prof_new    constant text := $q$INSERT INTO public.profiles (id, name) VALUES ('{uid}', 'invoice verify')$q$;
  c_admin_prof  constant text := $q$INSERT INTO public.profiles (id, name) VALUES ('{admin}', 'invoice verify admin')
                   ON CONFLICT (id) DO NOTHING$q$;
  c_as_user     constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{uid}","role":"authenticated"}', true)$q$;
  c_as_admin    constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{admin}","role":"authenticated","app_metadata":{"role":"admin"}}', true)$q$;
  c_role        constant text := 'SET LOCAL ROLE authenticated';
  c_reset       constant text := 'RESET ROLE';
  c_set_true    constant text := $q$SELECT public.set_invoice_withholding('{uid}', true)::text$q$;
  c_set_false   constant text := $q$SELECT public.set_invoice_withholding('{uid}', false)::text$q$;
  -- 源泉徴収の状態：「値 日時が入っているか 変えた人が管理者役か」
  c_wstate      constant text := $q$SELECT inv_withholding::text || ' ' || (inv_withholding_updated_at IS NOT NULL)::text || ' ' ||
                   coalesce((inv_withholding_updated_by = '{admin}')::text, 'null')
                   FROM public.profiles WHERE id = '{uid}'$q$;
BEGIN
  SELECT id INTO v_uid FROM auth.users ORDER BY created_at, id LIMIT 1;
  SELECT id INTO v_admin FROM auth.users WHERE id <> v_uid ORDER BY created_at, id LIMIT 1;
  IF v_uid IS NULL OR v_admin IS NULL THEN
    RAISE EXCEPTION 'auth.users に 2 人以上いないため確認できません（本人と管理者役に別の人が必要）';
  END IF;
  SELECT coalesce((SELECT md5(p::text) FROM public.profiles p WHERE p.id = v_uid), '（行なし）')   INTO v_uid_before;
  SELECT coalesce((SELECT md5(p::text) FROM public.profiles p WHERE p.id = v_admin), '（行なし）') INTO v_adm_before;

  -- ---------- Q1〜Q4 定義・権限（読み取りのみ） ----------
  INSERT INTO pg_temp.invoice_profile_result
  SELECT v_seq + n, item, label, expect, coalesce(got, 'null')
  FROM (VALUES
    (1, 'Q1', '列 inv_client：型・NOT NULL・既定値', 'text false ',
        (SELECT format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' ' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attname = 'inv_client' AND NOT a.attisdropped)),
    (2, 'Q1', '列 inv_tax_rate：型・NOT NULL・既定値', 'integer false ',
        (SELECT format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' ' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attname = 'inv_tax_rate' AND NOT a.attisdropped)),
    (3, 'Q1', '列 inv_main_taxable：型・NOT NULL・既定値', 'boolean false ',
        (SELECT format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' ' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attname = 'inv_main_taxable' AND NOT a.attisdropped)),
    (4, 'Q1', '列 inv_note：型・NOT NULL・既定値', 'text false ',
        (SELECT format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' ' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attname = 'inv_note' AND NOT a.attisdropped)),
    (5, 'Q1', '列 inv_withholding：型・NOT NULL・既定値（なし）', 'boolean true false',
        (SELECT format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' ' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attname = 'inv_withholding' AND NOT a.attisdropped)),
    (6, 'Q1', '列 inv_withholding_updated_at：型・NOT NULL・既定値', 'timestamp with time zone false ',
        (SELECT format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' ' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attname = 'inv_withholding_updated_at' AND NOT a.attisdropped)),
    (7, 'Q1', '列 inv_withholding_updated_by：型・NOT NULL・既定値', 'uuid false ',
        (SELECT format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull::text || ' ' || coalesce(pg_get_expr(d.adbin, d.adrelid), '')
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attname = 'inv_withholding_updated_by' AND NOT a.attisdropped)),
    (8, 'Q1', '足した 7 列の説明（COMMENT）の数', '7',
        (SELECT count(*)::text FROM pg_attribute a
          WHERE a.attrelid = 'public.profiles'::regclass AND NOT a.attisdropped
            AND a.attname IN ('inv_client', 'inv_tax_rate', 'inv_main_taxable', 'inv_note',
                              'inv_withholding', 'inv_withholding_updated_at', 'inv_withholding_updated_by')
            AND col_description(a.attrelid, a.attnum) IS NOT NULL)),
    (9, 'Q1', 'CHECK 制約（請求先の長さ・税率・備考の長さ）', 'profiles_inv_client_len_chk,profiles_inv_note_len_chk,profiles_inv_tax_rate_chk',
        (SELECT string_agg(conname::text, ',' ORDER BY conname::text COLLATE "C") FROM pg_constraint
          WHERE conrelid = 'public.profiles'::regclass AND contype = 'c'
            AND conname IN ('profiles_inv_client_len_chk', 'profiles_inv_tax_rate_chk', 'profiles_inv_note_len_chk'))),
    (10, 'Q1', '（参考）源泉徴収「あり」の人の数（判定しない）', '—',
        '—（' || (SELECT count(*) FROM public.profiles WHERE inv_withholding)::text || ' 人）'),

    (11, 'Q2', 'authenticated のテーブル単位：INSERT・UPDATE・SELECT・DELETE', 'false false true true',
        has_table_privilege('authenticated', 'public.profiles', 'INSERT')::text || ' ' ||
        has_table_privilege('authenticated', 'public.profiles', 'UPDATE')::text || ' ' ||
        has_table_privilege('authenticated', 'public.profiles', 'SELECT')::text || ' ' ||
        has_table_privilege('authenticated', 'public.profiles', 'DELETE')::text),
    (12, 'Q2', 'authenticated が UPDATE できる列（name・前の 13 列・新しい 4 列）',
        'inv_account_name,inv_account_no,inv_account_type,inv_address,inv_bank,inv_branch,inv_branch_no,inv_client,inv_email,inv_invoice_reg,inv_issuer,inv_main_taxable,inv_note,inv_rate,inv_tax_rate,inv_tel,inv_zip,name',
        (SELECT string_agg(a.attname::text, ',' ORDER BY a.attname::text COLLATE "C") FROM pg_attribute a
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND has_column_privilege('authenticated', 'public.profiles', a.attnum, 'UPDATE'))),
    (13, 'Q2', 'authenticated が INSERT できる列', 'id,name',
        (SELECT string_agg(a.attname::text, ',' ORDER BY a.attname::text COLLATE "C") FROM pg_attribute a
          WHERE a.attrelid = 'public.profiles'::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND has_column_privilege('authenticated', 'public.profiles', a.attnum, 'INSERT'))),
    (14, 'Q2', 'authenticated は源泉徴収を読める', 'true',
        has_column_privilege('authenticated', 'public.profiles', 'inv_withholding', 'SELECT')::text),
    (15, 'Q2', 'anon：読めない・足せない・書けない', 'false false false',
        has_column_privilege('anon', 'public.profiles', 'inv_withholding', 'SELECT')::text || ' ' ||
        has_column_privilege('anon', 'public.profiles', 'id', 'INSERT')::text || ' ' ||
        has_column_privilege('anon', 'public.profiles', 'inv_client', 'UPDATE')::text),

    (16, 'Q3', 'profiles のポリシー（前のまま）', 'profiles_insert:a,profiles_select:r,profiles_update:w',
        (SELECT string_agg(polname::text || ':' || polcmd::text, ',' ORDER BY polname::text COLLATE "C") FROM pg_policy
          WHERE polrelid = 'public.profiles'::regclass)),
    (17, 'Q3', 'profiles のトリガーの数（内部のものを除く）', '0',
        (SELECT count(*)::text FROM pg_trigger t
          WHERE t.tgrelid = 'public.profiles'::regclass AND NOT t.tgisinternal)),

    (18, 'Q4', 'public.set_invoice_withholding：SECURITY DEFINER・search_path・authenticated だけ実行できる', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('public.set_invoice_withholding(uuid, boolean)')
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (19, 'Q4', 'private.invoice_set_withholding：SECURITY DEFINER・search_path・PUBLIC・anon・authenticated は実行できない', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('private.invoice_set_withholding(uuid, boolean, uuid)')
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0)))
  ) AS v(n, item, label, expect, got);
  v_seq := v_seq + 19;

  -- ---------- Q5・Q6 動作テスト（1 件ずつ取り消す） ----------
  FOR v_case IN
    SELECT * FROM (VALUES
      -- Q5 本人
      ('Q5', '本人が請求先・税率・課税区分・備考を書ける',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_client = '確認社', inv_tax_rate = 8, inv_main_taxable = false, inv_note = '備考'
                 WHERE id = '{uid}'
                 RETURNING inv_client || ' ' || inv_tax_rate || ' ' || inv_main_taxable || ' ' || inv_note$q$],
       '確認社 8 false 備考'),
      ('Q5', '本人が前の画面の列（名前・単価・発行者・口座名義）を書ける',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET name = 'verify', inv_rate = 1234, inv_issuer = '発行者', inv_account_name = 'カクニン'
                 WHERE id = '{uid}'
                 RETURNING name || ' ' || inv_rate || ' ' || inv_issuer || ' ' || inv_account_name$q$],
       'verify 1234 発行者 カクニン'),
      ('Q5', '本人が自分の源泉徴収を読める（新しい行は「なし」）',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$SELECT inv_withholding::text FROM public.profiles WHERE id = '{uid}'$q$],
       'false'),
      ('Q5', '本人が自分の源泉徴収を書く',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_withholding = true WHERE id = '{uid}' RETURNING inv_withholding::text$q$],
       '42501:*'),
      ('Q5', '本人が源泉徴収を変えた日時・人を書く',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_withholding_updated_at = now(), inv_withholding_updated_by = '{uid}'
                 WHERE id = '{uid}' RETURNING id::text$q$],
       '42501:*'),
      ('Q5', '本人が請求先と源泉徴収を一緒に書く（全体が止まる）',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_client = 'x', inv_withholding = true WHERE id = '{uid}' RETURNING inv_client$q$],
       '42501:*'),
      ('Q5', '本人が源泉徴収「あり」で profiles を足す',
       ARRAY[c_prof_del, c_as_user, c_role,
             $q$INSERT INTO public.profiles (id, name, inv_withholding) VALUES ('{uid}', 'x', true) RETURNING id::text$q$],
       '42501:*'),
      ('Q5', '本人が id・name だけで profiles を足せる（源泉徴収は「なし」）',
       ARRAY[c_prof_del, c_as_user, c_role,
             $q$INSERT INTO public.profiles (id, name) VALUES ('{uid}', 'x') RETURNING inv_withholding::text$q$],
       'false'),
      ('Q5', '本人が他人の請求先を書き換える（RLS で 0 行）',
       ARRAY[c_admin_prof, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_client = 'x' WHERE id = '{admin}' RETURNING id::text$q$],
       '（結果なし）'),
      ('Q5', '税率 101',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_tax_rate = 101 WHERE id = '{uid}' RETURNING id::text$q$],
       '23514:*'),
      ('Q5', '税率 −1',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_tax_rate = -1 WHERE id = '{uid}' RETURNING id::text$q$],
       '23514:*'),
      ('Q5', '税率 8.5（整数でない。画面からは文字列で届く）',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_tax_rate = '8.5' WHERE id = '{uid}' RETURNING id::text$q$],
       '22P02:*'),
      ('Q5', '税率 0 と 100 は入る',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_tax_rate = 0 WHERE id = '{uid}'$q$,
             $q$UPDATE public.profiles SET inv_tax_rate = 100 WHERE id = '{uid}' RETURNING inv_tax_rate::text$q$],
       '100'),
      ('Q5', '請求先 201 文字',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_client = repeat('あ', 201) WHERE id = '{uid}' RETURNING id::text$q$],
       '23514:*'),
      ('Q5', '備考 1001 文字',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_note = repeat('あ', 1001) WHERE id = '{uid}' RETURNING id::text$q$],
       '23514:*'),
      ('Q5', '請求先 200 文字・備考 1000 文字は入る',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$UPDATE public.profiles SET inv_client = repeat('あ', 200), inv_note = repeat('あ', 1000) WHERE id = '{uid}'
                 RETURNING char_length(inv_client) || ' ' || char_length(inv_note)$q$],
       '200 1000'),
      ('Q5', '本人が set_invoice_withholding を呼ぶ',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role, c_set_true],
       '42501:invoice_admin_only'),
      ('Q5', 'ログインしていない（sub なし）で set_invoice_withholding を呼ぶ',
       ARRAY[$q$SELECT set_config('request.jwt.claims', '{"role":"authenticated"}', true)$q$, c_role, c_set_true],
       '42501:*'),
      ('Q5', '本人が private の本体を直接呼ぶ',
       ARRAY[c_prof_del, c_prof_new, c_as_user, c_role,
             $q$SELECT private.invoice_set_withholding('{uid}', true, '{uid}')::text$q$],
       '42501:*'),

      -- Q6 管理者
      ('Q6', '管理者が「あり」にする（戻り値）',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role, c_set_true],
       'true'),
      ('Q6', '「あり」にすると、日時と変えた管理者が入る',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role, c_set_true, c_reset, c_wstate],
       'true true true'),
      ('Q6', '「あり」→「なし」に戻せる',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role, c_set_true, c_set_false, c_reset, c_wstate],
       'false true true'),
      ('Q6', '同じ値（なし → なし）では日時・人を書かない',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role, c_set_false, c_reset, c_wstate],
       'false false null'),
      ('Q6', 'profiles の行がない人',
       ARRAY[c_as_admin, c_role,
             $q$SELECT public.set_invoice_withholding('00000000-0000-0000-0000-000000000000', true)::text$q$],
       'P0002:invoice_profile_not_found'),
      ('Q6', '値が NULL',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role,
             $q$SELECT public.set_invoice_withholding('{uid}', NULL)::text$q$],
       '22023:invoice_withholding_invalid'),
      ('Q6', '管理者が他人の源泉徴収を UPDATE で直接書く',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role,
             $q$UPDATE public.profiles SET inv_withholding = true WHERE id = '{uid}' RETURNING id::text$q$],
       '42501:*'),
      ('Q6', '管理者が他人の請求先を書き換える（RLS で 0 行）',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role,
             $q$UPDATE public.profiles SET inv_client = 'x' WHERE id = '{uid}' RETURNING id::text$q$],
       '（結果なし）'),
      ('Q6', '管理者が他人の源泉徴収を読める',
       ARRAY[c_prof_del, c_prof_new, c_as_admin, c_role,
             $q$SELECT inv_withholding::text FROM public.profiles WHERE id = '{uid}'$q$],
       'false')
    ) AS v(item, label, steps, expect)
  LOOP
    v_got := NULL;
    SELECT array_agg(replace(replace(s, '{uid}', v_uid::text), '{admin}', v_admin::text) ORDER BY ord)
      INTO v_steps
    FROM unnest(v_case.steps) WITH ORDINALITY AS t(s, ord);
    v_n := array_length(v_steps, 1);

    BEGIN
      FOR i IN 1 .. v_n - 1 LOOP
        EXECUTE v_steps[i];
      END LOOP;
      EXECUTE v_steps[v_n] INTO v_got;
      v_got := coalesce(v_got, '（結果なし）');

      -- 必ずここでブロックを取り消す（テスト用の行を残さない。役割も postgres に戻る）
      RAISE EXCEPTION 'rollback this test' USING ERRCODE = 'TSTRB';
    EXCEPTION
      WHEN SQLSTATE 'TSTRB' THEN
        NULL;  -- 取り消し済み。v_got は残っている
      WHEN others THEN
        v_got := SQLSTATE || ':' ||
                 coalesce(substring(SQLERRM FROM '((?:kintai_(?:closing|month)|invoice)_[a-z_]+)'), SQLERRM);
    END;

    v_seq := v_seq + 1;
    INSERT INTO pg_temp.invoice_profile_result VALUES (v_seq, v_case.item, v_case.label, v_case.expect, v_got);
  END LOOP;

  -- ---------- Q0 本人・管理者役の profiles が実行前と同じ ----------
  INSERT INTO pg_temp.invoice_profile_result VALUES
    (v_seq + 1, 'Q0', '本人の profiles の行が実行前と同じ（md5）', v_uid_before,
     coalesce((SELECT md5(p::text) FROM public.profiles p WHERE p.id = v_uid), '（行なし）')),
    (v_seq + 2, 'Q0', '管理者役の profiles の行が実行前と同じ（md5）', v_adm_before,
     coalesce((SELECT md5(p::text) FROM public.profiles p WHERE p.id = v_admin), '（行なし）'));
END;
$$;

-- 結果（先頭の「まとめ」行で NG の件数を見る。期待値: 0）
--   期待が「—」の行（参考）は判定しない
WITH r AS (
  SELECT seq, item, label, expect, got,
         CASE WHEN expect = '—' THEN '—'
              WHEN got IS NOT DISTINCT FROM expect
                OR (right(expect, 2) = ':*' AND split_part(got, ':', 1) = split_part(expect, ':', 1))
              THEN 'OK' ELSE 'NG' END AS judge
  FROM pg_temp.invoice_profile_result
)
SELECT judge AS 判定, item AS 項目, label AS 内容, expect AS 期待, got AS 結果
FROM (
  SELECT 0 AS seq, CASE WHEN count(*) FILTER (WHERE judge = 'NG') = 0 THEN 'OK' ELSE 'NG' END AS judge,
         'まとめ' AS item, 'NG の件数' AS label, '0' AS expect,
         (count(*) FILTER (WHERE judge = 'NG'))::text AS got
  FROM r
  UNION ALL
  SELECT seq, judge, item, label, expect, got FROM r
) t
ORDER BY seq;
