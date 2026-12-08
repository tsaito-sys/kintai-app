-- ============================================================
-- 月ごとの追加明細を DB に保存する（段階4-3）
--   請求書の追加明細（交通費・その他）を、本人×暦月で public.kintai_invoice_item に置く
--
--   このファイルですること（1 つのトランザクション）:
--     ・テーブル public.kintai_invoice_item を作る
--         id          bigint   自動採番
--         user_id     uuid     本人（auth.users を参照。kintai_closing と同じく ON DELETE は付けない）
--         month       date     その月の1日（請求書の期間（開始）の月）
--         kind        text     'transport'（交通費）か 'other'（その他）
--         name        text     品名（200 文字以内。空でもよい）
--         qty         numeric  数量（0 より大きく 99,999 以下。小数 4 桁まで）
--         unit_price  numeric  単価（−99,999,999〜99,999,999。小数 2 桁まで。交通費は税込の実費で 0 以上）
--         taxable     boolean  課税区分（true＝課税。交通費は常に false）
--         sort_order  integer  並び順（0 から）
--         created_at・updated_at
--       金額（floor(数量 × 単価)）は保存しない（画面と、あとの承認の SQL がそれぞれ計算する）
--     ・RLS：本人と管理者が読める。本人だけが自分の行を足す・書く・消す
--     ・権限：authenticated は SELECT・DELETE と、列ごとの INSERT・UPDATE（user_id・month は書き換えられない）
--     ・締めた月（提出済・承認済）の追加・編集・削除を止めるトリガー
--         勤怠と同じ鍵（private.kintai_closing_lock_key）を共有で取ってから、
--         同じ判定（private.kintai_month_is_closed）で確かめる。SQL Editor（postgres）でも止まる
--     ・保存の関数 public.save_kintai_invoice_items(p_month, p_items)
--         その月の自分の明細を全部消してから、送られた行を入れる（1 つのトランザクション。途中で失敗したら全部取り消し）
--
--   変えないもの:
--     ・kintai・kintai_closing・profiles と、締めの関数（提出・承認・差し戻し）
--       提出は同じ鍵を排他で取るので、明細の保存と提出が同時に走っても、すり抜けない
--
--   エラーの名前（メッセージの括弧内。画面はこの名前で見分ける）:
--     invoice_item_month_closed   締めた月の明細を追加・編集・削除しようとした（55000）
--     invoice_item_month_invalid  月が指定されていない・1日でない（22023）
--     invoice_item_invalid        明細の形が正しくない（配列でない・要素がオブジェクトでない）（22023）
--     invoice_item_too_many       1 か月 50 行を超えた（22023）
--
-- 実行方法:
--   Supabase Dashboard > SQL Editor にこのファイル全体を貼り、まとめて 1 回実行する。
--   BEGIN〜COMMIT で囲んであるので、途中でエラーになったら全部取り消される。
--   画面（index.html）より先に実行する。前の画面はこのテーブルを使わないので、前の画面のままでも動く
--   20261207_kintai_invoice_profile.sql（段階4-2）を先に実行しておくこと
--
-- 実行後の確認: supabase/checks/kintai_invoice_item_verify.sql
-- 戻す場合    : supabase/rollbacks/20261207_kintai_invoice_item_rollback.sql
--               （先に画面を前の版に戻してから）
-- ============================================================

BEGIN;

-- 他の処理がテーブルを使っていたら、待ち続けずにエラーで止める
SET LOCAL lock_timeout = '5s';

-- 前提の確認（違えば全部取り消し）
DO $$
BEGIN
  IF to_regclass('public.kintai_closing') IS NULL
     OR to_regprocedure('private.kintai_month_is_closed(uuid, text)') IS NULL
     OR to_regprocedure('private.kintai_closing_lock_key(uuid, date)') IS NULL THEN
    RAISE EXCEPTION '締めのテーブル・関数がありません（20261119_kintai_closing.sql を先に実行してください）';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_attribute
                  WHERE attrelid = 'public.profiles'::regclass AND attname = 'inv_withholding' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'profiles.inv_withholding がありません（20261207_kintai_invoice_profile.sql を先に実行してください）';
  END IF;
  IF to_regclass('public.kintai_invoice_item') IS NOT NULL THEN
    RAISE EXCEPTION 'kintai_invoice_item がすでにあります。このファイルは実行済みの可能性があります';
  END IF;
  IF to_regprocedure('public.save_kintai_invoice_items(date, jsonb)') IS NOT NULL
     OR to_regprocedure('public.kintai_invoice_item_guard()') IS NOT NULL
     OR to_regprocedure('private.kintai_invoice_item_assert_month_open(uuid, date)') IS NOT NULL THEN
    RAISE EXCEPTION '追加明細の関数がすでにあります。このファイルは実行済みの可能性があります';
  END IF;
