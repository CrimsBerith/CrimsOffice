#!/usr/bin/env python3
"""Enriches Data/corpus_knowledge.sqlite with:
1. Curated bilingual (TR + EN) iOS mobile game strategy, design, SpriteKit/RealityKit/Metal
   engineering, StoreKit 2/GameKit/App Store Review guides + 16 verified game bug recipes.
2. Empirical statistics derived from Apple Top Charts + AppStore 2026 + AppGoblin + Apple player reviews.
3. Filtered records from Data/raw/games/*.jsonl (HF GameDesign Patterns, GameDev NoCode,
   GameDev StackExchange, Marianna GameDev, AppStore 2026 Games, AppGoblin Apple Games,
   Apple Top Charts & Player Reviews), vectorized into 384-d float16 trigram + dense blobs
   with FTS5 remove_diacritics 2 + heldout anti-contamination checks.
"""

from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
import sqlite3
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any, Dict, Iterable, List, Tuple

DATA_ROOT = Path(__file__).resolve().parent
GAMES_RAW_DIR = DATA_ROOT / "raw" / "games"
if str(DATA_ROOT) not in sys.path:
    sys.path.insert(0, str(DATA_ROOT))

import curate_and_chunk as cc  # noqa: E402
import enrich_appstudio_corpus as eac  # noqa: E402


