# الأمان / Security

**آخر تدقيق / Last audit:** 2026-11-01 · **النطاق / Scope:** `backend/` (FastAPI) + `lib/` (Flutter) · لا يحتوي هذا الملف على أي سر. This file contains no secret.

كل حكم في الجدول مرتبط باختبار آلي يمكن تشغيله: `cd backend && .venv/Scripts/python -m pytest tests/test_security_evidence.py tests/test_security_audit.py tests/test_auth.py`.
Every verdict below points to an automated test you can run (command above).

---

## 1. العربية

### 1.1 النموذج الأمني باختصار
- **مفتاح واحد للمستخدم** (`X-API-Key`) لكل مسارات `/api/*`، و**رمز لكل جهاز** (`X-Device-Token`) لمسارات `/api/device/*` فقط: `POST /api/device/readings` و`GET /api/device/commands`، ولألواح الريلاي (`relay_esp32`) أيضاً `GET /api/device/pump-command` و`POST /api/device/pump-command/ack`. اللوحة لا تستطيع تشغيل مضخة أو تمديد تشغيل؛ أقصى ما يفعله تأكيدها هو إيقاف المضخة (انظر `ESP32_CONTRACT.md`).
- مساران بلا مصادقة عن قصد: `GET /health`، و`POST /api/devices/pair` (رمز الاقتران أحادي الاستعمال هو الاعتماد، وله حد معدل صارم وقفل لكل IP).
- لا جلسات ولا كوكيز. الهوية تُستخرج من الرمز فقط، ولا تُقرأ من جسم الطلب.

### 1.2 جدول الأصناف