END;
$$;


-- ------------------------------------------------------------
-- 1. テーブル
--    numeric は桁数を指定しない（numeric(12,4) などにすると、桁を超えた入力が黙って丸められ、画面の計算とずれる）。
--    桁の上限は CHECK で止めてエラーにする。小数の桁は値で比べる（1.50000 のような末尾の 0 は通す）
-- ------------------------------------------------------------
CREATE TABLE public.kintai_invoice_item (
  id          bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  user_id     uuid NOT NULL,
  month       date NOT NULL,
  kind        text NOT NULL,
  name        text NOT NULL DEFAULT '',
  qty         numeric NOT NULL,
  unit_price  numeric NOT NULL,
  taxable     boolean NOT NULL,
  sort_order  integer NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT kintai_invoice_item_pkey         PRIMARY KEY (id),
  CONSTRAINT kintai_invoice_item_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id),
  CONSTRAINT kintai_invoice_item_month_chk    CHECK (extract(day FROM month) = 1),
  CONSTRAINT kintai_invoice_item_kind_chk     CHECK (kind IN ('transport', 'other')),
  CONSTRAINT kintai_invoice_item_name_len_chk CHECK (char_length(name) <= 200),
  CONSTRAINT kintai_invoice_item_qty_chk
    CHECK (qty > 0 AND qty <= 99999 AND qty = round(qty, 4)),
  CONSTRAINT kintai_invoice_item_unit_price_chk
    CHECK (unit_price >= -99999999 AND unit_price <= 99999999 AND unit_price = round(unit_price, 2)),
  -- 交通費は非課税・税込の実費（0 以上）。減額は「その他」で入れる
  CONSTRAINT kintai_invoice_item_transport_chk
    CHECK (kind <> 'transport' OR (taxable = false AND unit_price >= 0)),
  CONSTRAINT kintai_invoice_item_sort_order_chk CHECK (sort_order >= 0)
);

CREATE INDEX kintai_invoice_item_user_month_idx
  ON public.kintai_invoice_item (user_id, month, sort_order);

COMMENT ON TABLE public.kintai_invoice_item IS
  '請求書の追加明細（本人×暦月）。締めた月（提出済・承認済）は追加・編集・削除できない（トリガー kintai_invoice_item_guard）';
COMMENT ON COLUMN public.kintai_invoice_item.month IS
  'その月の1日（請求書の期間（開始）の月）';
COMMENT ON COLUMN public.kintai_invoice_item.kind IS
  'transport＝交通費（非課税・税込の実費・0 以上）、other＝その他';
COMMENT ON COLUMN public.kintai_invoice_item.qty IS
  '数量（0 より大きく 99,999 以下。小数 4 桁まで）';
COMMENT ON COLUMN public.kintai_invoice_item.unit_price IS
  '単価（円。−99,999,999〜99,999,999。小数 2 桁まで）。金額 floor(数量 × 単価) は保存しない';
COMMENT ON COLUMN public.kintai_invoice_item.taxable IS
  '課税区分（true＝課税）。交通費は常に false';
COMMENT ON COLUMN public.kintai_invoice_item.sort_order IS
  '並び順（0 から。save_kintai_invoice_items が配列の順に入れる）';


-- ------------------------------------------------------------
-- 2. RLS と権限
-- ------------------------------------------------------------
ALTER TABLE public.kintai_invoice_item ENABLE ROW LEVEL SECURITY;

-- 本人と、管理者は全員の行を読める
CREATE POLICY kintai_invoice_item_select ON public.kintai_invoice_item
  FOR SELECT TO authenticated
  USING (
    (SELECT auth.uid()) = user_id
    OR ((SELECT auth.jwt()) -> 'app_metadata' ->> 'role') = 'admin'
  );
-- 足す・書く・消すのは本人の行だけ
CREATE POLICY kintai_invoice_item_insert ON public.kintai_invoice_item
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id);
CREATE POLICY kintai_invoice_item_update ON public.kintai_invoice_item
  FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = user_id)
  WITH CHECK ((SELECT auth.uid()) = user_id);
CREATE POLICY kintai_invoice_item_delete ON public.kintai_invoice_item
  FOR DELETE TO authenticated
  USING ((SELECT auth.uid()) = user_id);

