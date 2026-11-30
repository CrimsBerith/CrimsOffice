import Foundation
import SwiftUI

extension OfficeEngine {

    // MARK: - Multi-Agent Orchestrator (Blackboard + Swarms + Debate + Sprint + Build Gate)

    func runOfficePipeline(
        goal: String,
        participantIds: [UUID],
        mode: PipelineMode,
        debateRounds: Int = 2,
        swarmTopology: SwarmsTopology = .auto,
        swarmMaxLoops: Int = 1,
        rearrangeFlow: String = ""
    ) {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunningPipeline, !trimmed.isEmpty, !participantIds.isEmpty else { return }

        let pToken = UUID()
        pipelineToken = pToken
        isRunningPipeline = true
        lastPipelineOutputs = []
        lastBuildVerification = nil
        blackboard.clear()
        blackboard.write(key: "goal", value: trimmed, authorAgent: "Kullanıcı")
        pipelineStatusText = mode == .swarms
            ? "Swarms (\(swarmTopology.rawValue)) oturumu hazırlanıyor..."
            : "Ajanlar toplantı odasında toplanıyor..."
        log(.info, source: "Ofis Görevi", "Başlatıldı: \(mode.rawValue) (\(participantIds.count) ajan)")

        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.pipelineToken == pToken {
                    self.isRunningPipeline = false
                    self.pipelineTask = nil
                    self.pipelineToken = nil
                    self.recallAllAgentsToDesks()
                }
            }

            let editIdsBefore = Set(self.fileEdits.map(\.id))
            var swarmEditedPaths: [String] = []

            switch mode {
            case .swarms:
                swarmEditedPaths = await self.runSwarmsOrchestration(
                    goal: trimmed,
                    participantIds: participantIds,
                    topology: swarmTopology,
                    maxLoops: max(1, min(6, swarmMaxLoops)),
                    rearrangeFlow: rearrangeFlow
                )
            case .debate:
                await self.runLiveDebate(goal: trimmed, participantIds: participantIds, rounds: max(2, min(4, debateRounds)))
            case .projectSprint:
                await self.runAutonomousProjectSprint(goal: trimmed, participantIds: participantIds)
            case .sequential:
                var ctx = "ANA HEDEF:\n\(trimmed)"
                var prevId: UUID? = nil
                for (step, id) in participantIds.enumerated() {
                    if Task.isCancelled { break }
                    guard let a = self.agents.first(where: { $0.id == id }) else { continue }
                    if let pId = prevId {
                        self.showBeam(from: pId, to: id, label: "➡️ Devir", accentHex: a.accentHex, duration: 5.0)
                    }
                    self.pipelineStatusText = "Adım \(step + 1)/\(participantIds.count): \(a.name) çalışıyor..."
                    let p = step == 0
                        ? "OFİS GÖREVİ:\n\(trimmed)"
                        : "OFİS GÖREVİ (Adım \(step + 1)):\n\(ctx)\n\nRolün (\(a.title)) kapsamında görevi bir sonraki aşamaya taşı."
                    if let out = await self.executeTurn(agentId: id, prompt: p, zone: .meetingRoom) {
                        self.lastPipelineOutputs.append((a.name, a.title, a.modelId, out))
                        self.blackboard.write(key: "seq:\(a.name)", value: out, authorAgent: a.name)
                        self.recordDialogue(from: a, toName: "Ekip", content: String(out.prefix(260)), kind: .handoff)
                        ctx += "\n\n--- \(a.name) ÇIKTISI ---\n\(String(out.prefix(2400)))"
                    }
                    prevId = id
                }
            case .parallel:
                self.pipelineStatusText = "\(participantIds.count) ajan paralel çalışıyor..."
                await withTaskGroup(of: (UUID, String?).self) { group in
                    for id in participantIds {
                        group.addTask { @MainActor in
                            let out = await self.executeTurn(agentId: id, prompt: "PARALEL OFİS GÖREVİ:\n\(trimmed)", zone: .meetingRoom)
                            return (id, out)
                        }
                    }
                    for await (id, out) in group {
                        if let out, let a = self.agents.first(where: { $0.id == id }) {
                            self.lastPipelineOutputs.append((a.name, a.title, a.modelId, out))
                            self.blackboard.write(key: "parallel:\(a.name)", value: out, authorAgent: a.name)
                            self.recordDialogue(from: a, toName: "Ekip", content: String(out.prefix(220)), kind: .debate)
                        }
                    }
                }
            }

