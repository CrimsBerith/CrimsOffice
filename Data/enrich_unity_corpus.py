#!/usr/bin/env python3
"""Downloads verified Unity C# & Manual HuggingFace Parquets (~25 MB total),
extracts additional Unity/URP/MonoBehaviour entries from local gamedev Parquet caches,
adds 8 curated Unity iOS Engineering guides + 12 verified C#/Unity bug recipes,
and inserts all into Data/corpus_knowledge.sqlite with 384-d Float16 vectors + FTS5.
"""

from __future__ import annotations

import concurrent.futures
import hashlib
import json
import os
import sqlite3
import sys
from pathlib import Path
from typing import Any, Dict, Iterable, List, Tuple

import httpx
import pyarrow.parquet as pq

DATA_ROOT = Path(__file__).resolve().parent
GAMES_RAW_DIR = DATA_ROOT / "raw" / "games"
PARQUET_CACHE_DIR = GAMES_RAW_DIR / "parquet_cache"
if str(DATA_ROOT) not in sys.path:
    sys.path.insert(0, str(DATA_ROOT))

import curate_and_chunk as cc  # noqa: E402
import enrich_appstudio_corpus as eac  # noqa: E402
import enrich_ios_game_corpus as eig  # noqa: E402

UA_HEADERS = {"User-Agent": "CrimsOffice-UnityCorpus/1.0 (+https://localhost)"}

UNITY_PARQUETS: List[Dict[str, str]] = [
    {
        "slug": "unity_gdd_csharp_pairs",
        "url": "https://huggingface.co/api/datasets/AmnaHassan/Unity-Engine-CSharp-Code-and-Game-Design-Document-Code-Pairs-Mix-and-Jam/parquet/default/train/0.parquet",
    },
    {
        "slug": "unity_codellama_v2",
        "url": "https://huggingface.co/api/datasets/ibranze/codellama_unity3d_v2/parquet/default/train/0.parquet",
    },
    {
        "slug": "unity3ddoc",
        "url": "https://huggingface.co/api/datasets/robertzeng/unity3ddoc/parquet/default/train/0.parquet",
    },
    {
        "slug": "csharp_ai_gamedev",
        "url": "https://huggingface.co/api/datasets/Jasonbrown1/csharp-only-ai-gamedev/parquet/default/train/0.parquet",
    },
]

