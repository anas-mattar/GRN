# النشر على Docker Desktop مع Cloudflare Tunnel

النظام يعمل على جهازك داخل Docker، ويصل إليه العمال من أي مكان عبر عنوان `https://` من Cloudflare، دون فتح أي منفذ في الراوتر أو جدار الحماية.

```
الهاتف ──https──► Cloudflare ──نفق──► cloudflared ──► gateway ──► ocr (قراءة الصور محلياً)
                                         (Docker على جهازك)   └────► inventory-mock (لاحقاً: API نظامكم)
```

- **الـ Gateway وحده يُوصل إليه:** من هذا الجهاز على `http://localhost:5090`، ومن الإنترنت عبر النفق.
- **خدمة OCR والخادم الوهمي:** داخل شبكة Docker فقط.
- **مفاتيح الوصول إلزامية:** لا يبدأ النظام دونها.

## المتطلبات

- **Docker Desktop على Windows:** يحتاج نحو 6 GB مساحة، أغلبها صورة خدمة OCR (2.5 GB). خصّص له ذاكرة 4 GB على الأقل من Settings > Resources.
- **للعنوان الدائم:** حساب Cloudflare ونطاق (domain) مضاف إليه. للتجربة السريعة دون نطاق انظر "تجربة دون نطاق" أدناه.
- **جهاز يعمل باستمرار:** إذا نام الجهاز أو أُطفئ يتوقف الوصول. فعّل في Docker Desktop خيار **Start Docker Desktop when you sign in**، والحاويات تعود للعمل تلقائياً.

## أمر واحد

في PowerShell داخل مجلد المشروع:

```
powershell -ExecutionPolicy Bypass -File .\deploy.ps1
```

أو في Git Bash: `./deploy.sh`

السكربت ينفّذ الخطوات التالية كلها:
1. يتحقق من أن Docker يعمل.
2. ينشئ `.env` بمفاتيح جديدة.
3. يسألك عن token النفق: الصقه، أو اضغط Enter لعنوان مؤقت.
4. يبني ويشغّل كل الخدمات، وينتظر حتى يجهز الخادم.
5. يطبع العنوان ومفتاح الهواتف.

إعادة تشغيله آمنة: لا يغيّر المفاتيح ولا الـ token المحفوظين، ويحدّث الحاويات فقط.

| الخيار | PowerShell | Bash |
|---|---|---|
| إعطاء الـ token مباشرة | `-Token <token>` | `--token <token>` |
| عنوان مؤقت دون حساب Cloudflare | `-Quick` | `--quick` |
| دون نفق (هذا الجهاز فقط) | `-Local` | `--local` |
| دون إعادة بناء (أسرع) | `-NoBuild` | `--no-build` |

إعداد المسار في Cloudflare (الخطوة 2 أدناه) ما زال يدوياً لمرة واحدة. الخطوات التالية تشرح ما يفعله السكربت لمن يريد تنفيذها بنفسه.

## الخطوات

### 1. مفاتيح الوصول

في PowerShell داخل مجلد المشروع:

```
powershell -ExecutionPolicy Bypass -File deploy\init-env.ps1
```

ينشئ ملف `.env` بمفتاحين عشوائيين:

| المفتاح | لمن | يسمح بـ |
|---|---|---|
| `DEVICE_KEY` | يُكتب في هواتف العمال | المزامنة، رفع الصور، تأكيد الكراتين |
| `SUPERVISOR_KEY` | للمشرفين فقط | كل ما سبق، إضافة إلى عرض الصور والموافقة على المراجعات ورفضها |

ملف `.env` لا يُرفع إلى GitHub (مستثنى في `.gitignore`).

### 2. النفق في Cloudflare

1. في لوحة Cloudflare: **Networking > Tunnels > Create Tunnel**، وسمّه مثلاً `grn`.
2. انسخ الـ token من أمر التثبيت الذي يظهر، وهو النص الطويل بعد `--token`. ضعه في `.env`:
   ```
   CLOUDFLARE_TUNNEL_TOKEN=eyJ...
   ```
3. في صفحة النفق: **Routes > Add route > Published application**:
   - **Hostname:** مثلاً `grn` مع نطاقك، فيصبح العنوان `grn.example.com`.
   - **Service:** `http://gateway:8080`

   استخدم `gateway` وليس `localhost`، لأن cloudflared يعمل داخل شبكة Docker.

### 3. التشغيل

```
docker compose --profile tunnel up -d --build
```

- **أول بناء:** يأخذ 10 إلى 20 دقيقة، وينزّل نحو 3 GB.
- **التشغيلات التالية:** ثوانٍ.

للتحقق:

```
docker compose ps
docker compose logs gateway
```

