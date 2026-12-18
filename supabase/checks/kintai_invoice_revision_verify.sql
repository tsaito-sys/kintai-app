-- ============================================================
-- 20261217_kintai_invoice_revision.sql（再承認の請求書：番号の枝番・修正版の文）の実行後の確認 SQL
--
-- 使い方:
--   Supabase Dashboard > SQL Editor に、このファイル全体を貼って 1 回実行する
--   （DROP → CREATE TEMP → DO → SELECT の 4 文で 1 組。最後の SELECT の結果が表で出る）。
--   期待値: 判定の列がすべて OK（先頭の「まとめ」行は NG の件数 0）
--   kintai_invoice_snapshot_verify.sql（4-4 の確認）も続けて実行する（再承認の番号の期待は 209901-001-2）
--
-- 本番のデータを残さないための作り（kintai_invoice_snapshot_verify.sql と同じ）:
--   ・動作テスト（R1〜）は 1 件ずつ、DO ブロックの中の BEGIN〜EXCEPTION のブロックで動かし、
--     ブロックの最後で必ずエラーを出してそのブロックを取り消す
--   ・テストの人は auth.users の一番古いユーザー（本人）と 2 番目に古いユーザー（管理者役）
--     本人の profiles は、ブロックの中で単価・源泉・請求先などをテスト用の値に書き換える（取り消される）
--   ・テストの月は 2099年1月（別の月の確認だけ 2099年2月）。
--     締め（提出・承認・差し戻し）は private の関数に「今日」を渡して呼ぶ（Slack 通知は送らない）
--   ・請求日は承認した日（今日）になるので、文の日付を決まった値で比べるときは、
--     ブロックの中で有効な控えの issue_date を書き換えてから差し戻す（取り消される）
--   ・最後に R0 として、テストの行が残っていないことを確かめる
--
-- テストの基本の形（c_base）: kintai_invoice_snapshot_verify.sql と同じ
--   ・勤怠 2099-01-05 の 1 行（480 分）・単価 60,000 円・税率 10%・源泉あり・備考「テストの備考」
--
-- 確認する項目:
--   D1  関数（承認は '-001' の番号・計算は修正版の文・実行できる人・SECURITY DEFINER・search_path）
--   R1  初回の承認：番号・revision がない・備考はそのまま
--   R2  再承認：番号の枝番・revision・備考の修正版の文（本人の備考・備考が空）
--   R3  3 回目：直前の請求書（001-2）を指す
--   R4  金額は初回と同じ・見込みと控えがそろう・別の月・提出済からの差し戻し
--   R0  テストの行が残っていない
-- ============================================================