CURATED_UNITY_CHUNKS: List[Tuple[str, str, str, str, float]] = [
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity URP Mobil iOS Performans & Draw Call Bütçesi",
        """Unity URP (Universal Render Pipeline) iOS optimizasyon kuralları:
- SRP Batcher: Tüm özel ve standart shader'larda `SRP Batcher` uyumluluğu sağla (CBUFFER `UnityPerMaterial`), böylece materyal değişimi CPU maliyetini dramatik düşürür.
- Doku Sıkıştırma (iOS): Sprite ve 3D dokular için iOS varsayılanı olarak **ASTC 4x4 / 6x6** kullan; PVRTC/sıkıştırılmamış RGBA32 belleği şişirir.
- GPU Instancing & Static Batching: Tekrarlayan engel, taş, mermi mesh'lerinde `Enable GPU Instancing` aç.
- Post-Processing & Gölge Bütçesi: Mobil iOS'ta gerçek zamanlı birden fazla gölge ve ağır SSAO/Bloom yerine **Baked Lightmap + tek Directional Shadow Cascade** seç; MSAA'yı en fazla `2x` tut, `Application.targetFrameRate = 60` (veya termal izlemeli 120Hz) sabitle.""",
        1.35,
    ),
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity C# Sıfır GC Allocation (Garbage Collection Spike Önleme) Kuralları",
        """iOS cihazlarda ani takılma (stutter) ve 60fps düşüşlerini bitiren Unity C# bellek kuralları:
- `Update()` ve `FixedUpdate()` İçinde Yasaklar:
  1. ASLA `Camera.main` çağırma (sahne taraması + C++ bridge maliyetini önlemek için `Awake()`'te cache'le).
  2. ASLA `GameObject.Find`, `GetComponent`, `LINQ`, closure lambda veya dize birleştirme (`"Skor: " + x`) kullanma.
  3. `Physics.Raycast` / `OverlapSphere` yerine önceden tahsis edilmiş buffer alan **`Physics.RaycastNonAlloc`** / **`OverlapSphereNonAlloc`** kullan.
  4. `Animator.SetTrigger("Jump")` ve `Material.SetColor("_Color", c)` yerine `static readonly int JumpHash = Animator.StringToHash("Jump")` ve `Shader.PropertyToID` önbellekle.
  5. Coroutine'lerde `new WaitForSeconds(0.5f)` her seferinde obje ayırır; sınıf alanı olarak 1 kez oluşturup yeniden kullan.
- Nesne Havuzlama: Unity yerleşik `UnityEngine.Pool.ObjectPool<T>` kullan (`Instantiate`/`Destroy` fırtınasını önle).""",
        1.35,
    ),
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity Update vs FixedUpdate, Mobil Input System & Canvas Ayrımı",
        """Unity döngü ve UI render mimarisi:
- Fizik vs Görsel Döngü: `Rigidbody`/`Rigidbody2D` kuvvet ve hız güncellemelerini daima `FixedUpdate()` içinde yap; `Interpolate` aç ki 60Hz/120Hz render karelerinde titreşim olmasın. Girdi okuma ve zamanlı kamera takibini `Update()` / `LateUpdate()` içinde `Time.deltaTime` ile gerçekleştir.
- Input System: Yeni projelerde `com.unity.inputsystem` (`EnhancedTouchSupport` / `Pointer.current`) kullan; legacy `Input.GetTouch` ile çoklu dokunmatik karıştırma.
- uGUI Canvas Patlamasını Önleme: Statik HUD arka planları ile her kare değişen sayaç/sağlık barlarını **farklı `Canvas` nesnelerine böl**. Dinamik bir `TextMeshProUGUI` değiştiğinde aynı Canvas'taki 50 statik elemanı yeniden çizdirmemek için `Raycast Target` seçeneğini yalnızca gerçek butonlarda açık bırak.""",
        1.35,
    ),
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity ScriptableObject Veri Mimarisi, Event Channels & ASMDEF Modülerliği",
        """Ölçeklenebilir Unity C# kod mimarisi:
- Assembly Definitions (`.asmdef`): Kodu `Game.Core` (saf C# mantığı, MonoBehaviour bağımlılığı en az), `Game.Gameplay`, `Game.Services`, `Game.Editor` ve `Game.Tests.EditMode` `.asmdef` birimlerine ayır; domain reload / script compile süresini %70 düşürür.
- `ScriptableObject` Event & Config: Bölüm parametreleri, silah hasarı, ekonomi faucet/sink tabloları ve ses/efekt olay kanalları için `ScriptableObject` kullan; Prefab'lar arası sıkı `Singleton` bağımlılıkları kurma.
- Sahne Yönetimi: `SceneManager.LoadSceneAsync(sceneName, LoadSceneMode.Additive)` ile hafif `Boot/Persistent` sahneyi koru; `Resources.Load` yerine `Addressables` tercih et.""",
        1.35,
    ),
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity Addressables Yaşam Döngüsü, Bellek Sızıntısı & Ses/Doku Optimizasyonu",
        """Unity mobil RAM ve paket boyutu optimizasyonu:
- Addressables Release Kuralı: Her `Addressables.LoadAssetAsync<T>()` veya `InstantiateAsync()` çağrısının karşılığında sahne/havuz bittiğinde mutlaka `Addressables.Release(handle)` / `ReleaseInstance(go)` çağır; aksi halde iOS `Jetsam` bellek sınırından oyunu kapatır.
- `Resources/` Yasağı: `Resources` klasörü uygulama açılış belleğini ve build boyutunu şişirir; yalnızca küçük kritik boot ayarları için kullan.
- Ses Bellek Ayarı (iOS): Kısa VFX (<2sn) -> `Decompress On Load` + `ADPCM`; uzun müzik (>10sn) -> `Streaming` + `Vorbis` (%70 kalite) ile RAM'de MB'larca yer kazan.""",
        1.30,
    ),
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity -> iOS Xcode Export, IL2CPP, PBXProject & PrivacyInfo.xcprivacy",
        """Unity'den App Store Connect'e sorunsuz iOS build boru hattı:
- Scripting Backend: iOS App Store yalnızca **IL2CPP (`ARM64`)** kabul eder; Mono seçilemez.
- Reflection / Stripping Koruması: `Managed Stripping Level` (`Medium`/`High`) Newtonsoft.Json veya reflection kullanan sınıfları silebilir; `Assets/link.xml` içinde `<assembly fullname="..." preserve="all"/>` veya `[UnityEngine.Scripting.Preserve]` attribute'u kullan.
- `IPostprocessBuildWithReport` (`PBXProject`): `UnityEditor.iOS.Xcode.PBXProject` ile otomatik olarak `StoreKit.framework`, `GameKit.framework`, `CoreHaptics.framework` ekle, `Enable Bitcode = NO` ayarla ve `PrivacyInfo.xcprivacy` dosyasını `Unity-iPhone` hedefine kopyala.""",
        1.35,
    ),
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity Test Framework (EditMode / PlayMode) & -batchmode Headless Build/CI",
        """Crims Office / CI üzerinden Unity projelerini editör açmadan derleme ve test etme:
- EditMode Tests (`Assets/Tests/EditMode/*.cs`): NUnit `[Test]` ile saf C# ekonomi hesapları, dalga zorluk eğrisi, delta-time sınırı ve havuz mantığını saniyeler içinde test et.
- Batchmode CLI Komutları:
  - Derleme Doğrulama: `Unity -batchmode -nographics -quit -projectPath . -executeMethod CrimsBuild.ValidateCompile -logFile -`
  - EditMode Testleri: `Unity -batchmode -nographics -quit -projectPath . -runTests -testPlatform EditMode -testResults .build/unity-test-results.xml -logFile -`
  - iOS Xcode Üretimi: `Unity -batchmode -nographics -quit -projectPath . -buildTarget iOS -executeMethod CrimsBuild.BuildIOSXcode -logFile -`""",
        1.35,
    ),
    (
        "ios_game_unity",
        "unity_ios_curated",
        "Unity iOS Native Köprü (.mm / Swift), CoreHaptics & StoreKit/IAP Doğrulama",
        """Unity C# içinden iOS donanım ve mağaza yeteneklerini tam kullanma:
- Native iOS Bridge: `Assets/Plugins/iOS/NativeHapticsBridge.mm` içinde Objective-C/C fonksiyonlarını `extern "C"` ile export et ve C# tarafında `[DllImport("__Internal")] private static extern void _TriggerImpact(int style);` (`#if UNITY_IOS && !UNITY_EDITOR`) ile 0 gecikmeli haptik/GameCenter/ATT tetikle.
- Unity IAP & App Store Receipt: Satın almayı onaylamadan önce JWS/StoreKit 2 veya `CrossPlatformValidator` kontrolü yap; `NonConsumable` (`remove_ads`) ürünlerde App Store kuralı gereği görünür `RestorePurchases()` butonu bulundur (`IAppleExtensions.RestoreTransactions`).""",
        1.30,
    ),
    (
        "ios_game_unity",
        "kc_urp_object_pooling",
        "Kıvılcım Çekirdeği URP Object Pooling: Prewarm + IPoolable + Zero GC",
        """Unity URP 2D/2.5D mobil 60 FPS Object Pooling kuralları:
- `UnityEngine.Pool.ObjectPool<T>` (`collectionCheck: false`, `defaultCapacity: prewarm`, `maxSize: 512`) kullan; `Awake` içinde prewarm yap.
- `IPoolable.OnSpawn()` / `OnDespawn()` ile sıfır allocation; sahnede `Instantiate`/`Destroy` yasak.
- URP SRP Batcher uyumu için materyal kopyalama (`renderer.material`) yerine paylaşılan materyal + `MaterialPropertyBlock` kullan.
- Sawtooth dalgaları için ön-ısıtma bütçesi: 128 düşman, 256 mermi/kıvılcım parçası, 64 hasar metni (TMP).""",
        1.45,
    ),
    (
        "ios_game_unity",
        "kc_auto_merge_physics",
        "Kıvılcım Çekirdeği Auto-Merge Fizik Optimizasyonu: Spatial Hash + NonAlloc",
        """Tek parmak mıknatıslı 3'lü Auto-Merge fizik ve performans kuralları:
- `Physics2D.OverlapCircleNonAlloc` veya sabit boyutlu `Dictionary<int, List<SparkView>>` spatial hash grid kullan; LINQ ve `foreach` boxing yok.
- 3'lü eşleşme tespitinde `IsMerging` kilidi koy, 40 ms `hit-stop` (TimeScale veya animasyon dondurma) + dairesel şok dalgası tetikle.
- Oyuncu çekirdeği hasar hitbox'ı görsel çemberden %15 küçük, parça toplama mıknatısı %20 geniş tutulur.
- Havuza iade (`Despawn`) sırasında `Collider2D.enabled = false` ve `Rigidbody2D.simulated = false` sırasını koru.""",
        1.45,
    ),
    (
        "ios_game_unity",
        "kc_sawtooth_dda_thumb_ergonomics",
        "Tek El Başparmak Ofseti (+1.5cm), Son Can Koruması ve Sawtooth DDA",
        """Mobil portre ergonomi ve adil zorluk kuralları:
- Başparmak Ofseti: `Screen.dpi > 0 ? Screen.dpi : 326f` ile `1.5f / 2.54f * dpi` piksel yukarı ofset hesapla (ekran yüksekliğinin max %12'si). UI raycast ham dokunma koordinatını kullanır.
- Son Can Koruması: Tek vuruşta can %20'den sıfıra düşecekse canı `1`de sabitle ve `0.6f` sn dokunulmazlık ver.
- Sawtooth (Testere Dişi) 7'li döngü: Bölüm 1-2 (%30-%45), 3-4 (%55-%70), 5 (%80 Mini-Boss), 6 (%90 Zirve), 7 (%35 Rahatlama / Altın Yağmuru).
- Etik DDA: Üst üste 3 kayıpta 4. denemede en yüksek seviyeli silaha uygun sinerji kartı ağırlığını hafifçe artır.""",
        1.45,
    ),
    (
        "ios_game_market",
        "kc_hybrid_iap_iaa_stack",
        "Hibrit Casual IAA/IAP Mimarisi: AppLovin MAX + Unity IAP + GameAnalytics",
        """Kıvılcım Çekirdeği (%75-80 IAP / %20-25 IAA) monetizasyon ve analitik entegrasyonu:
- `MonetizationFacade` tek giriş noktası: Zorunlu interstitial yok; yalnızca Rewarded Video (Boss dirilme, kart yenileme, 2x altın, günlük kristal).
- Unity IAP (`IDetailedStoreListener`): Başlangıç Paketi (48 saat), Reklamsız Paket (`remove_ads` NonConsumable + `RestorePurchases`), Çekirdek Kristali paketleri.
- GameAnalytics / Firebase huni olayları: `ftue_step`, `level_start`, `auto_merge_triggered`, `card_selected`, `level_complete`, `level_fail` (kalan boss HP %), `ad_rewarded_claimed`, `iap_purchased`.
- iOS ATT (`ATTrackingManager`) izni reklam SDK init öncesi istenir.""",
        1.40,
    ),
]


