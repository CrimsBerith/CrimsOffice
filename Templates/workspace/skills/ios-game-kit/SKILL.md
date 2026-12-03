---
name: ios-game-kit
description: Native iOS 2D/3D oyun mimarisi (SpriteKit, RealityKit, Metal, ProMotion 120Hz, CoreHaptics, AVAudioEngine, GameKit, StoreKit 2).
---

# iOS Game Kit (SpriteKit & RealityKit / Metal)

- **Motor Seçimi:** 2D arcade/puzzle/roguelite için **SpriteKit (`SKScene` + SwiftUI `SpriteView`)**; 3D/ECS ve özel shader için **RealityKit + Metal 3** kullan (*`SceneKit` yeni projelerde kullanılmaz*).
- **Sabit Zaman Adımı (Delta Time):** `SKScene.update(_ currentTime:)` içinde `dt = min(currentTime - lastUpdateTime, 1.0 / 30.0)` uygula; arka plandan dönüşte fizik/hareket patlamasını engelle.
- **UI & Döngü Ayrımı:** Oyun nesnelerini SwiftUI `@State`/`ForEach` içinde güncelleme; `SKView`/`RealityView` yalnızca sahneyi çizsin, SwiftUI katmanı üstte HUD (skor, duraklatma, dükkan, ayarlar) sunsun.
- **Game Feel & Juice:** İlk dokunuşta 3 saniyelik tatmin sağla (`CoreHaptics` + ekran sarsıntısı + parçacık + yüzen kombo + düşük gecikmeli `AVAudioEngine`/ön-yüklenmiş ses havuzu).
- **Performans & Onay:** `SKTextureAtlas` batching, `preferredFrameRateRange` ile ProMotion 120fps uyumu, `ProcessInfo.thermalState` dinleme ve `PrivacyInfo.xcprivacy` + `StoreKit 2` `Transaction.updates` dinleyicisi.
