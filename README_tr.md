[English](README.md) | **Türkçe** | [简体中文](README_zh.md) | [Русский](README_RU.md)

<br>

<p align="center">
  <img src="./docs/images/Anx-logo.jpg" alt="Anx-logo" width="100" />
</p>
<h1 align="center">Anx Reader</h1>

Android, Windows ve web için [Anx Reader](https://github.com/Anxcye/anx-reader) tabanlı bir sürüm.

[Android ve Windows için indir](https://github.com/fcki1984/anx-reader/releases) · [Anx Cloud kurulumu](deploy/cloud/README.md)

1. **Çevrimdışı okuma.** 2.1.x sürümünü seçin. Çoğu Android cihazında `arm64-v8a` çalışır. Emin değilseniz `universal` paketini seçin. Windows için kurulum dosyası ve taşınabilir ZIP bulunur. Yerel kitaplık için hesap gerekmez.
2. **Cihazlar arasında okuma.** HTTPS kullanan tek kullanıcılı bir Anx Cloud sunucusu kurun. Siteyi tarayıcıda açın veya uygulamanın eşitleme ayarlarında site adresini, parolayı ve cihaz adını girin. Kitaplığı kontrol edin, seçin ve uygulamayı yeniden başlatın. Web arayüzü basitleştirilmiş Çince kullanır.
3. **2.0.17 sürümünden geçiş.** Önce yedek alın. Yerel kitaplar cihazınızda kalır. Seçtiğiniz kitapları kopyalayabilir veya eski arşivin bir kopyasını bir defaya mahsus boş sunucuya aktarabilirsiniz. WebDAV eşitlemesi sona erdi.

![](./docs/images/cloud-handoff.png)

| Özellik | Detaylar | Durum |
| --- | --- | --- |
| Format Desteği | EPUB / PDF / CBZ / MOBI / AZW3 / FB2 / TXT | ✅ |
| Bulut kitaplığı | Kitapları, notları, yorumları ve okuma ilerlemesini cihazlar arasında eşitleyin | ✅ |
| Yapay zekâ sohbeti | Seçili metin hakkında soru sorun, kaynakları inceleyin ve başka bir cihazda konuşmaya devam edin | ✅ |
| Özelleştirilebilir Okuma Deneyimi | Harf, satır, paragraf ve kenar boşluklarını ayarlayın<br>Yazı tipi boyutu, stili ve kalınlığını seçin<br>Temaları, arka planları, hizalamayı ve stilleri özelleştirin | ✅ |
| Not Alanı | Çeşitli renk/stil hazır ayarları<br>Zamana veya bölüme göre sıralama, renge göre filtreleme<br>TXT/Markdown/CSV olarak dışa aktarma<br>Paylaşılabilir, özenle tasarlanmış kartlar oluşturma | ✅ |
| Okuma Analizleri | Okuma süresini takip edin<br>Günlük/haftalık/aylık/yıllık istatistikleri görüntüleyin<br>Okuma alışkanlıklarını gösteren ısı haritası | ✅ |
| Gelişmiş Özellikler | Çok sesli, hız, ton ve uyku zamanlayıcılı TTS<br>Yan yana görünümle tam kitap çevirisi<br>Kitapları bulutta saklayıp gerektiğinde indirin<br>Basitleştirilmiş/Geleneksel Çince arasında tek dokunuşla geçiş | ✅ |

## Bir Sorunla Karşılaştım, Ne Yapmalıyım?

Sorunu bildirmeden önce sürümü, platformu ve adımları kaydedin. Günlükleri paylaşırken kişisel bilgileri çıkarın.

### Ekran Görüntüleri
| ![](./docs/images/wide1.png) | ![](./docs/images/wide2.png) |
| :------------------------------: | :----------------------------: |
|   ![](./docs/images/wide3.png)   |  ![](./docs/images/wide4.png)  |
|   ![](./docs/images/wide5.png)   |  ![](./docs/images/wide6.png)  |
|   ![](./docs/images/wide7.png)   |  ![](./docs/images/wide8.png)  |

| ![](./docs/images/mobile1.png) | ![](./docs/images/mobile2.png) | ![](./docs/images/mobile3.png) |
| :----------------------------: | :----------------------------: | :----------------------------: |
| ![](./docs/images/mobile4.png) | ![](./docs/images/mobile5.png) | ![](./docs/images/mobile6.png) |
| ![](./docs/images/mobile7.png) | ![](./docs/images/mobile8.png) | ![](./docs/images/mobile9.png) |

## Özgün projeye bağışlar
Anx Reader'ı seviyorsanız projeyi desteklemek için bağış yapmayı düşünebilirsiniz. Bağışlarınız, projeyi sürdürmemize ve geliştirmemize yardımcı olur.

❤️ [Bağış Yap](https://anxcye.com/home/7)

## Derleme
Anx Reader'ı kaynak kodundan derlemek ister misiniz? Lütfen şu adımları izleyin:
- [Flutter](https://flutter.dev) kurun.
- Projeyi klonlayın ve dizine girin.
- `flutter pub get` komutunu çalıştırın.
- Çok dilli dosyaları oluşturmak için `flutter gen-l10n` çalıştırın.
- Riverpod kodunu oluşturmak için `dart run build_runner build --delete-conflicting-outputs` çalıştırın.
- Uygulamayı başlatmak için `flutter run` komutunu çalıştırın.

Flutter sürüm uyumsuzluklarıyla karşılaşabilirsiniz. Detaylar için [Flutter dokümantasyonuna](https://flutter.dev/docs/get-started/install) bakın.

## Özgün projenin imzalama ilkesi ve sponsorları
- Katkıda bulunanlar ve gözden geçirenler: [Members ekibi](https://github.com/anxcye/anx-reader/graphs/contributors)
- Onaylayıcılar: [Owners](https://github.com/anxcye)
- [Gizlilik Politikası](https://anx.anxcye.com/privacy.html)
- [Hizmet Şartları](https://anx.anxcye.com/terms.html)

### Sponsorlar
| ![signpath](https://signpath.org/assets/favicon-50x50.png) | Windows'ta ücretsiz kod imzalama [SignPath.io](https://about.signpath.io/) tarafından sağlanır, sertifika [SignPath Foundation](https://signpath.org/) tarafından temin edilir |
|------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------|

## Lisans
Bu proje [MIT Lisansı](./LICENSE) ile lisanslanmıştır.

Sürüm 1.1.4'ten itibaren, Anx Reader projesinin açık kaynak lisansı MIT Lisansından GNU Genel Kamu Lisansı sürüm 3 (GPLv3) olarak değiştirilmiştir.

Sürüm 1.2.6'dan sonra seçim ve vurgulama özelliği yeniden yazılmış ve açık kaynak lisansı GPL-3.0 Lisansından MIT Lisansına dönmüştür. Tüm katkıda bulunanlar bu değişikliği kabul etmiştir (#116).

## Teşekkürler
[foliate-js](https://github.com/johnfactotum/foliate-js), MIT lisanslıdır ve e-kitap görüntüleyici olarak kullanılmaktadır. Böylesine harika bir proje sunduğu için yazara teşekkür ederiz.

[foliate](https://github.com/johnfactotum/foliate), GPL-3.0 lisanslıdır; seçim ve vurgulama özelliği bu projeden ilham almıştır. Ancak 1.2.6 sürümünden beri bu özellik yeniden yazılmıştır.

Ve birçok [diğer açık kaynak proje](./pubspec.yaml); katkıda bulunan tüm yazarlara teşekkürler.