-- user_id・month は書き換えられない（UPDATE の列に入れない）。id・日時は DB が入れる
REVOKE ALL ON TABLE public.kintai_invoice_item FROM PUBLIC, anon, authenticated;
GRANT SELECT, DELETE ON TABLE public.kintai_invoice_item TO authenticated;
GRANT INSERT (user_id, month, kind, name, qty, unit_price, taxable, sort_order)
  ON public.kintai_invoice_item TO authenticated;
GRANT UPDATE (kind, name, qty, unit_price, taxable, sort_order)
  ON public.kintai_invoice_item TO authenticated;
-- 自動採番は INSERT の権限だけで動く（sequence の権限は要らない）
REVOKE ALL ON SEQUENCE public.kintai_invoice_item_id_seq FROM PUBLIC, anon, authenticated;


-- ------------------------------------------------------------
-- 3. 締めた月の追加・編集・削除を止める
-- ------------------------------------------------------------

-- 締めた月ならエラー（private.kintai_assert_month_open の明細版。月は date で受け取る）
--   その月の鍵を共有で取ってから確かめる（提出と同時に走っても、すり抜けない）
--   2026年10月以前（締めの対象外）・user_id が NULL なら何もしない
CREATE FUNCTION private.kintai_invoice_item_assert_month_open(p_user_id uuid, p_month date)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_month date;
BEGIN
  IF p_user_id IS NULL OR p_month IS NULL THEN
    RETURN;
  END IF;
  v_month := date_trunc('month', p_month)::date;
  IF v_month < DATE '2026-11-01' THEN
    RETURN;
  END IF;

  PERFORM pg_advisory_xact_lock_shared(private.kintai_closing_lock_key(p_user_id, v_month));

  IF private.kintai_month_is_closed(p_user_id, to_char(v_month, 'YYYY-MM-DD')) THEN
    RAISE EXCEPTION '%年%月は締め（提出済・承認済）のため、追加明細を追加・編集・削除できません（invoice_item_month_closed）',
      extract(year FROM v_month), extract(month FROM v_month)
      USING ERRCODE = '55000';
  END IF;
END;
$$;

-- トリガー：INSERT は新しい行の月、DELETE は消す行の月、UPDATE は前と後の両方の月を確かめる。
--           UPDATE のときは updated_at を今の日時にする
CREATE FUNCTION public.kintai_invoice_item_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    PERFORM private.kintai_invoice_item_assert_month_open(OLD.user_id, OLD.month);
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    PERFORM private.kintai_invoice_item_assert_month_open(NEW.user_id, NEW.month);
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    NEW.updated_at := now();
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.kintai_invoice_item_assert_month_open(uuid, date) FROM PUBLIC, anon, authenticated;
-- トリガーとして呼ばれるときは EXECUTE 権限を確かめないので、直接は呼べないようにする
REVOKE ALL ON FUNCTION public.kintai_invoice_item_guard() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER kintai_invoice_item_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.kintai_invoice_item
  FOR EACH ROW EXECUTE FUNCTION public.kintai_invoice_item_guard();