DROP TABLE IF EXISTS pg_temp.invoice_revision_result;
CREATE TEMP TABLE invoice_revision_result (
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
  c_marker        constant text := 'invoice revision verify test';
  c_note_default  constant text :=
    E'いつもお世話になっております。来月度もよろしくお願いいたします。\nなお、振込手数料は貴社にてご負担いただけますと幸いです。';

  -- よく使う手順（{uid} = 本人、{admin} = 管理者役、{marker} = テスト用の作業内容 に置き換えて実行する）
  c_as_admin  constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{admin}","role":"authenticated","app_metadata":{"role":"admin"}}', true)$q$;
  c_role      constant text := 'SET LOCAL ROLE authenticated';
  c_reset     constant text := 'RESET ROLE';

  -- 基本の形（postgres で動かす）
  c_kintai    constant text := $q$INSERT INTO public.kintai (date, start_time, end_time, break_min, memo, user_id) VALUES
                 ('2099-01-05', '09:00', '18:00', 60, '{marker}', '{uid}')$q$;
  c_prof      constant text := $q$INSERT INTO public.profiles (id, name) VALUES ('{uid}', 'invoice revision verify')
                 ON CONFLICT (id) DO NOTHING$q$;
  c_prof_set  constant text := $q$UPDATE public.profiles SET
                 inv_rate = 60000, inv_withholding = true, inv_main_taxable = true, inv_tax_rate = 10,
                 inv_client = 'テスト株式会社', inv_issuer = 'テスト 太郎', inv_zip = '100-0001', inv_address = '東京都千代田区',
                 inv_tel = '03-0000-0000', inv_email = NULL, inv_invoice_reg = NULL,
                 inv_bank = 'テスト銀行', inv_branch = '本店', inv_branch_no = '001', inv_account_type = '普通',
                 inv_account_no = '1234567', inv_account_name = 'テスト タロウ', inv_note = 'テストの備考'
                 WHERE id = '{uid}'$q$;
  c_base      constant text[] := ARRAY[c_kintai, c_prof, c_prof_set];
  c_note_null constant text := $q$UPDATE public.profiles SET inv_note = NULL WHERE id = '{uid}'$q$;

  -- 明細（postgres で入れる。kintai_invoice_snapshot_verify.sql の明細 A と同じ）
  c_items_a   constant text := $q$INSERT INTO public.kintai_invoice_item
                 (user_id, month, kind, name, qty, unit_price, taxable, withholding_exempt, sort_order) VALUES
                 ('{uid}', '2099-01-01', 'transport', '交通費',     1,  1100, false, false, 0),
                 ('{uid}', '2099-01-01', 'other',     '課税の明細', 1,  5000, true,  false, 1),
                 ('{uid}', '2099-01-01', 'other',     '立替金',     1,  3000, false, true,  2),
                 ('{uid}', '2099-01-01', 'other',     '前月の修正', 1, -2000, true,  false, 3)$q$;

  -- 締め（postgres で動かす。「今日」は 2099-02-01）
  c_submit    constant text := $q$SELECT private.kintai_closing_submit('{uid}', '2099-01-01', '{uid}', '2099-02-01')$q$;
  c_approve   constant text := $q$SELECT private.kintai_closing_approve('{uid}', '2099-01-01', '{admin}')$q$;
  c_return    constant text := $q$SELECT private.kintai_closing_return('{uid}', '2099-01-01', '{admin}')$q$;

  -- 有効な控えの請求日を決まった日にする（差し戻しの前に使う。文の日付を決まった値で比べるため）
  c_issue_0203 constant text := $q$UPDATE public.kintai_invoice_snapshot SET issue_date = '2099-02-03'
                 WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$;
  c_issue_1123 constant text := $q$UPDATE public.kintai_invoice_snapshot SET issue_date = '2099-11-23'
                 WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$;

  -- 有効な控え：回数 番号 revision の番号 revision の請求日（ないときは -）
  c_view      constant text := $q$SELECT concat_ws(' ', seq, invoice_no,
                   coalesce(data #>> '{revision,of_invoice_no}', '-'), coalesce(data #>> '{revision,of_issue_date}', '-'))
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$;
  -- 有効な控えの備考
  c_note      constant text := $q$SELECT data ->> 'note'
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$;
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

  -- ---------- D1 関数（読み取りのみ） ----------
  INSERT INTO pg_temp.invoice_revision_result
  SELECT v_seq + n, item, label, expect, coalesce(got, 'null')
  FROM (VALUES
    (1, 'D1', '承認の関数：番号は ''-001'' ＋ 枝番（lpad の 3 桁の形ではない）', 'true false',
        (SELECT (prosrc LIKE '%''-001''%')::text || ' ' || (prosrc LIKE '%lpad(v_seq::text%')::text
           FROM pg_proc WHERE oid = 'private.kintai_closing_approve(uuid, date, uuid)'::regprocedure)),
    (2, 'D1', '計算の関数：修正版の文と revision がある', 'true true',
        (SELECT (prosrc LIKE '%の修正版です。%')::text || ' ' || (prosrc LIKE '%''revision''%')::text
           FROM pg_proc WHERE oid = 'private.kintai_invoice_build(uuid, date, integer, integer, integer)'::regprocedure)),
    (3, 'D1', '承認・計算の関数：SECURITY DEFINER・search_path が空', 'true true true true',
        (SELECT string_agg(p.prosecdef::text || ' ' || (p.proconfig = ARRAY['search_path=""'])::text, ' ' ORDER BY p.proname)
           FROM pg_proc p
           WHERE p.oid IN ('private.kintai_closing_approve(uuid, date, uuid)'::regprocedure,
                           'private.kintai_invoice_build(uuid, date, integer, integer, integer)'::regprocedure))),
    (4, 'D1', '承認・計算の関数：authenticated・anon は実行できない', 'false false false false',
        has_function_privilege('authenticated', 'private.kintai_closing_approve(uuid, date, uuid)', 'EXECUTE')::text || ' ' ||
        has_function_privilege('anon', 'private.kintai_closing_approve(uuid, date, uuid)', 'EXECUTE')::text || ' ' ||
        has_function_privilege('authenticated', 'private.kintai_invoice_build(uuid, date, integer, integer, integer)', 'EXECUTE')::text || ' ' ||
        has_function_privilege('anon', 'private.kintai_invoice_build(uuid, date, integer, integer, integer)', 'EXECUTE')::text),
    (5, 'D1', '見込みの関数：authenticated は実行できる・anon はできない', 'true false',
        has_function_privilege('authenticated', 'public.preview_kintai_invoice(uuid, date)', 'EXECUTE')::text || ' ' ||
        has_function_privilege('anon', 'public.preview_kintai_invoice(uuid, date)', 'EXECUTE')::text),
    (6, 'D1', '参考：本番の控えの数（全部・再承認 seq が 2 以上）', '—',
        (SELECT count(*)::text || ' ' || (count(*) FILTER (WHERE seq > 1))::text FROM public.kintai_invoice_snapshot))
  ) AS v(n, item, label, expect, got);
  v_seq := v_seq + 6;

  -- ---------- R1〜R4 動作テスト（1 件ずつ取り消す） ----------
  FOR v_case IN
    SELECT * FROM (VALUES
      -- R1 初回
      ('R1', '初回の承認：回数 番号 revision（なし）',
       c_base || ARRAY[c_submit, c_approve, c_view],
       '1 209901-001 - -'),
      ('R1', '初回の承認：data に revision の項目がない・備考は本人の備考のまま',
       c_base || ARRAY[c_submit, c_approve,
             $q$SELECT (data ? 'revision')::text || ' ' || (data ->> 'note')
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'false テストの備考'),
      ('R1', '初回の承認：備考が空なら既定の文（今までと同じ）',
       c_base || ARRAY[c_note_null, c_submit, c_approve,
             replace($q$SELECT ((data ->> 'note') = '{def}')::text || ' ' || (data #>> '{checks,note_default}')
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$, '{def}', c_note_default)],
       'true true'),

      -- R2 再承認
      ('R2', '再承認：回数 番号 revision の番号・請求日',
       c_base || ARRAY[c_submit, c_approve, c_issue_0203, c_return, c_submit, c_approve, c_view],
       '2 209901-001-2 209901-001 2099-02-03'),
      ('R2', '再承認：備考は修正版の文 ＋ 改行 ＋ 本人の備考（日付は 0 で埋めない）',
       c_base || ARRAY[c_submit, c_approve, c_issue_0203, c_return, c_submit, c_approve, c_note],
       E'本書は、2099年2月3日付 請求書No.209901-001 の修正版です。\nテストの備考'),
      ('R2', '再承認・備考が空：修正版の文 ＋ 改行 ＋ 既定の文（既定の文を使った印は true）',
       c_base || ARRAY[c_note_null, c_submit, c_approve, c_issue_0203, c_return, c_submit, c_approve,
             replace($q$SELECT ((data ->> 'note') = E'本書は、2099年2月3日付 請求書No.209901-001 の修正版です。\n' || '{def}')::text
                   || ' ' || (data #>> '{checks,note_default}')
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$,
                 '{def}', c_note_default)],
       'true true'),
      ('R2', '再承認：revision の請求日は、無効にした控えの請求日（書き換えないとき）',
       c_base || ARRAY[c_submit, c_approve, c_return, c_submit, c_approve,
             $q$SELECT ((s.data #>> '{revision,of_issue_date}')::date = p.issue_date)::text
                 FROM public.kintai_invoice_snapshot s
                 JOIN public.kintai_invoice_snapshot p ON p.closing_id = s.closing_id AND p.seq = 1
                 WHERE s.user_id = '{uid}' AND s.month = '2099-01-01' AND s.voided_at IS NULL$q$],
       'true'),
      ('R2', '再承認：前の控えは無効で残り、中身は変わらない（回数:番号:無効:revision の有無）',
       c_base || ARRAY[c_submit, c_approve, c_return, c_submit, c_approve,
             $q$SELECT string_agg(seq || ':' || invoice_no || ':' || (voided_at IS NOT NULL)::text || ':' || (data ? 'revision')::text,
                   ',' ORDER BY seq)
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       '1:209901-001:true:false,2:209901-001-2:false:true'),

      -- R3 3 回目
      ('R3', '3 回目：番号 001-3、revision と文は直前の 001-2 を指す（日付 2099年11月23日）',
       c_base || ARRAY[c_submit, c_approve, c_issue_0203, c_return, c_submit, c_approve,
             c_issue_1123, c_return, c_submit, c_approve,
             $q$SELECT concat_ws(' ', seq, invoice_no, data #>> '{revision,of_invoice_no}', data #>> '{revision,of_issue_date}',
                   split_part(data ->> 'note', E'\n', 1), split_part(data ->> 'note', E'\n', 2))
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$],
       '3 209901-001-3 209901-001-2 2099-11-23 本書は、2099年11月23日付 請求書No.209901-001-2 の修正版です。 テストの備考'),

      -- R4 金額・見込み・別の月・提出済からの差し戻し
      ('R4', '再承認でも金額は初回と同じ（同じ明細・同じ設定なら、金額の並びが 1 種類）',
       c_base || ARRAY[c_items_a, c_submit, c_approve, c_return, c_submit, c_approve,
             $q$SELECT count(*) || ' ' || count(DISTINCT concat_ws(' ', work_amount, taxable_subtotal, nontaxable_subtotal, tax, total,
                   withholding_base, withholding_tax, billed))
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       '2 1'),
      ('R4', '差し戻しのあとの見込み = 再承認の控え（番号・請求日・期限を除く）・見込みにも revision がある',
       c_base || ARRAY[c_items_a, c_submit, c_approve, c_return, c_submit, c_as_admin, c_role,
             $q$SELECT set_config('verify.revision_preview', public.preview_kintai_invoice('{uid}', '2099-01-01')::text, true)$q$,
             c_reset, c_approve,
             $q$SELECT (current_setting('verify.revision_preview')::jsonb = (data - 'invoice_no' - 'issue_date' - 'due_date'))::text
                   || ' ' || (current_setting('verify.revision_preview')::jsonb ? 'revision')::text
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-01-01' AND voided_at IS NULL$q$],
       'true true'),
      ('R4', '初回の見込みには revision がない',
       c_base || ARRAY[c_submit, c_as_admin, c_role,
             $q$SELECT (public.preview_kintai_invoice('{uid}', '2099-01-01') ? 'revision')::text$q$],
       'false'),
      ('R4', '別の月（2099年2月）の初回は 209902-001・revision なし（1 月の再承認に関係しない）',
       c_base || ARRAY[c_submit, c_approve, c_return, c_submit, c_approve,
             $q$INSERT INTO public.kintai (date, start_time, end_time, break_min, memo, user_id) VALUES
                 ('2099-02-05', '09:00', '18:00', 60, '{marker}', '{uid}')$q$,
             $q$SELECT private.kintai_closing_submit('{uid}', '2099-02-01', '{uid}', '2099-03-01')$q$,
             $q$SELECT private.kintai_closing_approve('{uid}', '2099-02-01', '{admin}')$q$,
             $q$SELECT invoice_no || ' ' || (data ? 'revision')::text || ' ' || (data ->> 'note')
                 FROM public.kintai_invoice_snapshot WHERE user_id = '{uid}' AND month = '2099-02-01'$q$],
       '209902-001 false テストの備考'),
      ('R4', '提出済（未承認）からの差し戻し → 承認：無効の控えがないので初回と同じ',
       c_base || ARRAY[c_submit, c_return, c_submit, c_approve, c_view],
       '1 209901-001 - -')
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
    INSERT INTO pg_temp.invoice_revision_result VALUES (v_seq, v_case.item, v_case.label, v_case.expect, v_got);
  END LOOP;

  -- ---------- R0 テストの行が残っていない ----------
  INSERT INTO pg_temp.invoice_revision_result VALUES
    (v_seq + 1, 'R0', '控えの行の数が実行前と同じ', v_snap_before::text,
     (SELECT count(*)::text FROM public.kintai_invoice_snapshot)),
    (v_seq + 2, 'R0', 'テストの月（2099年以降）の控えがない', '0',
     (SELECT count(*)::text FROM public.kintai_invoice_snapshot WHERE month >= DATE '2099-01-01')),
    (v_seq + 3, 'R0', '追加明細の行の数が実行前と同じ', v_items_before::text,
     (SELECT count(*)::text FROM public.kintai_invoice_item)),
    (v_seq + 4, 'R0', 'テスト用の勤怠が実行前と同じ数', v_kintai_before::text,
     (SELECT count(*)::text FROM public.kintai WHERE memo = c_marker)),
    (v_seq + 5, 'R0', '2099年以降の締めが実行前と同じ数', v_close_before::text,
     (SELECT count(*)::text FROM public.kintai_closing WHERE month >= DATE '2099-01-01')),
    (v_seq + 6, 'R0', '本人の profiles の行が実行前と同じ（md5）', v_prof_before,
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
  FROM pg_temp.invoice_revision_result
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
