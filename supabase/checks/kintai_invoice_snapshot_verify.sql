-- ============================================================
-- 20261209_kintai_invoice_snapshot.sql（承認の時点で請求書の控えを作る）の実行後の確認 SQL
--
-- 使い方:
--   Supabase Dashboard > SQL Editor に、このファイル全体を貼って 1 回実行する
--   （DROP → CREATE TEMP → DO → SELECT の 4 文で 1 組。最後の SELECT の結果が表で出る）。
--   期待値: 判定の列がすべて OK（先頭の「まとめ」行は NG の件数 0）
--
-- 本番のデータを残さないための作り（kintai_invoice_item_verify.sql と同じ）:
--   ・動作テスト（S6〜S9）は 1 件ずつ、DO ブロックの中の BEGIN〜EXCEPTION のブロックで動かし、
--     ブロックの最後で必ずエラーを出してそのブロックを取り消す
--   ・テストの人は auth.users の一番古いユーザー（本人）と 2 番目に古いユーザー（管理者役）
--     本人の profiles は、ブロックの中で単価・源泉・請求先などをテスト用の値に書き換える（取り消される）
--   ・テストの月は 2099年1月（年をまたぐ確認だけ 2099年12月）。
--     締め（提出・承認・差し戻し）は private の関数に「今日」を渡して呼ぶ（Slack 通知は送らない）
--   ・本人・管理者として動かすときは、request.jwt.claims を入れて SET LOCAL ROLE authenticated にする
--   ・最後に S0 として、テストの行が残っていないことを確かめる
--
-- テストの基本の形（c_base）:
--   ・勤怠 2099-01-05 の 1 行（9:00〜18:00・休憩 60 分 = 480 分）
--   ・単価 60,000 円 → 業務委託費 480,000 円（課税）。税率 10%。源泉あり。請求先・発行者・振込先・備考は入れてある
--   ・明細 A（c_items_a）：交通費 1 × 1,100／その他（課税）1 × 5,000／その他（非課税・源泉の対象外）1 × 3,000／
--     その他（課税）1 × −2,000（過去の月の修正）
--
-- 結果の見方:
--   55000:invoice_withholding_negative   … 源泉の対象額がマイナスなので承認が止まった
--   55000:invoice_withholding_over_limit … 源泉の対象額が 100 万円を超えたので承認が止まった
--   55000:invoice_item_month_closed      … 締めた月なので明細を変えられなかった
--   42501:*      … 権限がない・RLS で止まった（期待が「番号:*」の項目は、エラーの番号だけを比べる）
--   23514:*      … CHECK 制約の違反
--   金額の並び   … 課税小計 非課税小計 消費税 合計 源泉の対象額 源泉徴収税額 差引ご請求金額
--
-- 確認する項目:
--   S1  控えのテーブル・列・既定値・CHECK・UNIQUE・参照・索引・説明
--   S2  控えの権限：authenticated は SELECT だけ。anon は何もできない
--   S3  控えのポリシー 1 つ（本人と管理者が読める）
--   S4  追加明細の「源泉の対象外」の列・CHECK・列ごとの権限
--   S5  関数（SECURITY DEFINER / INVOKER・search_path・実行できる人・承認と差し戻しが置き換わっている）
--   S6  承認で入る控えの中身と金額（源泉あり・なし、業務委託費が非課税、税率 8%、未設定、0・マイナス・100 万円）
--   S7  差し戻し・再承認（前の控えは無効で残る。番号は初回が YYYYMM-001、再承認は YYYYMM-001-2、-3…。
--       4-6（20261217_kintai_invoice_revision.sql）の実行後の番号。4-6 より前は YYYYMM-002）
--   S8  控えを読める人・書けない人、見込みの関数
--   S9  追加明細の「源泉の対象外」の印（保存・CHECK・締めた月）
--   S0  承認済の 2026年11月分に控えがない・テストの行が残っていない
-- ============================================================