-- ------------------------------------------------------------
-- 4. 保存の関数（画面から rpc で 1 回呼ぶ）
--    ・SECURITY INVOKER（本人の権限で動く）。RLS・列ごとの権限・CHECK・トリガーがそのまま効く
--    ・user_id は auth.uid() を使い、画面からは受け取らない
--    ・その月の自分の明細を全部消してから、p_items の行を入れる。sort_order は配列の順に 0, 1, 2…
--    ・p_items の要素: {"kind": "transport"|"other", "name": text, "qty": 数か文字列, "unit_price": 数か文字列, "taxable": boolean}
--      ほかの key は読み飛ばす。name がなければ空
--    ・締めた月なら、トリガーのエラーで全部取り消し（その月に行が 1 つもなく、空の配列を送ったときは何も変わらないので通る）
--    ・入れた行数を返す
-- ------------------------------------------------------------
CREATE FUNCTION public.save_kintai_invoice_items(p_month date, p_items jsonb)
RETURNS integer
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_uid   uuid := auth.uid();
  v_count integer;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'ログインしていません。再ログインしてください'
      USING ERRCODE = '42501';
  END IF;
  IF p_month IS NULL OR extract(day FROM p_month) <> 1 THEN
    RAISE EXCEPTION '追加明細の月を、その月の1日で指定してください（invoice_item_month_invalid）'
      USING ERRCODE = '22023';
  END IF;
  -- OR の評価順は決まっていないため、配列かどうかを確かめてから長さ・中身を見る
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION '追加明細の形式が正しくありません（配列ではありません）（invoice_item_invalid）'
      USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION '追加明細は 1 か月 50 行までです（invoice_item_too_many）'
      USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) AS e(v) WHERE jsonb_typeof(e.v) <> 'object') THEN
    RAISE EXCEPTION '追加明細の形式が正しくありません（行がオブジェクトではありません）（invoice_item_invalid）'
      USING ERRCODE = '22023';
  END IF;

  -- その月の自分の明細を消す（締めた月なら、行があればトリガーで止まる）
  DELETE FROM public.kintai_invoice_item AS i
  WHERE i.user_id = v_uid AND i.month = p_month;

  -- 入れる（締めた月なら、トリガーで止まる）
  INSERT INTO public.kintai_invoice_item (user_id, month, kind, name, qty, unit_price, taxable, sort_order)
  SELECT v_uid, p_month, r.kind, coalesce(r.name, ''), r.qty, r.unit_price, r.taxable, (t.ord - 1)::integer
  FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(v, ord)
  CROSS JOIN LATERAL jsonb_to_record(t.v) AS r(
    kind       text,
    name       text,
    qty        numeric,
    unit_price numeric,
    taxable    boolean
  )
  ORDER BY t.ord;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.save_kintai_invoice_items(date, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_kintai_invoice_items(date, jsonb) TO authenticated;


-- 後の確認（違えば全部取り消し）
DO $$
BEGIN
  -- RLS とポリシー
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.kintai_invoice_item'::regclass) THEN
    RAISE EXCEPTION 'kintai_invoice_item の RLS が有効になっていません';
  END IF;
  IF (SELECT count(*) FROM pg_policy WHERE polrelid = 'public.kintai_invoice_item'::regclass) <> 4 THEN
    RAISE EXCEPTION 'kintai_invoice_item のポリシーが 4 つではありません';
  END IF;

  -- authenticated：SELECT・DELETE はテーブル単位、INSERT・UPDATE は列ごと（user_id・month は書き換えられない）
  IF NOT has_table_privilege('authenticated', 'public.kintai_invoice_item', 'SELECT')
     OR NOT has_table_privilege('authenticated', 'public.kintai_invoice_item', 'DELETE')
     OR has_table_privilege('authenticated', 'public.kintai_invoice_item', 'INSERT')
     OR has_table_privilege('authenticated', 'public.kintai_invoice_item', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.kintai_invoice_item', 'TRUNCATE')
     OR NOT has_column_privilege('authenticated', 'public.kintai_invoice_item', 'qty', 'INSERT')
     OR NOT has_column_privilege('authenticated', 'public.kintai_invoice_item', 'qty', 'UPDATE')
     OR has_column_privilege('authenticated', 'public.kintai_invoice_item', 'user_id', 'UPDATE')
     OR has_column_privilege('authenticated', 'public.kintai_invoice_item', 'month', 'UPDATE')
     OR has_column_privilege('authenticated', 'public.kintai_invoice_item', 'id', 'INSERT')
     OR has_column_privilege('authenticated', 'public.kintai_invoice_item', 'updated_at', 'UPDATE') THEN
    RAISE EXCEPTION 'authenticated の kintai_invoice_item の権限が想定と違います';
  END IF;

  -- anon は何もできない
  IF has_table_privilege('anon', 'public.kintai_invoice_item', 'SELECT')
     OR has_table_privilege('anon', 'public.kintai_invoice_item', 'DELETE')
     OR has_column_privilege('anon', 'public.kintai_invoice_item', 'qty', 'INSERT')
     OR has_column_privilege('anon', 'public.kintai_invoice_item', 'qty', 'UPDATE') THEN
    RAISE EXCEPTION 'anon が kintai_invoice_item を読める、または書ける状態になっています';
  END IF;

  -- トリガー
  IF NOT EXISTS (SELECT 1 FROM pg_trigger
                  WHERE tgrelid = 'public.kintai_invoice_item'::regclass
                    AND tgname = 'kintai_invoice_item_guard' AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'トリガー kintai_invoice_item_guard がありません';
  END IF;

  -- 関数の権限
  IF NOT has_function_privilege('authenticated', 'public.save_kintai_invoice_items(date, jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.save_kintai_invoice_items(date, jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.kintai_invoice_item_guard()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.kintai_invoice_item_guard()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.kintai_invoice_item_assert_month_open(uuid, date)', 'EXECUTE')
     OR has_function_privilege('anon', 'private.kintai_invoice_item_assert_month_open(uuid, date)', 'EXECUTE') THEN
    RAISE EXCEPTION '追加明細の関数の実行権限が想定と違います';
  END IF;
END;
$$;

COMMIT;