| الصنف (CWE) | ينطبق؟ | أين قد يظهر | الدليل | الحكم |
|---|---|---|---|---|
| OS command injection (78) / Command injection (77) | لا | لا يوجد `subprocess` ولا `os.system` في `backend/*.py` | `test_the_server_has_no_code_execution_deserialisation_or_shell_calls` (فحص AST)، وbandit بلا B602–B607 | **لا ينطبق** — لا يوجد استدعاء لصدفة النظام أصلاً |
| Code injection (94) | لا | `eval/exec/compile/pickle/yaml.load` | نفس الاختبار. مخرجات Gemini تُقرأ JSON وتُتحقق بـPydantic ولا تُنفَّذ أبداً | **لا ينطبق** |
| SSRF (918) | نعم (3 طلبات خارجية) | [boundary.py:52](../backend/boundary.py#L52) (Nominatim)، [weather.py:282](../backend/weather.py#L282) (Open-Meteo)، [advisor.py:151](../backend/advisor.py#L151) (Gemini عبر SDK) | `test_every_outbound_call_site_is_known`، `test_no_request_body_can_carry_a_url_host_or_endpoint`، `test_fixed_hosts_and_a_search_text_that_is_only_ever_a_query_parameter`، `test_weather_url_is_fixed_and_coordinates_are_bounded_numbers` | **محمي** — المضيفات ثابتة أو من البيئة فقط، ومدخل المستخدم يصل كمعامل استعلام مُرمَّز (`q`) أو كرقم محدود |
| Missing authorization (862) / Incorrect authorization (863) | نعم | كل مسار | `test_the_inventory_is_complete_and_every_protected_route_declares_its_dependency` يجرد المسارات برمجياً ويفشل إن أُضيف مسار غير مصنّف؛ `test_every_route_answers_401_without_the_right_credential` يجرّب 6–7 تركيبات اعتماد خاطئة لكل مسار | **محمي** (نموذج بدور واحد للمستخدم؛ انظر الحدود) |
| Missing authentication for critical function (306) | نعم (المضخات، الإيقاف الطارئ، إعادة التشغيل) | `/api/pump*`، `/api/system/*` | نفس الاختبارين + `test_a_device_token_cannot_start_stop_or_edit_any_pump` | **محمي** |
| Improper authentication (287) | نعم | [security.py:64-96](../backend/security.py#L64) | مقارنة ثابتة الزمن `secrets.compare_digest`؛ حد أدنى 24 حرفاً ومنع القيم الافتراضية (`test_settings_refuse_weak_or_placeholder_secrets_and_the_env_file_is_ignored_by_git`)؛ `test_token_lookup_is_by_hash_with_bounded_input` | **محمي** (لا مصادقة متعددة العوامل؛ انظر الحدود) |
| Trust boundary violation (501) | نعم | معرّف الجهاز في الجسم، مخرجات Gemini، الإحداثيات | `test_a_device_token_cannot_read_or_write_another_devices_data` (الحقل `device_id` في الجسم يُتجاهل)؛ Gemini لا يستلم إحداثيات ولا يُطبَّق اقتراحه دون موافقة (اختبارات `test_advisor` و`test_geo_layout`) | **محمي** |
| Improper privilege management (269) | نعم | فصل مفتاح المستخدم عن رمز الجهاز | `test_user_key_is_rejected_on_every_device_route`، `test_device_token_is_rejected_on_every_user_route`، وجرد المسارات أعلاه | **محمي** |
| Session fixation (384) | لا | لا جلسات ولا كوكيز | `test_there_are_no_cookies_or_server_side_sessions_so_nothing_can_be_fixated` | **لا ينطبق** |
| SQL injection (89) | نعم | 8 مواضع `f"..."` (يعدّها bandit B608) في [store.py:90](../backend/store.py#L90)، [store.py:320](../backend/store.py#L320)، [boundary.py:182](../backend/boundary.py#L182)، [boundary.py:213](../backend/boundary.py#L213)، [fieldmap.py:134](../backend/fieldmap.py#L134)، [fieldmap.py:144](../backend/fieldmap.py#L144)، [irrigation_elements.py:150](../backend/irrigation_elements.py#L150)، [irrigation_elements.py:176](../backend/irrigation_elements.py#L176) | `test_sql_is_never_built_with_concatenation_percent_or_format` (فحص AST مع قائمة تعابير معتمدة)، `test_the_sql_scanner_itself_catches_the_unsafe_shapes` (اختبار سلبي للفاحص)، `test_sql_metacharacters_in_text_fields_are_stored_as_plain_text` | **محمي** — كل القيم معاملات `?`؛ المُدرج في النص أسماء جداول من ثوابت أو أعمدة من قائمة بيضاء (`_UPDATABLE`). تنبيهات B608 الثمانية مراجعة يدوياً وهي إيجابيات كاذبة |
| Buffer overflow (120) | لا | Python/Dart بلغتين آمنتين للذاكرة | لا كود أصلي في المشروع. المكتبات الأصلية (sqlite3, uvicorn) خارج نطاقنا؛ `pip-audit` بلا ثغرات معروفة | **لا ينطبق** على كودنا |
| XSS (79) | جزئياً | نصوص يدخلها المستخدم (أسماء المجموعات والنباتات والملاحظات) تعود من الخادم | الخادم يرد JSON فقط مع `nosniff` و`CSP: default-src 'none'` (`test_every_answer_is_json_with_nosniff_and_a_closed_csp_so_a_name_cannot_run_as_script`). Flutter يرسم النص على Canvas، والتقرير PDF لا يفسّر HTML. `test_the_app_never_renders_server_text_as_html` يمنع إدخال `dart:html`/WebView/`flutter_html` | **محمي** — لا مسار يفسّر نصاً كـHTML |
| Path traversal (22) | لا | لا مسار ملف يتأثر بمدخل المستخدم | `test_no_request_data_ever_reaches_a_file_path`. مسارات القاعدة والسجل من البيئة فقط؛ أسماء ملفات التطبيق ثابتة | **لا ينطبق** |
| Unrestricted file upload (434) | نعم | `POST /api/scan` ([main.py:492](../backend/main.py#L492)) | حد 5 م.ب (`test_upload_size_limit_is_exact_and_checked_before_any_analysis`)، فحص النوع الحقيقي بالبايتات السحرية وتطابقه مع المعلن (`test_the_real_file_type_must_match_the_declared_type`، 6 حالات)، لا حفظ (`test_an_upload_is_never_saved_by_the_server`)، حد معدل (`test_the_scan_route_is_rate_limited_like_every_other`) | **محمي** (انظر الحدود: الفحص بالبايتات السحرية لا بفك ترميز كامل) |
| DoS / استهلاك الموارد (400) | نعم | حجم الجسم، القوائم، الشبكات الحسابية، الذكاء الاصطناعي | **ثغرة وُجدت وأُصلحت:** الطلبات المجزأة بلا `Content-Length` لم يكن لها حد (جُرّب 20 م.ب حتى مسار الاقتران غير المصادَق). الإصلاح `GuardMiddleware` يعدّ البايتات (1 م.ب لـJSON، 5 م.ب+ لرفع الصورة): `test_chunked_*`. بقية الحدود: كل نص وقائمة بحد أقصى (`test_every_text_and_list_field_of_every_request_model_has_a_maximum`)، 10,000 خلية، 50 رأساً، 30 مرشة، 10 خطوط، مهلة 3 ث للخريطة الحرارية (`test_heavy_routes_are_bounded_...`)، بحث بطلب كل ثانية وقابل للتعطيل | **محمي بعد الإصلاح** (انظر الحدود: المحدد بالذاكرة وميزانية الذكاء الاصطناعي) |
| تسريب معلومات حساسة بالأخطاء والسجلات (200/532) | نعم | رسائل الأخطاء، سجل التدقيق، سجل الخادم | **ثغرتان وُجدتا وأُصلحتا:** (1) `set_location` كان يكتب إحداثيات الأرض في سجل التدقيق ([controller.py:586](../backend/controller.py#L586)) → `test_system_location_change_is_audited_without_coordinates`؛ (2) استجابات 500 بلا ترويسات الأمان → `test_unhandled_error_hides_details_and_still_carries_security_headers`. الباقي: `test_errors_never_echo_keys_tokens_or_submitted_secrets`، `test_the_audit_log_has_no_keys_codes_or_coordinates_after_every_map_feature`، `test_user_text_cannot_forge_audit_log_lines` | **محمي بعد الإصلاح** |
| أسرار مضمّنة بالكود (798) | نعم | الكود والتاريخ | فحص أسماء الملفات في كل تاريخ Git: لا `.env` ولا مفاتيح ولا شهادات (غير `.env.example` الفارغ)؛ بحث بأنماط مفاتيح (Google/OpenAI/GitHub/PEM) لم يجد شيئاً. `.env` مُتجاهَل. مفاتيح الاختبار في `tests/conftest.py` قيم وهمية | **محمي** |
| IDOR | نعم (جهاز ضد جهاز) | `ingest`، `device_commands` | `test_a_device_token_cannot_read_or_write_another_devices_data`، `test_a_device_token_cannot_start_stop_or_edit_any_pump`، `test_a_stolen_token_dies_with_its_device_and_a_waiting_device_has_none` | **محمي** — لا توجد حسابات مستخدمين متعددين أصلاً (انظر الحدود) |
| CORS وترويسات الأمان | نعم | [main.py:245](../backend/main.py#L245) | `test_cors_allows_only_the_listed_origins_without_credentials_and_never_the_device_header`، `test_every_answer_carries_the_security_headers_including_errors_and_limits`، `test_default_cors_origins_never_include_a_wildcard` | **محمي** (بلا HSTS لأن لا HTTPS محلياً) |
| تخزين التوكنات والمفاتيح مجزّأة | نعم | قاعدة البيانات | `test_tokens_and_pairing_codes_are_stored_only_as_hashes` يقرأ ملف القاعدة الخام ولا يجد الرمز ولا الكود ولا المفتاح | **محمي** للتوكنات ورموز الاقتران؛ مفتاح المستخدم في `.env` نصاً (انظر الحدود) |

### 1.3 الثغرات التي وُجدت وأُصلحت (كل واحدة بـcommit مستقل واختبار)
1. **CWE-532:** إحداثيات موقع النظام في سجل التدقيق.
2. **CWE-400 / CWE-693:** لا حد على الطلبات المجزأة؛ استجابات 500 بلا ترويسات أمان. (إصلاح واحد في `GuardMiddleware`، commit واحد لأنهما في نفس الطبقة.)
3. **تصلّب الإعداد:** `ENABLE_DOCS` كان مفعّلاً افتراضياً فيكشف مخطط الـAPI بلا مصادقة؛ صار معطّلاً افتراضياً.
4. **تبعيات (وقائية، بلا ثغرة معروفة):** `python-multipart` 0.0.33 و`pydantic` 2.14.2، كلٌّ في commit مستقل بعد تشغيل كل الاختبارات.

### 1.4 نتائج الأدوات
- `pip-audit -r requirements.txt`: **لا ثغرات معروفة** (قبل التحديثات وبعدها).
- `bandit`: 15 تنبيهاً، 0 عالية. 8× B608 (إيجابيات كاذبة موثّقة أعلاه)، 4× B101 `assert` في منطق داخلي، B311 `random` للمحاكاة فقط (ليس للأمان)، B105 اسم ترويسة، B104 الربط بكل الواجهات (مقصود لوصول الأجهزة على الشبكة المحلية).
- `flutter pub outdated`: 17 تبعية انتقالية أقدم من الأحدث، لا تحديث أمني معلن اعتمدنا عليه؛ لم تُحدَّث لأن Dart لم يتغيّر ولا يوجد تقرير ثغرات من pub يوجب ذلك.
- الاختبارات: 498 قبل التدقيق، 545 بعده، كلها ناجحة.

### 1.5 الحدود المعروفة (بصراحة)
- **لا HTTPS محلياً.** الحركة بين التطبيق والخادم والأجهزة نص واضح على الشبكة المحلية، والمفاتيح تمر في الترويسات. للإنتاج ضع الخادم خلف وكيل عكسي بـHTTPS. التطبيق (بكل نسخه) يقبل `http://` فقط لعنوان محلي (localhost و127.x و10.x و172.16-31.x و192.168.x)، ويطلب `https://` لأي عنوان آخر، ويُفحص ذلك قبل كل طلب ([validators.dart](../lib/core/validators.dart)، اختبار `test/android_config_test.dart` و`unit_test.dart`).
- **مفتاح مستخدم واحد مشترك**، لا حسابات ولا أدوار ولا مصادقة متعددة العوامل ولا تدوير تلقائي. من يملك المفتاح يتحكم بكل شيء (بما فيه المضخات؛ حدود أمان المضخات تبقى سارية له).
- **المفتاح في تطبيق الويب:** على الويب يُحفظ مفتاح المستخدم في تخزين المتصفح (`flutter_secure_storage` على الويب ليس حماية قوية)، وأي XSS مستقبلي في الصفحة سيكشفه. على الموبايل يُحفظ في Keychain/Keystore.
- **مفتاح `API_KEY` في `.env` غير مجزّأ** (يُقارن في الذاكرة بزمن ثابت). رموز الأجهزة ورموز الاقتران فقط مجزّأة. رمز الاقتران من 6 أرقام فتجزئته SHA-256 قابلة للعكس بتجربة المليون احتمال إن تسرّبت القاعدة، لكنه أحادي الاستعمال وينتهي بعد 10 دقائق، وقفل كل IP بعد 5 محاولات خاطئة.
- **محدّد المعدل في الذاكرة:** يُصفَّر بإعادة التشغيل، وهو لكل عملية وكل IP؛ خلف وكيل عكسي يجب ضبط عناوين الوكلاء الموثوقة في uvicorn وإلا رأى كل الطلبات من IP الوكيل.
- **ميزانية الذكاء الاصطناعي:** مسارات Gemini تشترك في حد 300 طلب/دقيقة للمفتاح؛ لا حد يومي لكلفتها. التحكم هنا بيد حامل المفتاح فقط.
- **رفع الصورة:** الفحص بالبايتات السحرية (JPEG/PNG) لا بفك ترميز كامل، فملف مشوّه بترويسة صحيحة يمرّ إلى Gemini. لا يُحفظ ولا يُنفَّذ. Starlette قد يكتب جسم الرفع الكبير (>1 م.ب) في ملف مؤقت للنظام أثناء التحليل ويحذفه بعده؛ هذا خارج كودنا.
- **الخصوصية:** يُرسل لـGemini نص وأرقام عن النبات والمجموعة وصورة الورقة (لا إحداثيات أبداً)، ويُرسل نص البحث عن مكان إلى Nominatim من الخادم.
- **التوثيق التفاعلي:** عند `ENABLE_DOCS=true` يُتاح `/docs` و`/openapi.json` لأي أحد بلا مفتاح. ملف `backend/.env` المحلي (غير المرفوع) ما زال يحمل `ENABLE_DOCS=true`؛ غيّره عند النشر.
- **قاعدة البيانات غير مشفّرة** على القرص، والسجلات غير مشفّرة (لا تحمل أسراراً ولا إحداثيات).
- **التحقق على مستوى ASGI:** اختبارات الحد على الطلبات المجزأة تعمل عبر عميل الاختبار، لم تُجرَّب على uvicorn حي.
- **الحماية الفيزيائية للأجهزة** وعتادها (ESP32) خارج نطاق هذا التدقيق.
- لم تُفحص أمنياً الواجهة Flutter بتشغيلها (فحص ساكن للمصدر فقط). `pip-audit` يعرف الثغرات المنشورة فقط.

---

## 2. English

### 2.1 Security model in short
- **One user key** (`X-API-Key`) for every `/api/*` route, and **one token per device** (`X-Device-Token`) for the `/api/device/*` routes only: `POST /api/device/readings` and `GET /api/device/commands`, plus `GET /api/device/pump-command` and `POST /api/device/pump-command/ack` for relay boards (`relay_esp32`). A board cannot start a pump or extend a run; the most its confirmation can do is stop the pump (see `ESP32_CONTRACT.md`).
- Two routes are intentionally unauthenticated: `GET /health`, and `POST /api/devices/pair` (the single-use pairing code is the credential; strict rate limit plus a per-IP lockout).
- No sessions, no cookies. Device identity comes from the token only, never from the request body.

### 2.2 Category table

| Class (CWE) | Applies? | Where it could appear | Evidence | Verdict |
|---|---|---|---|---|
| OS command injection (78) / Command injection (77) | No | No `subprocess`/`os.system` in `backend/*.py` | `test_the_server_has_no_code_execution_deserialisation_or_shell_calls` (AST scan); bandit reports no B602–B607 | **N/A** — the server never calls a shell |
| Code injection (94) | No | `eval/exec/compile/pickle/yaml.load` | Same test. Gemini output is parsed as JSON and validated with Pydantic, never executed | **N/A** |
| SSRF (918) | Yes (3 outbound calls) | [boundary.py:52](../backend/boundary.py#L52) (Nominatim), [weather.py:282](../backend/weather.py#L282) (Open-Meteo), [advisor.py:151](../backend/advisor.py#L151) (Gemini via SDK) | `test_every_outbound_call_site_is_known`, `test_no_request_body_can_carry_a_url_host_or_endpoint`, `test_fixed_hosts_and_a_search_text_that_is_only_ever_a_query_parameter`, `test_weather_url_is_fixed_and_coordinates_are_bounded_numbers` | **Protected** — hosts are constants or environment-only; user input reaches the call only as an encoded query parameter or a bounded number |
| Missing / incorrect authorization (862/863) | Yes | Every route | `test_the_inventory_is_complete_and_every_protected_route_declares_its_dependency` enumerates the routes programmatically and fails if an unclassified route is added; `test_every_route_answers_401_without_the_right_credential` tries 6–7 wrong-credential combinations per route | **Protected** (single user role; see limits) |
| Missing authentication for critical function (306) | Yes (pumps, emergency stop, reboot) | `/api/pump*`, `/api/system/*` | Same two tests + `test_a_device_token_cannot_start_stop_or_edit_any_pump` | **Protected** |
| Improper authentication (287) | Yes | [security.py:64-96](../backend/security.py#L64) | Constant-time `secrets.compare_digest`; ≥24 chars and no placeholder values (`test_settings_refuse_weak_or_placeholder_secrets_and_the_env_file_is_ignored_by_git`); `test_token_lookup_is_by_hash_with_bounded_input` | **Protected** (no MFA; see limits) |
| Trust boundary violation (501) | Yes | Device id in the body, Gemini output, coordinates | `test_a_device_token_cannot_read_or_write_another_devices_data` (a body `device_id` is ignored); Gemini never receives coordinates and its suggestions need user approval (`test_advisor`, `test_geo_layout`) | **Protected** |
| Improper privilege management (269) | Yes | User key vs device token separation | `test_user_key_is_rejected_on_every_device_route`, `test_device_token_is_rejected_on_every_user_route`, route inventory | **Protected** |
| Session fixation (384) | No | No sessions or cookies | `test_there_are_no_cookies_or_server_side_sessions_so_nothing_can_be_fixated` | **N/A** |
| SQL injection (89) | Yes | 8 f-string SQL sites flagged by bandit B608 (store, boundary, fieldmap, irrigation_elements; links in the Arabic table) | `test_sql_is_never_built_with_concatenation_percent_or_format` (AST scan with an allow-list of interpolated expressions), `test_the_sql_scanner_itself_catches_the_unsafe_shapes` (negative controls), `test_sql_metacharacters_in_text_fields_are_stored_as_plain_text` | **Protected** — all values are `?` parameters; only literal table names or whitelisted column names are interpolated. B608 hits manually reviewed: false positives |
| Buffer overflow (120) | No | Python/Dart are memory-safe | No native code of ours. Native libraries (sqlite3, uvicorn) are out of scope; `pip-audit` reports none | **N/A** for our code |
| XSS (79) | Partly | User text (zone/plant names, notes) returned by the server | The server returns JSON only with `nosniff` and `CSP: default-src 'none'`. Flutter draws text on a canvas; the PDF package has no HTML parser. `test_the_app_never_renders_server_text_as_html` blocks adding `dart:html`/WebView/`flutter_html` | **Protected** — no path interprets text as HTML |
| Path traversal (22) | No | No file path depends on user input | `test_no_request_data_ever_reaches_a_file_path`. DB/log paths come from the environment; app file names are constants | **N/A** |
| Unrestricted file upload (434) | Yes | `POST /api/scan` ([main.py:492](../backend/main.py#L492)) | 5 MB cap, real type by magic bytes and matching the declared type (6 cases), never saved, rate limited (tests named in the Arabic table) | **Protected** (limit: magic bytes, not a full decode) |
| DoS / resource exhaustion (400) | Yes | Body size, lists, compute grids, AI | **Vulnerability found and fixed:** chunked requests without `Content-Length` had no limit (20 MB accepted, even on the unauthenticated pairing route). `GuardMiddleware` now counts received bytes (1 MB for JSON, 5 MB + overhead for the photo): `test_chunked_*`. Other bounds: every text/list field has a maximum, 10,000 grid cells, 50 vertices, 30 sprinklers, 10 drip lines, 3 s heat-map budget, place search ≤1 req/s and can be disabled | **Protected after the fix** (limits: in-memory limiter, AI budget) |
| Sensitive information in errors/logs (200/532) | Yes | Error bodies, audit log, server log | **Two findings fixed:** (1) `set_location` wrote the land's coordinates to the audit log ([controller.py:586](../backend/controller.py#L586)); (2) 500 responses lacked the security headers. Also tested: errors never echo keys/submitted secrets, no coordinates or secrets in the audit log after every map feature, log lines cannot be forged | **Protected after the fixes** |
| Hard-coded secrets (798) | Yes | Code and history | File names across all Git history: no `.env`, keys or certificates (other than the empty `.env.example`); key-pattern search (Google/OpenAI/GitHub/PEM) found nothing; `.env` is git-ignored. Test keys in `tests/conftest.py` are dummies | **Protected** |
| IDOR | Yes (device vs device) | `ingest`, `device_commands` | `test_a_device_token_cannot_read_or_write_another_devices_data`, `test_a_device_token_cannot_start_stop_or_edit_any_pump`, `test_a_stolen_token_dies_with_its_device_and_a_waiting_device_has_none` | **Protected** — there are no multiple user accounts to cross (see limits) |
| CORS and security headers | Yes | [main.py:245](../backend/main.py#L245) | `test_cors_allows_only_the_listed_origins_without_credentials_and_never_the_device_header`, `test_every_answer_carries_the_security_headers_including_errors_and_limits`, `test_default_cors_origins_never_include_a_wildcard` | **Protected** (no HSTS: no local HTTPS) |
| Tokens and keys stored hashed | Yes | Database | `test_tokens_and_pairing_codes_are_stored_only_as_hashes` reads the raw DB files and finds no token, pairing code or key | **Protected** for device tokens and pairing codes; the user key sits in `.env` as text (see limits) |

### 2.3 Fixed in this audit (one commit and one test each)
1. **CWE-532:** system location coordinates in the audit log.
2. **CWE-400 / CWE-693:** no cap on chunked requests; 500 answers without security headers (one fix in `GuardMiddleware`, one commit, same layer).
3. **Hardening:** `ENABLE_DOCS` defaulted to on, exposing the API schema without auth; now off by default.
4. **Dependencies (preventive, no known advisory):** `python-multipart` 0.0.33 and `pydantic` 2.14.2, each its own commit after a full test run.

### 2.4 Tool results
- `pip-audit -r requirements.txt`: **no known vulnerabilities** (before and after the updates).
- `bandit`: 15 findings, 0 high. 8× B608 (false positives, explained above), 4× B101 asserts on internal invariants, B311 `random` used for simulation only, B105 a header name, B104 binding to all interfaces (intended, devices reach the server over the LAN).
- `flutter pub outdated`: 17 transitive packages behind latest; none updated (Dart code unchanged, no advisory relied upon).
- Tests: 498 before the audit, 545 after, all passing.

### 2.5 Known limits (stated plainly)
- **No HTTPS locally.** App ↔ server ↔ device traffic is plaintext on the LAN and keys travel in headers. For production put the server behind an HTTPS reverse proxy. The app (every build) accepts `http://` only for a local address (localhost, 127.x, 10.x, 172.16-31.x, 192.168.x) and requires `https://` for any other host, checked before every request ([validators.dart](../lib/core/validators.dart)).
- **One shared user key.** No accounts, roles, MFA or automatic rotation. Whoever holds the key controls everything (pump safety limits still bind them).
- **The key lives in the web app.** On web the user key is kept in browser storage (`flutter_secure_storage` on web is weak protection); a future XSS would expose it. On mobile it is in Keychain/Keystore.
- **`API_KEY` in `.env` is not hashed** (compared in memory, constant time). Only device tokens and pairing codes are hashed. A 6-digit pairing code hashed with SHA-256 is reversible by brute force if the DB leaks, but it is single-use, expires in 10 minutes, and each IP is locked after 5 wrong attempts.
- **In-memory rate limiter:** resets on restart, per process and per IP; behind a reverse proxy configure uvicorn's trusted proxy addresses or every request appears to come from the proxy.
- **AI budget:** Gemini routes share the 300 req/min key budget; there is no daily cost cap. Only the key holder can spend it.
- **Photo upload:** validated by magic bytes (JPEG/PNG), not a full decode, so a malformed file with a valid header reaches Gemini. It is never stored or executed. Starlette may spool large (>1 MB) uploads to an OS temp file while parsing and deletes it afterwards; that is outside our code.
- **Privacy:** Gemini receives plant/zone text, numbers and the leaf photo (never coordinates); the server sends place-search text to Nominatim.
- **Interactive docs:** with `ENABLE_DOCS=true`, `/docs` and `/openapi.json` are public. The local, untracked `backend/.env` still has `ENABLE_DOCS=true`; change it when deploying.
- **No encryption at rest** for the database or logs (neither contains secrets or coordinates).
- **ASGI-level verification:** the chunked-body tests run through the test client, not against a live uvicorn.
- **Device hardware security** (ESP32 firmware, physical access) is out of scope.
- The Flutter app was reviewed by static source checks only, not by running it. `pip-audit` only knows published advisories.