يجب أن تظهر `ocr` بحالة `healthy` والخدمات الأخرى `Up`. سجل الـ Gateway يذكر `PaddleOcr ... photos stay on this network`.

### 4. الهواتف

في التطبيق: **Settings**
- **Server address:** `https://grn.example.com`
- **Access key:** قيمة `DEVICE_KEY` من `.env`

ثم **Test connection**.

## تجربة دون نطاق

```
docker compose --profile quick-tunnel up -d --build
docker compose --profile quick-tunnel logs cloudflared-quick
```

ابحث في السجل عن عنوان مثل `https://xxxx.trycloudflare.com` واستخدمه في الهاتف.

- **العنوان مؤقت:** يتغير مع كل إعادة تشغيل.
- **للتجربة فقط:** Cloudflare لا تضمن استمراره.

## التشغيل اليومي

| المهمة | الأمر |
|---|---|
| الحالة | `docker compose ps` |
| السجلات | `docker compose logs -f gateway` |
| الإيقاف | `docker compose --profile tunnel down` (البيانات تبقى) |
| التحديث بعد تعديل الكود | `git pull` ثم `docker compose --profile tunnel up -d --build` |
| تغيير مفتاح (مثلاً عند فقدان هاتف) | `deploy\new-key.ps1` ← ضع الناتج في `.env` ← `docker compose up -d gateway` ← أدخل المفتاح الجديد في الهواتف |

### النسخ الاحتياطي

قاعدة البيانات وكل صور الكراتين محفوظة في volume اسمه `grn_gateway-data`. أوقف الـ Gateway لحظة النسخ، ثم أعد تشغيله:

```
docker compose stop gateway
docker run --rm -v grn_gateway-data:/data -v "${PWD}:/backup" alpine tar czf /backup/grn-backup.tgz -C /data .
docker compose start gateway
```

انقل `grn-backup.tgz` إلى مكان آخر غير هذا الجهاز.

## الربط بنظام المخزون الحقيقي

الخادم الوهمي يحفظ بياناته في الذاكرة فقط، وتعود للأصل مع كل إعادة تشغيل. عندما يجهز API نظامكم، أضف عنوانه في `.env`:

```
INVENTORY_URL=http://host.docker.internal:5000
```

`host.docker.internal` يعني "هذا الجهاز" من داخل Docker. إذا كان النظام على خادم آخر فضع عنوانه. بعدها: `docker compose up -d gateway`.

## الأمان في هذا الإعداد

- **التشفير:** الاتصال من الهاتف إلى Cloudflare مشفّر بـ HTTPS، ثم يصل عبر النفق المشفّر إلى جهازك. لا منفذ مفتوح على الإنترنت.
- **مفاتيح الوصول:** كل طلب يحتاج مفتاحاً، ومفتاح الهاتف لا يكفي للمراجعة. المفاتيح عشوائية بطول 256 bit، ويُرفض أي مفتاح أقصر من 24 حرفاً.
- **حد الطلبات:** يُحسب لكل هاتف حسب عنوانه الحقيقي الذي ترسله Cloudflare (`CF-Connecting-IP`). هذا آمن لأن منفذ الـ Gateway مربوط بهذا الجهاز فقط، فلا يستطيع أحد تجاوز النفق وتزوير العنوان.
- **عزل الخدمات:** كل خدمة تعمل بمستخدم عادي وليس root.
- **وصف الـ API** (`/openapi`) مخفي في هذا الإعداد.
- **الصور لا تغادر جهازك:** ما لم تضع `ANTHROPIC_API_KEY` في `.env`.

**ما زال ناقصاً:**
- **حسابات للأشخاص:** المفتاح مشترك بين الهواتف، واسم العامل والمشرف ما زال نصاً يكتبه صاحبه.
- **طبقة حماية إضافية:** يمكن إضافة Cloudflare Access أمام النفق للمشرفين، أو قواعد WAF في Cloudflare.

## ما تم اختباره

- **هنا:** بنيت الصور الثلاث وشغّلتها معاً، وتحققت من:
  - رفض الطلب دون مفتاح، ومنع مفتاح الهاتف من المراجعة.
  - قراءة صورة مدارة بخدمة OCR داخل الحاوية.
  - ترحيل الكرتونة إلى المخزون.
  - المنطقة الزمنية.
  - بقاء البيانات بعد إعادة التشغيل.
  - مزامنة التطبيق مع الحاويات بالمفتاح.
- **على GitHub:** الـ workflow `Docker` يعيد هذه الفحوص مع كل تعديل، ويفتح نفقاً سريعاً حقيقياً ويختبر الوصول من الإنترنت.
- **لم يُختبر:** التشغيل على Docker Desktop في Windows نفسه، والنفق الدائم بنطاقك. إذا ظهر خطأ أرسل لي ناتج `docker compose logs`.