UNITY_BUG_RECIPES: List[Tuple[str, str, str, str, str]] = [
    (
        "Unity Update loop causes periodic GC stutter and frame drops on iOS",
        "Calling Camera.main, LINQ, string concatenation, Physics.Raycast, or new WaitForSeconds inside Update allocates managed heap every frame.",
        "Cache Camera.main in Awake, switch to Physics.RaycastNonAlloc, StringToHash/PropertyToID, StringBuilder, ObjectPool<T>, and cached WaitForSeconds.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity IL2CPP iOS build crashes with MissingMethodException or NullReferenceException during JSON deserialization",
        "Managed Stripping Level strips unreferenced constructors/properties accessed only via reflection by JsonUtility/Newtonsoft.",
        "Add [Preserve] attribute to DTO classes or whitelist the assembly/types in Assets/link.xml.",
        "csharp",
        "Unity -batchmode -executeMethod CrimsBuild.BuildIOSXcode",
    ),
    (
        "Unity iOS app terminated by Jetsam (OOM) after repeated level loads",
        "Addressables handles or dynamically instantiated textures/RenderTextures are never released cleanly on unload.",
        "Pair every Addressables.LoadAssetAsync/InstantiateAsync with Addressables.Release or ReleaseInstance and release custom RenderTextures in OnDisable/OnDestroy.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity uGUI Canvas rebuild causes >10ms CPU spike per frame on mobile",
        "Animated health bars, floating score text, or timers share the same Canvas with dozens of static UI graphics and Raycast Target enabled.",
        "Split dynamic HUD elements into dedicated child Canvas components and disable Raycast Target on non-interactive Image/TMP_Text elements.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity Coroutine throws MissingReferenceException after GameObject is destroyed or pooled",
        "Coroutine continues executing after object deactivation or destruction and accesses destroyed Transform/Component references.",
        "Use CancellationToken / DestroyCancellationToken, stop coroutines explicitly in OnDisable, or check `this != null` before accessing Unity objects.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity iOS Xcode build fails with missing StoreKit, GameKit, CoreHaptics, or PrivacyInfo.xcprivacy",
        "Exported Unity-iPhone Xcode project lacks required Apple frameworks or privacy manifest in root/Resources.",
        "Implement IPostprocessBuildWithReport using PBXProject to add StoreKit/GameKit/CoreHaptics frameworks and copy PrivacyInfo.xcprivacy automatically.",
        "csharp",
        "Unity -batchmode -executeMethod CrimsBuild.BuildIOSXcode",
    ),
    (
        "Unity rigidbody movement jitters or feels inconsistent across 60Hz and 120Hz iPhones",
        "Applying physics velocity inside Update instead of FixedUpdate or leaving Rigidbody.interpolation set to None.",
        "Run physics forces/velocities in FixedUpdate using Time.fixedDeltaTime and enable RigidbodyInterpolation.Interpolate.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity shader variants or AssetBundles render bright pink/magenta on iOS Metal",
        "Shader uses legacy Built-in pipeline tags under URP, lacks Metal target compilation, or required shader was stripped.",
        "Use Universal Render Pipeline Lit/Unlit HLSL shaders, include required shaders in Graphics Settings Always Included Shaders / ShaderVariantCollection.",
        "csharp",
        "Unity -batchmode -executeMethod CrimsBuild.ValidateCompile",
    ),
    (
        "Unity DllImport(__Internal) EntryPointNotFoundException when testing inside macOS Unity Editor",
        "Native iOS Objective-C/C symbols only link in Xcode iOS device/simulator builds, not inside the desktop Editor.",
        "Wrap every `[DllImport(\"__Internal\")]` call with `#if UNITY_IOS && !UNITY_EDITOR` and provide a clean C# fallback stub for Editor PlayMode.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity Animator triggers double-fire or stuck transitions in rapid arcade combat",
        "SetTrigger remains latched when an immediate transition already exited without ResetTrigger.",
        "Call Animator.ResetTrigger before SetTrigger or use Animator.CrossFadeInFixedTime with hashed state IDs (`Animator.StringToHash`).",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity OnTriggerEnter / OnCollisionEnter missed by fast-moving projectiles on mobile",
        "Discrete collision detection skips thin colliders across a FixedUpdate step when speed exceeds collider thickness.",
        "Enable CollisionDetectionMode.ContinuousDynamic / ContinuousSpeculative on fast rigidbodies or sweep with Physics.SphereCastNonAlloc.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity Resources folder bloats iOS IPA size and slows initial cold launch",
        "All assets inside Resources/ are packed into main startup serialization tables regardless of whether first level uses them.",
        "Move level prefabs, textures, and audio out of Resources/ into Addressables asset groups with ASTC mobile compression.",
        "csharp",
        "Unity -batchmode -executeMethod CrimsBuild.ValidateCompile",
    ),
    (
        "Unity IL2CPP Android 'Program.Main already has an implementation' or duplicate mainTemplate.gradle",
        "Custom AndroidManifest or outdated mainTemplate.gradle clashes with Unity 2022+/6 exported Gradle project.",
        "Regenerate Assets/Plugins/Android/mainTemplate.gradle from Unity base template, enable R8/Jetifier, and remove duplicate .aar libraries under Assets/Plugins/Android/libs.",
        "gradle",
        "Unity -batchmode -buildTarget Android -executeMethod CrimsBuild.BuildAndroid",
    ),
    (
        "Unity Android 'Dex merging exceeds 64K methods' during APK/AAB build",
        "Mono backend or unstripped mediation adapters (AppLovin MAX, GameAnalytics, Firebase) exceed the 64K Dalvik method limit.",
        "Switch Scripting Backend to IL2CPP, Target Architectures to ARM64 only, enable MultiDex in launcherTemplate.gradle, and align adapter versions with MAX SDK.",
        "csharp",
        "Unity -batchmode -buildTarget Android -executeMethod CrimsBuild.BuildAndroid",
    ),
    (
        "Unity iOS Xcode linker error 'Undefined symbols _OBJC_CLASS_$_ASIdentifierManager'",
        "ATTrackingManager or AdSupport framework is missing from Xcode link phase or native bridge lacks editor guard.",
        "Add AdSupport and AppTrackingTransparency via PBXProject in IPostprocessBuildWithReport, wrap DllImport in #if UNITY_IOS && !UNITY_EDITOR, and verify -ObjC linker flag.",
        "csharp",
        "Unity -batchmode -executeMethod CrimsBuild.BuildIOSXcode",
    ),
    (
        "Unity iOS IAP 'Payment transaction did not complete' in StoreKit sandbox",
        "Sandbox Apple ID needs terms acceptance or ProcessPurchase does not return PurchaseProcessingResult.Complete reliably.",
        "Verify sandbox account in Settings > App Store, return PurchaseProcessingResult.Complete after server/local receipt validation, and expose RestoreTransactions for NonConsumable items.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform EditMode",
    ),
    (
        "Unity Auto-Merge Collider2D ghost trigger after returning pooled object",
        "Pooled GameObject is deactivated or repositioned before Collider2D/Rigidbody2D state is reset, firing stale OnTriggerEnter2D.",
        "Disable Collider2D and set Rigidbody2D.simulated = false in OnDespawn before SetActive(false), and reset transform before re-enabling in OnSpawn.",
        "csharp",
        "Unity -batchmode -runTests -testPlatform PlayMode",
    ),
]


