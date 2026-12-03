---
name: unity-mobile-kit
description: Unity iOS URP performansı, sıfır-GC C# oyun döngüsü, ObjectPool<T>, Addressables, IL2CPP link.xml, PBXProject & EditMode NUnit testleri.
---

# Unity Mobile & iOS Engineering Kit

- **URP & Mobil Render:** URP'de `SRP Batcher` uyumluluğunu koru (`UnityPerMaterial` CBUFFER), iOS dokuları için **ASTC 4x4/6x6** kullan, tekrarlayan nesnelerde `GPU Instancing` aç, ağır gerçek zamanlı çoklu gölge yerine **Baked Lightmap + tek Directional Shadow** kullan.
- **Sıfır GC Allocation (`Update()` Kuralı):** `Update`/`FixedUpdate` içinde `Camera.main`, `GetComponent`, `GameObject.Find`, `LINQ`, closure veya dize birleştirme yapma; `Physics.RaycastNonAlloc`, `Animator.StringToHash`, `Shader.PropertyToID`, önbelleklenmiş `WaitForSeconds` ve `UnityEngine.Pool.ObjectPool<T>` kullan.
- **Fizik & UI Ayrımı:** Fizik güncellemelerini `FixedUpdate()` + `Interpolate` içinde tut; uGUI'de statik arka planla her kare güncellenen sayaçları farklı `Canvas`'lara böl (`Raycast Target` yalnızca butonlarda açık).
- **Bellek & Addressables:** Her `LoadAssetAsync` / `InstantiateAsync` için sahne çıkışında `Addressables.Release` çağır; büyük varlıkları `Resources/` içinde bırakma.
- **iOS IL2CPP & Xcode Post-Process:** `Assets/link.xml` + `[Preserve]` ile JSON/reflection stripping önle; `IPostprocessBuildWithReport` (`PBXProject`) ile `StoreKit.framework`, `GameKit.framework`, `CoreHaptics.framework` ve `PrivacyInfo.xcprivacy` ekle.
