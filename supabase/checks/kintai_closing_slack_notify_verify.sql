-- ============================================================
-- 20261126_kintai_closing_slack_notify.sql（提出の Slack 通知の列）の実行後の確認 SQL
--
-- 使い方:
--   Supabase Dashboard > SQL Editor に、このファイル全体を貼って 1 回実行する
--   （DROP → CREATE TEMP → DO → SELECT の 4 文で 1 組。最後の SELECT の結果が表で出る）。
--   期待値: 判定の列がすべて OK（先頭の「まとめ」行は NG の件数 0）
--   本物の Slack には送らない（DB だけの確認。Edge Function は呼ばない）
--
-- 本番のデータを残さないための作り（kintai_closing_verify.sql と同じ）:
--   ・動作テスト（N6・N7）は 1 件ずつ、DO ブロックの中の BEGIN〜EXCEPTION のブロックで動かし、
--     ブロックの最後で必ずエラーを出してそのブロックを取り消す
--   ・テストの人は auth.users の一番古いユーザー（本人）と 2 番目に古いユーザー（管理者役）、
--     月は 2099年1月。本体の関数（private）には「今日」を 2099-02-01 として渡す
--   ・最後に N0 として、テスト用の行（2099年の勤怠・締め・履歴）が 0 件であることを確かめる
--   ・この SQL 全体は 1 つのトランザクションなので now() が変わらない。再提出で submitted_at が
--     変わることを試すため、N7 では 1 回目の提出の submitted_at を 1 時間前にずらしてから再提出する
--
-- 結果の見方:
--   42501:*      … 権限がない（期待が「番号:*」の項目は、エラーの番号だけを比べる）
--
-- 確認する項目:
--   N1  列がある（timestamptz・NULL 可・既定値なし・説明あり）
--   N2  権限：authenticated は読めるが書けない。anon は読めない
--   N3  ポリシー：SELECT の 1 つだけ（INSERT・UPDATE・DELETE のポリシーはない）
--   N4  提出・承認・差し戻しの関数と権限は前のまま。kintai_closing にトリガーはない
--   N5  列を足した時点の行：提出済で未通知の数（参考。期待値は「—」で、判定しない）
--   N6  本人・管理者は列を読めるが、書けない
--   N7  通知済の印：印を付けると通知済。差し戻し → 再提出で未通知に戻る。承認・差し戻しで印は消えない
--   N0  テスト用の行が残っていない
-- ============================================================

