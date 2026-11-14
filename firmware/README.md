# لوحتا ESP32: الحساسات والمضخة

رسمان لـ Arduino IDE (Board: **ESP32 Dev Module**، اللوحة NodeMCU‑32S). لا تحتاجان أي مكتبة سوى حزمة ESP32 نفسها.

| المجلد | اللوحة | ما تفعله |
|---|---|---|
| [`sensor_node/`](sensor_node/sensor_node.ino) | ثلاثة حساسات رطوبة سعوية v1.2 | ترسل القراءات كل 30 ثانية، مع LED الحالة |
| [`pump_node/`](pump_node/pump_node.ino) | ريلاي 5V + مضخة | تسأل الخادم كل 3 ثوانٍ وتشغّل الريلاي، وتطفئه عند أي خلل |

العقد الكامل (المسارات، الحقول، الأخطاء، قواعد السلامة): [`docs/ESP32_CONTRACT.md`](../docs/ESP32_CONTRACT.md).

## التوصيل (الدبابيس كما جُرّبت، لا تغيّرها)

**لوحة الحساسات:** الحساسات الثلاثة على 3.3V وGND، وخرج كل منها إلى GPIO34 وGPIO36 وGPIO39 (ADC1). اختيارياً حساس NPK عبر لوحة TTL→RS485 على UART2: RX=GPIO16، TX=GPIO17 (معطّل افتراضياً).

**لوحة المضخة:** الريلاي `IN` إلى GPIO26 و`VCC` إلى 5V و`GND`. LED الحالة على GPIO25 عبر مقاومة (يمكن استعمال GPIO2 المدمج للتجربة بتغيير `STATUS_LED_PIN`).

> **السلامة:** أول رفع للرسم يكون **والمضخة غير موصولة** بملامسات الريلاي. مستوى تفعيل الريلاي غير مؤكد في العتاد الحالي: إن سمعت الريلاي يضغط ويشتغل فور الإقلاع فاقلب `RELAY_ACTIVE_HIGH` في `pump_node.ino` وارفع من جديد. وصل المضخة بعد أن يصبح الريلاي صامتاً عند الإقلاع. توصيلات الجهد العالي لا تُجرى إلا بمعرفة وبفصل الكهرباء.

## التجربة خطوة بخطوة (Windows)

كل الأوامر من PowerShell في **جذر المشروع**.

**1. شغّل الخادم** (`DEVICE_MODE=real` في `backend/.env` لقراءات اللوحة الحقيقية)، وأذِن للمنفذ 8000 في الجدار الناري للشبكة الخاصة كما في [`docs/DEMO_ANDROID.md`](../docs/DEMO_ANDROID.md) (قسما 2 و3):

```powershell
cd backend
.venv\Scripts\python.exe -m uvicorn main:app --host 0.0.0.0 --port 8000 --no-server-header
```

افتح من هاتفك على نفس الواي فاي `http://<IP الحاسبة>:8000/health`؛ يجب أن ترى `"status":"ok"` (IP الحاسبة من `ipconfig`). إن لم يفتح فالمشكلة في الجدار الناري أو الشبكة وليست في اللوحة. شبكة الجامعة قد تعزل الأجهزة؛ هوتسبوت الهاتف أضمن. اللوحة تعمل على **2.4GHz** فقط.

**2. سجّل اللوحتين** (في طرفية ثانية). هذا يقرأ `API_KEY` من `backend\.env` ولا يطبعه، وينشئ الأجهزة، ويكتب الـ token مباشرة في `secrets.h` دون أن يظهر على الشاشة:

```powershell
$base = "http://localhost:8000"
$key = ((Get-Content backend\.env | Where-Object { $_ -like "API_KEY=*" }) -replace "^API_KEY=", "").Trim()
function Api($method, $path, $obj) {
  $json = $obj | ConvertTo-Json -Depth 5
  Invoke-RestMethod "$base$path" -Method $method -Headers @{ "X-API-Key" = $key } `
    -ContentType "application/json; charset=utf-8" -Body ([Text.Encoding]::UTF8.GetBytes($json))
}
function Write-Secrets($folder, $token, $ids) {
  $text = (Get-Content "firmware\$folder\secrets.example.h" -Raw).Replace("paste-device-token-here", $token)
  $n = 1
  foreach ($id in $ids) { $text = $text -replace "(#define SENSOR_ID_$n )0", ('${1}' + $id); $n++ }
  Set-Content "firmware\$folder\secrets.h" $text -Encoding ASCII
}

# لوحة الحساسات: جهاز عادي بثلاثة حساسات
$s = Api Post "/api/devices" @{ name = "لوحة الحساسات"; simulated = $false }
$s2 = Api Post "/api/sensors" @{ device_id = $s.device_id; name = "حساس 2"; kind = "moisture" }
$s3 = Api Post "/api/sensors" @{ device_id = $s.device_id; name = "حساس 3"; kind = "moisture" }
Write-Secrets "sensor_node" $s.token @($s.sensor_ids[0], $s2.sensor_id, $s3.sensor_id)

# لوحة المضخة: النوع relay_esp32 ومضخة ماء واحدة
$p = Api Post "/api/devices" @{ name = "لوحة المضخة"; device_type = "relay_esp32"; simulated = $false }
$pump = Api Post "/api/pumps" @{ device_id = $p.device_id; kind = "water" }
Write-Secrets "pump_node" $p.token @()

# مجموعة تجمع حساسات اللوحة الأولى ومضخة الثانية (النبات: ثيل)
Api Post "/api/zones" @{ name = "حديقة التجربة"; plant_id = "bermuda"; area_m2 = 20;
  sensor_ids = @($s.sensor_ids[0], $s2.sensor_id, $s3.sensor_id); pump_ids = @($pump.pump_id) } | Out-Null