            let newEdits = self.fileEdits.filter { !editIdsBefore.contains($0.id) && !$0.rolledBack }.map(\.relativePath)
            let combinedEdited = newEdits + swarmEditedPaths
            if !Task.isCancelled && mode != .projectSprint && !combinedEdited.isEmpty {
                await self.verifyPipelineBuildGate(label: mode.rawValue, editedPaths: combinedEdited)
            }

            if !Task.isCancelled && self.autoSelfImprove && !self.lastPipelineOutputs.isEmpty {
                await self.distillLessonFromRecentWork(topic: trimmed, outputs: self.lastPipelineOutputs)
            }

            if Task.isCancelled {
                self.pipelineStatusText = "Görev durduruldu."
            } else {
                self.pipelineStatusText = "Görev tamamlandı (\(self.lastPipelineOutputs.count) çıktı)."
            }
        }
    }

    private func verifyPipelineBuildGate(label: String, editedPaths: [String]) async {
        guard autoVerifyBuild,
              let verifyCmd = PowerShellTools.combinedVerifyCommand(
                baseCommand: PowerShellTools.detectBuildCommand(workspacePath: workspacePath, customOverride: customBuildCommand),
                editedPaths: editedPaths,
                workspacePath: workspacePath
              ) else { return }
        pipelineStatusText = "Build Gate (\(label)): `\(verifyCmd)` doğrulanıyor..."
        let res = await PowerShellTools.runCommand(verifyCmd, workspacePath: workspacePath, wrapWithRTK: enableRTKProxy)
        if res.succeeded {
            lastBuildVerification = (true, "✅ `\(verifyCmd)` (\(label)) hatasız geçti!")
            log(.success, source: "Build Gate", "✅ \(label): `\(verifyCmd)` geçti.")
        } else {
            lastBuildVerification = (false, "⚠️ `\(verifyCmd)` (\(label)) başarısız")
            log(.warning, source: "Build Gate", "⚠️ \(label): `\(verifyCmd)` başarısız.")
        }
    }

    @discardableResult
    private func runSwarmsOrchestration(
        goal: String,
        participantIds: [UUID],
        topology: SwarmsTopology,
        maxLoops: Int,
        rearrangeFlow: String
    ) async -> [String] {
        let participants = participantIds.compactMap { id in agents.first(where: { $0.id == id }) }
        guard !participants.isEmpty else { return [] }

        for (idx, a) in participants.enumerated() {
            if let ai = agents.firstIndex(where: { $0.id == a.id }) {
                withAnimation(.spring(response: 0.75, dampingFraction: 0.8)) {
                    let angle = Double(idx) * (2.0 * Double.pi / Double(max(1, participants.count)))
                    agents[ai].currentPosition = Point2D(x: 0.50 + cos(angle) * 0.125, y: 0.50 + sin(angle) * 0.082)
                    agents[ai].currentZone = .meetingRoom
                    agents[ai].status = .collaborating
                    agents[ai].statusBubble = "🐝 Swarms (\(topology.rawValue))"
                }
            }
        }

        pipelineStatusText = "Swarms Daemon doğrulanıyor..."
        let boot = await SwarmsRuntimeService.ensureDaemonRunning(workspacePath: workspacePath)
        swarmsHealth = boot.health
        syncSwarmsConnectorState(online: boot.online, health: boot.health, message: boot.message)

        guard boot.online else {
            log(.warning, source: "Swarms", "Daemon erişilemedi (\(boot.message)); yerel Swift akışına geçiliyor.")
            pipelineStatusText = "Swarms çevrimdışı; yerel çoklu ajan akışına geçildi..."
            if participants.count >= 2 && (topology == .debateWithJudge || topology == .groupChat || topology == .roundRobin) {
                await runLiveDebate(goal: goal, participantIds: participantIds, rounds: 2)
            } else {
                for id in participantIds {
                    if Task.isCancelled { break }
                    if let a = agents.first(where: { $0.id == id }),
                       let out = await executeTurn(agentId: id, prompt: "SWARMS YEDEK GÖREVİ:\n\(goal)", zone: .meetingRoom) {
                        lastPipelineOutputs.append((a.name, a.title, a.modelId, out))
                        blackboard.write(key: "swarms-fallback:\(a.name)", value: out, authorAgent: a.name)
                    }
                }
            }
            return []
        }

        if participants.count >= 2 {
            for i in 0..<(participants.count - 1) {
                showBeam(from: participants[i].id, to: participants[i + 1].id, label: "🐝 \(topology.rawValue)", accentHex: participants[i].accentHex, duration: 6.0)
            }
        }

        pipelineStatusText = "🐝 Swarms (\(topology.rawValue)) çalışıyor (\(participants.count) ajan)..."
        let payloads = SwarmsRuntimeService.buildAgentPayloads(
            agents: participants,
            providers: providers,
            providerStatuses: providerStatuses,
            providerCooldowns: providerCooldowns,
            modelMetrics: modelMetrics,
            enableLocalTools: enableLocalTools
        )
        let trimmedFlow = rearrangeFlow.trimmingCharacters(in: .whitespacesAndNewlines)
        let ragHits = await memoryService.searchMemoryNeuralReranked(
            query: goal,
            workspacePath: workspacePath,
            limit: 4,
            authToken: SwarmsRuntimeService.loadOrCreateAuthToken()
        )
        let req = SwarmsRunRequestPayload(
            task: goal,
            swarmType: topology.rawValue,
            maxLoops: maxLoops,
            rearrangeFlow: (topology == .agentRearrange && !trimmedFlow.isEmpty) ? trimmedFlow : nil,
            workspacePath: workspacePath,
            allowLocalEdits: allowFileWrites,
            agents: payloads,
            director: payloads.first,
            retryPolicy: SwarmsRetryPolicy(maxRetries: 3, initialDelay: 1.0, multiplier: 2.0),
            blackboardSummary: blackboard.snapshotSummary(),
            ragSnippets: ragHits.map { "[\($0.source)] \(String($0.snippet.prefix(500)))" },
            budgetMaxUSD: budgetPolicy.maxTaskUSD,
            enableZDR: enableZDR
        )

        do {
            let res = try await SwarmsRuntimeService.runSwarm(req)
            if Task.isCancelled { return [] }
            lastSwarmsTelemetry = res.telemetry
            recordSwarmsTelemetry(res.telemetry)
            await refreshSwarmsStatus()

            for edited in res.editedFiles {
                appendFileEditRecord(FileEditRecord(
                    agentName: "Swarms (\(res.swarmType))",
                    relativePath: edited,
                    backupPath: "",
                    wasNewFile: false,
                    summary: "Swarms runtime düzenlemesi"
                ))
            }
            for item in res.artifacts {
                let block = "```\(item.kind)\n\(item.source)\n```"
                _ = registerArtifacts(from: block, agentName: item.agentName.isEmpty ? "Swarms" : item.agentName, messageId: nil)
            }
            _ = registerArtifacts(from: res.finalOutput, agentName: "Swarms", messageId: nil)

            if res.steps.isEmpty && !res.finalOutput.isEmpty {
                let lead = participants[0]
                lastPipelineOutputs.append((lead.name, "Swarms · \(res.swarmType)", lead.modelId, res.finalOutput))
                blackboard.write(key: "swarms:\(lead.name)", value: res.finalOutput, authorAgent: lead.name)
                recordDialogue(from: lead, toName: "Swarms", content: String(res.finalOutput.prefix(260)), kind: .debate)
                incrementCompletedTasks(for: lead.id)
            } else {
                var prevAgentId: UUID? = nil
                for step in res.steps {
                    let matched = participants.first(where: { $0.name.lowercased() == step.agentName.lowercased() })
                    let modelLabel = step.model.isEmpty ? (matched?.modelId ?? "swarms") : step.model
                    lastPipelineOutputs.append((step.agentName, "\(step.role) · \(res.swarmType)", modelLabel, step.output))
                    blackboard.write(key: "swarms:\(step.agentName)", value: step.output, authorAgent: step.agentName)
                    _ = registerArtifacts(from: step.output, agentName: step.agentName, messageId: nil)
                    if let matched {
                        incrementCompletedTasks(for: matched.id)
                        recordDialogue(from: matched, toName: "Swarms (\(res.swarmType))", content: String(step.output.prefix(260)), kind: .debate)
                        if let prev = prevAgentId, prev != matched.id {
                            showBeam(from: prev, to: matched.id, label: "🐝 Devir", accentHex: matched.accentHex, duration: 4.5)
                        }
                        prevAgentId = matched.id
                    } else {
                        recordDialogue(from: nil, toName: step.agentName, content: String(step.output.prefix(260)), kind: .debate)
                    }
                }
            }
            if res.usageUSD > 0 || res.totalCachedTokens > 0 {
                log(.info, source: "Swarms", "💰 Maliyet: $\(String(format: "%.4f", res.usageUSD)) | Cached token: \(res.totalCachedTokens)")
            }
            log(.success, source: "Swarms", "\(res.swarmType) tamamlandı (\(res.durationMs) ms, \(res.steps.count) adım, \(res.editedFiles.count) dosya).")
            return res.editedFiles
        } catch {
            if Task.isCancelled { return [] }
            log(.warning, source: "Swarms", "Çalıştırma hatası (\(error.localizedDescription)); yerel Swift tartışmasına geçiliyor.")
            pipelineStatusText = "Swarms hatası sonrası yerel yedek akış çalışıyor..."
            await runLiveDebate(goal: goal, participantIds: participantIds, rounds: 2)
            return []
        }
    }

    private func runLiveDebate(goal: String, participantIds: [UUID], rounds: Int) async {
        var transcript = "TOPLANTI KONUSU: \(goal)"
        var lastSpeakerId: UUID? = nil
        let effectiveRounds = participantIds.count < 2 ? 1 : rounds
        if participantIds.count < 2 {
            log(.warning, source: "Toplantı", "Tartışma modu için en az 2 ajan önerilir; tek ajan derin analizi çalıştırılıyor.")
        }

        for round in 1...effectiveRounds {
            for id in participantIds {
                if Task.isCancelled { return }
                guard let a = agents.first(where: { $0.id == id }) else { continue }
                pipelineStatusText = "Tur \(round)/\(effectiveRounds) — \(a.emoji) \(a.name) söz aldı..."
                if let prev = lastSpeakerId, prev != id {
                    showBeam(from: prev, to: id, label: "🗣️ Tur \(round)", accentHex: a.accentHex, duration: 5.5)
                }

                let prompt: String
                if effectiveRounds == 1 {
                    prompt = "TEK AJAN MİMARİ DEĞERLENDİRMESİ\nKonu: \(goal)\n\nRolün (\(a.title)) kapsamında artıları, eksileri, riskleri ve kesin teknik kararı 4 aşamalı raporda sun."
                } else if round == 1 && lastSpeakerId == nil {
                    prompt = "CANLI EKİP TARTIŞMASI (Tur 1/\(effectiveRounds))\nKonu: \(goal)\n\nAçılış görüşünü ve somut teknik önerini kısa, net ve tartışmaya açık biçimde sun."
                } else if round == effectiveRounds {
                    prompt = "CANLI EKİP TARTIŞMASI (Final Turu \(round)/\(effectiveRounds))\n\(transcript)\n\nDiğer ekip arkadaşlarının argümanlarını değerlendir, çelişkileri çöz ve kendi rolün (\(a.title)) açısından nihai uzlaşma kararını yaz."
                } else {
                    prompt = "CANLI EKİP TARTIŞMASI (Tur \(round)/\(effectiveRounds))\n\(transcript)\n\nÖnceki konuşmacılara doğrudan isim vererek yanıt ver: katıldığın ve itiraz ettiğin noktaları, riskleri ve daha iyi alternatifi belirt."
                }

                if let out = await executeTurn(agentId: id, prompt: prompt, zone: .meetingRoom) {
                    lastPipelineOutputs.append(("\(a.name) (Tur \(round))", a.title, a.modelId, out))
                    blackboard.write(key: "debate:\(a.name):r\(round)", value: out, authorAgent: a.name)
                    recordDialogue(from: a, toName: "Toplantı Odası", content: String(out.prefix(280)), kind: .debate)
                    transcript += "\n\n[\(a.name) — \(a.title) (Tur \(round))]:\n\(String(out.prefix(2000)))"
                    transcript = ContextCompactor.compactDebateTranscript(transcript, goal: goal, maxChars: 12_000)
                    lastSpeakerId = id
                }
            }
        }
    }

    @MainActor
    func resumeAutonomousSprint() {
        guard !isRunningPipeline,
              let session = activeSprintSession,
              session.status == .paused || session.status == .failed,
              !agents.isEmpty else { return }

        var ids = agents.prefix(4).map(\.id)
        if !ids.contains(session.agentId), agents.contains(where: { $0.id == session.agentId }) {
            ids.insert(session.agentId, at: 0)
        }

        let pToken = UUID()
        pipelineToken = pToken
        isRunningPipeline = true
        lastPipelineOutputs = []
        pipelineStatusText = "Duraklatılmış sprint (Faz \(max(1, session.currentIteration))/4) sürdürülüyor..."
        log(.info, source: "Sprint Kurtarma", "Faz \(max(1, session.currentIteration))/4'ten devam ediliyor.")

        pipelineTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.pipelineToken == pToken {
                    self.isRunningPipeline = false
                    self.pipelineTask = nil
                    self.pipelineToken = nil
                    self.recallAllAgentsToDesks()
                }
            }
            await self.runAutonomousProjectSprint(
                goal: session.goal,
                participantIds: ids,
                startFromIteration: max(1, session.currentIteration),
                resumeSessionId: session.id,
                initialContext: session.snapshotContext.isEmpty ? nil : session.snapshotContext
            )
            if !Task.isCancelled {
                self.pipelineStatusText = "Kurtarılan sprint tamamlandı (\(self.lastPipelineOutputs.count) çıktı)."
            }
        }
    }

    private func runAutonomousProjectSprint(
        goal: String,
        participantIds: [UUID],
        startFromIteration: Int = 1,
        resumeSessionId: UUID? = nil,
        initialContext: String? = nil
    ) async {
        let archCandidate = participantIds.first(where: { pid in
            guard let a = agents.first(where: { $0.id == pid }) else { return false }
            let n = a.name.lowercased(), t = a.title.lowercased()
            return n.contains("atlas") || n.contains("mimar") || t.contains("mimar") || t.contains("architect")
        }) ?? participantIds[0]

        let coderCandidate = participantIds.first(where: { pid in
            guard pid != archCandidate, let a = agents.first(where: { $0.id == pid }) else { return false }
            let n = a.name.lowercased(), t = a.title.lowercased()
            return n.contains("kod") || t.contains("yazılım") || t.contains("geliştirici") || t.contains("developer") || t.contains("swift")
        }) ?? (participantIds.first(where: { $0 != archCandidate }) ?? archCandidate)

        let auditorCandidate = participantIds.first(where: { pid in
            guard pid != archCandidate && pid != coderCandidate, let a = agents.first(where: { $0.id == pid }) else { return false }
            let n = a.name.lowercased(), t = a.title.lowercased()
            return n.contains("denet") || n.contains("kalkan") || t.contains("denet") || t.contains("güvenlik") || t.contains("audit") || t.contains("qa")
        }) ?? (participantIds.last ?? archCandidate)

        let architectId = archCandidate
        let coderId = coderCandidate
        let auditorId = auditorCandidate

        let coderAgent = agents.first(where: { $0.id == coderId })
        let coderName = coderAgent?.name ?? "Geliştirici"

        var sprintContext = initialContext ?? "PROJE SPRINT HEDEFİ:\n\(goal)\nAktif Klasör: \(workspacePath)"
        activeSprintSession = AutonomousSprintSession(
            id: resumeSessionId ?? UUID(),
            agentId: coderId,
            goal: goal,
            currentIteration: max(1, min(4, startFromIteration)),
            maxIterations: 4,
            status: .running,
            lastUpdate: Date(),
            snapshotContext: String(sprintContext.prefix(6000))
        )
        saveConfig()

        func checkpointSprint(iteration: Int, status: AutonomousSprintSession.SessionStatus) {
            activeSprintSession?.currentIteration = iteration
            activeSprintSession?.status = status
            activeSprintSession?.lastUpdate = Date()
            activeSprintSession?.snapshotContext = String(sprintContext.prefix(6000))
            saveConfig()
        }

        if startFromIteration <= 1, let arch = agents.first(where: { $0.id == architectId }) {
            pipelineStatusText = "1/4 Mimari Plan: \(arch.name) projeyi inceliyor..."
            let p1 = "\(sprintContext)\n\nGerekirse `list_dir` veya `read_file` kullanarak proje yapısını kontrol et. Değişecek dosyaları ve kesin uygulama adımlarını çıkar."
            if let out1 = await executeTurn(agentId: architectId, prompt: p1, zone: .meetingRoom) {
                lastPipelineOutputs.append((arch.name, "1. Mimari Plan", arch.modelId, out1))
                blackboard.write(key: "sprint:architect_plan", value: out1, authorAgent: arch.name)
                recordDialogue(from: arch, toName: coderName, content: "Plan hazır: " + String(out1.prefix(220)), kind: .handoff)
                sprintContext += "\n\n--- MİMARİ PLAN (\(arch.name)) ---\n\(String(out1.prefix(2600)))"
                checkpointSprint(iteration: 2, status: .running)
            }
        }
        if Task.isCancelled { checkpointSprint(iteration: max(1, startFromIteration), status: .paused); return }

        if startFromIteration <= 2, let coder = coderAgent {
            if architectId != coderId {
                showBeam(from: architectId, to: coderId, label: "📐 Plan → Kod", accentHex: coder.accentHex, duration: 5.5)
            }
            pipelineStatusText = "2/4 Geliştirme: \(coder.name) \(allowFileWrites ? "kodu uyguluyor..." : "yama önerisi hazırlıyor...")"
            let p2 = allowFileWrites
                ? "\(sprintContext)\n\n[FAZ 2 — GELİŞTİRME ROLÜ]\nPlanı uygula. Dosya düzenlemesi gerekiyorsa `patch_file` veya `write_file` aracını kullan (her değişiklik otomatik yedeklenir)."
                : "\(sprintContext)\n\n[FAZ 2 — SALT-OKUNUR ÖNERİ MODU]\nDosya yazma izni kapalı olduğu için dosyalara yazma yapmadan yalnızca doğrulanmış kod yama önerisi sun."
            if let out2 = await executeTurn(agentId: coderId, prompt: p2, zone: .desk) {
                lastPipelineOutputs.append((coder.name, allowFileWrites ? "2. Uygulama" : "2. Yama Önerisi", coder.modelId, out2))
                blackboard.write(key: "sprint:implementation", value: out2, authorAgent: coder.name)
                recordDialogue(from: coder, toName: "Ekip", content: "Uygulama tamam: " + String(out2.prefix(220)), kind: .handoff)
                sprintContext += "\n\n--- KOD UYGULAMASI (\(coder.name)) ---\n\(String(out2.prefix(2600)))"
                checkpointSprint(iteration: 3, status: .running)
            }
        }
        if Task.isCancelled { checkpointSprint(iteration: max(2, startFromIteration), status: .paused); return }

        if startFromIteration <= 3, autoVerifyBuild, let buildCmd = PowerShellTools.detectBuildCommand(workspacePath: workspacePath, customOverride: customBuildCommand) {
            var attempt = 0
            while attempt <= 2 {
                if Task.isCancelled { checkpointSprint(iteration: 3, status: .paused); return }
                let label = attempt == 0 ? "İlk Kontrol" : "Onarım Sonrası \(attempt)/2"
                pipelineStatusText = "3/4 Doğrulama: `\(buildCmd)` çalıştırılıyor (\(label))..."
                let buildRes = await PowerShellTools.runCommand(buildCmd, workspacePath: workspacePath, wrapWithRTK: enableRTKProxy)
                if Task.isCancelled { checkpointSprint(iteration: 3, status: .paused); return }
                if buildRes.succeeded {
                    lastBuildVerification = (true, "✅ `\(buildCmd)` hatasız geçti!")
                    log(.success, source: "Build Gate", "`\(buildCmd)` başarılı.")
                    blackboard.write(key: "sprint:build_gate", value: "PASSED: \(buildCmd)", authorAgent: "Build Gate")
                    recordDialogue(from: nil, toName: "Ekip", content: "✅ Derleme/Test geçti: `\(buildCmd)`", kind: .buildFix)
                    sprintContext += "\n\n--- BUILD DOĞRULAMA: BAŞARILI (`\(buildCmd)`) ---"
                    checkpointSprint(iteration: 4, status: .running)
                    break
                } else {
                    lastBuildVerification = (false, "⚠️ `\(buildCmd)` hata verdi (\(label))")
                    if !allowFileWrites {
                        log(.warning, source: "Build Gate", "Derleme hatası tespit edildi; dosya yazma kapalı olduğu için otomatik onarım atlandı.")
                        sprintContext += "\n\n--- BUILD HATASI (Salt-okunur mod) ---\n\(buildRes.output.prefix(2500))"
                        break
                    }
                    if attempt == 2 {
                        sprintContext += "\n\n--- BUILD HATASI (2 onarım sonrası) ---\n\(buildRes.output.prefix(2500))"
                        break
                    }
                    log(.warning, source: "Build Gate", "Hata tespit edildi, \(coderName)'ye otomatik onarım \(attempt + 1)/2 gönderiliyor...")
                    if let coder = coderAgent {
                        showBeam(from: auditorId, to: coderId, label: "🔧 Onarım #\(attempt + 1)", accentHex: "#EF4444", duration: 5.0)
                        recordDialogue(from: nil, toName: coder.name, content: "Build hatası yakalandı, otomatik onarım \(attempt + 1)/2 başlatıldı.", kind: .buildFix)
                        let fixPrompt = "OTOMATİK ONARIM (Deneme \(attempt + 1)/2)\n`\(buildCmd)` komutu şu hatayla başarısız oldu:\n```\n\(buildRes.output.prefix(3500))\n```\nKök nedeni bul ve `patch_file` / `write_file` ile hatayı düzelt."
                        if let fixOut = await executeTurn(agentId: coderId, prompt: fixPrompt, zone: .desk) {
                            lastPipelineOutputs.append((coder.name, "Otomatik Onarım #\(attempt + 1)", coder.modelId, fixOut))
                        }
                    }
                    attempt += 1
                }
            }
        }
        if Task.isCancelled { checkpointSprint(iteration: 3, status: .paused); return }

        if let auditor = agents.first(where: { $0.id == auditorId }) {
            if coderId != auditorId {
                showBeam(from: coderId, to: auditorId, label: "🛡️ Audit", accentHex: auditor.accentHex, duration: 5.0)
            }
            pipelineStatusText = "4/4 Denetim: \(auditor.name) son kontrolü yapıyor..."
            let p4 = "\(sprintContext)\n\n[FAZ 4 — GÜVENLİK & KALİTE DENETİMİ]\nYapılan değişiklikleri ve doğrulama sonucunu denetle. Kalan riskleri veya onay durumunu net yaz."
            if let out4 = await executeTurn(agentId: auditorId, prompt: p4, zone: .meetingRoom) {
                lastPipelineOutputs.append((auditor.name, "4. Güvenlik & Kalite Denetimi", auditor.modelId, out4))
                blackboard.write(key: "sprint:audit", value: out4, authorAgent: auditor.name)
                recordDialogue(from: auditor, toName: "Ekip", content: "Denetim: " + String(out4.prefix(220)), kind: .debate)
            }
        }
        checkpointSprint(iteration: 4, status: .completed)
    }
}
