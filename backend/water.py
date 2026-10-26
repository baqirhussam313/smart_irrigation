"""Crop water requirement (FAO-56 style).

    daily_liters = area_m2 * ET0 * Kc / irrigation_efficiency

ET0 (mm/day, from Open-Meteo `et0_fao_evapotranspiration`) multiplied by Kc is the
crop's water use in mm. One millimetre over one square metre is one litre, so the
result is directly in litres. Dividing by the irrigation efficiency adds the water
lost to the system (drip 0.9, sprinkler 0.75, surface 0.6).
"""

from __future__ import annotations

IRRIGATION_EFFICIENCY_DEFAULTS: dict[str, float] = {"drip": 0.9, "sprinkler": 0.75, "surface": 0.6}
DEFAULT_IRRIGATION_TYPE = "drip"


def compute_water_need(
    area_m2: float | None,
    et0_mm: float | None,
    kc: float | None,
    efficiency: float | None,
    has_plant: bool = True,
) -> dict:
    """Return {"daily_liters": float | None, "warnings": [{"code", "message_ar"}]}.

    daily_liters is None whenever an input is missing, never a guessed number.
    """
    warnings: list[dict] = []
    if not has_plant:
        warnings.append(
            {"code": "no_plant", "message_ar": "لم يتم اختيار نبات لهذه المنطقة، لا يمكن حساب الاحتياج المائي."}
        )
    elif kc is None:
        warnings.append(
            {
                "code": "kc_missing",
                "message_ar": "معامل المحصول (Kc) غير محدد لنبات هذه المنطقة. أدخل قيمته من مصدر موثوق "
                "(مثل نشرة FAO-56) حتى يمكن حساب الاحتياج المائي.",
            }
        )
    if area_m2 is None or area_m2 <= 0:
        warnings.append(
            {
                "code": "area_zero",
                "message_ar": "مساحة المنطقة صفر أو غير محددة. أدخل المساحة بالمتر المربع حتى يمكن حساب الاحتياج المائي.",
            }
        )
    if et0_mm is None:
        warnings.append(
            {
                "code": "et0_unavailable",
                "message_ar": "بيانات التبخر-نتح المرجعي (ET0) غير متاحة حالياً. تحقق من اتصال الخادم بخدمة الطقس.",
            }
        )
    if efficiency is None or efficiency <= 0 or efficiency > 1:
        warnings.append(
            {"code": "efficiency_invalid", "message_ar": "كفاءة الري يجب أن تكون بين 0 و1 (التنقيط 0.9 افتراضياً)."}
        )
    if warnings:
        return {"daily_liters": None, "warnings": warnings}
    assert area_m2 is not None and et0_mm is not None and kc is not None and efficiency is not None
    return {"daily_liters": round(area_m2 * et0_mm * kc / efficiency, 1), "warnings": []}