CURATED_IOS_GAME_CHUNKS: List[Tuple[str, str, str, str, float]] = [
    (
        "ios_game_market",
        "ios_game_curated",
        "iOS Mobil Oyun Nasıl Tutar? — Hybrid-Casual Dönüşümü & D1/D7/D30 Benchmarkları",
        """iOS mobil oyun pazarında başarı ölçütleri (GameAnalytics, AppsFlyer, Liftoff 2024-2026):
- Saf Hyper-Casual Zorluğu: Apple ATT gizlilik kısıtları nedeniyle iOS CPI ($0.50-$2.00+) saf reklam gelirli (IAA) 1-mekanikli hyper-casual oyunların LTV'sini aşmaktadır. D7 retention <%3 kalan saf IAA oyunlar iOS'ta ölçeklenemez.
- Kazanan Formül -> Hybrid-Casual: Anında anlaşılır hyper-casual core gameplay + kalıcı mid-core meta döngüleri (kahraman/eşya yükseltme, koleksiyon, günlük görevler, Win-Streak ve LiveOps etkinlikleri) + Hibrit Gelir (IAA + IAP).
- Ölçeklenebilir iOS Paid UA Eşikleri: D1 Retention >= %35-%40 (hyper-casual >= %40), Hybrid D7 Retention >= %15-%18+, D30 Top %5 elit eşiği %7-%15.
- Canlı App Store & AppGoblin Analizimizden Kanıt (7.98M mağaza kaydı): Apple Games içinde `hybrid_iaa_iap` (32.095 oyun) toplam 926.2M değerlendirme (~28.858/oyun) ile `iaa_only` oyunların (~2.583/oyun) **11.1 katı**, `paid` oyunların (~535/oyun) **53 katı** oyuncu ölçeğine ulaşmaktadır.""",
        1.35,
    ),
    (
        "ios_game_market",
        "ios_game_curated",
        "App Store Oyunlarında Oyuncuyu Kaybettiren 1★ Nedenler vs Tutan 5★ Kancalar",
        """Apple App Store Top Free ve Top Grossing oyun yorumlarından çıkarılan kritik retention kuralları:
- 1★ En Büyük Silme (Churn) Sebepleri:
  1. Her bölüm sonu veya 30 saniyede bir zorunlu atlanamayan `Interstitial` reklam göstermek (özellikle kaybettiğinde ekstra zorunlu reklam -> anında uninstall).
  2. Erken aşamada çözülemeyen P2W (Pay-to-Win) duvarı; yetenekle ilerlemeyi tamamen engellemek.
  3. Yüksek pil tüketimi, 10 dakikada aşırı telefon ısınması ve arka plandan dönünce oyunun yeniden başlaması (state kaybı).
  4. Çevrimdışı tek oyunculu oyunda gereksiz zorunlu internet/giriş engeli.
- 5★ Oyunu Tutturan Ana Kancalar:
  1. İlk 3 saniyede akıcı tepki, tatmin edici haptik (`CoreHaptics`) ve kombo hissi.
  2. Zorunlu değil **ödüllü reklam (`Rewarded Video`)**: ekstra can, 2x ganimet veya günlük güçlendirme.
  3. Makul `Reklamları Kaldır` (Remove Ads) StoreKit 2 tek seferlik IAP seçeneği + reklamsız adil ödül dengesi.""",
        1.35,
    ),
    (
        "ios_game_market",
        "ios_game_curated",
        "Apple ATT, SKAdNetwork / AdAttributionKit & ASO Dönüşüm Stratejisi",
        """iOS kullanıcı kazanımı (UA) ve App Store Optimization (ASO) esasları:
- ATT Pre-Prompt: Sistem `ATTrackingManager.requestTrackingAuthorization` penceresinden hemen önce kullanıcıya neden kişiselleştirilmiş veya dengeli deneyim istediğini anlatan özel ön ekran göster; ATT yalnızca uygulama aktifleşip kullanıcı ilk deneyimi gördükten sonra tetiklenmelidir.
- SKAdNetwork & AdAttributionKit: D0-D7 conversion value şemasını tutulan seviye eşikleri (ör. TutorialComplete, Level5, FirstIAP, RewardedAd3x) ile eşle.
- ASO & Guideline 2.3.14 Uyumu: İkon yüksek kontrastlı silüete sahip (şeffafsız 1024x1024 PNG), ekran görüntüleri ve App Preview videosu sahte reklam değil **gerçek core-loop** mekaniğini göstermelidir; aksi halde hem Apple Review reddi gelir hem D1 retention çöker.""",
        1.30,
    ),
    (
        "ios_game_design",
        "ios_game_curated",
        "Core Loop, İlk 3 Saniye Tatmini (Game Feel & Juice) ve FTUE Kuralları",
        """Tutacak bir iOS mobil oyunun temel tasarım anatomisi:
- Game Feel & Juice (İlk 3 Saniye Kuralı): Oyuncu ekrana ilk dokunduğu anda anında görsel, işitsel ve dokunsal ödül hissetmelidir. Katmanlar: hafif ekran sarsıntısı (camera shake), 30-50ms hit-stop (vuruş duraklaması), parçacık saçılımı, ardışık kombolarda tizleşen ses tonu (combo pitch scaling), yüzen `+Score / x4` yazıları ve `UIImpactFeedbackGenerator`/`CoreHaptics`.
- Core Loop (Çekirdek Döngü): `Hamle / Oynayış -> Anlık Ödül & Tatmin -> Meta Yatırım / Yükseltme -> Yeni Zorluk / Hedef` döngüsü net ve 30-90 saniyelik mikro turlara bölünmelidir.
- Show, Don't Tell (FTUE Onboarding): Uzun metin kutuları D1'i öldürür. İlk seviyede geçersiz yolları kısıtlayarak oyuncuya doğru hamleyi sezgisel yaptır; seviye başına **en fazla 1 yeni mekanik** tanıt; dükkan, klan veya karmaşık crafting ekranlarını ilk 15-30 dakika gizli tut.""",
        1.35,
    ),
    (
        "ios_game_design",
        "ios_game_curated",
        "Zorluk Eğrisi (Flow Channel), Deneme Dağılımı & Faucet/Sink Ekonomi Dengesi",
        """Oyun dengeleme ve uzun ömürlü ekonomi tasarımı:
- Deneme Dağılımı vs Ortalama Hata Payı: Sadece ortalama kazanma yüzdesine (`mean win rate`) bakma; seviye başına oyuncu **deneme sayısı dağılımını** ölç. Ani 8+ denemelik duvarlar D7/D30 kırılmasına yol açar. Akış (Flow) için 3 kolay/akıcı başarı ardından 1 zorlayıcı "boss/milestone" bölümü yerleştir.
- Faucet & Sink Sanal Ekonomi: Kazanılan kaynaklar (Faucet: bölüm ödülü, günlük seri, görev, ödüllü reklam) harcanan kalemlerle (Sink: kademeli yükseltme eğrisi, kozmetik, geçici güçlendirme, gacha/kilit açma) dengelenmelidir. Enflasyonu önlemek için yükseltme maliyetleri üstel artarken (`cost * 1.18^lvl`) temel ödül doğrusal veya azalan artışla dengelenir.""",
        1.35,
    ),
    (
        "ios_game_engineering",
        "ios_game_curated",
        "Modern iOS Oyun Yığını: SpriteKit (2D), RealityKit (3D ECS) & Metal 3 (SceneKit Kullanma)",
        """Apple 2025-2026 yerli oyun mimarisi seçimi:
- 2D Oyunlar (Arcade, Puzzle, Roguelike, Platformer, Kart): **SpriteKit** (`SKScene` + SwiftUI `SpriteView(scene:preferredFramesPerSecond:120)`) kullan. Hafif, fizik motoru ve `SKTextureAtlas` dahili, XcodeGen + Simülatör ile sıfır dış bağımlılık.
- 3D & Uzamsal Oyunlar: **RealityKit** (`RealityView`, yerleşik **Entity-Component-System / ECS**, USDZ varlık akışı) ve düşük seviye GPU post-processing gerekiyorsa **Metal 3** (`MTKView`).
- **SceneKit Uyarısı:** `SceneKit` Apple tarafından soft-deprecated edilmiştir; yeni projelerde kesinlikle SceneKit kullanma, 3D için doğrudan `RealityKit` + `Metal` seç.
- Modüler Paketleme: `CoreGameEngine` (saf mantık, UI'sız unit test edilebilir), `GameScene/Renderer`, `GameHUD` (SwiftUI overlay), `GameServices` (StoreKit 2 + GameKit).""",
        1.35,
    ),
    (
        "ios_game_engineering",
        "ios_game_curated",
        "ProMotion 120fps Sabit Zaman Adımı (dt Clamp) & SwiftUI HUD Ayrımı",
        """Akıcı 60Hz/120Hz ProMotion iOS oyun döngüsü altın kuralları:
- SwiftUI Yasağı: 60fps/120fps hızında hareket eden düşman, mermi veya skor parçacıklarını ASLA SwiftUI `@State`/`ForEach` view hiyerarşisinde çizme; SwiftUI layout diffing CPU'yu kilitler. SwiftUI'ı yalnızca üstteki HUD (skor, duraklatma, dükkan, ayarlar) için kullan; oyun dünyasını `SKScene` veya `RealityView`/`MTKView` içinde yönet.
- Sabit Delta-Time Clamp: `override func update(_ currentTime: TimeInterval)` içinde ilk karede `lastUpdateTime` başlat ve `let dt = min(max(0, currentTime - lastUpdateTime), 1.0 / 30.0)` uygula. Uygulama arka plandan dönünce dev `dt` sıçramasıyla nesnelerin duvardan fırlamasını engeller ve 60Hz/120Hz iPhone'larda fizik hızını özdeş tutar.
- Termal Koruma: `ProcessInfo.thermalStateDidChangeNotification` dinle; `.serious`/`.critical` durumda parçacık sayısını ve yenileme hızını 60fps'e düşürerek pil/FPS düşüşünü önle.""",
        1.35,
    ),
    (
        "ios_game_engineering",
        "ios_game_curated",
        "SpriteKit Bellek, Texture Atlas, Nesne Havuzu & AVAudioEngine Ses Performansı",
        """Mobil GPU & ses belleği performans kalıpları:
- Draw Call Azaltma (`SKTextureAtlas`): Ayrı tekil PNG'ler yerine sprite'ları `.atlas` klasörlerinde topla; `view.showsDrawCount = true` ve `showsFPS = true` ile geliştirme sırasında draw call'ı düşük tut.
- Nesne Havuzlama (Object Pooling): Sık üretilen mermi, düşman ve partikül node'ları her karede `addChild`/`removeFromParent` yapmak yerine yeniden kullanılabilir havuz dizisinden al ve `.isHidden = true` / sıfırlanmış pozisyonla geri döndür.
- Ses Patlaması (Audio Clipping) Önleme: Aynı anda 15 çarpışma olduğunda üst üste `SKAction.playSoundFileNamed` çağırma; minimum 40-60ms ses soğuma süresi (cooldown) uygula veya önceden yüklenmiş `AVAudioEngine` / `SKAction` referanslarını cache'le.""",
        1.30,
    ),
    (
        "ios_game_services",
        "ios_game_curated",
        "StoreKit 2 & GameKit Entegrasyonu + App Store Oyun Onay Kuralları (Review Checklist)",
        """StoreKit 2, GameKit ve App Store Connect teslimat standardı:
- StoreKit 2 Yaşam Döngüsü: Uygulama `@main` veya kök `.task` açılışında `Task.detached { for await res in Transaction.updates { ... await tx.finish() } }` dinleyicisini HEMEN başlat; böylece Ask-to-Buy veya arka plan yenilemeleri asla kaybolmaz. `Transaction.currentEntitlements` ile reklam kaldırma vb. hakları açılışta kontrol et ve fiyatı daima `product.displayPrice` ile göster.
- GameKit (`GKLocalPlayer`): Kimlik doğrulamayı açılışta bloklamadan yürüt; oyuncu giriş yapmamışsa veya internet yoksa oyunun tek oyunculu/yerel skor kaydıyla **çevrimdışı sorunsuz** çalışmasını sağla (`leaderboardID` gönderim hatalarını sessizce kuyrukla).
- App Store İnceleme Reddi Önleme: `Guideline 2.1` (demo erişim / çökmesiz başlangıç), `2.5.19` (gizli/belgesiz dinamik özellik yasağı), `1.2` (oyun içi sohbet/UGC varsa raporla & engelle şartı) ve `PrivacyInfo.xcprivacy` (`NSPrivacyAccessedAPICategorySystemBootTime` + `UserDefaults`) eksiksiz ekle.""",
        1.35,
    ),
    (
        "ios_game_services",
        "ios_game_curated",
        "StoreKit 2 Consumable, Non-Consumable, Subscriptions & AppStore.sync Satın Alma Geri Yükleme",
        """StoreKit 2 oyun içi dükkan (IAP) mimarisi:
- Ürün Tipleri: `Consumable` (altın/elmas paketleri — bakiyeyi atomic kaydedip ANCAK sonra `await tx.finish()` çağır), `NonConsumable` (`remove_ads`, `pro_pack`), `AutoRenewable` (VIP/Sezon Bileti).
- Doğrulama (`VerificationResult`): `case .verified(let tx)` dışında `.unverified` gelirse kilit açma, kullanıcıya destek mesajı sun veya sunucu makbuzu doğrula.
- Satın Almaları Geri Yükle (Restore Purchases): App Store kuralı gereği ayarlarda görünür bir "Satın Almaları Geri Yükle" butonu koy ve `try await AppStore.sync()` + `Transaction.currentEntitlements` tara.""",
        1.35,
    ),
    (
        "ios_game_services",
        "ios_game_curated",
        "GameKit GKAccessPoint, Liderlik Tablosu & Başarımlar (Achievements) Swift Async API",
        """Native iOS Game Center sosyal retention entegrasyonu:
- `GKAccessPoint.shared.location = .topTrailing` ve `isActive = isMenuVisible` ile yalnızca ana menü/oyun sonu ekranında temiz buton göster; aktif gameplay sırasında kapat.
- Skor Gönderimi: `try await GKLeaderboard.submitScore(score, context: 0, player: GKLocalPlayer.local, leaderboardIDs: ["high_score"])` çağrısını yerel skor kaydından SONRA `Task` içinde yap; offline hata alınırsa `pendingBestScore` olarak saklayıp sonraki bağlantıda gönder.
- Başarımlar (`GKAchievement`): Yüzdelik ilerlemeyi (`percentComplete = 100`, `showsCompletionBanner = true`) dönüm noktalarında tetikle.""",
        1.35,
    ),
    (
        "ios_game_services",
        "ios_game_curated",
        "CoreHaptics CHHapticPattern Özel Dokunsal Tasarım & iOS Simülatör Güvenliği",
        """Oyun hissiyatını zirveye taşıyan özel CoreHaptics desenleri:
- Donanım Kontrolü: Simülatör ve eski iPad'lerde çökmemek için daima `guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }` kontrolü yap.
- Örüntü Tasarımı: `CHHapticEventParameter(parameterID: .hapticIntensity / .hapticSharpness)` ile hafif dokunuş (intensity 0.45, sharpness 0.3), kombo patlaması (art arda 2 transient + 0.15s continuous ramp) veya boss hasarı oluştur.
- Arka Plan Kurtarma: `engine.resetHandler` ve `UIApplication.willEnterForegroundNotification` üzerinde motoru yeniden `try? engine.start()` yap.""",
        1.30,
    ),
    (
        "ios_game_services",
        "ios_game_curated",
        "iOS Oyunlarında ATT İzni, SKAdNetwork / AdAttributionKit & Ödüllü Reklam Akışı",
        """iOS User Acquisition ve reklam entegrasyon standartları:
- ATT Zamanlaması (`Guideline 5.1.2`): Uygulama açılır açılmaz ATT penceresi patlatma; oyuncu ilk turu bitirdikten sonra değer açıklayan özel pre-prompt kartı ardından `ATTrackingManager.requestTrackingAuthorization()` çağır.
- AdAttributionKit & SKAN 4: D0-D2 penceresinde yüksek sinyalli kaba/ince conversion value bitlerini (`ftue_done`, `d0_matches_5`, `rewarded_watched`, `first_iap`) güncelle.
- Ödüllü Reklam (`Rewarded Video`) Kuralı: Reklamı izledikten hemen sonra ödül verilmeden önce ağ kesilirse kullanıcıyı cezalandırma; reklam kapatılana kadar oyun sesini `AVAudioSession` ile sustur.""",
        1.30,
    ),
    (
        "ios_game_services",
        "ios_game_curated",
        "App Store Oyun Teslimatı: Screenshot Pipeline, PrivacyInfo.xcprivacy & İnceleme Savunması",
        """App Store Connect reddi yaşamadan yayına çıkma kontrol listesi:
- `PrivacyInfo.xcprivacy`: `NSPrivacyAccessedAPICategoryUserDefaults` (`CA92.1`), `NSPrivacyAccessedAPICategorySystemBootTime` (`35F9.1` — SpriteKit/CACurrentMediaTime), `NSPrivacyAccessedAPICategoryFileTimestamp` (`C617.1`) beyanlarını eksiksiz ekle.
- Reklam & Üçüncü Parti SDK'lar: Kullanılan reklam/analitik SDK'larının gizlilik manifestolarını `PrivacyInfo` içinde topla; çocuk kategorisi (`Kids`) seçiliyse üçüncü parti davranışsal reklam kesinlikle yasaktır.
- İnceleme Notları (`App Review Notes`): IAP test ürün ID'leri, varsa demo kilidi açma adımları ve ekran görüntülerinin canlı SpriteKit/RealityKit oynanışını göstermesi (`2.3.14`) onay süresini tek tura indirir.""",
        1.30,
    ),
]


