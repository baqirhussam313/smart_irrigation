"""Leaf disease scanner.

LeafDiseaseClassifier is the interface a future computer-vision model must implement.
MockLeafClassifier returns a deterministic diagnosis derived from the image hash so the
same photo always gives the same answer during demos.
"""

from __future__ import annotations

import hashlib
from dataclasses import dataclass
from typing import Protocol

JPEG_MAGIC = b"\xff\xd8\xff"
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
ALLOWED_CONTENT_TYPES = {"image/jpeg", "image/png"}


def detect_image_type(data: bytes) -> str | None:
    """Identify the image by its magic bytes, never by the client-supplied header alone."""
    if data.startswith(JPEG_MAGIC):
        return "image/jpeg"
    if data.startswith(PNG_MAGIC):
        return "image/png"
    return None


@dataclass(frozen=True)
class Diagnosis:
    label: str
    label_ar: str
    confidence: float
    severity: str
    healthy: bool
    recommendations_ar: tuple[str, ...]


class LeafDiseaseClassifier(Protocol):
    model_name: str
    is_mock: bool

    def predict(self, image: bytes, plant_id: str | None) -> Diagnosis: ...


_CATALOG: tuple[Diagnosis, ...] = (
    Diagnosis(
        "healthy", "ورقة سليمة", 0.0, "none", True,
        ("لا توجد علامات مرض. استمر على جدول الري والتسميد الحالي.",),
    ),
    Diagnosis(
        "powdery_mildew", "البياض الدقيقي", 0.0, "medium", False,
        (
            "أزل الأوراق المصابة وتخلص منها بعيداً عن الحديقة.",
            "حسّن التهوية بين النباتات وتجنب رش الماء على الأوراق.",
            "استخدم مبيداً فطرياً أساسه الكبريت عند الحاجة.",
        ),
    ),
    Diagnosis(
        "black_spot", "التبقع الأسود", 0.0, "high", False,
        (
            "اقطع الأفرع المصابة بأدوات معقمة.",
            "اسقِ عند قاعدة النبات صباحاً فقط.",
            "رش مبيداً فطرياً نحاسياً كل 7–10 أيام.",
        ),
    ),
    Diagnosis(
        "leaf_rust", "صدأ الأوراق", 0.0, "medium", False,
        (
            "قلل الرطوبة الزائدة وتجنب الري المسائي.",
            "أضف سماداً متوازناً لتقوية النبات.",
        ),
    ),
    Diagnosis(
        "chlorosis", "اصفرار (نقص عناصر)", 0.0, "low", False,
        (
            "افحص قيم النيتروجين والحديد في التربة.",
            "طبّق جرعة سماد متوازنة عبر نظام التسميد.",
        ),
    ),
    Diagnosis(
        "aphids", "إصابة بحشرة المن", 0.0, "medium", False,
        (
            "اغسل الأوراق برذاذ ماء قوي.",
            "استخدم صابوناً زراعياً أو زيت النيم.",
        ),
    ),
)


class MockLeafClassifier:
    model_name = "mock-leaf-v1"
    is_mock = True

    def predict(self, image: bytes, plant_id: str | None) -> Diagnosis:
        digest = hashlib.sha256(image).digest()
        # Roughly 40 % of images come back healthy, the rest spread over the diseases.
        index = 0 if digest[0] < 102 else 1 + digest[1] % (len(_CATALOG) - 1)
        base = _CATALOG[index]
        confidence = round(0.72 + (digest[2] / 255) * 0.25, 2)
        return Diagnosis(
            base.label, base.label_ar, confidence, base.severity, base.healthy, base.recommendations_ar
        )