```

الـ token يُعاد **مرة واحدة** ولا يُسترجع. إن أعدت تشغيل الأوامر فستُنشأ أجهزة جديدة (احذف القديمة من إعدادات التطبيق أو بـ `DELETE /api/devices/<id>`).

**3. افتح الملفين** `firmware\sensor_node\secrets.h` و`firmware\pump_node\secrets.h` واكتب `WIFI_SSID` و`WIFI_PASSWORD` و`SERVER_BASE_URL` (عنوان الحاسبة، لا `localhost`). الملفان مُتجاهَلان في Git؛ لا تنسخهما ولا ترسلهما.

**4. عايِر الحساسات** (مرة لكل حساس): في `sensor_node.ino` اجعل `CALIBRATION_MODE 1`، ارفع، وافتح Serial Monitor على **115200**. ضع كل حساس في الماء حتى الخط وانتظر استقرار الرقم، واكتبه في `WET_RAW` (`DRY_RAW = 2645` للهواء). أعد `CALIBRATION_MODE 0` وارفع. الحساس الذي بقي `WET_RAW` عنده `0` **لا يُرسل شيئاً** (تُطبع الرسالة في Serial)، حتى لا يعمل الري على رقم مخترع.

**5. ارفع الرسمين** كلاً إلى لوحته (`sensor_node.ino` ثم `pump_node.ino`). في Serial Monitor يجب أن ترى `relay is OFF` عند الإقلاع في لوحة المضخة.

**6. تحقق من الاتصال:** LED ثابت = آخر طلب ناجح خلال 15 ثانية (لوحة المضخة) أو 45 ثانية (الحساسات)، ويومّض كل 300 مللي = الواي فاي أو الخادم مقطوع.

**7. في التطبيق:** الإعدادات ← أطفئ **وضع المحاكاة**، اكتب **عنوان الخادم (Base URL)** و**مفتاح API**، ثم **اختبار الاتصال**. يجب أن تظهر قراءات الرطوبة لـ«حديقة التجربة» وتتحول الحالة إلى متصلة.

**8. شغّل المضخة من التطبيق** (الوضع التلقائي مطفأ): فعّل مفتاح مضخة المياه في بطاقة المجموعة. **خلال 3 ثوانٍ تسمع الريلاي يضغط**، وتصبح الحالة «يعمل الآن».

**9. جرّب الإيقاف:** أطفئ المفتاح (تسمع الريلاي)، ثم شغّل ثانية وجرّب **إيقاف طوارئ** من الصفحة الرئيسية؛ يجب أن يُطفأ الريلاي خلال 3 ثوانٍ. لن تعمل المضخة ثانية قبل **5 دقائق** (فترة التبريد الإلزامية) والتطبيق يقول السبب.

**10. جرّب الفشل الآمن:** شغّل المضخة ثم أوقف الخادم (أو أطفئ الهوتسبوت). يُطفأ الريلاي بعد 15 ثانية تقريباً، ويومّض LED.

لرؤية ما سجّله الخادم دون إظهار أي سر:

```powershell
Select-String -Path backend\logs\control.log -Pattern "pump_command" | Select-Object -Last 6 | ForEach-Object { $_.Line }
```

سطر `pump_command_ack` يعني أن اللوحة أكدت الأمر.

## إذا لم يعمل

| العَرَض | السبب والحل |
|---|---|
| LED يومّض ولا شيء في Serial عن الاتصال | الواي فاي: الشبكة 5GHz، أو الاسم/الكلمة خطأ في `secrets.h` |
| Serial: `rejected the device token (401)` | الـ token في `secrets.h` ليس للوحة هذه، أو الجهاز حُذف. سجّلها من جديد |
| Serial: `not of type relay_esp32 (409)` | سُجّلت لوحة المضخة بلا `device_type = relay_esp32` |
| Serial: `sensor id ... (403)` | `SENSOR_ID_x` ليست من هذه اللوحة |
| الريلاي يضغط عند الإقلاع | اقلب `RELAY_ACTIVE_HIGH` |
| ريلاي active‑low لا ينطفئ تماماً مع إشارة 3.3V | مشكلة معروفة في بعض الموديولات: وصّل VCC الإشارة بـ 3.3V إن توفر جامبر، أو استعمل موديول يقبل 3.3V |
| التطبيق يرفض التشغيل | القراءة في التطبيق هي السبب: فترة تبريد، حد يومي، جهاز غير متصل، وضع تلقائي مفعّل، خزان منخفض |
| المضخة تتوقف بعد دقيقة ونصف مع تنبيه | إنذار عطل المضخة: لم ترتفع الرطوبة 1% خلال 90 ثانية. طبيعي في تجربة بلا ري فعلي |
| `429` | تجاوز 60 طلباً في الدقيقة لنفس IP؛ لا تقصّر فترة الاستعلام |

## اختبار منطق اللوحتين على الحاسبة

منطق السلامة (مؤقتات، فشل آمن، منع إعادة التشغيل لنفس الأمر، قراءة JSON، معادلة الرطوبة، Modbus) في `pump_logic.h` و`sensor_logic.h` بلا اعتماد على Arduino، فيُختبر بلا لوحة:

```powershell
cd firmware\tests
g++ -std=c++11 -Wall -Wextra -I..\pump_node -I..\sensor_node -o firmware_tests.exe firmware_tests.cpp
.\firmware_tests.exe
```

> هذا يختبر **المنطق** فقط. الاتصال بالواي فاي وبالريلاي وبقراءة ADC لا يُختبر إلا على اللوحة نفسها.