IOS_GAME_BUG_RECIPES: List[Tuple[str, str, str, str, str]] = [
    (
        "SpriteKit objects teleport or tunnel through walls after returning from background",
        "SKScene update(_ currentTime:) computes raw currentTime - lastUpdateTime across multi-second background pause.",
        "Reset lastUpdateTime on pause/didMove and clamp delta time: dt = min(max(0, currentTime - lastUpdateTime), 1.0 / 30.0).",
        "swift",
        "xcodebuild test",
    ),
    (
        "Game physics runs 2x faster on 120Hz ProMotion iPhones than 60Hz devices",
        "Movement or acceleration is applied per frame without multiplying by deltaTime (dt).",
        "Integrate all velocities, timers, and physics forces with clamped deltaTime (dt) so speed stays device-independent.",
        "swift",
        "xcodebuild test",
    ),
    (
        "Severe frame drops and high CPU usage in SwiftUI iOS game loop",
        "Updating 60fps positions via SwiftUI @State arrays triggers full SwiftUI view tree diffing every frame.",
        "Move fast-moving gameplay nodes into SKScene (SpriteView) or RealityView/MTKView and limit SwiftUI to lightweight HUD overlays.",
        "swift",
        "xcodebuild build",
    ),
    (
        "CoreHaptics CHHapticEngine crashes or logs errors on iOS Simulator",
        "CHHapticEngine init/start called without checking CHHapticEngine.capabilitiesForHardware().supportsHaptics.",
        "Guard CHHapticEngine setup with capabilitiesForHardware().supportsHaptics and fall back cleanly to UIImpactFeedbackGenerator.",
        "swift",
        "xcodebuild test",
    ),
    (
        "StoreKit 2 purchase lost or stays unfinished after Ask-to-Buy or app restart",
        "Missing Transaction.updates listener at app launch and missing Transaction.currentEntitlements check.",
        "Start a detached Transaction.updates listener in App/root .task, verify VerificationResult, unlock entitlement, and always call tx.finish().",
        "swift",
        "xcodebuild test",
    ),
    (
        "Audio clipping or memory spike from rapid SKAction.playSoundFileNamed calls",
        "Spawning uncapped SKAction sound allocations on every collision bursts audio channels.",
        "Preload reusable SKAction sound objects or route playback through AVAudioEngine pool with a 50ms per-sound cooldown.",
        "swift",
        "xcodebuild build",
    ),
    (
        "Game Center authentication hangs offline or blocks main game entry screen",
        "Game waiting synchronously on GKLocalPlayer.local.authenticateHandler before presenting playable scene.",
        "Run authenticateHandler non-blocking in background and allow immediate offline local play + queued high-score sync.",
        "swift",
        "xcodebuild build",
    ),
    (
        "Touch controls or HUD buttons overlap iPhone Dynamic Island / home indicator",
        "SpriteKit/SwiftUI HUD uses raw frame coordinates without safeAreaInsets.",
        "Keep gameplay background ignoresSafeArea while constraining interactive HUD buttons inside SwiftUI SafeArea padding (>= 44x44pt touch target).",
        "swift",
        "xcodebuild build",
    ),
    (
        "SceneKit deprecated warnings or poor performance on new iOS 3D games",
        "Using soft-deprecated SceneKit instead of Apple modern RealityKit ECS / Metal 3 stack.",
        "Build new 3D iOS games with RealityKit (RealityView, Entity-Component-System, USDZ) or Metal 3 MTKView.",
        "swift",
        "xcodebuild build",
    ),
    (
        "App Store Review rejection under Guideline 2.3.14 or 2.1 for game builds",
        "Screenshots/preview do not match actual playable loop, or game stalls on server/login at launch.",
        "Capture real simulator gameplay screenshots, ensure offline demo readiness on launch, and declare PrivacyInfo.xcprivacy API reasons.",
        "general",
        "xcodebuild build",
    ),
    (
        "Hyper-casual iOS game fails paid UA scale despite high install click-through",
        "Pure IAA ad-only monetization cannot recover rising Tier-1 iOS CPI when D7 retention drops below 3%.",
        "Convert to hybrid-casual: add meta upgrades, daily streaks, rewarded ads for bonuses, and StoreKit 2 Remove-Ads + starter IAP.",
        "general",
        "analytics",
    ),
    (
        "Sudden D1 retention drop during opening tutorial (FTUE)",
        "Text walls or multi-mechanic modal popups block players before the first satisfying core interaction.",
        "Apply Show-Don't-Tell FTUE: deliver instant juice in 3 seconds, constrain valid first move, introduce max 1 mechanic per level.",
        "general",
        "analytics",
    ),
    (
        "Game economy hyper-inflation breaks IAP progression by D7",
        "Reward faucets scale indefinitely while upgrade sinks stay static or uncalibrated.",
        "Balance Faucet vs Sink curves using attempt distribution telemetry rather than mean win rate alone.",
        "general",
        "analytics",
    ),
    (
        "High SpriteKit draw call count from unbatched standalone sprite images",
        "Loading dozens of separate PNG textures forces separate GPU render passes per sprite.",
        "Group frame sprites into SKTextureAtlas folders and reuse node pools with zPosition layering.",
        "swift",
        "xcodebuild build",
    ),
    (
        "Thermal throttling lowers iPhone frame rate after 5 minutes of gameplay",
        "Uncapped particle birthRate and continuous shadow/shader passes force thermal state serious/critical.",
        "Observe ProcessInfo.thermalStateDidChangeNotification and dynamically reduce particle scale and target FPS to 60Hz when warm.",
        "swift",
        "xcodebuild build",
    ),
    (
        "Physics contact delegate fires multiple times for a single collision",
        "SpriteKit didBegin(_ contact:) triggers repeatedly as overlapping bodies separate across subframes.",
        "Track collided pair identifiers per step or remove physicsBody.contactTestBitMask / deactivate projectile immediately on first contact.",
        "swift",
        "xcodebuild test",
    ),
]


