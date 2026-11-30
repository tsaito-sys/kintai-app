-- ============================================================
-- 20261126_kintai_closing_slack_notify.sql を元に戻す
--   ・public.kintai_closing の列 slack_notified_submitted_at を消す（通知済の印も消える）
--   ・テーブルの行・ほかの列・関数・権限は変えない
--
-- ※ 実行する前に、次の 2 つを済ませる:
--   1. 画面（index.html）を、通知を足す前の版に戻して公開する
--      （新しい画面はこの列を読むので、列を消すと本人の帯が「締めの状態を読み込めませんでした」になる）
--   2. Edge Function closing-notify を消す
--        npx supabase functions delete closing-notify --project-ref hgiflgrsvocvdlfnqckp
--      （残しておくと、呼ばれたときに 500 db_error になる）
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
--   BEGIN〜COMMIT で囲んであるので、途中でエラーになったら全部取り消される。
--
-- 戻した後の確認（0 になるのが正しい）:
--   SELECT count(*) FROM pg_attribute
--    WHERE attrelid = 'public.kintai_closing'::regclass
--      AND attname = 'slack_notified_submitted_at' AND NOT attisdropped;
--   （戻した後は kintai_closing_slack_notify_verify.sql が NG になる）
-- ============================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
  IF to_regclass('public.kintai_closing') IS NULL THEN
    RAISE EXCEPTION 'public.kintai_closing がありません';
  END IF;
END;
$$;

ALTER TABLE public.kintai_closing DROP COLUMN IF EXISTS slack_notified_submitted_at;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_attribute
              WHERE attrelid = 'public.kintai_closing'::regclass
                AND attname = 'slack_notified_submitted_at' AND NOT attisdropped) THEN
    RAISE EXCEPTION '列 slack_notified_submitted_at が消えていません';
  END IF;
END;
$$;

COMMIT;
