-- ============================================================
-- 月の締め：提出したときの Slack 通知のための列を足す
--
--   通知の作り:
--     ・本人が提出したあと、画面が Edge Function closing-notify を呼んで Slack に送る
--     ・送れたら、関数（サービスロール）が「通知した提出の submitted_at」をこの列に入れる
--     ・slack_notified_submitted_at = submitted_at なら、今の提出は通知済
--       （差し戻しの後に再提出すると submitted_at が変わるので、自動で未通知に戻る）
--     ・提出済で未通知なら、本人の帯に「Slack に通知する」ボタンが出る
--
--   このファイルですること（1 つのトランザクション）:
--     ・public.kintai_closing に列 slack_notified_submitted_at timestamptz を足す（NULL 可・既定値なし）
--     ・すでにある行は NULL のまま（＝未通知。自動では送らない）。
--       提出済の行の数を NOTICE で出す（参考。0 件でなくても止めない）
--
--   変えないもの:
--     ・権限とポリシー。authenticated はテーブル全体の SELECT だけなので、新しい列も読めるが書けない
--       （書くのは closing-notify のサービスロールだけ）
--     ・提出・承認・差し戻しの関数、履歴、kintai のトリガー
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
--   BEGIN〜COMMIT で囲んであるので、途中でエラーになったら全部取り消される。
--
-- 実行後の確認: supabase/checks/kintai_closing_slack_notify_verify.sql
-- 戻す場合    : supabase/rollbacks/20261126_kintai_closing_slack_notify_rollback.sql
--               （先に画面を前の版に戻し、closing-notify を消してから）
-- ============================================================

BEGIN;

-- 他の処理がテーブルを使っていたら、待ち続けずにエラーで止める
SET LOCAL lock_timeout = '5s';

-- 前提の確認（違えば全部取り消し）
DO $$
DECLARE
  v_submitted bigint;
BEGIN
  IF to_regclass('public.kintai_closing') IS NULL THEN
    RAISE EXCEPTION 'public.kintai_closing がありません。先に 20261119_kintai_closing.sql を実行してください';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_attribute
              WHERE attrelid = 'public.kintai_closing'::regclass
                AND attname = 'slack_notified_submitted_at' AND NOT attisdropped) THEN
    RAISE EXCEPTION '列 slack_notified_submitted_at はすでにあります。このファイルは実行済みの可能性があります';
  END IF;

  SELECT count(*) INTO v_submitted FROM public.kintai_closing WHERE status = 'submitted';
  RAISE NOTICE '提出済の締めの数: %（列を足したあとは未通知になり、本人の帯に「Slack に通知する」が出る）', v_submitted;
END;
$$;

ALTER TABLE public.kintai_closing ADD COLUMN slack_notified_submitted_at timestamptz;

COMMENT ON COLUMN public.kintai_closing.slack_notified_submitted_at IS
  'Slack に通知した提出の submitted_at。submitted_at と同じなら今の提出は通知済（Edge Function closing-notify が書く）';

-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_attribute
                  WHERE attrelid = 'public.kintai_closing'::regclass
                    AND attname = 'slack_notified_submitted_at' AND NOT attisdropped
                    AND atttypid = 'timestamptz'::regtype AND NOT attnotnull AND NOT atthasdef) THEN
    RAISE EXCEPTION '列 slack_notified_submitted_at が期待どおりに作られていません';
  END IF;
  IF has_column_privilege('authenticated', 'public.kintai_closing', 'slack_notified_submitted_at', 'UPDATE')
     OR has_column_privilege('authenticated', 'public.kintai_closing', 'slack_notified_submitted_at', 'INSERT')
     OR has_column_privilege('anon', 'public.kintai_closing', 'slack_notified_submitted_at', 'SELECT') THEN
    RAISE EXCEPTION 'authenticated が書ける、または anon が読める状態になっています';
  END IF;
  IF NOT has_column_privilege('authenticated', 'public.kintai_closing', 'slack_notified_submitted_at', 'SELECT') THEN
    RAISE EXCEPTION 'authenticated が新しい列を読めません（本人の帯に通知済かを出せない）';
  END IF;
END;
$$;

COMMIT;