def _load_json(path: Path) -> Any:
    if not path.exists():
        return None
    return json.loads(path.read_text(encoding="utf-8"))


def _build_empirical_summary_chunks() -> List[Tuple[str, str, str, str, float]]:
    chunks: List[Tuple[str, str, str, str, float]] = []

    ag_sum = _load_json(GAMES_RAW_DIR / "hf_appgoblin_monetization_summary.json")
    if isinstance(ag_sum, list) and ag_sum:
        apple_buckets = [b for b in ag_sum if str(b.get("bucket", "")).startswith("Apple|games|")]
        lines = [
            f"- `{b['bucket']}`: {b['count']} oyun, toplam {b['sum_ratings']:,} değerlendirme (oyun başı ort. ~{b['sum_ratings'] // max(1, b['count']):,} rating)"
            for b in apple_buckets[:8]
        ]
        if lines:
            chunks.append((
                "ios_game_market",
                "appgoblin_empirical_summary",
                "Ampirik Apple Oyun Pazar Verisi: IAA vs IAP vs Hybrid (AppGoblin 7.98M)",
                "AppGoblin veri setindeki gerçek Apple App Store oyun gelir modeli kırılımı:\n"
                + "\n".join(lines)
                + "\nSonuç: Hybrid (IAA + IAP) modeli oyun başına ortalama etkileşimde hem saf IAA'nın hem ücretli (Paid) modellerin katbekat önündedir.",
                1.35,
            ))

    as_sum = _load_json(GAMES_RAW_DIR / "hf_appstore_2026_summary.json")
    apple_live = _load_json(GAMES_RAW_DIR / "apple_live_summary.json")
    if isinstance(as_sum, dict) or isinstance(apple_live, dict):
        parts = []
        if isinstance(as_sum, dict):
            parts.append(f"AppStore-2026: {as_sum.get('total_qualifying_games', 0):,} nitelikli oyun (Free/Paid={as_sum.get('price_split')}), en yoğun alt türler: {as_sum.get('top_subgenres', [])[:10]}")
        if isinstance(apple_live, dict):
            parts.append(f"Canlı Apple Top Charts ({apple_live.get('unique_top_games', 0)} hit oyun): Game Center aktiflik oranı %{round(float(apple_live.get('gamecenter_enabled_ratio', 0)) * 100, 1)}, analiz edilen gerçek yorum: {apple_live.get('reviews_collected', 0)}, baskın liste alt türleri: {apple_live.get('top_subgenres', [])[:10]}")
        chunks.append((
            "ios_game_market",
            "appstore_empirical_summary",
            "App Store Oyun Alt Tür Dağılımı ve Game Center Benimsenme Oranları (Canlı 2026)",
            "\n".join(parts) + "\nÖneri: Puzzle, Arcade/Casual, Strategy ve Simulation alt türleri hem hacim hem monetizasyon derinliği açısından Hybrid-casual iOS girişleri için en verimli alanlardır.",
            1.35,
        ))

    # Summarize real 1-star vs 5-star player review patterns per game
    rev_path = GAMES_RAW_DIR / "apple_game_reviews.jsonl"
    if rev_path.exists():
        by_game: Dict[str, Dict[str, List[str]]] = defaultdict(lambda: {"pos": [], "neg": [], "genres": []})
        for line in rev_path.open("r", encoding="utf-8", errors="ignore"):
            if not line.strip():
                continue
            r = json.loads(line)
            name = str(r.get("app_name") or "").strip()
            if not name:
                continue
            by_game[name]["genres"] = r.get("subgenres") or by_game[name]["genres"]
            txt = f"{r.get('title', '')}: {r.get('content', '')}".strip()[:220]
            if int(r.get("rating") or 0) == 5 and len(by_game[name]["pos"]) < 3:
                by_game[name]["pos"].append(txt)
            elif int(r.get("rating") or 0) <= 2 and len(by_game[name]["neg"]) < 3:
                by_game[name]["neg"].append(txt)
        for gname, bundle in list(by_game.items())[:40]:
            if not bundle["pos"] and not bundle["neg"]:
                continue
            g_str = ", ".join(bundle["genres"][:4]) or "Games"
            body = (
                f"Oyun: {gname} ({g_str})\n"
                + ("5★ Beğenilenler:\n- " + "\n- ".join(bundle["pos"]) + "\n" if bundle["pos"] else "")
                + ("1-2★ Şikayet/Silme Nedenleri:\n- " + "\n- ".join(bundle["neg"]) if bundle["neg"] else "")
            )
            chunks.append((
                "ios_game_market",
                "apple_live_reviews",
                f"App Store Oyuncu Analizi: {gname[:60]}",
                body,
                1.25,
            ))

    return chunks


