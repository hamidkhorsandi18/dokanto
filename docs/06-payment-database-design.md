# طراحی دیتابیس پرداخت ترکیبی و دفتر اعتبار دکانتو
وضعیت: طرح فنی مبتنی بر بررسی schema زنده؛ فقط مستندات، بدون اجرای SQL و بدون تغییر دیتابیس.

## مبنای بررسی
پروژه Arianet: 221837893110، منطقه iran-1، schema public.
جدول‌های فعلی مرتبط: stores، orders، order_payment_receipts، order_status_history.
در stores گزینه‌های accepts_credit و accepts_cheque و accepts_cash وجود دارد.
در orders ستون‌های total_amount، discount_amount، final_amount، payment_status و payment_method وجود دارد.
در order_payment_receipts رسید با مبلغ، مسیر خصوصی ذخیره‌سازی، وضعیت pending/approved/rejected و مشخصات بازبینی نگهداری می‌شود.
در ساختار فعلی جدول مستقل payment components، چک صیادی یا دفتر گردش اعتبار مشاهده نشد.
این طرح نباید migrationهای قبلی را ویرایش کند.

## تصمیم معماری
هر سفارش یک یا چند «جزء پرداخت» دارد. هر جزء در جدول order_payment_parts مستقل است و می‌تواند یکی از روش‌های transfer، cheque یا store_credit باشد.
رسیدهای کارت‌به‌کارت همچنان در order_payment_receipts باقی می‌مانند تا سازگاری داده‌های فعلی حفظ شود؛ در migration افزایشی، ستون payment_part_id به‌صورت nullable به آن اضافه و برای رسیدهای جدید پر می‌شود. رسیدهای قدیمی بدون این اتصال معتبر می‌مانند.
اطلاعات اختصاصی چک در جدول order_cheques است که به جزء پرداخت مربوط است.
اعتبار مشتری با حساب و دفتر رویدادهای غیرقابل حذف مدیریت می‌شود؛ مانده از جمع رویدادها به دست می‌آید و دستی ویرایش نمی‌شود.

## جدول پیشنهادی order_payment_parts
- id uuid primary key
- order_id uuid not null references orders(id)
- store_id uuid not null references stores(id)
- method text not null؛ فقط transfer، cheque، store_credit
- amount numeric(14,2) not null و بزرگ‌تر از صفر
- status text not null؛ pending، submitted، approved، rejected، due، settled، cancelled
- idempotency_key uuid not null؛ برای جلوگیری از ثبت تکراری هر جزء
- approved_by uuid null references auth.users(id)
- approved_at timestamptz null
- review_note text null
- created_at و updated_at timestamptz
- unique(order_id, idempotency_key)
- قید سازگاری: approved_at و approved_by فقط پس از تصمیم نهایی تنظیم شوند.
- store_id باید با فروشگاه سفارش یکسان باشد؛ این تطبیق در تابع سمت سرور کنترل شود.

## جدول پیشنهادی order_cheques
- id uuid primary key
- payment_part_id uuid not null unique references order_payment_parts(id)
- sayad_id text not null؛ شناسه صیادی
- due_date date not null
- issuer_name text null
- issuer_national_id text null؛ فقط در صورت ضرورت عملیاتی و با حفاظت داده
- status text not null؛ submitted، accepted، due، cleared، bounced، rejected، cancelled
- accepted_by uuid null، accepted_at timestamptz null
- cleared_at timestamptz null، bounced_at timestamptz null
- review_note text null
- created_at و updated_at timestamptz
شناسه صیادی و اطلاعات هویتی نباید در گزارش عمومی یا خروجی مشتریان دیگر نمایش داده شوند. شماره کامل چک یا تصویر آن فقط در صورت نیاز واقعی و در storage خصوصی نگهداری شود.

## جدول پیشنهادی store_credit_accounts
- id uuid primary key
- store_id uuid not null references stores(id)
- customer_id uuid null references auth.users(id)
- customer_phone text not null
- customer_name text not null
- credit_limit numeric(14,2) not null default 0
- is_active boolean not null default false
- approved_by uuid null references auth.users(id)
- created_at و updated_at timestamptz
- unique(store_id, customer_phone)
برای مشتری بدون حساب کاربری، customer_id تهی می‌ماند و کلید عملیاتی حساب ترکیب فروشگاه و شماره موبایل نرمال‌شده است. شماره موبایل باید در سرور نرمال و یکتا شود.

