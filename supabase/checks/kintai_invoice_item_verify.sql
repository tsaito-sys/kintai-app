-- ============================================================
-- 20261207_kintai_invoice_item.sql（月ごとの追加明細を DB に保存する）の実行後の確認 SQL
--
-- 使い方:
--   Supabase Dashboard > SQL Editor に、このファイル全体を貼って 1 回実行する
--   （DROP → CREATE TEMP → DO → SELECT の 4 文で 1 組。最後の SELECT の結果が表で出る）。
--   期待値: 判定の列がすべて OK（先頭の「まとめ」行は NG の件数 0）
--
-- 本番のデータを残さないための作り（kintai_closing_verify.sql と同じ）:
--   ・動作テスト（I5〜I7）は 1 件ずつ、DO ブロックの中の BEGIN〜EXCEPTION のブロックで動かし、
--     ブロックの最後で必ずエラーを出してそのブロックを取り消す
--   ・テストの人は auth.users の一番古いユーザー（本人）と 2 番目に古いユーザー（管理者役）
--   ・テストの月は 2099年1月・2月（I7 の一部は締めの対象外の 2026年10月）。
--     締め（提出・承認・差し戻し）は private の関数に「今日」＝ 2099-02-01 を渡して呼ぶ（Slack 通知は送らない）
--   ・本人・管理者として動かすときは、request.jwt.claims を入れて SET LOCAL ROLE authenticated にする
--   ・最後に I0 として、テストの行が残っていないことを確かめる
--
-- 結果の見方:
--   55000:invoice_item_month_closed … 締めた月なので止まった
--   42501:*      … 権限がない・RLS で止まった（期待が「番号:*」の項目は、エラーの番号だけを比べる）
--   23514:*      … CHECK 制約の違反
--   23502:*      … NOT NULL の違反
--
-- 確認する項目:
--   I1  テーブル・列・既定値・CHECK・参照・索引・説明
--   I2  権限：authenticated は SELECT・DELETE と列ごとの INSERT・UPDATE（user_id・month は書き換えられない）。anon は何もできない
--   I3  ポリシー 4 つ（本人と管理者が読める。本人だけが書ける）
--   I4  トリガー・関数（SECURITY DEFINER / INVOKER・search_path・実行できる人）
--   I5  本人として動かす：保存の関数で置き換える。範囲外の値は止まり、全部取り消される
--   I6  管理者として動かす：本人の明細を読めるが、書けない
--   I7  締めとの関係：提出済・承認済の月は止まる。差し戻すと直せる。SQL Editor でも止まる
--   I0  テストの行が残っていない
-- ============================================================

DROP TABLE IF EXISTS pg_temp.invoice_item_result;
CREATE TEMP TABLE invoice_item_result (
  seq    integer,
  item   text,
  label  text,
  expect text,
  got    text
);

