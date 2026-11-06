# العرض على هاتف أندرويد (APK)

دليل تشغيل التطبيق على هاتف حقيقي متصل بالخادم على اللابتوب، للعرض أمام لجنة التخرج. الأوامر لـPowerShell، وهي الطرفية الافتراضية في VS Code.

## 0. مرة واحدة: أدوات بناء أندرويد

`flutter doctor` يجب أن يُظهر علامة ✓ أمام **Android toolchain**. إن لم تظهر:

1. ثبّت Android Studio من https://developer.android.com/studio . هو يحمّل Android SDK ومعه Java (JDK).
2. افتحه مرة واحدة، واترك معالج الإعداد يكمل التنزيل، ثم ثبّت من **SDK Manager → SDK Tools** العنصر **Android SDK Command-line Tools**.
3. في الطرفية:
   ```powershell
   flutter doctor --android-licenses   # اقبل الرخص
   flutter doctor                      # تأكد من ✓ أمام Android toolchain
   ```

## 1. بناء الـAPK

```powershell
cd C:\Users\EN\Desktop\smart_irrigation
flutter build apk --release
```

يكون الملف هنا: `build\app\outputs\flutter-apk\app-release.apk`. لمعرفة حجمه:

```powershell
"{0:N1} MB" -f ((Get-Item build\app\outputs\flutter-apk\app-release.apk).Length / 1MB)
```

- **لا مفتاح داخل الـAPK.** مفتاح API يُدخل في الإعدادات على الهاتف، ويُخزَّن في `flutter_secure_storage` (مشفّراً بمخزن مفاتيح أندرويد). يتحقق من ذلك الاختبار `test/android_config_test.dart`.
- **التوقيع للعرض فقط.** الـAPK موقّع بمفتاح التطوير (debug) كما في قالب Flutter. هذا يكفي للتثبيت المباشر، لكنه لا يصلح للنشر على Google Play.

## 2. تشغيل الخادم ليصل إليه الهاتف

يجب أن يستمع الخادم على كل واجهات الشبكة (`--host 0.0.0.0`)، لا على `127.0.0.1` فقط:

```powershell
cd C:\Users\EN\Desktop\smart_irrigation\backend
.venv\Scripts\python.exe -m uvicorn main:app --host 0.0.0.0 --port 8000 --no-server-header
```

للعرض على بيانات العرض (`data/demo.db`، انظر README قسم 3b) بدل بياناتك:

```powershell
$env:DB_FILE='data/demo.db'; $env:DEVICE_MODE='mock'; .venv\Scripts\python.exe -m uvicorn main:app --host 0.0.0.0 --port 8000 --no-server-header
```

بعد العرض أغلق الطرفية، أو نفّذ `Remove-Item Env:DB_FILE, Env:DEVICE_MODE` لتعود إلى بياناتك.

## 3. الجدار الناري: الشبكة الخاصة فقط

عند أول تشغيل قد يسألك Windows عن السماح لـPython. اختر **الشبكات الخاصة فقط (Private)**، ولا تختر العامة (Public).

1. تأكد أن شبكة الـWi-Fi معرّفة كشبكة خاصة:
   ```powershell
   Get-NetConnectionProfile          # NetworkCategory يجب أن تكون Private
   ```
   إن كانت Public، غيّرها من **الإعدادات → الشبكة والإنترنت → Wi-Fi → خصائص الشبكة → نوع ملف تعريف الشبكة → خاص**. افعل ذلك على شبكة تثق بها فقط: بيتك، أو نقطة اتصال هاتفك.

2. افتح PowerShell **كمسؤول**، وأضف قاعدة للمنفذ 8000. القاعدة تقبل الاتصال فقط من شبكة خاصة، ومن أجهزة على نفس الشبكة المحلية:
   ```powershell
   New-NetFirewallRule -DisplayName "Smart Irrigation 8000 (LAN)" -Direction Inbound -Protocol TCP `
     -LocalPort 8000 -Action Allow -Profile Private -RemoteAddress LocalSubnet
   ```

3. بعد العرض احذف القاعدة:
   ```powershell
   Remove-NetFirewallRule -DisplayName "Smart Irrigation 8000 (LAN)"
   ```

> **شبكة الجامعة** غالباً تمنع الأجهزة من رؤية بعضها (client isolation). الأضمن يوم العرض: شغّل **نقطة اتصال (Hotspot) من الهاتف**، ووصّل اللابتوب بها. هكذا يصل الهاتف إلى اللابتوب، ويبقى للهاتف إنترنت لبلاطات الخريطة.

## 4. معرفة IP اللابتوب

```powershell
ipconfig
```

خذ قيمة **IPv4 Address** تحت محوّل الـWi-Fi (Wireless LAN adapter Wi-Fi)، مثل `192.168.1.10` أو `192.168.43.120` أو `10.x.x.x` أو `172.20.10.x`. أو بأمر واحد:

```powershell
Get-NetIPAddress -AddressFamily IPv4 -InterfaceAlias Wi-Fi | Select-Object IPAddress
```

**تحقق من الهاتف قبل فتح التطبيق:** افتح متصفح الهاتف على `http://<IP>:8000/health`. يجب أن ترى `"status":"ok"`. إن لم تفتح الصفحة، فالمشكلة في الجدار الناري أو الشبكة، لا في التطبيق.

