import { asString, asNullableString } from '@/lib/mapping'
import type { WardSupplyItem } from '@/types/ward-supplies'

// get_ward_supply_items（supabase/migrations/20260716999998_add_ward_supplies.sql）が返す行。
// RETURNS TABLE (id UUID, name TEXT, internal_note TEXT) と同じ並び・同じ NULL 許容
type WardSupplyRow = {
  id: string
  name: string
  internal_note: string | null
}

// 関数が返す列と型定義の項目が 1 対 1 で対応している（欠けも余りも無い）。
// 値は他の repository と同じく、実行時にも確かめてから渡す
export function mapRow(row: WardSupplyRow): WardSupplyItem {
  return {
    id: asString(row.id),
    name: asString(row.name),
    internalNote: asNullableString(row.internal_note),
  }
}
