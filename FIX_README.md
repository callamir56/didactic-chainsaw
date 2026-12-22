# فیکس مشکل «Database lookup failed» هنگام ساخت اکانت — Persian Vice

نوتیفیکیشنی که توی اسکرین‌شات پایین سمت چپ دیده می‌شد:

> **Database lookup failed. Please try again.**

از `P_identity_custom/server/main.lua` میومد و موقع زدن دکمه‌ی **Confirm identity**
برای اکانت جدید (که هنوز ردیفش توی جدول `users` وجود نداره) همیشه رخ می‌داد.

## علت‌ها (دو باگ اصلی)

### ۱) «پیدا نشد» با «خطای دیتابیس» قاطی شده بود — دلیل مستقیم پیام اسکرین‌شات
توی `fetchUserRows` اگر هیچ کاربری پیدا نمی‌شد (حالت عادیِ بازیکن جدید)،
کالبک با `success = false` برمی‌گشت. هندلر ثبت اکانت این `false` رو
«Database lookup failed» تفسیر می‌کرد و اصلاً به مسیر `INSERT` نمی‌رسید؛
یعنی **هیچ اکانت جدیدی نمی‌تونست ساخته بشه**. فقط کاربری که ردیفش از قبل
توی دیتابیس بود از این مرحله رد می‌شد.

فیکس: پیدا نشدن = موفقیت با لیست خالی (`success = true`)، مگر اینکه
مچ پسوندی مبهم باشه (ambiguity) که اون برای امنیت عین قبل `false` می‌مونه.

### ۲) سینتکس پارامتر `@name` روی oxmysql کار نمی‌کنه
همه‌ی کوئری‌ها با `@identifier` و … نوشته شده بودن. این سینتکس مال
`mysql-async` ـه؛ `oxmysql` فقط `:name` (named) یا `?` (positional) رو می‌فهمه
و `@name` رو بی‌صدا حذف می‌کرد (پارامترها خالی می‌شدن، MySQL مقدار رو
متغیر جلسه‌ای NULL می‌دید)؛ یعنی lookup همیشه خالی برمی‌گشت و INSERT/UPDATEها
هم NULL می‌نوشتن یا رد می‌شدن.

فیکس: همه‌ی کوئری‌ها در **هر دو** ریسورس (`P_identity_custom` و `P_creator`)
به `?` positional با آرایه‌ی پارامتر تبدیل شدن. این فرم روی oxmysql،
mysql-async و ghmattimysql هر سه کار می‌کنه.

### ۳) لایه‌ی دیتابیس مقاوم‌سازی شد
- آرگومان دوم callbackهای oxmysql یعنی `(result, error)` حالا چک می‌شه؛
  قبلاً خطای SQL به‌عنوان «موفقیت با نتیجه‌ی خالی» رد می‌شد.
- در `fxmanifest.lua` هر دو ریسورس گزینه‌ی زیر اضافه شد تا oxmysql خطا رو
  به callback برگردونه به‌جای اینکه فقط لاگ کنه و callback رو هرگز صدا نزنه:
  ```lua
  mysql_option 'return_callback_errors'
  ```
- برای callbackهایی که هرگز برگردونده نمی‌شن (رفتار پیش‌فرض oxmysql هنگام
  خطای SQL)، تایم‌اوت ۸ ثانیه گذاشته شده تا به‌جای هنگ بی‌نهایت، خطای واقعی
  لاگ بشه و قفل ثبت اکانت بازیکن گیر نکنه.
- فراخوانی fallback از طریق `exports.oxmysql` مثل خود `MySQL.lua`ی oxmysql
  انجام می‌شه با `isPromise=true` تا خطا به callback برسه.

## نصب / آپدیت

1. دو پوشه‌ی `P_identity_custom` و `P_creator` رو جایگزین نسخه‌های قبلی توی
   سرور کن (فایل زیپ پیوست دقیقاً همین دو پوشه‌ست).
2. ترتیب استارت توی `server.cfg` — oxmysql باید قبل از این دو ریسورس باشه:
   ```
   ensure oxmysql
   ensure P_creator
   ensure P_identity_custom
   ```
3. اگر ستون‌های identity توی جدول `users` رو نداری، `install.sql` داخل
   `P_identity_custom` رو روی دیتابیست اجرا کن.
   (نکته: `ADD COLUMN IF NOT EXISTS` سینتکس MariaDB ـه؛ روی MySQL 8 اگه خطا
   داد، ستون‌ها رو دستی چک کن.)
4. سرور رو ری‌استارت کن و با یه اکانت/لایسنس جدید تست کن: فرم رو پر کن →
   Confirm identity → باید وارد کرکتر کریتور بشی، بدون نوتیفیکیشن خطا.

## اگه باز هم خطا دیدی

حالا خطای واقعی توی کنسول سرور لاگ می‌شه، دنبال این خطوط بگرد:

```
[P_identity_custom] Database query failed: ...
[P_identity_custom] Database query timed out after 8000ms ...
[P_identity_custom] No supported MySQL adapter was found ...
```

و قبل از پینگ دادن، خطای خود oxmysql (`P_identity_custom was unable to execute a query!`)
رو هم از کنسول بردار و بفرست؛ معمولاً ستون گم‌شده یا وصل نبودن دیتابیس رو نشون می‌ده.