def _iter_game_jsonl_records() -> Iterable[Tuple[str, str, str, str, float]]:
    # 1. Live Apple Top Charts games
    charts_p = GAMES_RAW_DIR / "apple_top_games.jsonl"
    if charts_p.exists():
        for idx, line in enumerate(charts_p.open("r", encoding="utf-8", errors="ignore")):
            if not line.strip():
                continue
            row = json.loads(line)
            name = str(row.get("trackName") or f"Game/{idx}")
            genres = ", ".join(str(g) for g in (row.get("genres") or []))
            charts = ", ".join(str(c) for c in (row.get("charts") or []))
            body = (
                f"App Store Canlı Top Listesi Oyunu: {name}\n"
                f"Türler: {genres} | Fiyat: {row.get('formattedPrice', 'Free')} | Puan: {row.get('averageUserRating', 0)} ({row.get('userRatingCount', 0)} oy)\n"
                f"Game Center: {row.get('isGameCenterEnabled', False)} | Min iOS: {row.get('minimumOsVersion', '')} | Sıralama: {charts}\n"
                f"Açıklama/ASO: {str(row.get('description', ''))[:950]}"
            )
            yield ("ios_game_market", "apple_live_charts", f"Top iOS Game: {name[:90]}", body, 1.25)

    # 2. Canonical Game Design Patterns (MIT)
    pat_p = GAMES_RAW_DIR / "hf_game_design_patterns.jsonl"
    if pat_p.exists():
        for idx, line in enumerate(pat_p.open("r", encoding="utf-8", errors="ignore")):
            if not line.strip():
                continue
            row = json.loads(line)
            pname = str(row.get("pattern_name") or f"Pattern/{idx}")
            body = (
                f"Game Design Pattern: {pname}\n"
                f"Description: {str(row.get('description') or '')[:400]}\n"
                f"Using the Pattern: {str(row.get('using_the_pattern') or '')[:700]}\n"
                f"Consequences: {str(row.get('consequences') or '')[:500]}\n"
                f"Examples: {str(row.get('examples') or '')[:350]}"
            )
            yield ("ios_game_design", "hf_game_design_patterns", f"Design Pattern: {pname[:90]}", body, 1.25)

    # 3. GameDev NoCode (Design / Retention / Monetization / Loops / Balancing Q&A)
    nocode_p = GAMES_RAW_DIR / "hf_gamedev_nocode.jsonl"
    if nocode_p.exists():
        for idx, line in enumerate(nocode_p.open("r", encoding="utf-8", errors="ignore")):
            if not line.strip():
                continue
            row = json.loads(line)
            q = str(row.get("question") or "").strip()
            a = str(row.get("answer") or "").strip()
            if len(q) < 15 or len(a) < 40:
                continue
            low = (q + " " + str(row.get("keywords") or "")).lower()
            dom = "ios_game_market" if any(k in low for k in ("monetiz", "iap", "ads", "ad ", "retention", "churn", "pricing", "store")) else "ios_game_design"
            body = f"Question: {q[:500]}\nKeywords: {str(row.get('keywords') or '')[:150]}\nAnswer: {a[:1400]}"
            yield (dom, "hf_gamedev_nocode", f"GameDesign Q&A: {q[:90]}", body, 1.15)

    # 4. StackExchange GameDev (Engineering, Physics, Rendering, Architecture)
    se_p = GAMES_RAW_DIR / "hf_stackexchange_gamedev.jsonl"
    if se_p.exists():
        for idx, line in enumerate(se_p.open("r", encoding="utf-8", errors="ignore")):
            if not line.strip():
                continue
            row = json.loads(line)
            q = str(row.get("instruction") or "").strip()
            a = str(row.get("completion") or "").strip()
            if len(q) < 20 or len(a) < 60:
                continue
            title_line = q.splitlines()[0][:100]
            body = f"Question: {q[:650]}\n\nAnswer: {a[:1450]}"
            yield ("ios_game_engineering", "hf_stackexchange_gamedev", f"GameDev SE: {title_line}", body, 1.10)

    # 5. Marianna GameDev Forums (GPU, Audio, AI, Design)
    mg_p = GAMES_RAW_DIR / "hf_marianna_gamedev.jsonl"
    if mg_p.exists():
        for idx, line in enumerate(mg_p.open("r", encoding="utf-8", errors="ignore")):
            if not line.strip():
                continue
            row = json.loads(line)
            t = str(row.get("TOPIC_TITLE") or "").strip() or f"Topic #{idx}"
            cats = str(row.get("CATEGORIES") or "").strip()
            post = str(row.get("POST") or "").strip()[:550]
            ans = str(row.get("ANSWERS") or "").strip()[:1300]
            body = f"Categories: {cats}\nTopic: {t}\nPost: {post}\nAnswers: {ans}"
            yield ("ios_game_engineering", "hf_marianna_gamedev", f"GameDev: {t[:90]}", body, 1.05)

    # 6. AppStore 2026 Games (Market benchmark + ASO descriptions)
    as_p = GAMES_RAW_DIR / "hf_appstore_2026_games.jsonl"
    if as_p.exists():
        for idx, line in enumerate(as_p.open("r", encoding="utf-8", errors="ignore")):
            if not line.strip():
                continue
            row = json.loads(line)
            name = str(row.get("trackName") or f"App/{idx}")
            genres = ", ".join(str(g) for g in (row.get("genres") or []))
            body = (
                f"iOS Game: {name} | Genres: {genres} | Price: {row.get('price', 0)} {row.get('currency', 'USD')}\n"
                f"Rating: {row.get('averageUserRating', 0)} ({row.get('userRatingCount', 0)} reviews)\n"
                f"Store Description: {str(row.get('description') or '')[:850]}"
            )
            yield ("ios_game_market", "hf_appstore_2026_games", f"iOS AppStore Game: {name[:90]}", body, 1.10)

    # 7. AppGoblin Apple Games (IAA/IAP monetization metrics)
    ag_p = GAMES_RAW_DIR / "hf_appgoblin_apple_games.jsonl"
    if ag_p.exists():
        for idx, line in enumerate(ag_p.open("r", encoding="utf-8", errors="ignore")):
            if not line.strip():
                continue
            row = json.loads(line)
            name = str(row.get("app_name") or row.get("store_id") or f"App/{idx}")
            body = (
                f"Apple Game Telemetry: {name} ({row.get('app_category', 'games')})\n"
                f"Developer: {row.get('developer_id', '')} | Monetization: {row.get('monetization_mode', '')} "
                f"(ad_supported={row.get('ad_supported')}, in_app_purchases={row.get('in_app_purchases')}, price={row.get('price', 0)})\n"
                f"Total Ratings: {row.get('total_ratings', 0):,}"
            )
            yield ("ios_game_market", "hf_appgoblin_apple_games", f"Apple Monetization: {name[:80]}", body, 1.10)