DO $$
DECLARE
  v_uid           uuid;
  v_admin         uuid;
  v_items_before  bigint;
  v_kintai_before bigint;
  v_close_before  bigint;
  v_prof_before   text;
  v_got           text;
  v_steps         text[];
  v_n             integer;
  v_seq           integer := 0;
  v_case          record;
  c_marker        constant text := 'invoice item verify test';

  -- よく使う手順（{uid} = 本人、{admin} = 管理者役、{marker} = テスト用の作業内容 に置き換えて実行する）
  c_as_user     constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{uid}","role":"authenticated"}', true)$q$;
  c_as_admin    constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{admin}","role":"authenticated","app_metadata":{"role":"admin"}}', true)$q$;
  c_role        constant text := 'SET LOCAL ROLE authenticated';
  c_reset       constant text := 'RESET ROLE';
  -- 保存（交通費 1 × 1,100、その他 0.5 × 1,001、その他 1 × −3,000）
  c_save3       constant text := $q$SELECT public.save_kintai_invoice_items('2099-01-01',
                   '[{"kind":"transport","name":"交通費","qty":"1","unit_price":"1100","taxable":false},
                     {"kind":"other","name":"調整","qty":"0.5","unit_price":"1001","taxable":true},
                     {"kind":"other","name":"値引き","qty":1,"unit_price":-3000,"taxable":true}]')::text$q$;
  c_save1       constant text := $q$SELECT public.save_kintai_invoice_items('2099-01-01',
                   '[{"kind":"other","name":"再保存","qty":2,"unit_price":500,"taxable":true}]')::text$q$;
  c_save_empty  constant text := $q$SELECT public.save_kintai_invoice_items('2099-01-01', '[]')::text$q$;
  c_save_feb    constant text := $q$SELECT public.save_kintai_invoice_items('2099-02-01',
                   '[{"kind":"other","name":"2月","qty":1,"unit_price":100,"taxable":true}]')::text$q$;
  c_list        constant text := $q$SELECT coalesce(string_agg(sort_order || ':' || kind || ':' || name || ':' || qty || ':' || unit_price || ':' || taxable,
                   ',' ORDER BY sort_order), '（なし）')
                   FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01'$q$;
  c_cnt         constant text := $q$SELECT count(*)::text FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01'$q$;
  c_cnt_feb     constant text := $q$SELECT count(*)::text FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-02-01'$q$;
  c_upd         constant text := $q$UPDATE public.kintai_invoice_item SET name = '変更', qty = 3
                   WHERE user_id = '{uid}' AND month = '2099-01-01' AND sort_order = 1 RETURNING name || ' ' || qty$q$;
  c_del         constant text := $q$WITH d AS (DELETE FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01' RETURNING 1)
                   SELECT count(*)::text FROM d$q$;
  c_ins_direct  constant text := $q$INSERT INTO public.kintai_invoice_item (user_id, month, kind, name, qty, unit_price, taxable, sort_order)
                   VALUES ('{uid}', '2099-01-01', 'other', '直接', 1, 100, true, 9) RETURNING (id IS NOT NULL)::text$q$;
  c_ins_admin   constant text := $q$INSERT INTO public.kintai_invoice_item (user_id, month, kind, name, qty, unit_price, taxable, sort_order)
                   VALUES ('{admin}', '2099-01-01', 'other', '管理者役', 1, 100, true, 0)$q$;
  -- 締め（postgres で動かす。「今日」は 2099-02-01）
  c_ins_kintai  constant text := $q$INSERT INTO public.kintai (date, start_time, end_time, break_min, memo, user_id) VALUES
                   ('2099-01-05', '09:00', '18:00', 60, '{marker}', '{uid}')$q$;
  c_submit      constant text := $q$SELECT private.kintai_closing_submit('{uid}', '2099-01-01', '{uid}', '2099-02-01')$q$;
  c_return      constant text := $q$SELECT private.kintai_closing_return('{uid}', '2099-01-01', '{admin}')$q$;
  c_rate        constant text := $q$INSERT INTO public.profiles (id, name, inv_rate) VALUES ('{uid}', 'invoice item verify', 1500)
                   ON CONFLICT (id) DO UPDATE SET inv_rate = 1500$q$;
  c_approve     constant text := $q$SELECT private.kintai_closing_approve('{uid}', '2099-01-01', '{admin}')$q$;
  -- 一行の保存（{items} の部分を差し替えて使う）
  c_one         constant text := $q$SELECT public.save_kintai_invoice_items('2099-01-01', '[{items}]')::text$q$;
BEGIN
  SELECT id INTO v_uid FROM auth.users ORDER BY created_at, id LIMIT 1;
  SELECT id INTO v_admin FROM auth.users WHERE id <> v_uid ORDER BY created_at, id LIMIT 1;
  IF v_uid IS NULL OR v_admin IS NULL THEN
    RAISE EXCEPTION 'auth.users に 2 人以上いないため確認できません（本人と管理者役に別の人が必要）';
  END IF;
  SELECT count(*) INTO v_items_before FROM public.kintai_invoice_item;
  SELECT count(*) INTO v_kintai_before FROM public.kintai WHERE memo = c_marker;
  SELECT count(*) INTO v_close_before FROM public.kintai_closing WHERE month >= DATE '2099-01-01';
  SELECT coalesce((SELECT md5(p::text) FROM public.profiles p WHERE p.id = v_uid), '（行なし）') INTO v_prof_before;

  -- ---------- I1〜I4 定義・権限（読み取りのみ） ----------
  INSERT INTO pg_temp.invoice_item_result
  SELECT v_seq + n, item, label, expect, coalesce(got, 'null')
  FROM (VALUES
    (1, 'I1', 'テーブルがあり、RLS が有効', 'true',
        (SELECT relrowsecurity::text FROM pg_class WHERE oid = to_regclass('public.kintai_invoice_item'))),
    (2, 'I1', '列：名前・型・NOT NULL（並び順）',
        'id:bigint:true,user_id:uuid:true,month:date:true,kind:text:true,name:text:true,qty:numeric:true,unit_price:numeric:true,taxable:boolean:true,sort_order:integer:true,created_at:timestamp with time zone:true,updated_at:timestamp with time zone:true',
        (SELECT string_agg(a.attname::text || ':' || format_type(a.atttypid, a.atttypmod) || ':' || a.attnotnull::text, ',' ORDER BY a.attnum)
           FROM pg_attribute a WHERE a.attrelid = to_regclass('public.kintai_invoice_item') AND a.attnum > 0 AND NOT a.attisdropped)),
    (3, 'I1', 'id は自動採番（GENERATED ALWAYS）', 'a',
        (SELECT a.attidentity::text FROM pg_attribute a
          WHERE a.attrelid = to_regclass('public.kintai_invoice_item') AND a.attname = 'id')),
    (4, 'I1', '既定値（品名・作成日時・更新日時）', 'name:''''::text,created_at:now(),updated_at:now()',
        (SELECT string_agg(a.attname::text || ':' || pg_get_expr(d.adbin, d.adrelid), ',' ORDER BY a.attnum)
           FROM pg_attribute a JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = to_regclass('public.kintai_invoice_item') AND NOT a.attisdropped)),
    (5, 'I1', 'CHECK 制約',
        'kintai_invoice_item_kind_chk,kintai_invoice_item_month_chk,kintai_invoice_item_name_len_chk,kintai_invoice_item_qty_chk,kintai_invoice_item_sort_order_chk,kintai_invoice_item_transport_chk,kintai_invoice_item_unit_price_chk',
        (SELECT string_agg(conname::text, ',' ORDER BY conname::text COLLATE "C") FROM pg_constraint
          WHERE conrelid = to_regclass('public.kintai_invoice_item') AND contype = 'c')),
    (6, 'I1', 'user_id は auth.users を参照（ON DELETE なし）', '1',
        (SELECT count(*)::text FROM pg_constraint
          WHERE conrelid = to_regclass('public.kintai_invoice_item') AND contype = 'f'
            AND confrelid = 'auth.users'::regclass AND confdeltype = 'a')),
    (7, 'I1', '索引 (user_id, month, sort_order)', '1',
        (SELECT count(*)::text FROM pg_indexes
          WHERE schemaname = 'public' AND tablename = 'kintai_invoice_item'
            AND indexname = 'kintai_invoice_item_user_month_idx'
            AND indexdef LIKE '%(user_id, month, sort_order)%')),
    (8, 'I1', '説明（テーブルの COMMENT・列の COMMENT の数）', 'true 6',
        (obj_description(to_regclass('public.kintai_invoice_item'), 'pg_class') IS NOT NULL)::text || ' ' ||
        (SELECT count(*)::text FROM pg_attribute a
          WHERE a.attrelid = to_regclass('public.kintai_invoice_item') AND a.attnum > 0 AND NOT a.attisdropped
            AND col_description(a.attrelid, a.attnum) IS NOT NULL)),

    (9, 'I2', 'authenticated のテーブル単位：INSERT・UPDATE・SELECT・DELETE', 'false false true true',
        has_table_privilege('authenticated', 'public.kintai_invoice_item', 'INSERT')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_item', 'UPDATE')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_item', 'SELECT')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_item', 'DELETE')::text),
    (10, 'I2', 'authenticated が INSERT できる列（id・日時は入れられない）',
        'kind,month,name,qty,sort_order,taxable,unit_price,user_id',
        (SELECT string_agg(a.attname::text, ',' ORDER BY a.attname::text COLLATE "C") FROM pg_attribute a
          WHERE a.attrelid = 'public.kintai_invoice_item'::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND has_column_privilege('authenticated', 'public.kintai_invoice_item', a.attnum, 'INSERT'))),
    (11, 'I2', 'authenticated が UPDATE できる列（user_id・month は書き換えられない）',
        'kind,name,qty,sort_order,taxable,unit_price',
        (SELECT string_agg(a.attname::text, ',' ORDER BY a.attname::text COLLATE "C") FROM pg_attribute a
          WHERE a.attrelid = 'public.kintai_invoice_item'::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND has_column_privilege('authenticated', 'public.kintai_invoice_item', a.attnum, 'UPDATE'))),
    (12, 'I2', 'authenticated の TRUNCATE・REFERENCES・TRIGGER', 'false false false',
        has_table_privilege('authenticated', 'public.kintai_invoice_item', 'TRUNCATE')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_item', 'REFERENCES')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_item', 'TRIGGER')::text),
    (13, 'I2', 'anon：読めない・消せない・どの列も足せない・書けない', 'false false false false',
        has_table_privilege('anon', 'public.kintai_invoice_item', 'SELECT')::text || ' ' ||
        has_table_privilege('anon', 'public.kintai_invoice_item', 'DELETE')::text || ' ' ||
        (SELECT coalesce(bool_or(has_column_privilege('anon', 'public.kintai_invoice_item', a.attnum, 'INSERT')), false)::text
           FROM pg_attribute a WHERE a.attrelid = 'public.kintai_invoice_item'::regclass AND a.attnum > 0 AND NOT a.attisdropped) || ' ' ||
        (SELECT coalesce(bool_or(has_column_privilege('anon', 'public.kintai_invoice_item', a.attnum, 'UPDATE')), false)::text
           FROM pg_attribute a WHERE a.attrelid = 'public.kintai_invoice_item'::regclass AND a.attnum > 0 AND NOT a.attisdropped)),
    (14, 'I2', '自動採番の sequence：authenticated・anon は使えない', 'false false',
        has_sequence_privilege('authenticated', pg_get_serial_sequence('public.kintai_invoice_item', 'id'), 'USAGE')::text || ' ' ||
        has_sequence_privilege('anon', pg_get_serial_sequence('public.kintai_invoice_item', 'id'), 'USAGE')::text),

    (15, 'I3', 'ポリシー（名前:種類）',
        'kintai_invoice_item_delete:d,kintai_invoice_item_insert:a,kintai_invoice_item_select:r,kintai_invoice_item_update:w',
        (SELECT string_agg(polname::text || ':' || polcmd::text, ',' ORDER BY polname::text COLLATE "C") FROM pg_policy
          WHERE polrelid = 'public.kintai_invoice_item'::regclass)),
    (16, 'I3', 'ポリシーはどれも authenticated 向け・PERMISSIVE', '4',
        (SELECT count(*)::text FROM pg_policy
          WHERE polrelid = 'public.kintai_invoice_item'::regclass AND polpermissive
            AND polroles = ARRAY['authenticated'::regrole::oid])),

    (17, 'I4', 'トリガー（名前:種類:有効）。種類 31 = BEFORE・行ごと・INSERT・UPDATE・DELETE', 'kintai_invoice_item_guard:31:O',
        (SELECT string_agg(t.tgname::text || ':' || t.tgtype::text || ':' || t.tgenabled::text, ',' ORDER BY t.tgname::text)
           FROM pg_trigger t WHERE t.tgrelid = 'public.kintai_invoice_item'::regclass AND NOT t.tgisinternal)),
    (18, 'I4', 'public.kintai_invoice_item_guard：SECURITY DEFINER・search_path・だれも直接は実行できない', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('public.kintai_invoice_item_guard()')
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (19, 'I4', 'private.kintai_invoice_item_assert_month_open：SECURITY DEFINER・search_path・PUBLIC・anon・authenticated は実行できない', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('private.kintai_invoice_item_assert_month_open(uuid, date)')
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (20, 'I4', 'public.save_kintai_invoice_items：SECURITY INVOKER・search_path・authenticated だけ実行できる', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('public.save_kintai_invoice_items(date, jsonb)')
            AND NOT p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (21, 'I4', '（参考）追加明細の行の数（判定しない）', '—',
        '—（' || v_items_before::text || ' 行）')
  ) AS v(n, item, label, expect, got);
  v_seq := v_seq + 21;

  -- ---------- I5〜I7 動作テスト（1 件ずつ取り消す） ----------
  FOR v_case IN
    SELECT * FROM (VALUES
      -- I5 本人
      ('I5', '保存の関数で 3 行入れる（戻り値）',
       ARRAY[c_as_user, c_role, c_save3],
       '3'),
      ('I5', '3 行が配列の順に入る（並び順:種類:品名:数量:単価:課税）',
       ARRAY[c_as_user, c_role, c_save3, c_list],
       '0:transport:交通費:1:1100:false,1:other:調整:0.5:1001:true,2:other:値引き:1:-3000:true'),
      ('I5', 'もう一度保存すると置き換わる',
       ARRAY[c_as_user, c_role, c_save3, c_save1, c_list],
       '0:other:再保存:2:500:true'),
      ('I5', '空の配列で保存すると、その月の明細がなくなる',
       ARRAY[c_as_user, c_role, c_save3, c_save_empty, c_cnt],
       '0'),
      ('I5', 'ほかの月（2099年2月）の明細は消えない',
       ARRAY[c_as_user, c_role, c_save_feb, c_save3, c_save_empty, c_cnt_feb],
       '1'),
      ('I5', '50 行は入る',
       ARRAY[c_as_user, c_role,
             $q$SELECT public.save_kintai_invoice_items('2099-01-01',
                 (SELECT jsonb_agg(jsonb_build_object('kind', 'other', 'name', '行' || g, 'qty', 1, 'unit_price', g, 'taxable', true))
                    FROM generate_series(1, 50) g))::text$q$],
       '50'),
      ('I5', '51 行',
       ARRAY[c_as_user, c_role,
             $q$SELECT public.save_kintai_invoice_items('2099-01-01',
                 (SELECT jsonb_agg(jsonb_build_object('kind', 'other', 'name', '行' || g, 'qty', 1, 'unit_price', g, 'taxable', true))
                    FROM generate_series(1, 51) g))::text$q$],
       '22023:invoice_item_too_many'),
      ('I5', '配列でない',
       ARRAY[c_as_user, c_role, $q$SELECT public.save_kintai_invoice_items('2099-01-01', '{}')::text$q$],
       '22023:invoice_item_invalid'),
      ('I5', '行がオブジェクトでない',
       ARRAY[c_as_user, c_role, $q$SELECT public.save_kintai_invoice_items('2099-01-01', '[1]')::text$q$],
       '22023:invoice_item_invalid'),
      ('I5', '月が1日でない',
       ARRAY[c_as_user, c_role, $q$SELECT public.save_kintai_invoice_items('2099-01-15', '[]')::text$q$],
       '22023:invoice_item_month_invalid'),
      ('I5', 'ログインしていない（sub なし）で保存',
       ARRAY[$q$SELECT set_config('request.jwt.claims', '{"role":"authenticated"}', true)$q$, c_role, c_save1],
       '42501:*'),
      ('I5', '数量 0',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":0,"unit_price":1,"taxable":true}')],
       '23514:*'),
      ('I5', '数量の小数 5 桁（0.00001）',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":"0.00001","unit_price":1,"taxable":true}')],
       '23514:*'),
      ('I5', '数量 100,000',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":100000,"unit_price":1,"taxable":true}')],
       '23514:*'),
      ('I5', '数量 0.0001・99,999・末尾の 0（1.50000）は入る',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}',
             '{"kind":"other","qty":"0.0001","unit_price":1,"taxable":true},
              {"kind":"other","qty":99999,"unit_price":1,"taxable":true},
              {"kind":"other","qty":"1.50000","unit_price":1,"taxable":true}')],
       '3'),
      ('I5', '単価の小数 3 桁（1.001）',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":1,"unit_price":"1.001","taxable":true}')],
       '23514:*'),
      ('I5', '単価 100,000,000',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":1,"unit_price":100000000,"taxable":true}')],
       '23514:*'),
      ('I5', '単価 −100,000,000',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":1,"unit_price":-100000000,"taxable":true}')],
       '23514:*'),
      ('I5', '単価 ±99,999,999・小数 2 桁（−0.01）は入る（その他はマイナスも入る）',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}',
             '{"kind":"other","qty":1,"unit_price":99999999,"taxable":true},
              {"kind":"other","qty":1,"unit_price":-99999999,"taxable":false},
              {"kind":"other","qty":1,"unit_price":"-0.01","taxable":true}')],
       '3'),
      ('I5', '交通費で課税',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"transport","qty":1,"unit_price":1000,"taxable":true}')],
       '23514:*'),
      ('I5', '交通費でマイナスの単価',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"transport","qty":1,"unit_price":-1,"taxable":false}')],
       '23514:*'),
      ('I5', '種類が transport・other 以外',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"fee","qty":1,"unit_price":1,"taxable":true}')],
       '23514:*'),
      ('I5', '種類がない',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"qty":1,"unit_price":1,"taxable":true}')],
       '23502:*'),
      ('I5', '品名 201 文字',
       ARRAY[c_as_user, c_role,
             $q$SELECT public.save_kintai_invoice_items('2099-01-01',
                 jsonb_build_array(jsonb_build_object('kind', 'other', 'name', repeat('あ', 201), 'qty', 1, 'unit_price', 1, 'taxable', true)))::text$q$],
       '23514:*'),
      ('I5', '品名 200 文字は入る・品名がなければ空',
       ARRAY[c_as_user, c_role,
             $q$SELECT public.save_kintai_invoice_items('2099-01-01',
                 jsonb_build_array(jsonb_build_object('kind', 'other', 'name', repeat('あ', 200), 'qty', 1, 'unit_price', 1, 'taxable', true),
                                   jsonb_build_object('kind', 'other', 'qty', 1, 'unit_price', 1, 'taxable', true)))$q$,
             $q$SELECT string_agg(char_length(name)::text, ' ' ORDER BY sort_order)
                 FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       '200 0'),
      ('I5', '違反の行を含む保存は全部取り消され、前の 3 行が残る（エラーの番号 行数）',
       ARRAY[c_as_user, c_role, c_save3,
             $q$DO $d$ BEGIN
                  PERFORM public.save_kintai_invoice_items('2099-01-01',
                    '[{"kind":"other","name":"ok","qty":1,"unit_price":1,"taxable":true},
                      {"kind":"other","name":"ng","qty":0,"unit_price":1,"taxable":true}]');
                EXCEPTION WHEN others THEN
                  PERFORM set_config('verify.invoice_item_err', SQLSTATE, true);
                END $d$ $q$,
             $q$SELECT current_setting('verify.invoice_item_err', true) || ' ' ||
                 (SELECT count(*) FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01')::text$q$],
       '23514 3'),
      ('I5', '本人が直接 INSERT できる（自動採番が動く）',
       ARRAY[c_as_user, c_role, c_ins_direct],
       'true'),
      ('I5', '本人が他人の user_id で INSERT',
       ARRAY[c_as_user, c_role,
             $q$INSERT INTO public.kintai_invoice_item (user_id, month, kind, name, qty, unit_price, taxable, sort_order)
                 VALUES ('{admin}', '2099-01-01', 'other', 'x', 1, 1, true, 0) RETURNING id::text$q$],
       '42501:*'),
      ('I5', '本人が自分の行の品名・数量を UPDATE できる',
       ARRAY[c_as_user, c_role, c_save3, c_upd],
       '変更 3'),
      ('I5', '本人が月を UPDATE',
       ARRAY[c_as_user, c_role, c_save3,
             $q$UPDATE public.kintai_invoice_item SET month = '2099-02-01' WHERE user_id = '{uid}' AND month = '2099-01-01' RETURNING id::text$q$],
       '42501:*'),
      ('I5', '本人が user_id を UPDATE',
       ARRAY[c_as_user, c_role, c_save3,
             $q$UPDATE public.kintai_invoice_item SET user_id = '{admin}' WHERE user_id = '{uid}' AND month = '2099-01-01' RETURNING id::text$q$],
       '42501:*'),
      ('I5', '本人が自分の行を消せる',
       ARRAY[c_as_user, c_role, c_save3, c_del],
       '3'),
      ('I5', 'UPDATE で更新日時が今の日時になる（postgres が 2000年を書いても、トリガーが今の日時にする）',
       ARRAY[c_as_user, c_role, c_save3, c_reset,
             $q$UPDATE public.kintai_invoice_item SET updated_at = '2000-01-01'
                 WHERE user_id = '{uid}' AND month = '2099-01-01' AND sort_order = 0 RETURNING (updated_at = now())::text$q$],
       'true'),
      ('I5', '本人が他人の明細を読む（見えない）',
       ARRAY[c_ins_admin, c_as_user, c_role,
             $q$SELECT count(*)::text FROM public.kintai_invoice_item WHERE user_id = '{admin}'$q$],
       '0'),
      ('I5', '本人が他人の明細を UPDATE（0 行）',
       ARRAY[c_ins_admin, c_as_user, c_role,
             $q$WITH u AS (UPDATE public.kintai_invoice_item SET name = 'x' WHERE user_id = '{admin}' RETURNING 1) SELECT count(*)::text FROM u$q$],
       '0'),
      ('I5', '本人が他人の明細を DELETE（0 行）',
       ARRAY[c_ins_admin, c_as_user, c_role,
             $q$WITH d AS (DELETE FROM public.kintai_invoice_item WHERE user_id = '{admin}' RETURNING 1) SELECT count(*)::text FROM d$q$],
       '0'),

      -- I6 管理者
      ('I6', '管理者が本人の明細を読める',
       ARRAY[c_as_user, c_role, c_save3, c_as_admin, c_cnt],
       '3'),
      ('I6', '管理者が本人の明細を UPDATE（0 行）',
       ARRAY[c_as_user, c_role, c_save3, c_as_admin,
             $q$WITH u AS (UPDATE public.kintai_invoice_item SET name = 'x' WHERE user_id = '{uid}' RETURNING 1) SELECT count(*)::text FROM u$q$],
       '0'),
      ('I6', '管理者が本人の明細を DELETE（0 行）',
       ARRAY[c_as_user, c_role, c_save3, c_as_admin, c_del],
       '0'),
      ('I6', '管理者が本人の user_id で INSERT',
       ARRAY[c_as_admin, c_role, c_ins_direct],
       '42501:*'),
      ('I6', '管理者が保存の関数を呼ぶと、管理者自身の行になる（本人の行 管理者の行）',
       ARRAY[c_as_user, c_role, c_save3, c_as_admin, c_save1,
             $q$SELECT (SELECT count(*) FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01')::text || ' ' ||
                       (SELECT count(*) FROM public.kintai_invoice_item WHERE user_id = '{admin}' AND month = '2099-01-01')::text$q$],
       '3 1'),

      -- I7 締めとの関係（明細 3 行を入れてから、postgres で提出する）
      ('I7', '提出済：保存',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role, c_save1],
       '55000:invoice_item_month_closed'),
      ('I7', '提出済：空の配列で保存（行を消す）',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role, c_save_empty],
       '55000:invoice_item_month_closed'),
      ('I7', '提出済：UPDATE',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role, c_upd],
       '55000:invoice_item_month_closed'),
      ('I7', '提出済：DELETE',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role, c_del],
       '55000:invoice_item_month_closed'),
      ('I7', '提出済：INSERT',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role, c_ins_direct],
       '55000:invoice_item_month_closed'),
      ('I7', '提出済：明細は読める',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role, c_cnt],
       '3'),
      ('I7', '提出済：ほかの月（2099年2月）は保存できる',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role, c_save_feb],
       '1'),
      ('I7', '提出済：締めの対象外の月（2026年10月）は保存できる',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_role,
             $q$SELECT public.save_kintai_invoice_items('2026-10-01',
                 '[{"kind":"other","name":"10月","qty":1,"unit_price":100,"taxable":true}]')::text$q$],
       '1'),
      ('I7', '差し戻し後：保存できる',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_return, c_role, c_save1],
       '1'),
      ('I7', '再提出後：保存',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit, c_return, c_submit, c_role, c_save1],
       '55000:invoice_item_month_closed'),
      ('I7', '承認後：保存',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_rate, c_submit, c_approve, c_role, c_save1],
       '55000:invoice_item_month_closed'),
      ('I7', '承認後の差し戻し：保存できる',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_rate, c_submit, c_approve, c_return, c_role, c_save1],
       '1'),
      ('I7', 'SQL Editor の権限（postgres）でも止まる',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_submit,
             $q$WITH d AS (DELETE FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01' RETURNING 1)
                 SELECT count(*)::text FROM d$q$],
       '55000:invoice_item_month_closed'),
      ('I7', '明細があっても提出・承認はできる（締めの関数は変えていない）',
       ARRAY[c_ins_kintai, c_as_user, c_role, c_save3, c_reset, c_rate, c_submit, c_approve,
             $q$SELECT status || ' ' || amount::text FROM public.kintai_closing WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'approved 12000')
    ) AS v(item, label, steps, expect)
  LOOP
    v_got := NULL;
    SELECT array_agg(replace(replace(replace(s, '{uid}', v_uid::text), '{admin}', v_admin::text), '{marker}', c_marker) ORDER BY ord)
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
    INSERT INTO pg_temp.invoice_item_result VALUES (v_seq, v_case.item, v_case.label, v_case.expect, v_got);
  END LOOP;

  -- ---------- I0 テストの行が残っていない ----------
  INSERT INTO pg_temp.invoice_item_result VALUES
    (v_seq + 1, 'I0', '追加明細の行の数が実行前と同じ', v_items_before::text,
     (SELECT count(*)::text FROM public.kintai_invoice_item)),
    (v_seq + 2, 'I0', 'テストの月（2099年1月・2月）の追加明細がない', '0',
     (SELECT count(*)::text FROM public.kintai_invoice_item WHERE month >= DATE '2099-01-01')),
    (v_seq + 3, 'I0', 'テスト用の勤怠が実行前と同じ数', v_kintai_before::text,
     (SELECT count(*)::text FROM public.kintai WHERE memo = c_marker)),
    (v_seq + 4, 'I0', '2099年以降の締めが実行前と同じ数', v_close_before::text,
     (SELECT count(*)::text FROM public.kintai_closing WHERE month >= DATE '2099-01-01')),
    (v_seq + 5, 'I0', '本人の profiles の行が実行前と同じ（md5）', v_prof_before,
     coalesce((SELECT md5(p::text) FROM public.profiles p WHERE p.id = v_uid), '（行なし）'));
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
  FROM pg_temp.invoice_item_result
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
