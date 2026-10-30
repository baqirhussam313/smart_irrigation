"""Leaf disease scanner.

LeafDiseaseClassifier is the interface a leaf model must implement. GeminiLeafClassifier is the real one: Gemini
looks at the photo and must say whether it shows a plant leaf at all (`is_plant_leaf`) and how sure it is
(`confidence`). A photo that is not clearly a leaf, or a low confidence, is refused here: this module never turns
"I cannot tell" into "healthy leaf". The diagnosis text comes from the fixed catalog below, not from the model.

MockLeafClassifier derives a diagnosis from the image hash. It cannot tell a leaf from a person, so it exists only
for tests that inject it explicitly; the app never uses it by default. The image is analysed in memory and is
never written to disk or to the database.
"""

from __future__ import annotations

import hashlib
from dataclasses import dataclass
from typing import Callable, Literal, Protocol

from pydantic import BaseModel, Field, model_validator

from config import LEAF_MIN_CONFIDENCE
from security import ApiError

JPEG_MAGIC = b"\xff\xd8\xff"
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
ALLOWED_CONTENT_TYPES = {"image/jpeg", "image/png"}

NOT_A_LEAF_MESSAGE_AR = "الصورة لا تحتوي ورقة نبات واضحة، صوّر الورقة عن قرب"
SCAN_UNAVAILABLE_MESSAGE_AR = "تعذّر تحليل الصورة الآن، حاول مرة أخرى بعد قليل."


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
    Diagnosis(
        "other_disease", "إصابة غير محددة", 0.0, "medium", False,
        (
            "اعرض الورقة على مختص زراعي لتحديد الإصابة بدقة.",
            "افصل النبات المصاب عن غيره إن أمكن.",
        ),
    ),
)
_BY_LABEL = {d.label: d for d in _CATALOG}

LeafLabel = Literal[
    "healthy", "powdery_mildew", "black_spot", "leaf_rust", "chlorosis", "aphids", "other_disease", "not_a_leaf"
]


class LeafAnalysis(BaseModel):
    """What Gemini may return for a photo (validated strictly; anything else counts as a failed call)."""

    is_plant_leaf: bool
    confidence: float = Field(ge=0, le=1)
    label: LeafLabel
    severity: Literal["none", "low", "medium", "high"]

    @model_validator(mode="after")
    def _consistent(self) -> "LeafAnalysis":
        if (self.label == "healthy") != (self.severity == "none") and self.label != "not_a_leaf":
            raise ValueError("healthy needs severity none, and a disease needs a severity above none")
        return self


def diagnosis_from_analysis(analysis: LeafAnalysis, min_confidence: float = LEAF_MIN_CONFIDENCE) -> Diagnosis:
    """The only place a Gemini answer becomes a diagnosis. Raises 422 not_a_leaf when it must not be shown."""
    if not analysis.is_plant_leaf or analysis.label == "not_a_leaf" or analysis.confidence < min_confidence:
        raise ApiError(422, "not_a_leaf", NOT_A_LEAF_MESSAGE_AR)
    base = _BY_LABEL[analysis.label]
    return Diagnosis(
        base.label, base.label_ar, round(analysis.confidence, 2),
        "none" if base.healthy else analysis.severity, base.healthy, base.recommendations_ar,
    )


# image bytes, mime type -> validated analysis, or None when the call failed (timeout, network, invalid JSON).
LeafAnalyzer = Callable[[bytes, str], "LeafAnalysis | None"]


class GeminiLeafClassifier:
    is_mock = False

    def __init__(self, analyze: LeafAnalyzer, model_name: str, min_confidence: float = LEAF_MIN_CONFIDENCE) -> None:
        self._analyze = analyze
        self.model_name = model_name
        self._min_confidence = min_confidence

    def predict(self, image: bytes, plant_id: str | None) -> Diagnosis:
        mime = detect_image_type(image)
        if mime is None:
            raise ApiError(415, "unsupported_media_type", "محتوى الملف ليس صورة JPEG أو PNG صالحة.")
        analysis = self._analyze(image, mime)
        if analysis is None:
            raise ApiError(503, "scan_unavailable", SCAN_UNAVAILABLE_MESSAGE_AR)
        return diagnosis_from_analysis(analysis, self._min_confidence)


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