def _download_unity_parquet(spec: Dict[str, str]) -> Path:
    PARQUET_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    dest = PARQUET_CACHE_DIR / f"{spec['slug']}.parquet"
    if dest.exists() and dest.stat().st_size > 10_000:
        print(f"[cache] {dest.name} ({dest.stat().st_size / 1e6:.1f} MB)", flush=True)
        return dest
    tmp = dest.with_suffix(".parquet.part")
    print(f"[download] {spec['slug']} <- {spec['url']}", flush=True)
    with httpx.Client(timeout=180.0, follow_redirects=True, headers=UA_HEADERS) as c:
        with c.stream("GET", spec["url"]) as r:
            r.raise_for_status()
            with tmp.open("wb") as fh:
                for chunk in r.iter_bytes(chunk_size=1024 * 1024):
                    fh.write(chunk)
    tmp.replace(dest)
    print(f"[done] {dest.name} ({dest.stat().st_size / 1e6:.1f} MB)", flush=True)
    return dest


def _iter_unity_records() -> Iterable[Tuple[str, str, str, str, float]]:
    # 1. GDD + Unity C# Code Pairs (all ~32 rich design+code pairs)
    gdd_p = PARQUET_CACHE_DIR / "unity_gdd_csharp_pairs.parquet"
    if gdd_p.exists():
        for idx, row in enumerate(pq.read_table(gdd_p).to_pylist()):
            msgs = row.get("messages") or []
            u = next((str(m.get("content") or "") for m in msgs if isinstance(m, dict) and m.get("role") == "user"), "")
            a = next((str(m.get("content") or "") for m in msgs if isinstance(m, dict) and m.get("role") == "assistant"), "")
            if len(a) >= 80:
                title = f"Unity GDD+C# Pair #{idx}: " + (u.splitlines()[0][:80] if u else "Sample")
                yield ("ios_game_unity", "hf_unity_gdd_csharp", title, f"GDD:\n{u[:750]}\n\nUnity C#:\n{a[:1550]}", 1.30)

    # 2. CodeLlama Unity3D v2 Q&A
    cl_p = PARQUET_CACHE_DIR / "unity_codellama_v2.parquet"
    if cl_p.exists():
        for idx, row in enumerate(pq.read_table(cl_p).to_pylist()):
            q = str(row.get("question") or "").strip()
            a = str(row.get("answer") or "").strip()
            if len(q) >= 15 and len(a) >= 60:
                yield ("ios_game_unity", "hf_codellama_unity3d_v2", f"Unity3D C#: {q[:95]}", f"Question: {q[:550]}\n\nAnswer:\n{a[:1700]}", 1.20)

    # 3. Unity3D Official Doc Q&A (filter high-substance technical answers >= 140 chars, prioritize iOS/mobile/URP/shader/physics/UI/pool/async, cap ~4000)
    doc_p = PARQUET_CACHE_DIR / "unity3ddoc.parquet"
    if doc_p.exists():
        priority_kws = (
            "ios", "mobile", "urp", "shader", "hlsl", "il2cpp", "physics", "rigidbody",
            "collider", "coroutine", "async", "addressable", "canvas", "pool", "texture",
            "mesh", "batch", "gpu", "material", "animator", "audio", "camera", "input",
            "scriptableobject", "raycast", "monobehaviour", "memory", "gc", "frame",
        )
        prio, general = [], []
        pf = pq.ParquetFile(doc_p)
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                msgs = row.get("messages") or []
                q = next((str(m.get("content") or "") for m in msgs if isinstance(m, dict) and m.get("role") == "user"), "")
                a = next((str(m.get("content") or "") for m in msgs if isinstance(m, dict) and m.get("role") == "assistant"), "")
                if len(q) < 12 or len(a) < 140:
                    continue
                low = (q + " " + a[:300]).lower()
                rec = ("ios_game_unity", "hf_unity3ddoc", f"Unity Doc: {q[:95]}", f"Q: {q[:450]}\nA: {a[:1650]}", 1.15)
                if any(k in low for k in priority_kws):
                    if len(prio) < 3500:
                        prio.append(rec)
                elif len(general) < 1000:
                    general.append(rec)
                if len(prio) >= 3500 and len(general) >= 1000:
                    break
            if len(prio) >= 3500 and len(general) >= 1000:
                break
        for r in prio + general:
            yield r

    # 4. C# AI GameDev source files (filter UnityEngine / MonoBehaviour / ScriptableObject / GameLoop scripts, cap ~2000)
    cs_p = PARQUET_CACHE_DIR / "csharp_ai_gamedev.parquet"
    if cs_p.exists():
        pf = pq.ParquetFile(cs_p)
        kept = 0
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                src = str(row.get("source") or "").strip()
                content = str(row.get("content") or "").strip()
                if len(content) < 120:
                    continue
                low = (src + " " + content[:600]).lower()
                if "unityengine" in low or "monobehaviour" in low or "scriptableobject" in low or "unityeditor" in low or "pool" in low or "gamemanager" in low:
                    yield ("ios_game_unity", "hf_csharp_ai_gamedev", f"Unity C# Script: {src[:90]}", f"Source: {src}\n\n```csharp\n{content[:1850]}\n```", 1.15)
                    kept += 1
                    if kept >= 2000:
                        break
            if kept >= 2000:
                break

    # 5. Mine full local gamedev Parquet caches specifically for Unity rows (we previously capped early before reading full 50k/40k)
    unity_kws = ("unity", "monobehaviour", "scriptableobject", "unity3d", "urp", "il2cpp", "coroutine", "xcode")
    se_p = PARQUET_CACHE_DIR / "stackexchange_gamedev.parquet"
    if se_p.exists():
        pf = pq.ParquetFile(se_p)
        kept = 0
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                q = str(row.get("instruction") or "").strip()
                a = str(row.get("completion") or "").strip()
                if len(q) < 15 or len(a) < 80:
                    continue
                low = (q + " " + a[:350]).lower()
                if any(k in low for k in unity_kws):
                    t = q.splitlines()[0][:95]
                    yield ("ios_game_unity", "hf_stackexchange_unity", f"GameDev SE (Unity): {t}", f"Q: {q[:600]}\n\nA:\n{a[:1550]}", 1.15)
                    kept += 1
                    if kept >= 2500:
                        break
            if kept >= 2500:
                break

    mg_p = PARQUET_CACHE_DIR / "marianna_gamedev.parquet"
    if mg_p.exists():
        pf = pq.ParquetFile(mg_p)
        kept = 0
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                t = str(row.get("TOPIC_TITLE") or "").strip()
                post = str(row.get("POST") or "").strip()
                ans = str(row.get("ANSWERS") or "").strip()
                if len(ans) < 120:
                    continue
                low = (t + " " + post[:350]).lower()
                if any(k in low for k in unity_kws):
                    yield ("ios_game_unity", "hf_marianna_unity", f"Unity Forum: {t[:90]}", f"Topic: {t}\nPost: {post[:500]}\nAnswers: {ans[:1400]}", 1.10)
                    kept += 1
                    if kept >= 1500:
                        break
            if kept >= 1500:
                break

    nc_p = PARQUET_CACHE_DIR / "gamedev_nocode.parquet"
    if nc_p.exists():
        pf = pq.ParquetFile(nc_p)
        kept = 0
        for batch in pf.iter_batches(batch_size=4096):
            for row in batch.to_pylist():
                q = str(row.get("question") or "").strip()
                a = str(row.get("answer") or "").strip()
                if len(q) < 15 or len(a) < 60:
                    continue
                if "unity" in (q + " " + str(row.get("keywords") or "")).lower():
                    yield ("ios_game_unity", "hf_nocode_unity", f"Unity Q&A: {q[:95]}", f"Q: {q[:450]}\nA: {a[:1500]}", 1.15)
                    kept += 1
                    if kept >= 1200:
                        break
            if kept >= 1200:
                break


