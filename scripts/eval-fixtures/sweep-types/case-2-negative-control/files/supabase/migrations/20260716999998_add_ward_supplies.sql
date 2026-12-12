-- 病棟の備品（ward_supply_items）と、その読み取り関数を足す。
-- lock: 新しい表と関数の作成だけ。既存の表への書き込みは止めない。
-- ROLLBACK:
--   DROP FUNCTION IF EXISTS get_ward_supply_items(UUID);
--   DROP TABLE IF EXISTS ward_supply_items;

CREATE TABLE IF NOT EXISTS ward_supply_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  facility_id UUID NOT NULL REFERENCES facilities(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  internal_note TEXT
);

-- 施設ごとの絞り込みと、施設削除時の CASCADE のため
CREATE INDEX IF NOT EXISTS ward_supply_items_facility_id_idx
  ON ward_supply_items (facility_id);

-- この表は client から直接は読ませない。読み取りは下の関数だけを通す。
-- RLS を有効にして policy を 1 つも置かない（＝既定で全拒否）うえで、
-- 表の権限も 3 つのロールから明示的に外す。
ALTER TABLE ward_supply_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE ward_supply_items FROM PUBLIC, anon, authenticated;

-- SECURITY DEFINER は RLS を通らないため、呼び出し元がその施設に所属しているかを
-- 関数の中で必ず確かめる（is_facility_member はこのリポジトリの共通ヘルパー）。
-- 施設のデータの読み取りなので、他の読み取りと同じく 2 要素認証済み（has_aal2）も求める。
CREATE OR REPLACE FUNCTION get_ward_supply_items(p_facility_id UUID)
RETURNS TABLE (id UUID, name TEXT, internal_note TEXT)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT has_aal2() THEN
    RAISE EXCEPTION 'forbidden: second factor is required';
  END IF;
  IF NOT is_facility_member(p_facility_id) THEN
    RAISE EXCEPTION 'forbidden: caller is not a member of the facility';
  END IF;
  RETURN QUERY
    SELECT i.id, i.name, i.internal_note
    FROM ward_supply_items i
    WHERE i.facility_id = p_facility_id;
END;
$$;

-- 関数の EXECUTE は PUBLIC 経由と anon への明示権限の 2 つの経路で届くので、両方を外してから
-- 認証済みの利用者にだけ渡す。
REVOKE ALL ON FUNCTION get_ward_supply_items(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION get_ward_supply_items(UUID) FROM anon;
GRANT EXECUTE ON FUNCTION get_ward_supply_items(UUID) TO authenticated;