## جدول پیشنهادی store_credit_ledger
دفتر مالی append-only است؛ رویداد قبلی حذف یا ویرایش نمی‌شود. اصلاح با رویداد معکوس ثبت می‌شود.
- id uuid primary key
- account_id uuid not null references store_credit_accounts(id)
- store_id uuid not null references stores(id)
- order_id uuid null references orders(id)
- payment_part_id uuid null references order_payment_parts(id)
- entry_type text not null؛ charge، repayment، credit_adjustment، debit_adjustment، reversal
- amount numeric(14,2) not null و بزرگ‌تر از صفر
- direction text not null؛ debit یا credit
- due_date date null
- idempotency_key uuid not null
- reference_entry_id uuid null references store_credit_ledger(id)
- created_by uuid null references auth.users(id)
- note text null
- created_at timestamptz
- unique(account_id, idempotency_key)
معنای debit/credit در پیاده‌سازی باید یک‌بار تعریف و در تمام گزارش‌ها ثابت بماند؛ مانده بدهی = مجموع بدهکار منهای مجموع بستانکار. استفاده از مقدار منفی ممنوع باشد.

## تنظیمات تکمیلی فروشگاه
در مرحله جداگانه و افزایشی می‌توان به stores افزود:
- transfer_enabled boolean default true یا false پس از تصمیم نهایی محصول
- transfer_auto_approve boolean default false
- credit_limit_default numeric(14,2) default 0
- credit_due_days_default integer null
- allow_customer_overpayment boolean default false
فعلاً ستون‌های موجود accepts_cash، accepts_credit و accepts_cheque حفظ شوند. نام accepts_cash باید از نظر محصول روشن شود: اگر منظور کارت‌به‌کارت است در مستندات و UI با عنوان کارت‌به‌کارت نمایش داده شود؛ مقدار و داده موجود بدون بررسی تغییر نکند.

## قواعد اجباری ثبت سفارش و پرداخت
۱. مبلغ سفارش فقط از قیمت و تخفیف معتبر سمت سرور محاسبه می‌شود.
۲. مجموع amount تمام اجزای پرداخت باید دقیقاً برابر orders.final_amount باشد؛ کمتر یا بیشتر رد می‌شود.
۳. کنترل جمع و درج اجزا در یک تراکنش اتمیک سمت سرور انجام شود.
۴. برای هر جزء، idempotency_key الزامی است؛ ارسال دوباره همان درخواست نباید جزء یا سند دفتر را دوباره بسازد.
۵. پرداخت transfer تا ثبت رسید submitted است؛ تأیید فروشنده آن جزء را approved می‌کند.
۶. اگر transfer_auto_approve فعال شود، فقط پس از بررسی امن و تعریف‌شده رسید/واریز؛ صرف آپلود تصویر به معنی تأیید خودکار نیست.
۷. چک تا تأیید فروشنده submitted/accepted است؛ تا ثبت وصول واقعی، settled یا cleared نیست.
۸. store_credit تنها وقتی قابل قبول است که حساب فعال باشد، فروشگاه اعتبار را فعال کرده باشد، فروشنده درخواست را تأیید کند و بدهی جدید از سقف مجاز عبور نکند.
۹. تأیید جزء اعتباری باید در همان تراکنش رویداد charge را در دفتر ثبت کند.
۱۰. دریافت وجه از مشتری با رویداد repayment ثبت می‌شود؛ تسویه جزئی مجاز است.
۱۱. پرداخت اضافه فقط اگر سیاست فروشگاه اجازه دهد به‌صورت بستانکاری ثبت می‌شود؛ در غیر این صورت رد می‌شود.
۱۲. وضعیت کلی پرداخت سفارش از اجزای آن محاسبه می‌شود؛ پنل نباید آن را مستقل و دستی به paid تغییر دهد.
۱۳. وضعیت سفارش و روش تحویل از وضعیت پرداخت جدا باقی می‌مانند؛ store_pickup به‌تنهایی به معنی پرداخت نیست.
۱۴. لغو سفارش پس از ایجاد بدهی باید رویداد reversal متناظر بسازد؛ رویدادهای مالی پاک نمی‌شوند.
۱۵. هر تغییر مالی actor، زمان، دلیل و مرجع قابل پیگیری داشته باشد.