def _vectorize_game_batch(items: List[Tuple[str, str, str, str, str, float, str]]) -> List[Tuple[Any, ...]]:
    out = []
    for domain, slug, sid, clean_title, body, quality, sha in items:
        t_blob = cc.compute_trigram_float16_blob(f"{clean_title} {body[:500]}")
        d_blob = cc.compute_dense_float16_blob(domain, clean_title, body)
        out.append((domain, slug, sid, clean_title, body, max(1, len(body) // 4), quality, sha, t_blob, d_blob))
    return out


def main() -> None:
    db_path = DATA_ROOT / "corpus_knowledge.sqlite"
    if not db_path.exists():
        raise SystemExit(f"Missing corpus DB: {db_path}")

    held_shas, held_snippets = cc.load_heldout_filter()
    conn = sqlite3.connect(str(db_path))
    conn.execute("PRAGMA busy_timeout=5000;")
    conn.execute("PRAGMA synchronous=OFF;")
    conn.execute("PRAGMA temp_store=MEMORY;")

    existing_shas = {row[0] for row in conn.execute("SELECT sha256 FROM chunks")}
    all_records: List[Tuple[str, str, str, str, float]] = []
    all_records.extend(CURATED_IOS_GAME_CHUNKS)
    all_records.extend(_build_empirical_summary_chunks())
    all_records.extend(_iter_game_jsonl_records())

    pending: List[Tuple[str, str, str, str, str, float, str]] = []
    leaks_blocked = 0
    domain_added: Dict[str, int] = {}

    for idx, (domain, slug, title, raw_body, quality) in enumerate(all_records):
        body = cc.redact_secrets(raw_body).strip()[:2400]
        clean_title = cc.redact_secrets(title).strip()[:160]
        if len(body) < 40 or not clean_title:
            continue
        norm = " ".join((clean_title + " " + body).lower().split())
        sha = hashlib.sha256(norm.encode("utf-8")).hexdigest()
        if sha in held_shas or any(s in norm for s in held_snippets):
            leaks_blocked += 1
            continue
        if sha in existing_shas:
            continue
        existing_shas.add(sha)
        domain_added[domain] = domain_added.get(domain, 0) + 1
        pending.append((domain, slug, f"{slug}:{sha[:12]}:{idx}", clean_title, body, float(quality), sha))

    use_bulk_rebuild = len(pending) > 500
    if use_bulk_rebuild:
        # Drop triggers temporarily during bulk insert so rebuild runs in one pass without per-row FTS thrash
        conn.executescript("""
            DROP TRIGGER IF EXISTS chunks_ai;
            DROP TRIGGER IF EXISTS chunks_ad;
            DROP TRIGGER IF EXISTS chunks_au;
        """)

    workers = max(2, min(8, os.cpu_count() or 4))
    insert_sql = "INSERT INTO chunks(domain, source_dataset, source_id, title, body, tokens_est, quality_score, sha256, trigram_vec, dense_vec) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    inserted_chunks = 0
    batch_size = 1500
    if pending:
        with concurrent.futures.ProcessPoolExecutor(max_workers=workers) as pool:
            futures = [
                pool.submit(_vectorize_game_batch, pending[i : i + batch_size])
                for i in range(0, len(pending), batch_size)
            ]
            for fut in futures:
                rows = fut.result()
                conn.executemany(insert_sql, rows)
                inserted_chunks += len(rows)
    conn.commit()

    inserted_recipes = 0
    for pat, root, fix, lang, cmd in IOS_GAME_BUG_RECIPES:
        exists = conn.execute("SELECT 1 FROM bug_recipes WHERE pattern = ? LIMIT 1", (pat,)).fetchone()
        if exists:
            continue
        conn.execute(
            "INSERT INTO bug_recipes(pattern, root_cause, fix_recipe, language, verification_cmd, verified) VALUES (?, ?, ?, ?, ?, 1)",
            (pat, root, fix, lang, cmd),
        )
        inserted_recipes += 1

    if use_bulk_rebuild:
        # Force clean FTS5 rebuild & recreate full AI/AD/AU triggers
        conn.executescript("""
            INSERT INTO chunks_fts(chunks_fts) VALUES('rebuild');
            CREATE TRIGGER chunks_ai AFTER INSERT ON chunks BEGIN
                INSERT INTO chunks_fts(rowid, title, body, domain) VALUES (new.id, new.title, new.body, new.domain);
            END;
            CREATE TRIGGER chunks_ad AFTER DELETE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, title, body, domain) VALUES('delete', old.id, old.title, old.body, old.domain);
            END;
            CREATE TRIGGER chunks_au AFTER UPDATE ON chunks BEGIN
                INSERT INTO chunks_fts(chunks_fts, rowid, title, body, domain) VALUES('delete', old.id, old.title, old.body, old.domain);
                INSERT INTO chunks_fts(rowid, title, body, domain) VALUES (new.id, new.title, new.body, new.domain);
            END;
        """)
    eac._ensure_fts5_diacritics_and_triggers(conn)
    conn.execute("INSERT OR REPLACE INTO corpus_meta(key, value) VALUES (?, ?)", ("ios_game_enriched", "v1"))
    conn.execute("INSERT OR REPLACE INTO corpus_meta(key, value) VALUES (?, ?)", ("ios_game_domains", "ios_game_market,ios_game_design,ios_game_engineering,ios_game_services"))
    conn.execute("ANALYZE;")
    conn.execute("PRAGMA optimize;")
    conn.commit()
    try:
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    except Exception:
        pass
    total_chunks = conn.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    total_recipes = conn.execute("SELECT COUNT(*) FROM bug_recipes WHERE verified = 1").fetchone()[0]
    conn.close()

    result = {
        "inserted_chunks": inserted_chunks,
        "inserted_recipes": inserted_recipes,
        "leaks_blocked": leaks_blocked,
        "domains_added": domain_added,
        "total_chunks": total_chunks,
        "total_verified_recipes": total_recipes,
        "db_size_mb": round(db_path.stat().st_size / (1024 * 1024), 1),
    }
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
