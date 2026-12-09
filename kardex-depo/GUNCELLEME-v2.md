# KARDEX Depo — güncelleme notları

1. Supabase → SQL Editor → New query → yeni `supabase.sql` dosyasının tamamını yapıştır → Run
   (mevcut veriler silinmez; eski içerikler stoğa 0 adetle aktarılır)
2. GitHub → kardex deposu → `kardex-depo` klasörüne gir → Add file → Upload files
   → `app.js`, `style.css`, `kardex-sablon.csv` dosyalarını sürükle → Commit changes
3. 1–2 dk sonra uygulamayı açıp sayfayı yenile (telefonda uygulamayı kapatıp tekrar aç)

Excel ile toplu sayım: `kardex-sablon.csv` → her satıra bir ürün (aynı adres birden çok satırda olabilir),
Ürün + Adet (+ Birim) doldur → Liste → İçe aktar / sayım. Adetler dosyadaki değere ayarlanır,
farklar “sayım” hareketi olarak geçmişe yazılır.

## v3 — QR sistemi
1. Supabase SQL Editor → yeni `supabase.sql` tamamı → Run (sayım doğrulama kaydı eklendi)
2. GitHub `kardex-depo` klasörüne `app.js`, `style.css`, `index.html` yükle → Commit (config.js YÜKLEME)