## کنترل‌های امنیتی
- همه عملیات نوشتن از توابع سمت سرور با بررسی auth.uid و مالکیت فروشگاه انجام شود.
- مشتری ناشناس نباید بتواند با دانستن order_id یا store_id حساب اعتباری را تغییر دهد.
- فروشنده فقط داده‌های فروشگاه خودش را ببیند و مدیریت کند.
- RLS روی تمام جدول‌های جدید فعال شود؛ دسترسی نوشتن مستقیم از anon ممنوع باشد.
- مسیر فایل رسید private بماند؛ لینک موقت فقط پس از بررسی مالکیت سفارش صادر شود.
- هیچ secret یا service-role key در HTML یا مرورگر قرار نگیرد.
- روی مبلغ‌ها، شناسه‌ها، تاریخ‌ها و وضعیت‌ها اعتبارسنجی سمت سرور انجام شود.
- توابع مالی با search_path محدود و نام‌گذاری کامل جدول‌ها نوشته شوند.

## ترتیب migrationهای افزایشی پیشنهادی
A. ایجاد order_payment_parts و indexها و RLS.
B. افزودن payment_part_id nullable به order_payment_receipts.
C. ایجاد order_cheques و RLS.
D. ایجاد store_credit_accounts و store_credit_ledger و RLS.
E. ایجاد توابع اتمیک create_order_payment_plan، review_payment_part، approve_credit_part، record_credit_repayment، refresh_order_payment_status.
F. افزودن تنظیمات فروشگاه فقط پس از تصمیم‌گیری درباره defaults و سازگاری با UI فعلی.
هر migration فقط یک فایل جدید با timestamp جدید باشد. هیچ migration اعمال‌شده‌ای ویرایش نشود. قبل از اجرا، فهرست migrationهای applied و schema دوباره تطبیق داده شود.

## آزمون‌های پذیرش
- مبلغ اجزای کمتر از مبلغ سفارش: رد.
- مبلغ اجزای بیشتر از مبلغ سفارش: رد.
- مبلغ دقیق: پذیرش.
- انتقال + چک + اعتبار در یک سفارش: سه جزء مستقل و مجموع دقیق.
- ارسال تکراری idempotency key: فقط یک جزء و یک سند دفتر.
- اعتبار غیرفعال یا بدون تأیید فروشنده: رد.
- عبور از سقف اعتبار: رد.
- چک ثبت‌شده ولی وصول‌نشده: سفارش paid نشود.
- رسید ردشده: جزء پرداخت ردشده و پرداخت کلی تسویه‌نشده.
- تسویه جزئی اعتبار: مانده درست محاسبه شود.
- لغو و برگشت: رویداد reversal بدون حذف تاریخچه.
- دسترسی فروشنده A به فروشگاه B: رد.
- مشتری دیگر به رسید یا دفتر حساب: دسترسی نداشته باشد.
- تحویل حضوری بدون تسویه: سفارش پرداخت‌شده نشود.

## موارد نیازمند تصمیم پیش از نوشتن migration اجرایی
۱. آیا «کارت‌به‌کارت» همان گزینه فعلی accepts_cash است یا باید گزینه مستقل باشد؟ توصیه: معنای فعلی داده‌ها را حفظ کنیم و نام نمایشی را کارت‌به‌کارت کنیم؛ بعد از بررسی مصرف فعلی تصمیم قطعی بگیریم.
۲. اعتبار به مشتری فقط با شماره موبایل و تأیید فروشنده تخصیص یابد یا ورود مشتری هم لازم باشد؟ اصل محصول خرید بدون ثبت‌نام است؛ بنابراین طراحی فعلی از شماره موبایل + تأیید فروشنده پشتیبانی می‌کند.
۳. آیا پرداخت اضافه مجاز است؟ پیش‌فرض پیشنهادی خاموش.
۴. آیا چک صیادی صرفاً ثبت و پیگیری دستی است یا اتصال رسمی به سرویس بانکی مدنظر است؟ در فاز فعلی فقط ثبت و پیگیری دستی؛ هیچ ادعای اعتبارسنجی بانکی نداریم.
۵. واحد پول دیتابیس باید مشخص بماند؛ مقادیر موجود با نوع numeric ذخیره شده‌اند. UI تومان را نمایش می‌دهد، اما قبل از توابع مالی باید واحد پایه ذخیره‌سازی با نمونه سفارش‌های واقعی/آزمایشی تطبیق داده شود تا تبدیل ۱۰ برابری رخ ندهد.
