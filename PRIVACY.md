# Gizlilik Politikası / Privacy Policy — MARKET MMS

**Son Güncelleme / Last Updated:** 28 Kasım 2026 / November 28, 2026  
**Uygulama / Application:** MARKET MANAGEMENT SYSTEM (MARKET MMS)  
**Depo / Repository:** https://github.com/halilkrkn/market-pos

---

## Türkçe

### 1. Yerel Öncelikli (Offline-First) Veri Mimarisi
MARKET MMS, küçük ve orta ölçekli marketlerin satış, stok, ürün kataloğu ve kasa operasyonlarını yönetmek için tasarlanmış **offline-first** bir sistemdir. Tüm ticari veriler (ürünler, satışlar, stok hareketleri ve ayarlar) yalnızca kullanıcının kendi yerel Windows Master Hub ve yetkili mağaza içi istemci cihazlarındaki **SQLite** veritabanlarında saklanır.

### 2. Google Drive Yedekleme ve İzin Kapsamı (`drive.file`)
Google Drive bağlantısı tamamen **isteğe bağlıdır** ve yalnızca işletme sahibinin açık onayıyla etkinleştirilir.
- MARKET MMS yalnızca `https://www.googleapis.com/auth/drive.file` kapsamını talep eder.
- Bu kapsam sayesinde uygulama **yalnızca kendi oluşturduğu yedekleme klasörü ve şifreli `.mmsbak` yedek dosyalarına** erişebilir; Google Drive hesabınızdaki diğer dosya veya klasörlere erişmez, okumaz, değiştirmez veya silmez.
- Yedek dosyaları Google Drive'a yüklenmeden önce cihaz/Hub üzerinde güçlü simetrik şifreleme (**AES-256-CBC + HMAC-SHA256**, PBKDF2-HMAC-SHA256 anahtar türetme) ile şifrelenir.
- OAuth erişim ve yenileme belirteçleri Hub üzerinde işletim sistemi korumalı **DPAPI** kasasında şifreli olarak saklanır.

### 3. Üçüncü Taraf Paylaşımı ve Uzak Sunucu Yokluğu
- MARKET MMS hiçbir satış, stok, fiyat, müşteri, hesap veya OAuth verisini geliştirici sunucularına, reklam ağlarına, analiz sağlayıcılarına veya üçüncü taraflara **göndermez, satmaz ve paylaşmaz**.
- Uygulama içi telemetri veya davranışsal izleme bulunmamaktadır.

### 4. Bağlantıyı Kesme ve İzinleri İptal Etme
Kullanıcı istediği zaman:
- Uygulama içinden (**Ayarlar → Yedekleme → Google Drive Bağlantısını Kes**) bağlantıyı ve yerel OAuth jetonlarını silebilir,
- Veya Google Hesap İzinleri sayfasından (<https://myaccount.google.com/permissions>) MARKET MMS erişimini doğrudan iptal edebilir.

---

## English

### 1. Offline-First Local Storage Architecture
MARKET MMS is an **offline-first** retail store management application. All store operational data (products, sales, stock movements, and configuration) is stored exclusively inside local **SQLite** databases on the merchant's Windows Local Master Hub and paired in-store client devices.

### 2. Optional Google Drive Backup & `drive.file` Scope
Connecting Google Drive is completely **optional** and initiated only by explicit owner consent.
- MARKET MMS requests only the `https://www.googleapis.com/auth/drive.file` OAuth scope.
- Under `drive.file`, the app can access **only the backup folders and encrypted `.mmsbak` backup files created by MARKET MMS itself**. It cannot view, read, modify, or delete any other files in your Google Drive.
- All backup snapshots are encrypted client-side before upload (**AES-256-CBC + HMAC-SHA256** with PBKDF2-HMAC-SHA256 key derivation).
- OAuth tokens are stored encrypted at rest on the Hub using Windows **DPAPI** protection.

### 3. No Third-Party Data Sharing or Developer Servers
- MARKET MMS does **not** transmit, sell, log remotely, or share any merchant data, backup contents, or OAuth tokens with developer-operated servers, advertisers, analytics services, or third parties.

### 4. Revoking Access
You may revoke Google Drive access at any time:
- Within MARKET MMS (**Settings → Backup → Disconnect Google Drive**), which revokes and deletes the locally stored OAuth credentials, or
- Through your Google Account permissions page at <https://myaccount.google.com/permissions>.