DROP TABLE IF EXISTS pg_temp.slack_notify_result;
CREATE TEMP TABLE slack_notify_result (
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
  v_rate_before text;
  v_got         text;
  v_steps       text[];
  v_n           integer;
  v_seq         integer := 0;
  v_case        record;      -- テスト 1 件（SQL のテーブルの別名 c とぶつからない名前にする）
  c_marker      constant text := 'closing slack notify verify test';

  -- よく使う手順（{uid} = 本人、{admin} = 管理者、{marker} = テスト用の作業内容 に置き換えて実行する）
  c_ins         constant text := $q$INSERT INTO public.kintai (date, start_time, end_time, break_min, memo, user_id) VALUES
                   ('2099-01-05', '09:00', '18:00', 60, '{marker}', '{uid}'),
                   ('2099-01-06', '09:00', '17:30', 60, '{marker}', '{uid}')$q$;
  c_submit      constant text := $q$SELECT private.kintai_closing_submit('{uid}', '2099-01-01', '{uid}', '2099-02-01')$q$;
  c_rate        constant text := $q$INSERT INTO public.profiles (id, name, inv_rate) VALUES ('{uid}', 'closing verify', 1500)
                   ON CONFLICT (id) DO UPDATE SET inv_rate = 1500$q$;
  c_as_user     constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{uid}","role":"authenticated"}', true)$q$;
  c_as_admin    constant text := $q$SELECT set_config('request.jwt.claims', '{"sub":"{admin}","role":"authenticated","app_metadata":{"role":"admin"}}', true)$q$;
  c_role        constant text := 'SET LOCAL ROLE authenticated';
  c_reset       constant text := 'RESET ROLE';
  c_approve     constant text := $q$SELECT public.approve_kintai_closing('{uid}', '2099-01-01')$q$;
  c_return      constant text := $q$SELECT public.return_kintai_closing('{uid}', '2099-01-01')$q$;
  -- 1 回目の提出を 1 時間前にずらし、その提出を通知済にする（closing-notify が書くのと同じ値）
  c_shift_mark  constant text := $q$UPDATE public.kintai_closing
                   SET submitted_at = submitted_at - interval '1 hour',
                       slack_notified_submitted_at = submitted_at - interval '1 hour'
                   WHERE user_id = '{uid}' AND month = '2099-01-01'$q$;
  -- 状態と「通知済か」（列 = submitted_at）
  c_state       constant text := $q$SELECT status || ' ' ||
                   coalesce((slack_notified_submitted_at = submitted_at)::text, 'null')
                   FROM public.kintai_closing WHERE user_id = '{uid}' AND month = '2099-01-01'$q$;
BEGIN
  SELECT id INTO v_uid FROM auth.users ORDER BY created_at, id LIMIT 1;
  SELECT id INTO v_admin FROM auth.users WHERE id <> v_uid ORDER BY created_at, id LIMIT 1;
  IF v_uid IS NULL OR v_admin IS NULL THEN
    RAISE EXCEPTION 'auth.users に 2 人以上いないため確認できません（本人と管理者役に別の人が必要）';
  END IF;
  SELECT coalesce((SELECT coalesce(p.inv_rate::text, 'null') FROM public.profiles p WHERE p.id = v_uid), '（行なし）')
    INTO v_rate_before;

  -- ---------- N1〜N5 定義・権限（読み取りのみ） ----------
  INSERT INTO pg_temp.slack_notify_result
  SELECT v_seq + n, item, label, expect, coalesce(got, 'null')
  FROM (VALUES
    (1, 'N1', '列 slack_notified_submitted_at：timestamptz・NULL 可・既定値なし', 'true',
        (SELECT (a.atttypid = 'timestamptz'::regtype AND NOT a.attnotnull AND NOT a.atthasdef)::text
           FROM pg_attribute a
          WHERE a.attrelid = 'public.kintai_closing'::regclass
            AND a.attname = 'slack_notified_submitted_at' AND NOT a.attisdropped)),
    (2, 'N1', '列の説明（COMMENT）がある', 'true',
        (SELECT (col_description('public.kintai_closing'::regclass, a.attnum) IS NOT NULL)::text
           FROM pg_attribute a
          WHERE a.attrelid = 'public.kintai_closing'::regclass
            AND a.attname = 'slack_notified_submitted_at' AND NOT a.attisdropped)),
    (3, 'N2', 'authenticated：読める・足せない・書き換えられない', 'true false false',
        (SELECT has_column_privilege('authenticated', 'public.kintai_closing', 'slack_notified_submitted_at', 'SELECT')::text || ' ' ||
                has_column_privilege('authenticated', 'public.kintai_closing', 'slack_notified_submitted_at', 'INSERT')::text || ' ' ||
                has_column_privilege('authenticated', 'public.kintai_closing', 'slack_notified_submitted_at', 'UPDATE')::text)),
    (4, 'N2', 'anon：読めない', 'false',
        has_column_privilege('anon', 'public.kintai_closing', 'slack_notified_submitted_at', 'SELECT')::text),
    (5, 'N3', 'kintai_closing のポリシー：SELECT の kintai_closing_select の 1 つだけ', 'kintai_closing_select:r',
        (SELECT string_agg(polname::text || ':' || polcmd::text, ',' ORDER BY polname) FROM pg_policy
          WHERE polrelid = 'public.kintai_closing'::regclass)),
    (6, 'N4', '画面から呼ぶ関数 3 つ（提出・承認・差し戻し）：SECURITY DEFINER・search_path・authenticated だけ実行できる', '3',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid IN (to_regprocedure('public.submit_kintai_closing(date)'),
                          to_regprocedure('public.approve_kintai_closing(uuid, date)'),
                          to_regprocedure('public.return_kintai_closing(uuid, date)'))
            AND p.prosecdef AND p.proconfig = ARRAY['search_path=""']
            AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (7, 'N4', 'private の本体 3 つ（提出・承認・差し戻し）：PUBLIC・anon・authenticated は実行できない', '3',
        (SELECT count(*)::text FROM pg_proc p
          WHERE p.oid IN (to_regprocedure('private.kintai_closing_submit(uuid, date, uuid, date)'),
                          to_regprocedure('private.kintai_closing_approve(uuid, date, uuid)'),
                          to_regprocedure('private.kintai_closing_return(uuid, date, uuid)'))
            AND p.proconfig = ARRAY['search_path=""']
            AND NOT has_function_privilege('anon', p.oid, 'EXECUTE')
            AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')
            AND p.proacl IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) g WHERE g.grantee = 0))),
    (8, 'N4', 'kintai_closing のトリガーの数（内部のものを除く）', '0',
        (SELECT count(*)::text FROM pg_trigger t
          WHERE t.tgrelid = 'public.kintai_closing'::regclass AND NOT t.tgisinternal)),
    (9, 'N5', '（参考）提出済で未通知の締めの数（列を足した時点の行は未通知。判定しない）', '—',
        '—（' || (SELECT count(*) FROM public.kintai_closing
                   WHERE status = 'submitted'
                     AND slack_notified_submitted_at IS DISTINCT FROM submitted_at)::text || ' 件）')
  ) AS v(n, item, label, expect, got);
  v_seq := v_seq + 9;

  -- ---------- N6・N7 動作テスト（1 件ずつ取り消す） ----------
  FOR v_case IN
    SELECT * FROM (VALUES
      -- N6 読めるが書けない
      ('N6', '本人が自分の締めの列を読める（提出直後は未通知）',
       ARRAY[c_ins, c_submit, c_as_user, c_role,
             $q$SELECT coalesce(slack_notified_submitted_at::text, 'null') FROM public.kintai_closing
                 WHERE user_id = '{uid}' AND month = '2099-01-01'$q$],
       'null'),
      ('N6', '本人が列を書き換える（通知済にしようとする）',
       ARRAY[c_ins, c_submit, c_as_user, c_role,
             $q$UPDATE public.kintai_closing SET slack_notified_submitted_at = submitted_at
                 WHERE user_id = '{uid}' AND month = '2099-01-01' RETURNING status$q$],
       '42501:*'),   -- 権限がない（文言は環境で変わるので番号だけ見る）
      ('N6', '管理者が列を書き換える',
       ARRAY[c_ins, c_submit, c_as_admin, c_role,
             $q$UPDATE public.kintai_closing SET slack_notified_submitted_at = submitted_at
                 WHERE user_id = '{uid}' AND month = '2099-01-01' RETURNING status$q$],
       '42501:*'),   -- 権限がない（文言は環境で変わるので番号だけ見る）

      -- N7 通知済の印の動き
      ('N7', '提出直後は未通知（列は NULL）',
       ARRAY[c_ins, c_submit, c_state],
       'submitted null'),
      ('N7', '印を付けると通知済',
       ARRAY[c_ins, c_submit, c_shift_mark, c_state],
       'submitted true'),
      ('N7', '通知済 → 管理者が差し戻し（印は消えない。状態は差し戻し）',
       ARRAY[c_ins, c_submit, c_shift_mark, c_as_admin, c_role, c_return, c_reset, c_state],
       'returned true'),
      ('N7', '通知済 → 差し戻し → 再提出で未通知に戻る（submitted_at が変わる）',
       ARRAY[c_ins, c_submit, c_shift_mark, c_as_admin, c_role, c_return, c_reset, c_submit, c_state],
       'submitted false'),
      ('N7', '通知済 → 承認（印は消えない）→ 差し戻し → 再提出で未通知',
       ARRAY[c_ins, c_rate, c_submit, c_shift_mark, c_as_admin, c_role, c_approve, c_return, c_reset,
             c_submit, c_state],
       'submitted false'),
      ('N7', '通知済のまま承認すると、承認済で印は残る',
       ARRAY[c_ins, c_rate, c_submit, c_shift_mark, c_as_admin, c_role, c_approve, c_reset, c_state],
       'approved true')
    ) AS v(item, label, steps, expect)
  LOOP
    v_got := NULL;
    SELECT array_agg(replace(replace(replace(s, '{uid}', v_uid::text), '{admin}', v_admin::text), '{marker}', c_marker)
                     ORDER BY ord)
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
                 coalesce(substring(SQLERRM FROM '(kintai_(?:closing|month)_[a-z_]+)'), SQLERRM);
    END;

    v_seq := v_seq + 1;
    INSERT INTO pg_temp.slack_notify_result VALUES (v_seq, v_case.item, v_case.label, v_case.expect, v_got);
  END LOOP;

  -- ---------- N0 テスト用の行が残っていない ----------
  INSERT INTO pg_temp.slack_notify_result VALUES
    (v_seq + 1, 'N0', 'テスト用の勤怠（本人・管理者役の 2099年の行）の数', '0',
     (SELECT count(*)::text FROM public.kintai
       WHERE user_id IN (v_uid, v_admin) AND left(date, 4) = '2099')),
    (v_seq + 2, 'N0', 'テスト用の締め（2099年）の数', '0',
     (SELECT count(*)::text FROM public.kintai_closing WHERE month >= DATE '2099-01-01')),
    (v_seq + 3, 'N0', 'テスト用の履歴（2099年）の数', '0',
     (SELECT count(*)::text FROM public.kintai_closing_log WHERE month >= DATE '2099-01-01')),
    (v_seq + 4, 'N0', '本人の profiles の単価が実行前と同じ', v_rate_before,
     coalesce((SELECT coalesce(p.inv_rate::text, 'null') FROM public.profiles p WHERE p.id = v_uid), '（行なし）'));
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
  FROM pg_temp.slack_notify_result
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
