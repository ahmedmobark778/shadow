# Azure: الخطوات بالترتيب (من غير أي كارت)

## 1) حساب مايكروسوفت — دقيقة واحدة، يعملها بنفسه
- من متصفحه العادي: https://signup.live.com — نفس الشاشة اللي وقفنا عندها.
- الإيميل: `ahmedmobarek429@gmail.com` (اللي بيستخدمه)، والاسم Ahmed / Mobark.
- **مايعملش حساب جديد بكلمة سر يبعتها لنا** — أول ما يخلص، إحنا نكمّل من المتصفح بحسابه،
  ولو احتجنا كلمة السر نخزّنها في الـ vault.

## 2) تنظيم Azure DevOps
- https://dev.azure.com → Sign in بنفس الحساب.
- Create new organization (أي اسم، مثلاً `ahmedmobark`) → Create project باسم `shadow`
  (Private، وGitHub كـ source مش مطلوب هنا).

## 3) ربط الريبو — مقيّد بـ `shadow` بس
- Project settings → **Service connections** → New service connection → **GitHub** →
  Grant access / OAuth → Authorize.
- في شاشة الاختيار: **Only select repositories** → اختار `ahmedmobark778/shadow` **بس**.
- اسم الاتصال: `gh-shadow`.
- ⚠️ لو الشاشة طلبت أي صلاحية أوسع من الريبو الواحد (org access، أو كل الريبوهات) —
  نقف ونسأل قبل الموافقة.

## 4) البايبلاين
- Pipelines → New pipeline → **GitHub** → اختار `shadow` (عن طريق الاتصال اللي فوق)
  → **Existing Azure Pipelines YAML file** → Branch: `fix/site` → Path: `/azure-pipelines.yml`
  → Continue → **Save** (مش Run لسه).
- Variables → New variable: `GH_TOKEN` = توكن جيت هاب (نفس اللي بنستخدمه)،
  واضغط **Keep this value secret**.

## 5) أول بناء
- Run pipeline → اختار branch `fix/site` → Run.
- متوقع ~10-12 دقيقة (ماكينة 2 cores / 7 جيجا، وفيها Android SDK وNDK جاهزين).
- الناتج: إصدار `build-<رقم>` في الريبو الخاص + استبدال `latest` في المِرور العام
  بنفس رقم البناء اللي جوه الملف، وسطر في `installs.jsonl` لعدّاد النسخة القديمة.

## رقم البناء
`100000 + BuildId` (مثلاً 100042). الألف المية دي بتخلي أي رقم جاي من GitHub
(run_number، دلوقتي في الـ250) مستحيل يتصادم مع أرقام Azure لسنين.