DROP TABLE IF EXISTS pg_temp.invoice_snapshot_result;
CREATE TEMP TABLE invoice_snapshot_result (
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
  v_snap_before   bigint;
  v_items_before  bigint;
  v_kintai_before bigint;
  v_close_before  bigint;
  v_prof_before   text;
  v_got           text;
  v_steps         text[];
  v_n             integer;
  v_seq           integer := 0;
  v_case          record;
  c_marker        constant text := 'invoice snapshot verify test';

  -- よく使う手順（{uid} = 本人、{admin} = 管理者役、{marker} = テスト用の作業内容 に置き換えて実行する）
  c_as_user   constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{uid}","role":"authenticated"}', true)$q$;
  c_as_admin  constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{admin}","role":"authenticated","app_metadata":{"role":"admin"}}', true)$q$;
  -- 管理者役の人を、管理者の印なしで（ほかの本人として）
  c_as_other  constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{admin}","role":"authenticated"}', true)$q$;
  c_role      constant text := 'SET LOCAL ROLE authenticated';
  c_reset     constant text := 'RESET ROLE';

  -- 基本の形（postgres で動かす）
  c_kintai    constant text := $q$INSERT INTO public.kintai (date, start_time, end_time, break_min, memo, user_id) VALUES
                 ('2099-01-05', '09:00', '18:00', 60, '{marker}', '{uid}')$q$;
  c_prof      constant text := $q$INSERT INTO public.profiles (id, name) VALUES ('{uid}', 'invoice snapshot verify')
                 ON CONFLICT (id) DO NOTHING$q$;
  c_prof_set  constant text := $q$UPDATE public.profiles SET
                 inv_rate = 60000, inv_withholding = true, inv_main_taxable = true, inv_tax_rate = 10,
                 inv_client = 'テスト株式会社', inv_issuer = 'テスト 太郎', inv_zip = '100-0001', inv_address = '東京都千代田区',
                 inv_tel = '03-0000-0000', inv_email = NULL, inv_invoice_reg = NULL,
                 inv_bank = 'テスト銀行', inv_branch = '本店', inv_branch_no = '001', inv_account_type = '普通',
                 inv_account_no = '1234567', inv_account_name = 'テスト タロウ', inv_note = 'テストの備考'
                 WHERE id = '{uid}'$q$;
  c_base      constant text[] := ARRAY[c_kintai, c_prof, c_prof_set];

  -- profiles の変え方
  c_wh_off    constant text := $q$UPDATE public.profiles SET inv_withholding = false WHERE id = '{uid}'$q$;
  c_main_non  constant text := $q$UPDATE public.profiles SET inv_main_taxable = false WHERE id = '{uid}'$q$;
  c_tax8      constant text := $q$UPDATE public.profiles SET inv_tax_rate = 8 WHERE id = '{uid}'$q$;
  c_rate_1m   constant text := $q$UPDATE public.profiles SET inv_rate = 125000 WHERE id = '{uid}'$q$;   -- 480 分 → 1,000,000 円
  c_rate_null constant text := $q$UPDATE public.profiles SET inv_rate = NULL WHERE id = '{uid}'$q$;
  c_blank     constant text := $q$UPDATE public.profiles SET
                 inv_tax_rate = NULL, inv_main_taxable = NULL, inv_note = NULL,
                 inv_client = NULL, inv_issuer = NULL, inv_zip = NULL, inv_address = NULL, inv_tel = NULL,
                 inv_bank = NULL, inv_branch = NULL, inv_account_type = NULL, inv_account_no = NULL, inv_account_name = NULL
                 WHERE id = '{uid}'$q$;

  -- 明細（postgres で入れる）
  c_items_a   constant text := $q$INSERT INTO public.kintai_invoice_item
                 (user_id, month, kind, name, qty, unit_price, taxable, withholding_exempt, sort_order) VALUES
                 ('{uid}', '2099-01-01', 'transport', '交通費',     1,  1100, false, false, 0),
                 ('{uid}', '2099-01-01', 'other',     '課税の明細', 1,  5000, true,  false, 1),
                 ('{uid}', '2099-01-01', 'other',     '立替金',     1,  3000, false, true,  2),
                 ('{uid}', '2099-01-01', 'other',     '前月の修正', 1, -2000, true,  false, 3)$q$;
  -- 一行（{item} = 種類, 品名, 数量, 単価, 課税, 対象外）
  c_item      constant text := $q$INSERT INTO public.kintai_invoice_item
                 (user_id, month, kind, name, qty, unit_price, taxable, withholding_exempt, sort_order) VALUES
                 ('{uid}', '2099-01-01', {item}, 0)$q$;

  -- 締め（postgres で動かす。「今日」は 2099-02-01）
  c_submit    constant text := $q$SELECT private.kintai_closing_submit('{uid}', '2099-01-01', '{uid}', '2099-02-01')$q$;
  c_approve   constant text := $q$SELECT private.kintai_closing_approve('{uid}', '2099-01-01', '{admin}')$q$;
  c_return    constant text := $q$SELECT private.kintai_closing_return('{uid}', '2099-01-01', '{admin}')$q$;
  -- 承認を試し、止まったらエラーの番号を残す（そのあとの状態を見るため）
  c_try_approve constant text := $q$DO $d$ BEGIN
                   PERFORM private.kintai_closing_approve('{uid}', '2099-01-01', '{admin}');
                 EXCEPTION WHEN others THEN
                   PERFORM set_config('verify.snapshot_err', SQLSTATE, true);
                 END $d$ $q$;
  c_after_try constant text := $q$SELECT coalesce(current_setting('verify.snapshot_err', true), '（エラーなし）') || ' ' ||
                 (SELECT status FROM public.kintai_closing WHERE user_id = '{uid}' AND month = '2099-01-01') || ' ' ||
                 (SELECT count(*) FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}')::text$q$;

  -- 有効な控えの金額（課税小計 非課税小計 消費税 合計 対象額 源泉 差引）
  c_totals    constant text := $q$SELECT concat_ws(' ', taxable_subtotal, nontaxable_subtotal, tax, total,
                 withholding_base, withholding_tax, billed)
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$;
  -- 有効な控えの明細（種類:請求書の金額:請求書の課税:源泉の対象:源泉の計算の金額）
  c_items_view constant text := $q$SELECT string_agg(
                 (t.e ->> 'kind') || ':' || (t.e ->> 'invoice_amount') || ':' || (t.e ->> 'invoice_taxable') || ':' ||
                 (t.e ->> 'withholding_target') || ':' || coalesce(t.e ->> 'withholding_amount', '-'), ',' ORDER BY t.o)
                 FROM public.kintai_invoice_snapshot s
                 CROSS JOIN LATERAL jsonb_array_elements(s.data -> 'items') WITH ORDINALITY AS t(e, o)
                 WHERE s.user_id = '{uid}' AND s.month = '2099-01-01' AND s.voided_at IS NULL$q$;
  -- 保存の関数で一行（{items} を差し替える）
  c_one       constant text := $q$SELECT public.save_kintai_invoice_items('2099-01-01', '[{items}]')::text$q$;
  c_exempt_list constant text := $q$SELECT string_agg(kind || ':' || withholding_exempt::text, ',' ORDER BY sort_order)
                 FROM public.kintai_invoice_item WHERE user_id = '{uid}' AND month = '2099-01-01'$q$;
BEGIN
  SELECT id INTO v_uid FROM auth.users ORDER BY created_at, id LIMIT 1;
  SELECT id INTO v_admin FROM auth.users WHERE id <> v_uid ORDER BY created_at, id LIMIT 1;
  IF v_uid IS NULL OR v_admin IS NULL THEN
    RAISE EXCEPTION 'auth.users に 2 人以上いないため確認できません（本人と管理者役に別の人が必要）';
  END IF;
  SELECT count(*) INTO v_snap_before FROM public.kintai_invoice_snapshot;
  SELECT count(*) INTO v_items_before FROM public.kintai_invoice_item;
  SELECT count(*) INTO v_kintai_before FROM public.kintai WHERE memo = c_marker;
  SELECT count(*) INTO v_close_before FROM public.kintai_closing WHERE month >= DATE '2099-01-01';
  SELECT coalesce((SELECT md5(p::text) FROM public.profiles p WHERE p.id = v_uid), '（行なし）') INTO v_prof_before;

  -- ---------- S1〜S5 定義・権限（読み取りのみ） ----------
  INSERT INTO pg_temp.invoice_snapshot_result
  SELECT v_seq + n, item, label, expect, coalesce(got, 'null')
  FROM (VALUES
    (1, 'S1', '控えのテーブルがあり、RLS が有効', 'true',
        (SELECT relrowsecurity::text FROM pg_class WHERE oid = to_regclass('public.kintai_invoice_snapshot'))),
    (2, 'S1', '列：名前・型・NOT NULL（並び順）',
        'id:bigint:true,closing_id:bigint:true,user_id:uuid:true,month:date:true,seq:integer:true,invoice_no:text:true,issue_date:date:true,due_date:date:true,withholding:boolean:true,work_amount:bigint:true,taxable_subtotal:bigint:true,nontaxable_subtotal:bigint:true,tax:bigint:true,total:bigint:true,withholding_base:bigint:true,withholding_tax:bigint:true,billed:bigint:true,data:jsonb:true,calc_version:smallint:true,created_at:timestamp with time zone:true,created_by:uuid:false,voided_at:timestamp with time zone:false,voided_by:uuid:false',
        (SELECT string_agg(a.attname::text || ':' || format_type(a.atttypid, a.atttypmod) || ':' || a.attnotnull::text, ',' ORDER BY a.attnum)
           FROM pg_attribute a WHERE a.attrelid = to_regclass('public.kintai_invoice_snapshot') AND a.attnum > 0 AND NOT a.attisdropped)),
    (3, 'S1', 'id は自動採番（GENERATED ALWAYS）・既定値は作成日時だけ', 'a created_at:now()',
        (SELECT a.attidentity::text FROM pg_attribute a
          WHERE a.attrelid = to_regclass('public.kintai_invoice_snapshot') AND a.attname = 'id') || ' ' ||
        (SELECT string_agg(a.attname::text || ':' || pg_get_expr(d.adbin, d.adrelid), ',' ORDER BY a.attnum)
           FROM pg_attribute a JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = to_regclass('public.kintai_invoice_snapshot') AND NOT a.attisdropped)),
    (4, 'S1', 'CHECK 制約',
        'kintai_invoice_snapshot_amounts_chk,kintai_invoice_snapshot_data_chk,kintai_invoice_snapshot_month_chk,kintai_invoice_snapshot_seq_chk,kintai_invoice_snapshot_voided_chk',
        (SELECT string_agg(conname::text, ',' ORDER BY conname::text COLLATE "C") FROM pg_constraint
          WHERE conrelid = to_regclass('public.kintai_invoice_snapshot') AND contype = 'c')),
    (5, 'S1', 'UNIQUE 制約（締め×回数・本人×番号）',
        'kintai_invoice_snapshot_closing_seq_key,kintai_invoice_snapshot_user_no_key',
        (SELECT string_agg(conname::text, ',' ORDER BY conname::text COLLATE "C") FROM pg_constraint
          WHERE conrelid = to_regclass('public.kintai_invoice_snapshot') AND contype = 'u')),
    (6, 'S1', '参照：auth.users と kintai_closing（ON DELETE なし）', 'auth.users:a,public.kintai_closing:a',
        (SELECT string_agg(n.nspname || '.' || r.relname || ':' || c.confdeltype::text, ',' ORDER BY n.nspname || '.' || r.relname)
           FROM pg_constraint c
           JOIN pg_class r ON r.oid = c.confrelid
           JOIN pg_namespace n ON n.oid = r.relnamespace
          WHERE c.conrelid = to_regclass('public.kintai_invoice_snapshot') AND c.contype = 'f')),
    (7, 'S1', '有効な控えは 1 つの締めに 1 つ（部分 UNIQUE 索引）・本人×月の索引', '1 1',
        (SELECT count(*)::text FROM pg_indexes
          WHERE schemaname = 'public' AND tablename = 'kintai_invoice_snapshot'
            AND indexname = 'kintai_invoice_snapshot_active_key'
            AND indexdef LIKE 'CREATE UNIQUE INDEX%(closing_id) WHERE (voided_at IS NULL)') || ' ' ||
        (SELECT count(*)::text FROM pg_indexes
          WHERE schemaname = 'public' AND tablename = 'kintai_invoice_snapshot'
            AND indexname = 'kintai_invoice_snapshot_user_month_idx'
            AND indexdef LIKE '%(user_id, month)%')),
    (8, 'S1', '説明（テーブルの COMMENT・列の COMMENT の数）', 'true 8',
        (obj_description(to_regclass('public.kintai_invoice_snapshot'), 'pg_class') IS NOT NULL)::text || ' ' ||
        (SELECT count(*)::text FROM pg_attribute a
          WHERE a.attrelid = to_regclass('public.kintai_invoice_snapshot') AND a.attnum > 0 AND NOT a.attisdropped
            AND col_description(a.attrelid, a.attnum) IS NOT NULL)),

    (9, 'S2', 'authenticated のテーブル単位：INSERT・UPDATE・SELECT・DELETE', 'false false true false',
        has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'INSERT')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'UPDATE')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'SELECT')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'DELETE')::text),
    (10, 'S2', 'authenticated の TRUNCATE・REFERENCES・TRIGGER', 'false false false',
        has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'TRUNCATE')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'REFERENCES')::text || ' ' ||
        has_table_privilege('authenticated', 'public.kintai_invoice_snapshot', 'TRIGGER')::text),
    (11, 'S2', 'authenticated はどの列も INSERT・UPDATE できない', 'false false',
        (SELECT coalesce(bool_or(has_column_privilege('authenticated', 'public.kintai_invoice_snapshot', a.attnum, 'INSERT')), false)::text
           FROM pg_attribute a WHERE a.attrelid = 'public.kintai_invoice_snapshot'::regclass AND a.attnum > 0 AND NOT a.attisdropped) || ' ' ||
        (SELECT coalesce(bool_or(has_column_privilege('authenticated', 'public.kintai_invoice_snapshot', a.attnum, 'UPDATE')), false)::text
           FROM pg_attribute a WHERE a.attrelid = 'public.kintai_invoice_snapshot'::regclass AND a.attnum > 0 AND NOT a.attisdropped)),
    (12, 'S2', 'anon：読めない・どの列も足せない', 'false false',
        has_table_privilege('anon', 'public.kintai_invoice_snapshot', 'SELECT')::text || ' ' ||
        (SELECT coalesce(bool_or(has_column_privilege('anon', 'public.kintai_invoice_snapshot', a.attnum, 'INSERT')), false)::text
           FROM pg_attribute a WHERE a.attrelid = 'public.kintai_invoice_snapshot'::regclass AND a.attnum > 0 AND NOT a.attisdropped)),
    (13, 'S2', '自動採番の sequence：authenticated・anon は使えない', 'false false',
        has_sequence_privilege('authenticated', pg_get_serial_sequence('public.kintai_invoice_snapshot', 'id'), 'USAGE')::text || ' ' ||
        has_sequence_privilege('anon', pg_get_serial_sequence('public.kintai_invoice_snapshot', 'id'), 'USAGE')::text),

    (14, 'S3', 'ポリシー（名前:種類）', 'kintai_invoice_snapshot_select:r',
        (SELECT string_agg(polname::text || ':' || polcmd::text, ',' ORDER BY polname::text COLLATE "C") FROM pg_policy
          WHERE polrelid = 'public.kintai_invoice_snapshot'::regclass)),
    (15, 'S3', 'ポリシーは authenticated 向け・PERMISSIVE', '1',
        (SELECT count(*)::text FROM pg_policy
          WHERE polrelid = 'public.kintai_invoice_snapshot'::regclass AND polpermissive
            AND polroles = ARRAY['authenticated'::regrole::oid])),

    (16, 'S4', '追加明細の withholding_exempt：型・NOT NULL・既定値', 'boolean:true:false',
        (SELECT format_type(a.atttypid, a.atttypmod) || ':' || a.attnotnull::text || ':' || pg_get_expr(d.adbin, d.adrelid)
           FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = 'public.kintai_invoice_item'::regclass AND a.attname = 'withholding_exempt' AND NOT a.attisdropped)),
    (17, 'S4', '追加明細の CHECK 制約（exempt_chk が増えた）',
        'kintai_invoice_item_exempt_chk,kintai_invoice_item_kind_chk,kintai_invoice_item_month_chk,kintai_invoice_item_name_len_chk,kintai_invoice_item_qty_chk,kintai_invoice_item_sort_order_chk,kintai_invoice_item_transport_chk,kintai_invoice_item_unit_price_chk',
        (SELECT string_agg(conname::text, ',' ORDER BY conname::text COLLATE "C") FROM pg_constraint
          WHERE conrelid = 'public.kintai_invoice_item'::regclass AND contype = 'c')),
    (18, 'S4', '追加明細の種類は今までどおり（transport・other）', 'true',
        (SELECT (pg_get_constraintdef(oid) LIKE '%transport%other%' AND pg_get_constraintdef(oid) NOT LIKE '%correction%')::text
           FROM pg_constraint WHERE conrelid = 'public.kintai_invoice_item'::regclass AND conname = 'kintai_invoice_item_kind_chk')),
    (19, 'S4', 'authenticated が INSERT できる列',
        'kind,month,name,qty,sort_order,taxable,unit_price,user_id,withholding_exempt',
        (SELECT string_agg(a.attname::text, ',' ORDER BY a.attname::text COLLATE "C") FROM pg_attribute a
          WHERE a.attrelid = 'public.kintai_invoice_item'::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND has_column_privilege('authenticated', 'public.kintai_invoice_item', a.attnum, 'INSERT'))),
    (20, 'S4', 'authenticated が UPDATE できる列',
        'kind,name,qty,sort_order,taxable,unit_price,withholding_exempt',
        (SELECT string_agg(a.attname::text, ',' ORDER BY a.attname::text COLLATE "C") FROM pg_attribute a
          WHERE a.attrelid = 'public.kintai_invoice_item'::regclass AND a.attnum > 0 AND NOT a.attisdropped
            AND has_column_privilege('authenticated', 'public.kintai_invoice_item', a.attnum, 'UPDATE'))),
    (21, 'S4', 'anon は withholding_exempt を足せない・書けない', 'false false',
        has_column_privilege('anon', 'public.kintai_invoice_item', 'withholding_exempt', 'INSERT')::text || ' ' ||
        has_column_privilege('anon', 'public.kintai_invoice_item', 'withholding_exempt', 'UPDATE')::text),

    (22, 'S5', 'private.kintai_invoice_build：SECURITY DEFINER・search_path・PUBLIC・anon・authenticated は実行できない', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('private.kintai_invoice_build(uuid, date, integer, integer, integer)')
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (23, 'S5', 'public.preview_kintai_invoice：SECURITY DEFINER・search_path・authenticated だけ実行できる', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('public.preview_kintai_invoice(uuid, date)')
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (24, 'S5', '承認・差し戻しの private の関数：PUBLIC・anon・authenticated は実行できない', '2',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid IN (to_regprocedure('private.kintai_closing_approve(uuid, date, uuid)'),
                          to_regprocedure('private.kintai_closing_return(uuid, date, uuid)'))
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (25, 'S5', '承認の関数が控えを作り、差し戻しの関数が控えを無効にする（置き換わっている）', 'true true',
        (SELECT (prosrc LIKE '%kintai_invoice_build%' AND prosrc LIKE '%INSERT INTO public.kintai_invoice_snapshot%')::text
           FROM pg_proc WHERE oid = to_regprocedure('private.kintai_closing_approve(uuid, date, uuid)')) || ' ' ||
        (SELECT (prosrc LIKE '%UPDATE public.kintai_invoice_snapshot%')::text
           FROM pg_proc WHERE oid = to_regprocedure('private.kintai_closing_return(uuid, date, uuid)'))),
    (26, 'S5', 'public.save_kintai_invoice_items：SECURITY INVOKER・authenticated だけ・withholding_exempt を読む', '1',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid = to_regprocedure('public.save_kintai_invoice_items(date, jsonb)')
            AND NOT p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.prosrc LIKE '%withholding_exempt%')),
    (27, 'S5', '（参考）控えの行の数（判定しない）', '—',
        '—（' || v_snap_before::text || ' 行）')
  ) AS v(n, item, label, expect, got);
  v_seq := v_seq + 27;

  -- ---------- S6〜S9 動作テスト（1 件ずつ取り消す） ----------
  FOR v_case IN
    SELECT * FROM (VALUES
      -- S6 承認で入る控え
      ('S6', '源泉あり・業務委託費は課税・明細 A（交通費は税抜 1,000 で課税）の金額',
       c_base || ARRAY[c_items_a, c_submit, c_approve, c_totals],
       '484000 3000 48400 535400 484000 49416 485984'),
      ('S6', '同じ形の明細（立替金は対象外。前月の修正のマイナスは対象額を減らす）',
       c_base || ARRAY[c_items_a, c_submit, c_approve, c_items_view],
       'transport:1000:true:true:1000,other:5000:true:true:5000,other:3000:false:false:-,other:-2000:true:true:-2000'),
      ('S6', '番号・期限・回数・請求日（日本時間の今日）・承認した人・有効・業務委託費・源泉の有無・計算の版',
       c_base || ARRAY[c_submit, c_approve,
             $q$SELECT concat_ws(' ', s.invoice_no, s.due_date::text, s.seq,
                   (s.issue_date = (now() AT TIME ZONE 'Asia/Tokyo')::date)::text, (s.created_by = '{admin}')::text,
                   (s.voided_at IS NULL)::text, (s.work_amount = c.amount)::text, s.withholding::text, s.calc_version)
                 FROM public.kintai_invoice_snapshot s JOIN public.kintai_closing c ON c.id = s.closing_id
                 WHERE s.user_id = '{uid}' AND s.month = '2099-01-01'$q$],
       '209901-001 2099-02-28 1 true true true true true 1'),
      ('S6', '控えの中身（data）の項目',
       c_base || ARRAY[c_submit, c_approve,
             $q$SELECT string_agg(k, ',' ORDER BY k COLLATE "C")
                 FROM public.kintai_invoice_snapshot s, jsonb_object_keys(s.data) AS k
                 WHERE s.user_id = '{uid}' AND s.month = '2099-01-01'$q$],
       'bank,calc_version,checks,client,due_date,invoice_no,issue_date,issuer,items,main_taxable,note,period_from,period_to,tax_rate,totals,withholding,withholding_rate_bp,work'),
      ('S6', '控えの請求先・発行者・振込先・期間・業務委託費（data の中）',
       c_base || ARRAY[c_submit, c_approve,
             $q$SELECT concat_ws(' ', data ->> 'client', data #>> '{issuer,name}', data #>> '{bank,account_name}',
                   data ->> 'period_from', data ->> 'period_to', data #>> '{work,work_days}', data #>> '{work,total_work_min}',
                   data #>> '{work,rate}', data #>> '{work,amount}')
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'テスト株式会社 テスト 太郎 テスト タロウ 2099-01-01 2099-01-31 1 480 60000 480000'),
      ('S6', '源泉あり・業務委託費が非課税：交通費は実費のまま非課税、対象額にも実費',
       c_base || ARRAY[c_main_non, c_items_a, c_submit, c_approve, c_totals],
       '3000 484100 300 487400 484100 49426 437974'),
      ('S6', '源泉あり・業務委託費が非課税の交通費の行',
       c_base || ARRAY[c_main_non, c_items_a, c_submit, c_approve, c_items_view],
       'transport:1100:false:true:1100,other:5000:true:true:5000,other:3000:false:false:-,other:-2000:true:true:-2000'),
      ('S6', '源泉なし：今の請求書と同じ計算（交通費は実費・非課税、源泉 0、差引 = 合計）',
       c_base || ARRAY[c_wh_off, c_items_a, c_submit, c_approve, c_totals],
       '483000 4100 48300 535400 0 0 535400'),
      ('S6', '源泉なし：どの行も源泉の対象ではない（対象の行の数）',
       c_base || ARRAY[c_wh_off, c_items_a, c_submit, c_approve,
             $q$SELECT count(*)::text FROM public.kintai_invoice_snapshot s,
                   jsonb_array_elements(s.data -> 'items') AS e
                 WHERE s.user_id = '{uid}' AND (e ->> 'withholding_target')::boolean$q$],
       '0'),
      ('S6', '税率 8%・交通費 1 × 1,000 → 税抜 floor(100,000 ÷ 108) = 925',
       c_base || ARRAY[c_tax8, replace(c_item, '{item}', $i$'transport', '交通費', 1, 1000, false, false$i$),
             c_submit, c_approve, c_totals],
       '480925 0 38474 519399 480925 49102 470297'),
      ('S6', '税率・課税区分・備考・文字の項目が未設定：10%・課税・既定の備考で作り、注意に入る（未設定の項目の数）',
       c_base || ARRAY[c_blank, c_submit, c_approve,
             $q$SELECT concat_ws(' ', data ->> 'tax_rate', data ->> 'main_taxable', total,
                   data #>> '{checks,tax_rate_default}', data #>> '{checks,main_taxable_default}',
                   data #>> '{checks,note_default}', jsonb_array_length(data #> '{checks,missing}'))
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       '10 true 528000 true true true 10'),
      ('S6', '備考が未設定：既定の文（画面の既定の文と同じ）',
       c_base || ARRAY[c_blank, c_submit, c_approve,
             $q$SELECT ((data ->> 'note') = E'いつもお世話になっております。来月度もよろしくお願いいたします。\nなお、振込手数料は貴社にてご負担いただけますと幸いです。')::text
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'true'),
      ('S6', '備考と文字の項目が入っている：その備考・注意なし',
       c_base || ARRAY[c_submit, c_approve,
             $q$SELECT concat_ws(' ', data ->> 'note', data #>> '{checks,note_default}', jsonb_array_length(data #> '{checks,missing}'))
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'テストの備考 false 0'),
      ('S6', '源泉の対象額が 0：源泉 0 で承認できる',
       c_base || ARRAY[replace(c_item, '{item}', $i$'other', '修正', 1, -480000, true, false$i$),
             c_submit, c_approve, c_totals],
       '0 0 0 0 0 0 0'),
      ('S6', '源泉の対象額がマイナス（−1 円）：承認が止まる',
       c_base || ARRAY[replace(c_item, '{item}', $i$'other', '修正', 1, -480001, true, false$i$),
             c_submit, c_approve],
       '55000:invoice_withholding_negative'),
      ('S6', '源泉の対象額がマイナス：締めは提出済のまま・控えは入らない（エラー 状態 控えの数）',
       c_base || ARRAY[replace(c_item, '{item}', $i$'other', '修正', 1, -480001, true, false$i$),
             c_submit, c_try_approve, c_after_try],
       '55000 submitted 0'),
      ('S6', '源泉の対象額がマイナスでも、対象外の行なら止まらない',
       c_base || ARRAY[replace(c_item, '{item}', $i$'other', '値引き', 1, -480001, true, true$i$),
             c_submit, c_approve, c_totals],
       '-1 0 -1 -2 480000 49008 -49010'),
      ('S6', '源泉なしなら、明細でマイナスになっても止まらない（消費税も −∞ の方へ切り捨て）',
       c_base || ARRAY[c_wh_off, replace(c_item, '{item}', $i$'other', '修正', 1, -480001, true, false$i$),
             c_submit, c_approve, c_totals],
       '-1 0 -1 -2 0 0 -2'),
      ('S6', '源泉の対象額がちょうど 1,000,000 円：承認できる',
       c_base || ARRAY[c_rate_1m, c_submit, c_approve, c_totals],
       '1000000 0 100000 1100000 1000000 102100 997900'),
      ('S6', '源泉の対象額が 1,000,001 円：承認が止まる',
       c_base || ARRAY[c_rate_1m, replace(c_item, '{item}', $i$'other', '追加', 1, 1, true, false$i$),
             c_submit, c_approve],
       '55000:invoice_withholding_over_limit'),
      ('S6', '1,000,001 円：締めは提出済のまま・控えは入らない（エラー 状態 控えの数）',
       c_base || ARRAY[c_rate_1m, replace(c_item, '{item}', $i$'other', '追加', 1, 1, true, false$i$),
             c_submit, c_try_approve, c_after_try],
       '55000 submitted 0'),
      ('S6', '1,000,001 円でも、1 円の行が対象外なら承認できる',
       c_base || ARRAY[c_rate_1m, replace(c_item, '{item}', $i$'other', '立替', 1, 1, false, true$i$),
             c_submit, c_approve, c_totals],
       '1000000 1 100000 1100001 1000000 102100 997901'),
      ('S6', '源泉なしなら、100 万円を超えても止まらない',
       c_base || ARRAY[c_wh_off, c_rate_1m, replace(c_item, '{item}', $i$'other', '追加', 1, 1, true, false$i$),
             c_submit, c_approve, c_totals],
       '1000001 0 100000 1100001 0 0 1100001'),
      ('S6', '明細の金額はマイナスも −∞ の方へ切り捨て（0.5 × −1,001 = −501）',
       c_base || ARRAY[c_wh_off, replace(c_item, '{item}', $i$'other', '端数', 0.5, -1001, true, false$i$),
             c_submit, c_approve,
             $q$SELECT data #>> '{items,0,amount}' FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       '-501'),
      ('S6', '年をまたぐ月（2099年12月分）：番号・支払期限は翌月末・期間の末日',
       c_base || ARRAY[
             $q$INSERT INTO public.kintai (date, start_time, end_time, break_min, memo, user_id) VALUES
                 ('2099-12-05', '09:00', '18:00', 60, '{marker}', '{uid}')$q$,
             $q$SELECT private.kintai_closing_submit('{uid}', '2099-12-01', '{uid}', '2100-01-01')$q$,
             $q$SELECT private.kintai_closing_approve('{uid}', '2099-12-01', '{admin}')$q$,
             $q$SELECT concat_ws(' ', invoice_no, due_date::text, data ->> 'period_to')
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-12-01'$q$],
       '209912-001 2100-01-31 2099-12-31'),
      ('S6', '承認のあとで請求先を変えても、控えは変わらない',
       c_base || ARRAY[c_submit, c_approve,
             $q$UPDATE public.profiles SET inv_client = '変更後' WHERE id = '{uid}'$q$,
             $q$SELECT data ->> 'client' FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'テスト株式会社'),

      -- S7 差し戻し・再承認
      ('S7', '承認 → 差し戻し：控えは消えず、無効になる（無効の数 無効にした人）',
       c_base || ARRAY[c_submit, c_approve, c_return,
             $q$SELECT count(*) FILTER (WHERE voided_at IS NOT NULL)::text || ' ' || bool_and(voided_by = '{admin}')::text
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       '1 true'),
      ('S7', '差し戻し → 再提出 → 再承認：有効な控えの回数・番号、有効の数、全部の数',
       c_base || ARRAY[c_submit, c_approve, c_return, c_submit, c_approve,
             $q$SELECT (SELECT seq || ' ' || invoice_no FROM public.kintai_invoice_snapshot
                         WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL) || ' ' ||
                       (SELECT count(*) FILTER (WHERE voided_at IS NULL) || ' ' || count(*)
                          FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01')$q$],
       '2 209901-001-2 1 2'),   -- 4-6（20261217_kintai_invoice_revision.sql）で枝番に。前は 209901-002
      ('S7', '再承認の前に源泉を「なし」にした：前の控えは前の金額のまま残る（回数:源泉:無効）',
       c_base || ARRAY[c_items_a, c_submit, c_approve, c_return, c_wh_off, c_submit, c_approve,
             $q$SELECT string_agg(seq || ':' || withholding_tax || ':' || (voided_at IS NOT NULL)::text, ',' ORDER BY seq)
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       '1:49416:true,2:0:false'),
      ('S7', '提出済（未承認）からの差し戻し：控えはない',
       c_base || ARRAY[c_submit, c_return,
             $q$SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}'$q$],
       '0'),
      ('S7', '再承認でも締めの金額と控えの業務委託費がそろう',
       c_base || ARRAY[c_submit, c_approve, c_return, c_rate_1m, c_submit, c_approve,
             $q$SELECT c.amount || ' ' || s.work_amount FROM public.kintai_closing c
                 JOIN public.kintai_invoice_snapshot s ON s.closing_id = c.id AND s.voided_at IS NULL
                 WHERE c.user_id = '{uid}' AND c.month = '2099-01-01'$q$],
       '1000000 1000000'),

      -- S8 読める人・書けない人・見込み
      ('S8', '本人は自分の控えを読める',
       c_base || ARRAY[c_submit, c_approve, c_as_user, c_role,
             $q$SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}'$q$],
       '1'),
      ('S8', 'ほかの本人（管理者でない）は読めない',
       c_base || ARRAY[c_submit, c_approve, c_as_other, c_role,
             $q$SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}'$q$],
       '0'),
      ('S8', '管理者は読める',
       c_base || ARRAY[c_submit, c_approve, c_as_admin, c_role,
             $q$SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}'$q$],
       '1'),
      ('S8', '本人が控えを INSERT',
       c_base || ARRAY[c_submit, c_approve, c_as_user, c_role,
             $q$INSERT INTO public.kintai_invoice_snapshot (closing_id, user_id, month, seq, invoice_no, issue_date, due_date,
                   withholding, work_amount, taxable_subtotal, nontaxable_subtotal, tax, total, withholding_base,
                   withholding_tax, billed, data, calc_version)
                 SELECT closing_id, user_id, month, 9, 'x', issue_date, due_date, false, 0, 0, 0, 0, 0, 0, 0, 0, '{}', 1
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' RETURNING id::text$q$],
       '42501:*'),
      ('S8', '本人が控えを UPDATE（無効にする）',
       c_base || ARRAY[c_submit, c_approve, c_as_user, c_role,
             $q$UPDATE public.kintai_invoice_snapshot SET voided_at = now() WHERE user_id = '{uid}' RETURNING id::text$q$],
       '42501:*'),
      ('S8', '管理者が控えを UPDATE',
       c_base || ARRAY[c_submit, c_approve, c_as_admin, c_role,
             $q$UPDATE public.kintai_invoice_snapshot SET total = 0 WHERE user_id = '{uid}' RETURNING id::text$q$],
       '42501:*'),
      ('S8', '本人が控えを DELETE',
       c_base || ARRAY[c_submit, c_approve, c_as_user, c_role,
             $q$DELETE FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' RETURNING id::text$q$],
       '42501:*'),
      ('S8', '本人が計算の関数（private）を呼ぶ',
       c_base || ARRAY[c_as_user, c_role,
             $q$SELECT private.kintai_invoice_build('{uid}', '2099-01-01', 1, 480, 60000)::text$q$],
       '42501:*'),
      ('S8', '見込みと、承認で入った控えの中身が同じ（番号・請求日・期限を除く）',
       c_base || ARRAY[c_items_a, c_submit, c_as_admin, c_role,
             $q$SELECT set_config('verify.snapshot_preview', public.preview_kintai_invoice('{uid}', '2099-01-01')::text, true)$q$,
             c_reset, c_approve,
             $q$SELECT (current_setting('verify.snapshot_preview')::jsonb = (data - 'invoice_no' - 'issue_date' - 'due_date'))::text
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'true'),
      ('S8', '見込み：100 万円を超えるときも止めずに返し、印が付く（対象額 印）',
       c_base || ARRAY[c_rate_1m, replace(c_item, '{item}', $i$'other', '追加', 1, 1, true, false$i$), c_as_admin, c_role,
             $q$SELECT (v #>> '{totals,withholding_base}') || ' ' || (v #>> '{checks,withholding_over_limit}')
                 FROM (SELECT public.preview_kintai_invoice('{uid}', '2099-01-01') AS v) t$q$],
       '1000001 true'),
      ('S8', '見込み：本人（管理者でない）が呼ぶ',
       c_base || ARRAY[c_as_user, c_role, $q$SELECT public.preview_kintai_invoice('{uid}', '2099-01-01')::text$q$],
       '42501:kintai_closing_admin_only'),
      ('S8', '見込み：単価が未設定',
       c_base || ARRAY[c_rate_null, c_as_admin, c_role, $q$SELECT public.preview_kintai_invoice('{uid}', '2099-01-01')::text$q$],
       '55000:kintai_closing_no_rate'),
      ('S8', '見込み：月が1日でない',
       c_base || ARRAY[c_as_admin, c_role, $q$SELECT public.preview_kintai_invoice('{uid}', '2099-01-15')::text$q$],
       '22023:kintai_closing_month_invalid'),
      ('S8', '見込みは何も書かない（控えの数）',
       c_base || ARRAY[c_submit, c_as_admin, c_role,
             $q$SELECT public.preview_kintai_invoice('{uid}', '2099-01-01')::text$q$,
             $q$SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}'$q$],
       '0'),

      -- S9 追加明細の「源泉の対象外」の印
      ('S9', '保存の関数で印を付けられる（種類:印）',
       ARRAY[c_as_user, c_role,
             $q$SELECT public.save_kintai_invoice_items('2099-01-01',
                 '[{"kind":"other","name":"立替","qty":1,"unit_price":3000,"taxable":false,"withholding_exempt":true},
                   {"kind":"transport","name":"交通費","qty":1,"unit_price":1100,"taxable":false}]')::text$q$,
             c_exempt_list],
       'other:true,transport:false'),
      ('S9', '前の画面の形（印の項目なし）で保存すると、対象で入る',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":1,"unit_price":1,"taxable":true}'), c_exempt_list],
       'other:false'),
      ('S9', '印が null なら対象で入る',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"other","qty":1,"unit_price":1,"taxable":true,"withholding_exempt":null}'), c_exempt_list],
       'other:false'),
      ('S9', '交通費に印を付ける',
       ARRAY[c_as_user, c_role, replace(c_one, '{items}', '{"kind":"transport","qty":1,"unit_price":1000,"taxable":false,"withholding_exempt":true}')],
       '23514:*'),
      ('S9', '本人が自分の行の印だけを UPDATE できる',
       c_base || ARRAY[c_items_a, c_as_user, c_role,
             $q$UPDATE public.kintai_invoice_item SET withholding_exempt = true
                 WHERE user_id = '{uid}' AND month = '2099-01-01' AND sort_order = 1 RETURNING withholding_exempt::text$q$],
       'true'),
      ('S9', '提出済の月で印だけを UPDATE',
       c_base || ARRAY[c_items_a, c_submit, c_as_user, c_role,
             $q$UPDATE public.kintai_invoice_item SET withholding_exempt = true
                 WHERE user_id = '{uid}' AND month = '2099-01-01' AND sort_order = 1 RETURNING withholding_exempt::text$q$],
       '55000:invoice_item_month_closed'),
      ('S9', '承認済の月で印だけを UPDATE',
       c_base || ARRAY[c_items_a, c_submit, c_approve, c_as_user, c_role,
             $q$UPDATE public.kintai_invoice_item SET withholding_exempt = false
                 WHERE user_id = '{uid}' AND month = '2099-01-01' AND sort_order = 2 RETURNING withholding_exempt::text$q$],
       '55000:invoice_item_month_closed')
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
    INSERT INTO pg_temp.invoice_snapshot_result VALUES (v_seq, v_case.item, v_case.label, v_case.expect, v_got);
  END LOOP;

  -- ---------- S0 承認済の 2026年11月分・テストの行が残っていない ----------
  INSERT INTO pg_temp.invoice_snapshot_result VALUES
    (v_seq + 1, 'S0', '2026年11月分（承認済）には控えを作っていない', '0',
     (SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE month = DATE '2026-11-01')),
    (v_seq + 2, 'S0', '控えの行の数が実行前と同じ', v_snap_before::text,
     (SELECT count(*)::text FROM public.kintai_invoice_snapshot)),
    (v_seq + 3, 'S0', 'テストの月（2099年以降）の控えがない', '0',
     (SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE month >= DATE '2099-01-01')),
    (v_seq + 4, 'S0', '追加明細の行の数が実行前と同じ', v_items_before::text,
     (SELECT count(*)::text FROM public.kintai_invoice_item)),
    (v_seq + 5, 'S0', 'テスト用の勤怠が実行前と同じ数', v_kintai_before::text,
     (SELECT count(*)::text FROM public.kintai WHERE memo = c_marker)),
    (v_seq + 6, 'S0', '2099年以降の締めが実行前と同じ数', v_close_before::text,
     (SELECT count(*)::text FROM public.kintai_closing WHERE month >= DATE '2099-01-01')),
    (v_seq + 7, 'S0', '本人の profiles の行が実行前と同じ（md5）', v_prof_before,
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
  FROM pg_temp.invoice_snapshot_result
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