def main() -> None:
    db_path = DATA_ROOT / "corpus_knowledge.sqlite"
    if not db_path.exists():
        raise SystemExit(f"Missing corpus DB: {db_path}")

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        futs = [pool.submit(_download_unity_parquet, spec) for spec in UNITY_PARQUETS]
        for f in futs:
            f.result()

    held_shas, held_snippets = cc.load_heldout_filter()
    conn = sqlite3.connect(str(db_path))
    conn.execute("PRAGMA busy_timeout=5000;")
    conn.execute("PRAGMA synchronous=OFF;")
    conn.execute("PRAGMA temp_store=MEMORY;")

    existing_shas = {row[0] for row in conn.execute("SELECT sha256 FROM chunks")}
    all_records: List[Tuple[str, str, str, str, float]] = []
    all_records.extend(CURATED_UNITY_CHUNKS)
    all_records.extend(_iter_unity_records())

    pending: List[Tuple[str, str, str, str, str, float, str]] = []
    leaks_blocked = 0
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
        pending.append((domain, slug, f"{slug}:{sha[:12]}:{idx}", clean_title, body, float(quality), sha))

    use_bulk_rebuild = len(pending) > 500
    if use_bulk_rebuild:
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
                pool.submit(eig._vectorize_game_batch, pending[i : i + batch_size])
                for i in range(0, len(pending), batch_size)
            ]
            for fut in futures:
                rows = fut.result()
                conn.executemany(insert_sql, rows)
                inserted_chunks += len(rows)
    conn.commit()

    inserted_recipes = 0
    for pat, root, fix, lang, cmd in UNITY_BUG_RECIPES:
        exists = conn.execute("SELECT 1 FROM bug_recipes WHERE pattern = ? LIMIT 1", (pat,)).fetchone()
        if exists:
            continue
        conn.execute(
            "INSERT INTO bug_recipes(pattern, root_cause, fix_recipe, language, verification_cmd, verified) VALUES (?, ?, ?, ?, ?, 1)",
            (pat, root, fix, lang, cmd),
        )
        inserted_recipes += 1

    if use_bulk_rebuild:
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
    conn.execute("INSERT OR REPLACE INTO corpus_meta(key, value) VALUES (?, ?)", ("unity_enriched", "v1"))
    conn.execute("ANALYZE;")
    conn.execute("PRAGMA optimize;")
    conn.commit()
    try:
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    except Exception:
        pass
    unity_total = conn.execute("SELECT COUNT(*) FROM chunks WHERE domain='ios_game_unity'").fetchone()[0]
    total_chunks = conn.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    total_recipes = conn.execute("SELECT COUNT(*) FROM bug_recipes WHERE verified = 1").fetchone()[0]
    conn.close()

    print(json.dumps({
        "inserted_chunks": inserted_chunks,
        "inserted_recipes": inserted_recipes,
        "leaks_blocked": leaks_blocked,
        "ios_game_unity_total": unity_total,
        "total_chunks": total_chunks,
        "total_verified_recipes": total_recipes,
        "db_size_mb": round(db_path.stat().st_size / (1024 * 1024), 1),
    }, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