## 5. تثبيت الـAPK على الهاتف

**الطريقة الأسهل:** انسخ `app-release.apk` إلى الهاتف عبر كابل USB أو Google Drive أو تيليجرام، وافتحه من الهاتف. سيطلب أندرويد السماح بـ**تثبيت تطبيقات غير معروفة** للتطبيق الذي فتحت منه الملف (مثل «الملفات» أو المتصفح). اسمح له ثم ثبّت.

**بالكابل مع خيارات المطوّر:**
1. فعّل **خيارات المطوّر**، ثم **تصحيح USB**.
2. نفّذ:
   ```powershell
   adb install -r build\app\outputs\flutter-apk\app-release.apk
   ```
   `adb` موجود داخل Android SDK في `platform-tools`.

## 6. إدخال العنوان والمفتاح في التطبيق

1. افتح التطبيق، ثم **الإعدادات**.
2. أطفئ **وضع المحاكاة**.
3. في **عنوان الخادم (Base URL)** اكتب `http://<IP اللابتوب>:8000`، مثل `http://192.168.1.10:8000`، ثم اضغط **حفظ العنوان**.
   - على محاكي أندرويد العنوان هو `http://10.0.2.2:8000`، وهو الافتراضي.
   - `http://` مقبول فقط لعنوان محلي: 192.168.x.x أو 10.x.x.x أو 172.16-31.x.x أو localhost. أي عنوان آخر يحتاج `https://`، ويرفض التطبيق الحفظ مع رسالة توضح السبب، ويرفض أيضاً أي طلب قبل إرساله.
4. في **مفتاح API** الصق قيمة `API_KEY` من ملف `backend/.env` على اللابتوب، ثم اضغط **حفظ المفتاح بأمان**.
   - افتح الملف بنفسك وانسخ القيمة. لا ترسلها في محادثة، ولا تصوّرها، ولا تضعها في الكود.
   - إن عرضت الشاشة أمام اللجنة، أخفِ الملف قبل العرض.
5. اضغط **اختبار الاتصال**. يجب أن تظهر «تم الاتصال بالخادم بنجاح».

## 7. الخريطة والموقع على الهاتف

- **بلاطات الخريطة** تُحمَّل من `https://tile.openstreetmap.org`، فيحتاج الهاتف إنترنت (بيانات الهاتف أو نقطة الاتصال تكفي). بدون إنترنت، أو إذا فشلت البلاطات، يعرض التطبيق المخطط 2D مع رسالة عربية خلال ثوانٍ، وزر التبديل يبقى متاحاً.
- **«موقعي الحالي»** يطلب إذن الموقع عند الضغط فقط، ولا يُرسل الموقع إلى الخادم.

## مشاكل شائعة

| العرض | السبب والحل |
|---|---|
| «تعذر الاتصال» أو انتهاء المهلة | الخادم يعمل بدون `--host 0.0.0.0`، أو الجدار الناري يمنع، أو الهاتف على شبكة غير شبكة اللابتوب. جرّب `http://<IP>:8000/health` من متصفح الهاتف. |
| «http:// مسموح فقط لعنوان على الشبكة المحلية» | العنوان المدخل ليس محلياً. تحقق من الـIP من `ipconfig`. |
| «مفتاح API غير صحيح» | القيمة لا تطابق `API_KEY` في `backend/.env`. ربما تغيّر الملف بعد تشغيل الخادم، فأعد تشغيله. |
| الخريطة رمادية أو 2D | لا إنترنت على الهاتف، أو تحميل البلاطات محجوب. المخطط 2D هو البديل المقصود. |
| الـIP تغيّر في يوم العرض | عنوان DHCP يتغيّر. أعد `ipconfig` وعدّل العنوان في الإعدادات. |
