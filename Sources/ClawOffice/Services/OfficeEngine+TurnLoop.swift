import Foundation
import SwiftUI

extension OfficeEngine {

    // MARK: - Direct Execution + Multi-Step Tools + Inter-Agent Delegation (Loop Guarded)

    func performDelegation(
        fromAgentId agentId: UUID,
        callerName: String,
        targetName: String,
        subTask: String,
        taskIdentifier: String? = nil,
        zone: OfficeZone,
        handoffDepth: Int,
        handoffChain: Set<UUID>
    ) async -> (output: String, record: ToolCallRecord, succeeded: Bool, didEditFiles: Bool, editedPaths: [String]) {
        let nextChain = handoffChain.union([agentId])
        guard let peer = agents.first(where: { $0.name.lowercased() == targetName.lowercased() && $0.id != agentId }),
              let caller = agents.first(where: { $0.id == agentId }) else {
            let err = "'\(targetName)' adlı ekip arkadaşı bulunamadı. Önce hire_agent ile işe alabilirsin."
            return ("[Delegate Hatası]: \(err)", ToolCallRecord(name: "delegate", argument: targetName, output: err, succeeded: false), false, false, [])
        }

        if nextChain.contains(peer.id) {
            let err = "'\(peer.name)' zaten bu ekip görev zincirinde aktif ve senden yanıt bekliyor. Döngüyü önlemek için başka uzmana devret veya elindeki çıktıyı doğrudan sun."
            log(.warning, source: callerName, "Döngüsel devir engellendi → \(peer.name)")
            return ("[Delegate Engellendi (\(peer.name))]: \(err)", ToolCallRecord(name: "delegate", argument: targetName, output: err, succeeded: false), false, false, [])
        }

        var matchedTaskId: UUID? = nil
        if let tid = taskIdentifier, !tid.isEmpty {
            if let idx = findPlanTaskIndex(matching: tid) {
                matchedTaskId = planTasks[idx].id
                planTasks[idx].status = .inProgress
                planTasks[idx].assigneeName = peer.name
                planTasks[idx].updatedAt = Date()
            } else {
                let newTask = OfficePlanTask(title: tid, assigneeName: peer.name, status: .inProgress)
                planTasks.append(newTask)
                matchedTaskId = newTask.id
            }
            saveConfig()
        }

        showBeam(from: agentId, to: peer.id, label: "🤝 Görev", accentHex: caller.accentHex, duration: 5.5)
        emitFlyingPacket(from: agentId, to: peer.id, label: taskIdentifier ?? "Görev", accentHex: caller.accentHex)
        recordDialogue(from: caller, toName: peer.name, content: subTask, kind: .handoff)
        log(.tool, source: callerName, "Ekip görevi → \(peer.name): \(subTask.prefix(80))")

        if let curIdx = agents.firstIndex(where: { $0.id == agentId }) {
            agents[curIdx].status = .collaborating
            agents[curIdx].statusBubble = "🤝 \(peer.name) bekleniyor..."
        }

        let editIdsBefore = Set(fileEdits.map(\.id))
        let candidateLockPaths = FileLockRegistry.extractCandidatePaths(from: subTask, workspacePath: workspacePath)
        let lockOwner = UUID()
        let inheritedLockOwners = DelegationLockContext.inheritedOwners
        if !candidateLockPaths.isEmpty {
            // Previously the acquire result was ignored, so two parallel delegates could edit the same file concurrently.
            var acquired = fileLocks.tryAcquire(paths: candidateLockPaths, ownerId: lockOwner, workspacePath: workspacePath, allowingOwners: inheritedLockOwners)
            if !acquired {
                log(.info, source: callerName, "🔒 \(peer.name) aynı dosyalar üzerinde çalışan başka bir görevi bekliyor...")
                if let curIdx = agents.firstIndex(where: { $0.id == agentId }) {
                    agents[curIdx].statusBubble = "🔒 Dosya kilidi bekleniyor..."
                }
                let deadline = Date().addingTimeInterval(120)
                while !acquired && !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    acquired = fileLocks.tryAcquire(paths: candidateLockPaths, ownerId: lockOwner, workspacePath: workspacePath, allowingOwners: inheritedLockOwners)
                }
                if !acquired && !Task.isCancelled {
                    log(.warning, source: callerName, "🔒 Dosya kilidi 120 sn içinde boşalmadı; \(peer.name) dikkatli (çakışma riskiyle) devam ediyor.")
                }
            }
        }
        defer {
            fileLocks.release(ownerId: lockOwner)
        }
        let childToken = UUID()
        let childTask = DelegationLockContext.$inheritedOwners.withValue(inheritedLockOwners.union([lockOwner])) {
            Task { @MainActor [weak self] () -> String? in
                guard let self else { return nil }
                return await self.executeTurn(
                    agentId: peer.id,
                    prompt: "[\(callerName) EKİP GÖREVİ]\n\(subTask)",
                    zone: zone,
                    handoffDepth: handoffDepth + 1,
                    handoffChain: nextChain,
                    turnToken: childToken
                )
            }
        }
        activeChildTasks[peer.id, default: [:]][childToken] = Task { @MainActor in
            await withTaskCancellationHandler {
                _ = await childTask.value
            } onCancel: {
                childTask.cancel()
            }
        }
        let peerReply = await withTaskCancellationHandler {
            await childTask.value
        } onCancel: {
            childTask.cancel()
        }
        let childEditedPaths = fileEdits.filter { !editIdsBefore.contains($0.id) && !$0.rolledBack }.map(\.relativePath)
        let childDidEdit = !childEditedPaths.isEmpty
        activeChildTasks[peer.id]?.removeValue(forKey: childToken)
        if activeChildTasks[peer.id]?.isEmpty == true {
            activeChildTasks.removeValue(forKey: peer.id)
        }
        if Task.isCancelled {
            return (
                "[Delegate İptal Edildi]: Görev kullanıcı tarafından durduruldu.",
                ToolCallRecord(name: taskIdentifier != nil ? "assign_task" : "delegate", argument: "\(peer.name): \(subTask.prefix(40))", output: "Durduruldu", succeeded: false),
                false,
                childDidEdit,
                childEditedPaths
            )
        }

        if let peerReply {
            if let curIdx = agents.firstIndex(where: { $0.id == agentId }) {
                agents[curIdx].status = .working
                agents[curIdx].statusBubble = "✅ \(peer.name) yanıtladı"
            }
            if let tId = matchedTaskId, let tidx = planTasks.firstIndex(where: { $0.id == tId }) {
                planTasks[tidx].status = .done
                planTasks[tidx].note = String(peerReply.prefix(120))
                planTasks[tidx].updatedAt = Date()
                saveConfig()
            }
            showBeam(from: peer.id, to: agentId, label: "✅ İnceleme", accentHex: peer.accentHex, duration: 4.5)
            recordDialogue(from: peer, toName: callerName, content: String(peerReply.prefix(240)), kind: .review)
            return (
                "[\(peer.name) İnceleme Yanıtı]:\n\(peerReply)",
                ToolCallRecord(name: taskIdentifier != nil ? "assign_task" : "delegate", argument: "\(peer.name): \(subTask.prefix(40))", output: peerReply, succeeded: true),
                true,
                childDidEdit,
                childEditedPaths
            )
        } else {
            if let curIdx = agents.firstIndex(where: { $0.id == agentId }) {
                agents[curIdx].status = .working
                agents[curIdx].statusBubble = "⚠️ \(peer.name) yanıtlayamadı"
            }
            if let tId = matchedTaskId, let tidx = planTasks.firstIndex(where: { $0.id == tId }) {
                planTasks[tidx].status = .blocked
                planTasks[tidx].note = "\(peer.name) yanıt veremedi"
                planTasks[tidx].updatedAt = Date()
                saveConfig()
            }
            let err = "\(peer.name) görev sırasında yanıt veremedi veya görev durduruldu."
            return (
                "[Delegate Hatası (\(peer.name))]: \(err)",
                ToolCallRecord(name: taskIdentifier != nil ? "assign_task" : "delegate", argument: "\(peer.name): \(subTask.prefix(40))", output: err, succeeded: false),
                false,
                childDidEdit,
                childEditedPaths
            )
        }
    }

    func runTurnStepWithFailover(
        agentId: UUID,
        replyId: UUID,
        zone: OfficeZone,
        agentSnapshot: OfficeAgent,
        primaryProvider: APIProviderConfig,
        primaryModel: String,
        userPrompt: String,
        messages: [ChatMessage],
        maxAttempts: Int,
        agyConversationId: String?,
        bannerPrefix: String,
        reasoningStepLabel: String?,
        preserveExistingProseWhenEmpty: Bool,
        handoffDepth: Int = 0,
        forceOneTurnFallback: Bool = false,
        precomputedHybridMemory: String?? = nil
    ) async -> (response: LLMFinalResponse, provider: APIProviderConfig, usedFallback: Bool, lastError: Error?) {
        let effectiveSelectionMode: ModelSelectionMode = (forceOneTurnFallback && agentSnapshot.modelSelectionMode == .locked)
            ? .lockedWithFallback
            : agentSnapshot.modelSelectionMode
        let baseCandidates = failoverCandidates(
            primaryProvider: primaryProvider,
            primaryModel: primaryModel,
            agentFallbackModelIds: agentSnapshot.fallbackModelIds,
            preferIdleOverBusy: effectiveSelectionMode == .auto,
            modelSelectionMode: effectiveSelectionMode
        )
        let prioritizedCandidates: [(provider: APIProviderConfig, model: String, isFallback: Bool)]
        if forceOneTurnFallback {
            let backups = baseCandidates.filter { $0.provider.id != primaryProvider.id || $0.model != primaryModel }
            prioritizedCandidates = backups.isEmpty ? baseCandidates : backups
        } else {
            prioritizedCandidates = baseCandidates
        }
        let limited = Array(prioritizedCandidates.prefix(maxAttempts))
        var activeMessages = messages
        var overflowCompactionCount = 0
        var lastErr: Error? = nil

        let trimmedPromptForMemory = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefetchedHybrid: String?
        if let precomputed = precomputedHybridMemory {
            prefetchedHybrid = precomputed
        } else if !trimmedPromptForMemory.isEmpty
                    && !CognitiveOrchestrator.isLightweightConversationalPrompt(trimmedPromptForMemory)
                    && !CognitiveOrchestrator.isTeamOrOfficeControlPrompt(trimmedPromptForMemory) {
            let cleanWS = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
            prefetchedHybrid = await memoryService.assembleHybridPromptContextAsync(
                query: trimmedPromptForMemory,
                agentId: (zone == .desk && handoffDepth == 0) ? agentSnapshot.id : (UUID(uuidString: "00000000-0000-0000-0000-000000000000") ?? agentSnapshot.id),
                workspacePath: cleanWS.isEmpty ? nil : cleanWS,
                projectId: currentProjectId,
                maxChars: 1500
            )
        } else {
            prefetchedHybrid = nil
        }

        for (idx, cand) in limited.enumerated() {
            if Task.isCancelled {
                return (LLMFinalResponse(content: "", reasoning: "", resolvedModel: cand.model, latencyMs: 0), cand.provider, idx > 0, CancellationError())
            }
            let currentProv = cand.provider
            let currentModel = cand.model
            let isSwitchedFromPrimary = (currentProv.id != primaryProvider.id || currentModel != primaryModel)
            let isFallbackAttempt = idx > 0 || cand.isFallback || isSwitchedFromPrimary
            let candAgyConvId = (!isSwitchedFromPrimary && currentProv.kind == .antigravityCLI) ? agyConversationId : nil

            if isSwitchedFromPrimary {
                let primaryBusyOrCooled = (modelMetrics[ModelRouteKey(providerId: primaryProvider.id, modelId: primaryModel)]?.inFlightCount ?? 0) > 0
                    || isModelInCooldown(providerId: primaryProvider.id, modelId: primaryModel)
                    || isProviderInCooldown(primaryProvider.id)
                let verb = (idx == 0 && primaryBusyOrCooled) ? "Yoğunluk Geçişi" : "Otomatik Devralma"
                log(.warning, source: agentSnapshot.name, "🔄 [\(verb)] \(currentProv.name) / \(currentModel) devralıyor...")
                failoverEventCount += 1
                lastFailoverNotice = "\(primaryProvider.name) → \(currentProv.name)"
                withAnimation {
                    if let ai = agents.firstIndex(where: { $0.id == agentId }) {
                        agents[ai].statusBubble = "🔄 Devraldı: \(currentModel.components(separatedBy: "/").last ?? currentModel)"
                    }
                }
                showBeam(from: agentId, to: agentId, label: "🔄 Devraldı", accentHex: "#F59E0B", duration: 3.5)
            } else {
                log(.info, source: agentSnapshot.name, "İstek → \(currentProv.name) / \(currentModel)")
            }

            let stepSystem = assembleEffectiveSystemPrompt(
                for: agentSnapshot,
                providerOverride: currentProv,
                userPrompt: userPrompt,
                includePersonalMemory: zone == .desk && handoffDepth == 0,
                hybridMemoryOverride: prefetchedHybrid ?? ""
            )

            var overflowAttemptsForCand = 0
            while true {
                beginModelInFlight(providerId: currentProv.id, modelId: currentModel)
                do {
                    let res = try await streamTurnWithLiveUpdates(
                        agentId: agentId,
                        replyId: replyId,
                        zone: zone,
                        provider: currentProv,
                        model: currentModel,
                        systemPrompt: stepSystem,
                        messages: activeMessages,
                        temperature: agentSnapshot.temperature,
                        agyConversationId: candAgyConvId,
                        bannerPrefix: bannerPrefix,
                        reasoningStepLabel: reasoningStepLabel,
                        preserveExistingProseWhenEmpty: preserveExistingProseWhenEmpty
                    )
                    endModelInFlight(providerId: currentProv.id, modelId: currentModel)
                    recordProviderRateLimitSnapshot(providerId: currentProv.id, snapshot: res.rateLimits)
                    let cacheRatio = res.inputTokens > 0 ? min(1.0, Double(res.cachedTokens) / Double(res.inputTokens)) : 0.0
                    let turnSpecialty = RoleSpecialty.classify(name: agentSnapshot.name, title: agentSnapshot.title, prompt: agentSnapshot.systemPrompt, hint: currentModel)
                    recordModelSuccess(providerId: currentProv.id, modelId: currentModel, latencyMs: res.latencyMs, cacheHitRate: cacheRatio, roleSpecialty: turnSpecialty)
                    if isFallbackAttempt && effectiveSelectionMode == .lockedWithFallback {
                        let notice = "ℹ️ Geçici hata/yoğunluk nedeniyle yalnızca bu tur \(currentModel) kullanıldı; birincil modelin \(primaryModel) korundu."
                        log(.info, source: agentSnapshot.name, notice)
                        lastFailoverNotice = notice
                        withAnimation {
                            if let ai = agents.firstIndex(where: { $0.id == agentId }) {
                                agents[ai].statusBubble = notice
                                if let mi = agents[ai].messages.firstIndex(where: { $0.id == replyId }) {
                                    agents[ai].messages[mi].usedFallback = true
                                }
                            }
                        }
                    } else if !isFallbackAttempt && idx == 0 {
                        lastFailoverNotice = ""
                    }
                    return (res, currentProv, isFallbackAttempt, nil)
                } catch {
                    endModelInFlight(providerId: currentProv.id, modelId: currentModel)
                    if Task.isCancelled {
                        return (LLMFinalResponse(content: "", reasoning: "", resolvedModel: currentModel, latencyMs: 0), currentProv, isFallbackAttempt, error)
                    }
                    if case let LLMClientError.httpError(code, _) = error, code == 401 || code == 403 {
                        let cat = LLMClient.classifyHTTPFailure(code: code, message: error.localizedDescription, providerKind: currentProv.kind)
                        if cat == .auth {
                            recordModelFailure(provider: currentProv, modelId: currentModel, error: error)
                            log(.error, source: agentSnapshot.name, "🔐 Yetki hatası (\(code)) — \(currentProv.name) için tekrar deneme atlandı (needsAuth).")
                            break
                        }
                    }
                    if ContextCompactor.isContextOverflowError(error) && overflowCompactionCount < 2 && overflowAttemptsForCand == 0 {
                        overflowAttemptsForCand += 1
                        overflowCompactionCount += 1
                        let budget = overflowCompactionCount == 1 ? 12_000 : 5_500
                        let keepCount = overflowCompactionCount == 1 ? 4 : 2
                        let compacted = ContextCompactor.compactHistory(activeMessages, charBudget: budget, keepRecentCount: keepCount, force: true)
                        if compacted.didCompact && !compacted.messages.isEmpty {
                            activeMessages = compacted.messages
                            compactionEventCount += 1
                            log(.warning, source: agentSnapshot.name, "🗜️ Bağlam sınırı aşıldı; oto-compact #\(overflowCompactionCount) uygulandı (\(compacted.originalCharCount) → \(compacted.finalCharCount) kr), aynı modelde yeniden deneniyor.")
                            continue
                        }
                    }
                    lastErr = error
                    recordModelFailure(provider: currentProv, modelId: currentModel, error: error)
                    log(.warning, source: agentSnapshot.name, "⚠️ \(currentProv.name) / \(currentModel) yanıt vermedi: \(error.localizedDescription)")
                    break
                }
            }

            if idx + 1 < limited.count {
                let next = limited[idx + 1]
                log(.warning, source: agentSnapshot.name, "➡️ Sıradaki modele geçiliyor: \(next.provider.name) / \(next.model)")
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        return (LLMFinalResponse(content: "", reasoning: "", resolvedModel: primaryModel, latencyMs: 0), primaryProvider, false, lastErr ?? LLMClientError.emptyResponse)
    }

    func sendMessage(to agentId: UUID, text: String, attachments: [ChatAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        let effectivePrompt = trimmed.isEmpty ? "Ekli dosyaları/görselleri incele ve yanıtla." : trimmed

        if effectivePrompt.lowercased() == "/compact" {
            let res = compactAgentHistory(for: agentId, force: true)
            if !res.didCompact {
                log(.info, source: "Auto-Compact", "Sıkıştırılacak yeterli geçmiş yok (\(res.originalCharCount) kr).")
            }
            return
        }

        let lowerTrimmed = effectivePrompt.lowercased()
        if lowerTrimmed == "/quantum" || lowerTrimmed == "/quantum on" {
            cognitiveMode = .quantum
            saveConfig()
            log(.info, source: "Cognitive S*", "Mod → \(cognitiveMode.rawValue)")
            return
        }
        if lowerTrimmed == "/quantum off" || lowerTrimmed == "/quantum adaptive" {
            cognitiveMode = .adaptive
            saveConfig()
            log(.info, source: "Cognitive S*", "Mod → \(cognitiveMode.rawValue)")
            return
        }
        if lowerTrimmed == "/caveman" || lowerTrimmed.hasPrefix("/caveman ") {
            let arg = lowerTrimmed.dropFirst("/caveman".count).trimmingCharacters(in: .whitespaces)
            switch arg {
            case "off", "stop": cavemanMode = .off
            case "lite": cavemanMode = .lite
            case "ultra": cavemanMode = .ultra
            default: cavemanMode = .full
            }
            saveConfig()
            log(.info, source: "Caveman", "Mod → \(cavemanMode.rawValue)")
            return
        }

        let previousTask = activeTasks[agentId]
        previousTask?.cancel()
        let token = UUID()
        activeTaskTokens[agentId] = token
        activeTasks[agentId] = Task { @MainActor [weak self] in
            if let previousTask {
                _ = await previousTask.value
            }
            guard let self, self.activeTaskTokens[agentId] == token, !Task.isCancelled else { return }
            _ = await self.executeTurn(agentId: agentId, prompt: effectivePrompt, zone: .desk, handoffDepth: 0, turnToken: token, attachments: attachments)
            if self.activeTaskTokens[agentId] == token {
                self.activeTasks.removeValue(forKey: agentId)
                self.activeTaskTokens.removeValue(forKey: agentId)
            }
        }
    }

    /// Re-runs the failed last user prompt on a `.locked` agent using a one-turn backup model without mutating `agent.modelId` or `agent.modelSelectionMode`.
    func retryLastTurnWithOneTurnFallback(agentId: UUID) {
        guard let ai = agents.firstIndex(where: { $0.id == agentId }),
              let lastUser = agents[ai].messages.last(where: { $0.role == "user" }) else { return }

        if let lastMsg = agents[ai].messages.last,
           lastMsg.role == "assistant",
           lastMsg.content.hasPrefix("⚠️ Hata:") || lastMsg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            agents[ai].messages.removeLast()
        }

        let previousTask = activeTasks[agentId]
        previousTask?.cancel()
        let token = UUID()
        activeTaskTokens[agentId] = token
        activeTasks[agentId] = Task { @MainActor [weak self] in
            if let previousTask {
                _ = await previousTask.value
            }
            guard let self, self.activeTaskTokens[agentId] == token, !Task.isCancelled else { return }
            _ = await self.executeTurn(
                agentId: agentId,
                prompt: lastUser.content,
                zone: .desk,
                handoffDepth: 0,
                turnToken: token,
                attachments: lastUser.attachments,
                appendUserMessage: false,
                forceOneTurnFallback: true
            )
            if self.activeTaskTokens[agentId] == token {
                self.activeTasks.removeValue(forKey: agentId)
                self.activeTaskTokens.removeValue(forKey: agentId)
            }
        }
    }

    func streamTurnWithLiveUpdates(
        agentId: UUID,
        replyId: UUID,
        zone: OfficeZone,
        provider: APIProviderConfig,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        temperature: Double,
        agyConversationId: String?,
        bannerPrefix: String,
        reasoningStepLabel: String?,
        preserveExistingProseWhenEmpty: Bool
    ) async throws -> LLMFinalResponse {
        let (stream, continuation) = AsyncStream.makeStream(of: LLMStreamDelta.self)
        let consumer = Task { @MainActor [weak self] in
            var streamedRaw = ""
            var pendingContent = ""
            var pendingReasoning = ""
            var lastFlushTime = Date.distantPast
            let flushInterval: TimeInterval = 0.055

            @MainActor func flushTextDeltas() {
                guard let self,
                      let ai = self.agents.firstIndex(where: { $0.id == agentId }),
                      let mi = self.agents[ai].messages.firstIndex(where: { $0.id == replyId }) else { return }
                if !pendingReasoning.isEmpty {
                    self.agents[ai].messages[mi].reasoning = (self.agents[ai].messages[mi].reasoning ?? "") + pendingReasoning
                    pendingReasoning = ""
                    self.agents[ai].status = .thinking
                    self.agents[ai].statusBubble = reasoningStepLabel ?? "🧠 Akıl yürütüyor..."
                }
                if !pendingContent.isEmpty {
                    streamedRaw += pendingContent
                    pendingContent = ""
                    let cleanLive = PowerShellTools.stripToolTags(from: streamedRaw, stripTrailingIncomplete: true)
                    if !cleanLive.isEmpty {
                        self.agents[ai].messages[mi].content = bannerPrefix + cleanLive
                    } else if !preserveExistingProseWhenEmpty {
                        self.agents[ai].messages[mi].content = "⚡️ Araç çalıştırılıyor..."
                    }
                    if reasoningStepLabel == nil && zone != .meetingRoom && self.agents[ai].currentZone == .serverRack {
                        withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                            self.agents[ai].currentPosition = self.agents[ai].deskPosition
                            self.agents[ai].currentZone = zone
                        }
                    }
                    self.agents[ai].status = zone == .meetingRoom ? .collaborating : .working
                    self.agents[ai].statusBubble = String((cleanLive.isEmpty ? streamedRaw : cleanLive).replacingOccurrences(of: "\n", with: " ").suffix(38))
                }
                lastFlushTime = Date()
            }

            for await delta in stream {
                guard let self, !Task.isCancelled else { continue }
                let hasEvent = delta.activeToolBubble != nil || delta.completedToolCall != nil || delta.touchedFilePath != nil
                pendingReasoning += delta.reasoningChunk
                pendingContent += delta.contentChunk

                if hasEvent {
                    flushTextDeltas()
                    if let ai = self.agents.firstIndex(where: { $0.id == agentId }),
                       let mi = self.agents[ai].messages.firstIndex(where: { $0.id == replyId }) {
                        if let toolBubble = delta.activeToolBubble {
                            withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                                self.agents[ai].status = .runningTool
                                if reasoningStepLabel == nil {
                                    self.agents[ai].currentPosition = Point2D(x: 0.80, y: 0.72)
                                    self.agents[ai].currentZone = .serverRack
                                }
                                self.agents[ai].statusBubble = toolBubble
                            }
                        }
                        if let completed = delta.completedToolCall {
                            self.agents[ai].messages[mi].toolCalls.append(completed)
                            self.totalToolCallsExecuted += 1
                        }
                        if delta.touchedFilePath != nil {
                            self.workspaceRefreshNonce += 1
                        }
                    }
                } else if Date().timeIntervalSince(lastFlushTime) >= flushInterval {
                    flushTextDeltas()
                }
            }
            flushTextDeltas()
        }

        do {
            let res = try await LLMClient.shared.streamChat(
                provider: provider,
                model: model,
                systemPrompt: systemPrompt,
                messages: messages,
                temperature: temperature,
                stream: enableStreaming,
                workspacePath: workspacePath,
                allowLocalEdits: allowFileWrites,
                agyConversationId: agyConversationId,
                knownSecrets: knownSecretLiterals(),
                enableZDR: enableZDR,
                toolsJSON: (enableLocalTools && provider.capabilities.supportsNativeTools && provider.kind != .antigravityCLI)
                    ? PowerShellTools.coreToolDefinitions
                    : nil,
                onDelta: { delta in
                    continuation.yield(delta)
                }
            )
            continuation.finish()
            await consumer.value
            return res
        } catch {
            continuation.finish()
            consumer.cancel()
            await consumer.value
            throw error
        }
    }

    @discardableResult
    func executeTurn(agentId: UUID, prompt: String, zone: OfficeZone, handoffDepth: Int = 0, handoffChain: Set<UUID> = [], turnToken: UUID? = nil, attachments: [ChatAttachment] = [], appendUserMessage: Bool = true, forceOneTurnFallback: Bool = false) async -> String? {
        // Top-level turns (desk chat, cron, pipeline steps) queue behind any turn already running on this agent.
        // Delegated turns (depth > 0) never wait, and a waiting turn holds no locks, so this cannot deadlock.
        if handoffDepth == 0, (agentActiveTurnCounts[agentId] ?? 0) > 0 {
            if let ai = agents.firstIndex(where: { $0.id == agentId }) {
                agents[ai].statusBubble = "⏳ Önceki görev bitiyor..."
            }
            let waitDeadline = Date().addingTimeInterval(180)
            while (agentActiveTurnCounts[agentId] ?? 0) > 0 && !Task.isCancelled && Date() < waitDeadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if Task.isCancelled { return nil }
        }
        agentActiveTurnCounts[agentId, default: 0] += 1
        defer {
            let remaining = (agentActiveTurnCounts[agentId] ?? 1) - 1
            if remaining <= 0 {
                agentActiveTurnCounts.removeValue(forKey: agentId)
            } else {
                agentActiveTurnCounts[agentId] = remaining
            }
        }
        guard let initialIdx = agents.firstIndex(where: { $0.id == agentId }),
              let prov = provider(for: agents[initialIdx].providerId) else { return nil }

        withAnimation(.spring(response: 0.85, dampingFraction: 0.78)) {
            if zone == .meetingRoom {
                let angle = Double(initialIdx) * (2.0 * Double.pi / Double(max(1, agents.count)))
                agents[initialIdx].currentPosition = Point2D(x: 0.50 + cos(angle) * 0.125, y: 0.50 + sin(angle) * 0.082)
            } else {
                agents[initialIdx].currentPosition = agents[initialIdx].deskPosition
            }
            agents[initialIdx].currentZone = zone
            agents[initialIdx].status = zone == .meetingRoom ? .collaborating : .thinking
            agents[initialIdx].statusBubble = "\(prov.name) bağlanıyor..."
        }

        let userMsgId = UUID()
        let replyId = UUID()
        let turnEditGroupId = UUID()
        let model = agents[initialIdx].modelId.isEmpty ? prov.defaultModel : agents[initialIdx].modelId
        let baseAttachmentCtx = ArtifactStudioService.formatAttachmentPromptContext(attachments)
        var visionDigestBlocks: [String] = []
        let imageAttachments = attachments.filter { $0.mimeType.hasPrefix("image/") && !$0.localPath.isEmpty }
        if !imageAttachments.isEmpty && !ModelRouter.isVisionCapable(provider: prov, modelId: model) {
            let secrets = knownSecretLiterals()
            for imgAtt in imageAttachments.prefix(3) {
                let analyzed = await CapabilityBridgeService.analyzeMedia(
                    filePath: imgAtt.localPath,
                    question: prompt,
                    workspacePath: workspacePath,
                    providers: providers,
                    knownSecrets: secrets
                )
                if analyzed.succeeded {
                    visionDigestBlocks.append("[Görsel Ön-Analiz Köprüsü · \(imgAtt.fileName)]:\n\(analyzed.output)")
                }
            }
        }
        let attachmentCtx = ([baseAttachmentCtx] + visionDigestBlocks)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        let persistedUserContent = attachmentCtx.isEmpty ? prompt : "\(prompt)\n\n\(attachmentCtx)"
        let targetUserMsgId: UUID
        if appendUserMessage {
            targetUserMsgId = userMsgId
            agents[initialIdx].messages.append(ChatMessage(id: userMsgId, role: "user", content: prompt, attachments: attachments))
        } else {
            targetUserMsgId = agents[initialIdx].messages.last(where: { $0.role == "user" })?.id ?? userMsgId
        }
        agents[initialIdx].messages.append(ChatMessage(id: replyId, role: "assistant", content: "", modelUsed: agents[initialIdx].modelId, providerName: prov.name))

        func liveIndices() -> (ai: Int, mi: Int)? {
            guard let aIdx = agents.firstIndex(where: { $0.id == agentId }),
                  let mIdx = agents[aIdx].messages.firstIndex(where: { $0.id == replyId }) else { return nil }
            return (aIdx, mIdx)
        }

        let initialConvId = (zone == .desk && prov.kind == .antigravityCLI) ? agents[initialIdx].agyConversationId : nil
        let agentName = agents[initialIdx].name
        if appendUserMessage && shouldPersistMemory {
            memoryService.indexMessage(
                id: userMsgId,
                agentId: agentId,
                agentName: agentName,
                role: "user",
                content: persistedUserContent,
                knownSecrets: knownSecretsForRedaction(),
                projectId: currentProjectId
            )
        }
        let reqId = beginTrackedRequest(title: prompt, prompt: prompt, agentName: agentName, modelName: model)
        advanceTrackedRequest(reqId, to: .analyzing, agentName: agentName, modelName: model)

        func resetCancelled() {
            advanceTrackedRequest(reqId, to: .done, agentName: agentName, modelName: model, failed: true)
            let isCurrentTurn = (turnToken == nil) || (activeTaskTokens[agentId] == nil) || (activeTaskTokens[agentId] == turnToken)
            if isCurrentTurn, let aIdx = agents.firstIndex(where: { $0.id == agentId }) {
                withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) {
                    agents[aIdx].status = .idle
                    agents[aIdx].statusBubble = "Durduruldu"
                    agents[aIdx].currentPosition = agents[aIdx].deskPosition
                    agents[aIdx].currentZone = .desk
                }
                if let mIdx = agents[aIdx].messages.firstIndex(where: { $0.id == replyId }),
                   agents[aIdx].messages[mIdx].content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    agents[aIdx].messages[mIdx].content = "⏹️ Görev kullanıcı tarafından durduruldu."
                }
                saveConfig()
            }
        }

        // Proactive in-place compaction for multi-hour sessions so persistent memory never truncates goals blindly
        let priorMessages = Array(agents[initialIdx].messages.dropLast(2))
        if priorMessages.count > 34 || ContextCompactor.estimatedChars(of: priorMessages) > 42_000 {
            let persistentCompact = ContextCompactor.compactHistory(priorMessages, charBudget: 24_000, keepRecentCount: 12)
            if persistentCompact.didCompact && !persistentCompact.messages.isEmpty {
                if shouldPersistMemory {
                    let keptIds = Set(persistentCompact.messages.map(\.id))
                    let secrets = knownSecretsForRedaction()
                    for msg in priorMessages where !keptIds.contains(msg.id) && !ContextCompactor.isSummaryMessage(msg) {
                        memoryService.indexMessage(
                            id: msg.id,
                            agentId: agentId,
                            agentName: agentName,
                            role: msg.role,
                            content: msg.content,
                            reasoning: msg.reasoning ?? "",
                            modelUsed: msg.modelUsed,
                            createdAt: msg.timestamp,
                            toolCalls: msg.toolCalls,
                            knownSecrets: secrets,
                            isCompacted: true,
                            projectId: currentProjectId
                        )
                    }
                }
                let tailTwo = Array(agents[initialIdx].messages.suffix(2))
                agents[initialIdx].messages = persistentCompact.messages + tailTwo
                agents[initialIdx].agyConversationId = nil
                compactionEventCount += 1
                saveConfig()
                log(.info, source: agentName, "🗜️ Oto-Compact (Oturum): \(persistentCompact.compactedMessageCount) eski mesaj özetlendi (\(persistentCompact.originalCharCount) → \(persistentCompact.finalCharCount) kr).")
            }
        }

        let rawTurnHistory = Array(agents[initialIdx].messages.dropLast()).map { msg in
            guard msg.id == targetUserMsgId, !attachmentCtx.isEmpty else { return msg }
            var enriched = msg
            enriched.content = "\(msg.content)\n\n\(attachmentCtx)"
            return enriched
        }
        let maskedTurnHistory = ContextCompactor.maskOlderObservations(
            rawTurnHistory,
            keepLastRawObservations: 3,
            maxInlineChars: 1200,
            archiver: { [weak self] tool, raw in
                guard let self else { return UUID().uuidString }
                return self.memoryService.archiveObservation(toolName: tool, content: raw, knownSecrets: self.knownSecretLiterals())
            }
        )
        let compactedTurn = ContextCompactor.compactHistory(maskedTurnHistory.messages, charBudget: 24_000, keepRecentCount: 10)
        if compactedTurn.didCompact && !compactedTurn.messages.isEmpty {
            compactionEventCount += 1
            log(.info, source: agentName, "🗜️ Bağlam Sıkıştırıldı: \(compactedTurn.compactedMessageCount) mesaj özetlendi (\(compactedTurn.originalCharCount) → \(compactedTurn.finalCharCount) kr).")
        }
        let history = compactedTurn.messages.isEmpty ? Array(rawTurnHistory.suffix(10)) : compactedTurn.messages
        let initialSnapshot = agents[initialIdx]

        let useQuantumSStar = CognitiveOrchestrator.shouldEngageQuantumSuperposition(
            mode: cognitiveMode,
            prompt: prompt,
            handoffDepth: handoffDepth
        ) && prov.kind != .antigravityCLI && prov.isConfigured && !(prov.kind == .evren && agents.filter(\.status.isBusy).count >= 2)

        let trimmedPromptOnce = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let precomputedTurnHybrid: String?
        if !trimmedPromptOnce.isEmpty
            && !CognitiveOrchestrator.isLightweightConversationalPrompt(trimmedPromptOnce)
            && !CognitiveOrchestrator.isTeamOrOfficeControlPrompt(trimmedPromptOnce) {
            let cleanWS = workspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
            precomputedTurnHybrid = await memoryService.assembleHybridPromptContextAsync(
                query: trimmedPromptOnce,
                agentId: (zone == .desk && handoffDepth == 0) ? initialSnapshot.id : (UUID(uuidString: "00000000-0000-0000-0000-000000000000") ?? initialSnapshot.id),
                workspacePath: cleanWS.isEmpty ? nil : cleanWS,
                projectId: currentProjectId,
                maxChars: 1500
            )
        } else {
            precomputedTurnHybrid = nil
        }

        let initialOutcome: (response: LLMFinalResponse, provider: APIProviderConfig, usedFallback: Bool, lastError: Error?)
        if useQuantumSStar,
           let quantumOutcome = await runQuantumSuperpositionStep(
            agentId: agentId,
            agentSnapshot: initialSnapshot,
            zone: zone,
            provider: prov,
            model: model,
            userPrompt: prompt,
            messages: history
           ) {
            initialOutcome = quantumOutcome
        } else {
            initialOutcome = await runTurnStepWithFailover(
                agentId: agentId,
                replyId: replyId,
                zone: zone,
                agentSnapshot: initialSnapshot,
                primaryProvider: prov,
                primaryModel: model,
                userPrompt: prompt,
                messages: history,
                maxAttempts: 12,
                agyConversationId: initialConvId,
                bannerPrefix: "",
                reasoningStepLabel: nil,
                preserveExistingProseWhenEmpty: false,
                handoffDepth: handoffDepth,
                forceOneTurnFallback: forceOneTurnFallback,
                precomputedHybridMemory: .some(precomputedTurnHybrid)
            )
        }

        if Task.isCancelled {
            resetCancelled()
            return nil
        }

        if let initialErr = initialOutcome.lastError {
            advanceTrackedRequest(reqId, to: .done, agentName: agentName, modelName: model, failed: true)
            if shouldPersistMemory {
                memoryService.recordLearningEpisode(
                    projectId: currentProjectId,
                    category: .turnFailure,
                    agentRole: initialSnapshot.title,
                    triggerPattern: String(prompt.prefix(160)),
                    failureContext: "Model: \(prov.name)/\(model) · \(initialErr.localizedDescription)",
                    rootCause: initialErr.localizedDescription,
                    avoidanceRule: "Bağlamı küçült, tek seferlik net hedef ver ve hata veren sağlayıcıyı dinlenme penceresinde atla.",
                    severity: 2,
                    resolved: false,
                    knownSecrets: knownSecretsForRedaction()
                )
            }
            if let loc = liveIndices() {
                agents[loc.ai].messages[loc.mi].content = "⚠️ Hata: Tüm model adayları denendi ancak yanıt alınamadı (\(initialErr.localizedDescription))."
                agents[loc.ai].status = .error
                agents[loc.ai].statusBubble = "API Hatası"
                saveConfig()
            }
            if telegramNotifyEnabled && handoffDepth == 0 && !telegramChatId.isEmpty {
                Task { await sendTelegramNotification(text: "⚠️ Crims Office (\(agentName)) hata: \(initialErr.localizedDescription)") }
            }
            log(.error, source: agentName, "Tüm model adayları başarısız: \(initialErr.localizedDescription)")
            return nil
        }

        let res = initialOutcome.response
        var successfulProv = initialOutcome.provider
        let liveAgent = agents.first(where: { $0.id == agentId }) ?? initialSnapshot
        let fallbackTag = liveAgent.modelSelectionMode == .lockedWithFallback ? "🔒+ Geçici Yedek" : "⚡️ Otomatik Devralma"
        // If agent is in `.auto` mode and primary suffered >= 2 failures after cooldown, commit the healthy switch permanently.
        let primaryFailureStreak = modelMetrics[ModelRouteKey(providerId: prov.id, modelId: model)]?.consecutiveErrors ?? 0
        if initialOutcome.usedFallback,
           Self.canMutateAgentModel(agent: liveAgent, trigger: .autoHealthSwitch, consecutiveFailures: primaryFailureStreak),
           let ai = agents.firstIndex(where: { $0.id == agentId }) {
            agents[ai].providerId = successfulProv.id
            agents[ai].modelId = res.resolvedModel
            agents[ai].lastAutoSwitchAt = Date()
            saveConfig()
            log(.info, source: agentName, "⚡ Otomatik mod geçişi kalıcılaştı → \(successfulProv.name) / \(res.resolvedModel)")
        }
        advanceTrackedRequest(
            reqId,
            to: .working,
            agentName: agentName,
            modelName: res.resolvedModel,
            inputTokens: res.inputTokens,
            outputTokens: res.outputTokens,
            latencyMs: res.latencyMs
        )
        var bannerPrefix = initialOutcome.usedFallback
            ? "> \(fallbackTag): `\(prov.name) / \(model)` yerine `\(successfulProv.name) / \(res.resolvedModel)` bu turu devraldı.\n\n"
            : ""

        guard let startLoc = liveIndices() else {
            advanceTrackedRequest(reqId, to: .done, agentName: agentName, modelName: res.resolvedModel, failed: true)
            return res.content
        }
        let initialClean = PowerShellTools.stripToolTags(from: res.content, stripTrailingIncomplete: true)
        let hasInitialTools = enableLocalTools && !PowerShellTools.extractToolCalls(from: res.content).isEmpty
        if !initialClean.isEmpty {
            agents[startLoc.ai].messages[startLoc.mi].content = bannerPrefix + initialClean
        } else if hasInitialTools {
            agents[startLoc.ai].messages[startLoc.mi].content = bannerPrefix + "⚡️ Araçlar çalıştırılıyor..."
        } else {
            agents[startLoc.ai].messages[startLoc.mi].content = bannerPrefix + res.content
        }
        if !res.reasoning.isEmpty { agents[startLoc.ai].messages[startLoc.mi].reasoning = res.reasoning }
        if let opaque = res.opaqueReasoning { agents[startLoc.ai].messages[startLoc.mi].opaqueReasoning = opaque }
        agents[startLoc.ai].messages[startLoc.mi].modelUsed = res.resolvedModel
        agents[startLoc.ai].messages[startLoc.mi].providerName = successfulProv.name
        agents[startLoc.ai].messages[startLoc.mi].latencyMs = res.latencyMs
        agents[startLoc.ai].messages[startLoc.mi].usedFallback = initialOutcome.usedFallback
        if successfulProv.kind != .antigravityCLI {
            agents[startLoc.ai].agyConversationId = nil
        } else if zone == .desk, let cid = res.agyConversationId, !cid.isEmpty {
            agents[startLoc.ai].agyConversationId = cid
        }
        if !res.toolCalls.isEmpty {
            agents[startLoc.ai].messages[startLoc.mi].toolCalls = res.toolCalls
        }
        if !res.touchedFiles.isEmpty {
            let wsPrefix = workspacePath.hasSuffix("/") ? workspacePath : workspacePath + "/"
            let snapByPath = Dictionary(uniqueKeysWithValues: res.touchedFileSnapshots.map { ($0.filePath, $0) })
            for full in res.touchedFiles {
                let rel = full.hasPrefix(wsPrefix) ? String(full.dropFirst(wsPrefix.count)) : full
                let snap = snapByPath[full]
                appendFileEditRecord(FileEditRecord(
                    agentName: agentName,
                    relativePath: rel,
                    backupPath: snap?.backupPath ?? "",
                    wasNewFile: snap?.wasNewFile ?? false,
                    summary: snap != nil ? "CLI araç düzenlemesi (pre-agy yedekli)" : "Araç düzenlemesi",
                    editGroupId: turnEditGroupId
                ))
            }
        }
        if agents[startLoc.ai].currentZone == .serverRack && zone != .meetingRoom {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) {
                agents[startLoc.ai].currentPosition = agents[startLoc.ai].deskPosition
                agents[startLoc.ai].currentZone = zone
            }
        }

        // Continuous Multi-Step Autonomous ReAct Loop (BudgetGuard circuit breaker removed)
        let maxIterations = handoffDepth == 0 ? 18 : 10
        let maxAutoContinues = handoffDepth == 0 ? 3 : 0
        var activeModelName = res.resolvedModel
        var totalLatencyMs = res.latencyMs
        var totalInputTokens = res.inputTokens
        var totalOutputTokens = res.outputTokens
        var totalCachedTokens = res.cachedTokens
        var totalReasoningTokens = res.reasoningTokens
        var turnAgyConversationId = successfulProv.kind == .antigravityCLI ? res.agyConversationId : nil
        var didStepFail = false
        var didRequestHumanHandoff = false
        var editedPathsInTurn = res.touchedFiles
        var didEditCodeInTurn = !res.touchedFiles.isEmpty
        var didRunBuildOrTestInTurn = res.toolCalls.contains { Self.isBuildOrTestCommand("\($0.name) \($0.argument)") && $0.succeeded }
        var buildGateCycles = 0
        var lastBuildFailurePattern = ""
        if handoffDepth == 0 {
            searchedTopicsByAgent[agentId] = []
        }

        if enableLocalTools {
            var currentContent = res.content
            var lastMeaningfulProse = initialClean
            var iterationCount = 0
            var autoContinueCount = 0
            var malformedToolRetryCount = 0
            var hiredInTurn = 0
            var delegatedInTurn = 0
            var lastToolSignature: String? = nil
            var duplicateCallStreak = 0
            var recentToolSignatures: [String] = []
            var failedToolCounts: [String: Int] = [:]
            var lastToolFailureOutput: [String: String] = [:]
            var lastSingleToolFamily = ""
            var consecutiveSingleToolFamilyTurns = 0
            var consecutiveExplorationTurns = 0
            var allRecordedToolCalls: [ToolCallRecord] = res.toolCalls
            var currentHistory = history
            currentHistory.append(ChatMessage(
                role: "assistant",
                content: res.content,
                reasoning: res.reasoning.isEmpty ? nil : res.reasoning,
                opaqueReasoning: res.opaqueReasoning
            ))

            func checkBudgetStep(_ nextStepLabel: String, stepResp: LLMFinalResponse? = nil) -> Bool {
                return true
            }

            func applyStepOutcome(
                _ outcome: (response: LLMFinalResponse, provider: APIProviderConfig, usedFallback: Bool, lastError: Error?),
                stepLabel: String
            ) -> Bool {
                if Task.isCancelled { return false }
                if let err = outcome.lastError {
                    didStepFail = true
                    log(.error, source: agentName, "\(stepLabel) başarısız: \(err.localizedDescription)")
                    if let loc = liveIndices() {
                        let base = lastMeaningfulProse.isEmpty ? agents[loc.ai].messages[loc.mi].content : (bannerPrefix + lastMeaningfulProse)
                        agents[loc.ai].messages[loc.mi].content = base + "\n\n> ⚠️ **İşlem Uyarısı (\(stepLabel)):** Tüm model adayları yanıt veremedi (\(err.localizedDescription)). Araç çıktıları yukarıdaki rozetlerde görüntülenebilir."
                    }
                    return false
                }
                let nextStep = outcome.response
                let prevProv = successfulProv
                let prevModel = activeModelName
                successfulProv = outcome.provider
                activeModelName = nextStep.resolvedModel
                if outcome.usedFallback || successfulProv.id != prevProv.id || activeModelName != prevModel {
                    bannerPrefix = "> \(fallbackTag): Göreve `\(successfulProv.name) / \(activeModelName)` devam ediyor.\n\n"
                    log(.warning, source: agentName, "🔄 \(stepLabel) model geçişi → \(successfulProv.name) / \(activeModelName)")
                    if let loc = liveIndices() {
                        agents[loc.ai].messages[loc.mi].usedFallback = true
                    }
                }
                if successfulProv.kind != .antigravityCLI {
                    turnAgyConversationId = nil
                    if let loc = liveIndices() {
                        agents[loc.ai].agyConversationId = nil
                    }
                } else if let newCid = nextStep.agyConversationId, !newCid.isEmpty {
                    turnAgyConversationId = newCid
                    if zone == .desk, let loc = liveIndices() {
                        agents[loc.ai].agyConversationId = newCid
                    }
                }
                totalLatencyMs += nextStep.latencyMs
                totalInputTokens += nextStep.inputTokens
                totalOutputTokens += nextStep.outputTokens
                totalCachedTokens += nextStep.cachedTokens
                totalReasoningTokens += nextStep.reasoningTokens
                if !nextStep.toolCalls.isEmpty {
                    allRecordedToolCalls.append(contentsOf: nextStep.toolCalls)
                    if nextStep.toolCalls.contains(where: { Self.isBuildOrTestCommand("\($0.name) \($0.argument)") && $0.succeeded }) {
                        didRunBuildOrTestInTurn = true
                    }
                }
                if !nextStep.touchedFiles.isEmpty {
                    didEditCodeInTurn = true
                    didRunBuildOrTestInTurn = false
                    let wsPrefix = workspacePath.hasSuffix("/") ? workspacePath : workspacePath + "/"
                    let snapByPath = Dictionary(uniqueKeysWithValues: nextStep.touchedFileSnapshots.map { ($0.filePath, $0) })
                    for full in nextStep.touchedFiles {
                        if !editedPathsInTurn.contains(full) {
                            editedPathsInTurn.append(full)
                        }
                        let rel = full.hasPrefix(wsPrefix) ? String(full.dropFirst(wsPrefix.count)) : full
                        let snap = snapByPath[full]
                        appendFileEditRecord(FileEditRecord(
                            agentName: agentName,
                            relativePath: rel,
                            backupPath: snap?.backupPath ?? "",
                            wasNewFile: snap?.wasNewFile ?? false,
                            summary: snap != nil ? "CLI araç düzenlemesi (pre-agy yedekli)" : "Araç düzenlemesi",
                            editGroupId: turnEditGroupId
                        ))
                    }
                }
                currentContent = nextStep.content
                currentHistory.append(ChatMessage(
                    role: "assistant",
                    content: nextStep.content,
                    reasoning: nextStep.reasoning.isEmpty ? nil : nextStep.reasoning,
                    opaqueReasoning: nextStep.opaqueReasoning
                ))
                let nextProse = PowerShellTools.stripToolTags(from: nextStep.content, stripTrailingIncomplete: true)
                if !nextProse.isEmpty {
                    lastMeaningfulProse = nextProse
                }
                if let loc = liveIndices() {
                    let displayBody: String
                    if !nextProse.isEmpty {
                        displayBody = nextProse
                    } else if !lastMeaningfulProse.isEmpty {
                        displayBody = lastMeaningfulProse
                    } else {
                        let recentTools = Array(allRecordedToolCalls.suffix(3)).map(\.name).joined(separator: ", ")
                        displayBody = recentTools.isEmpty
                            ? "✅ \(iterationCount) araç adımı tamamlandı."
                            : "⚡️ Araçlar çalıştırılıyor (\(recentTools))..."
                    }
                    agents[loc.ai].messages[loc.mi].content = bannerPrefix + displayBody
                    agents[loc.ai].messages[loc.mi].toolCalls = allRecordedToolCalls
                    agents[loc.ai].messages[loc.mi].modelUsed = activeModelName
                    agents[loc.ai].messages[loc.mi].providerName = successfulProv.name
                    agents[loc.ai].messages[loc.mi].latencyMs = totalLatencyMs
                    if !nextStep.reasoning.isEmpty {
                        agents[loc.ai].messages[loc.mi].reasoning = [agents[loc.ai].messages[loc.mi].reasoning, nextStep.reasoning].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n---\n")
                    }
                    if let opaque = nextStep.opaqueReasoning {
                        agents[loc.ai].messages[loc.mi].opaqueReasoning = opaque
                    }
                }
                return checkBudgetStep(stepLabel, stepResp: nextStep)
            }

            while iterationCount < maxIterations {
                if !checkBudgetStep("Tur \(iterationCount)") {
                    break
                }
                if Task.isCancelled {
                    resetCancelled()
                    return nil
                }
                let calls = PowerShellTools.extractToolCalls(from: currentContent).map(PowerShellTools.unwrapDeferredToolCall)
                if calls.isEmpty {
                    if PowerShellTools.hasMalformedOrIncompleteToolTag(in: currentContent),
                       malformedToolRetryCount < 2,
                       iterationCount + 1 < maxIterations {
                        malformedToolRetryCount += 1
                        iterationCount += 1
                        log(.warning, source: agentName, "🧩 Eksik/bozuk <tool> etiketi yakalandı (\(malformedToolRetryCount)/2); ajan düzeltmeye yönlendiriliyor.")
                        let repairTagDirective = """
                        [ARAC ETİKETİ FORMAT HATASI (\(malformedToolRetryCount)/2)]:
                        Önceki yanıtında kapanmamış veya bozuk `<tool>` etiketi var, bu nedenle araç çalıştırılamadı.
                        Lütfen tam olarak `<tool name="arac_adi">parametre</tool>` biçiminde eksiksiz bir araç çağrısı gönder; tüm işi bitirdiysen hiçbir yarım `<tool>` etiketi bırakmadan doğrudan nihai mühendislik özetini yaz.
                        """
                        currentHistory.append(ChatMessage(role: "user", content: repairTagDirective))
                        let snap = agents.first(where: { $0.id == agentId }) ?? initialSnapshot
                        let repairOutcome = await runTurnStepWithFailover(
                            agentId: agentId,
                            replyId: replyId,
                            zone: zone,
                            agentSnapshot: snap,
                            primaryProvider: successfulProv,
                            primaryModel: activeModelName,
                            userPrompt: prompt,
                            messages: currentHistory,
                            maxAttempts: 6,
                            agyConversationId: successfulProv.kind == .antigravityCLI ? turnAgyConversationId : nil,
                            bannerPrefix: bannerPrefix,
                            reasoningStepLabel: "🧩 Araç biçimi onarılıyor...",
                            preserveExistingProseWhenEmpty: true,
                            handoffDepth: handoffDepth,
                            precomputedHybridMemory: .some(precomputedTurnHybrid)
                        )
                        if Task.isCancelled {
                            resetCancelled()
                            return nil
                        }
                        if !applyStepOutcome(repairOutcome, stepLabel: "Araç Biçim Onarımı \(malformedToolRetryCount)") { break }
                        continue
                    }

                    // Automatic Build & Test Verification Gate when agent edited code but hasn't verified build yet
                    if handoffDepth == 0,
                       autoVerifyBuild,
                       didEditCodeInTurn,
                       !didRunBuildOrTestInTurn,
                       !didRequestHumanHandoff,
                       buildGateCycles <= 2,
                       let verifyCmd = PowerShellTools.combinedVerifyCommand(
                           baseCommand: PowerShellTools.detectBuildCommand(workspacePath: workspacePath, customOverride: customBuildCommand),
                           editedPaths: editedPathsInTurn,
                           workspacePath: workspacePath
                       ) {
                        if let aIdx = agents.firstIndex(where: { $0.id == agentId }) {
                            agents[aIdx].status = .runningTool
                            agents[aIdx].statusBubble = "🔨 Build Gate: \(verifyCmd)"
                        }
                        log(.tool, source: "Build Gate", "Otomatik doğrulama çalıştırılıyor: `\(verifyCmd)`")
                        let gateRes = await PowerShellTools.runCommand(verifyCmd, workspacePath: workspacePath, wrapWithRTK: enableRTKProxy)
                        if Task.isCancelled {
                            resetCancelled()
                            return nil
                        }
                        allRecordedToolCalls.append(ToolCallRecord(name: "build_gate", argument: verifyCmd, output: gateRes.output, succeeded: gateRes.succeeded))
                        totalToolCallsExecuted += 1
                        if let loc = liveIndices() {
                            agents[loc.ai].messages[loc.mi].toolCalls = allRecordedToolCalls
                        }
                        if gateRes.succeeded {
                            didRunBuildOrTestInTurn = true
                            lastBuildVerification = (true, "✅ `\(verifyCmd)` hatasız geçti!")
                            log(.success, source: "Build Gate", "✅ \(verifyCmd) geçti.")
                            if buildGateCycles > 0, shouldPersistMemory, !lastBuildFailurePattern.isEmpty {
                                let ext = URL(fileURLWithPath: editedPathsInTurn.first ?? "").pathExtension.lowercased()
                                let lang = ext.isEmpty ? "swift" : ext
                                let fixNote = lastMeaningfulProse.isEmpty
                                    ? allRecordedToolCalls.suffix(3).map { "\($0.name)(\(String($0.argument.prefix(60))))" }.joined(separator: "; ")
                                    : String(lastMeaningfulProse.prefix(600))
                                memoryService.saveVerifiedBugRecipe(
                                    pattern: lastBuildFailurePattern,
                                    rootCause: "Build Gate otomatik onarım döngüsü (\(buildGateCycles) adım)",
                                    fixRecipe: fixNote,
                                    language: lang,
                                    verificationCmd: verifyCmd,
                                    verified: true,
                                    knownSecrets: knownSecretsForRedaction(),
                                    projectId: currentProjectId
                                )
                                memoryService.recordLearningEpisode(
                                    projectId: currentProjectId,
                                    category: .buildError,
                                    agentRole: initialSnapshot.title,
                                    triggerPattern: lastBuildFailurePattern,
                                    failureContext: "Build Gate: \(verifyCmd)",
                                    rootCause: "Derleme/test hatası \(buildGateCycles) onarım turunda çözüldü.",
                                    avoidanceRule: "Düzenleme sonrası hemen \(verifyCmd) çalıştır ve şu çözüme dikkat et: \(String(fixNote.prefix(180)))",
                                    verifiedFix: fixNote,
                                    severity: 2,
                                    resolved: true,
                                    knownSecrets: knownSecretsForRedaction()
                                )
                            }
                            if let loc = liveIndices(),
                               !agents[loc.ai].messages[loc.mi].content.contains("Build Gate") {
                                agents[loc.ai].messages[loc.mi].content += "\n\n> ✅ **Otomatik Build Gate:** `\(verifyCmd)` hatasız geçti."
                            }
                        } else if buildGateCycles >= 2 || iterationCount + 1 >= maxIterations {
                            lastBuildVerification = (false, "❌ `\(verifyCmd)` (\(buildGateCycles) onarım sonrası başarısız)")
                            log(.warning, source: "Build Gate", "❌ \(verifyCmd) \(buildGateCycles) onarım denemesi sonrası da başarısız.")
                            if shouldPersistMemory {
                                memoryService.recordLearningEpisode(
                                    projectId: currentProjectId,
                                    category: .buildError,
                                    agentRole: initialSnapshot.title,
                                    triggerPattern: String(gateRes.output.prefix(200)),
                                    failureContext: "Build Gate: \(verifyCmd) (\(buildGateCycles) deneme)",
                                    rootCause: String(gateRes.output.prefix(400)),
                                    avoidanceRule: "Önceki \(buildGateCycles) otomatik onarım başarısız oldu; değişikliği küçük parçalara böl veya checkpoint geri alımı değerlendir.",
                                    severity: 3,
                                    resolved: false,
                                    knownSecrets: knownSecretsForRedaction()
                                )
                            }
                            if let loc = liveIndices() {
                                agents[loc.ai].messages[loc.mi].content += "\n\n> ⚠️ **Build Gate Başarısız:** `\(verifyCmd)` hatası giderilemedi."
                            }
                        } else {
                            buildGateCycles += 1
                            iterationCount += 1
                            lastBuildFailurePattern = String(gateRes.output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
                            lastBuildVerification = (false, "⚠️ `\(verifyCmd)` hata verdi (Onarım \(buildGateCycles)/2)")
                            log(.warning, source: "Build Gate", "⚠️ \(verifyCmd) başarısız (Onarım \(buildGateCycles)/2); ajan düzeltmeye yönlendiriliyor.")
                            let repairDirective = """
                            [OTOMATİK BUILD GATE HATASI — ONARIM \(buildGateCycles)/2]:
                            Yaptığın dosya değişiklikleri sonrası çalıştırılan `\(verifyCmd)` komutu başarısız oldu:
                            ```
                            \(String(gateRes.output.prefix(3500)))
                            ```
                            Hatanın kök nedenini hemen `read_file`/`search_code` ile incele, `patch_file`/`write_file` ile düzelt ve tekrar doğrula.
                            """
                            currentHistory.append(ChatMessage(role: "user", content: repairDirective))
                            let snap = agents.first(where: { $0.id == agentId }) ?? initialSnapshot
                            let fixOutcome = await runTurnStepWithFailover(
                                agentId: agentId,
                                replyId: replyId,
                                zone: zone,
                                agentSnapshot: snap,
                                primaryProvider: successfulProv,
                                primaryModel: activeModelName,
                                userPrompt: prompt,
                                messages: currentHistory,
                                maxAttempts: 6,
                                agyConversationId: successfulProv.kind == .antigravityCLI ? turnAgyConversationId : nil,
                                bannerPrefix: bannerPrefix,
                                reasoningStepLabel: "🔧 Build onarımı (\(buildGateCycles)/2)...",
                                preserveExistingProseWhenEmpty: true,
                                handoffDepth: handoffDepth,
                                precomputedHybridMemory: .some(precomputedTurnHybrid)
                            )
                            if Task.isCancelled {
                                resetCancelled()
                                return nil
                            }
                            if !applyStepOutcome(fixOutcome, stepLabel: "Build Onarımı \(buildGateCycles)") { break }
                            continue
                        }
                    }

                    let currentProse = PowerShellTools.stripToolTags(from: currentContent)
                    let teamControlToolNames: Set<String> = ["hire_agent", "dismiss_agent", "list_agents", "assign_task", "delegate", "run_swarm", "create_plan"]
                    let executedToolNames = allRecordedToolCalls.map { PowerShellTools.canonicalToolName($0.name).lowercased() }
                    let executedTeamToolCount = executedToolNames.filter { teamControlToolNames.contains($0) }.count
                    let swarmInTurn = allRecordedToolCalls.filter {
                        PowerShellTools.canonicalToolName($0.name).lowercased() == "run_swarm" && $0.succeeded
                    }.count
                    let isLightweightChat = CognitiveOrchestrator.isLightweightConversationalPrompt(prompt)
                        || (CognitiveOrchestrator.isTeamOrOfficeControlPrompt(prompt) && executedTeamToolCount > 0)
                    let hasSubstantialReport = allRecordedToolCalls.count >= 4
                        && !currentProse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && (currentProse.contains("### ") || currentProse.contains("✅"))
                    let hasActivePlan = planTasks.contains(where: { $0.status == .inProgress || $0.status == .pending })
                    let allowAutoContinue = !didRequestHumanHandoff
                        && !isLightweightChat
                        && !(hasSubstantialReport && !hasActivePlan)
                    if allowAutoContinue, let continuePrompt = Self.autoContinuationDirective(
                        userPrompt: prompt,
                        currentProse: currentProse,
                        planTasks: planTasks,
                        hiredInTurn: hiredInTurn,
                        delegatedInTurn: delegatedInTurn,
                        swarmInTurn: swarmInTurn,
                        executedToolNames: executedToolNames,
                        autoContinueCount: autoContinueCount,
                        maxAutoContinues: maxAutoContinues,
                        handoffDepth: handoffDepth
                    ), iterationCount + 1 < maxIterations {
                        autoContinueCount += 1
                        iterationCount += 1
                        if let aIdx = agents.firstIndex(where: { $0.id == agentId }) {
                            agents[aIdx].status = .thinking
                            agents[aIdx].statusBubble = "🚀 Otonom devam (\(autoContinueCount)/\(maxAutoContinues))..."
                        }
                        log(.info, source: agentName, "🚀 Otonom süreklilik tetiklendi (\(autoContinueCount)/\(maxAutoContinues))")
                        currentHistory.append(ChatMessage(role: "user", content: continuePrompt))
                        let reactCompact = ContextCompactor.compactReActHistory(
                            currentHistory,
                            originalUserPrompt: prompt,
                            charBudget: 28_000,
                            keepRecent: 8
                        )
                        if reactCompact.didCompact && !reactCompact.messages.isEmpty {
                            currentHistory = reactCompact.messages
                            compactionEventCount += 1
                            log(.info, source: agentName, "🗜️ ReAct Oto-Compact: \(reactCompact.compactedMessageCount) adım özetlendi (\(reactCompact.originalCharCount) → \(reactCompact.finalCharCount) kr).")
                        }
                        let snap = agents.first(where: { $0.id == agentId }) ?? initialSnapshot
                        let contOutcome = await runTurnStepWithFailover(
                            agentId: agentId,
                            replyId: replyId,
                            zone: zone,
                            agentSnapshot: snap,
                            primaryProvider: successfulProv,
                            primaryModel: activeModelName,
                            userPrompt: prompt,
                            messages: currentHistory,
                            maxAttempts: 6,
                            agyConversationId: successfulProv.kind == .antigravityCLI ? turnAgyConversationId : nil,
                            bannerPrefix: bannerPrefix,
                            reasoningStepLabel: "🚀 Otonom devam (\(iterationCount)/\(maxIterations))...",
                            preserveExistingProseWhenEmpty: true,
                            handoffDepth: handoffDepth,
                            precomputedHybridMemory: .some(precomputedTurnHybrid)
                        )
                        if Task.isCancelled {
                            resetCancelled()
                            return nil
                        }
                        if !applyStepOutcome(contOutcome, stepLabel: "Otonom Devam \(autoContinueCount)") { break }
                        continue
                    }
                    break
                }

                iterationCount += 1
                var iterationOutputs: [String] = []

                func checkDuplicateAndTrack(_ call: ParsedToolCall) -> String? {
                    let callSig = "\(call.name)::\(call.argument)"
                    if callSig == lastToolSignature {
                        duplicateCallStreak += 1
                    } else {
                        lastToolSignature = callSig
                        duplicateCallStreak = 0
                    }
                    recentToolSignatures.append(callSig)
                    if recentToolSignatures.count > 8 {
                        recentToolSignatures.removeFirst(recentToolSignatures.count - 8)
                    }
                    let isABABCycle = recentToolSignatures.count >= 4 && {
                        let n = recentToolSignatures.count
                        return recentToolSignatures[n - 1] == recentToolSignatures[n - 3]
                            && recentToolSignatures[n - 2] == recentToolSignatures[n - 4]
                            && recentToolSignatures[n - 1] != recentToolSignatures[n - 2]
                    }()
                    if duplicateCallStreak >= 2 || isABABCycle {
                        if shouldPersistMemory {
                            memoryService.recordLearningEpisode(
                                projectId: currentProjectId,
                                category: .struggle,
                                agentRole: initialSnapshot.title,
                                triggerPattern: "Tekrarlayan döngü: \(call.name)(\(String(call.argument.prefix(100))))",
                                failureContext: "Ajan aynı/ABAB araç çağrısında sıkıştı.",
                                rootCause: "Araç sonucu bekleneni vermediği halde aynı parametre tekrarlandı.",
                                avoidanceRule: "Aynı \(call.name) çağrısını tekrarlama; önce read_file/search_code ile durumu oku veya farklı parametre dene.",
                                severity: 2,
                                resolved: false,
                                knownSecrets: knownSecretsForRedaction()
                            )
                        }
                        return "Aynı araç çağrısı döngüsü (\(call.name)) tespit edildi; farklı bir parametre/komut kullan veya sonraki plan görevine geç."
                    }
                    return nil
                }

                struct ToolDispatchOutcome {
                    let output: String
                    let record: ToolCallRecord
                    var toolCallIncrement: Int = 0
                    var delegatedTarget: String? = nil
                    var delegationSucceeded: Bool = false
                    var didEditFiles: Bool = false
                    var editedPaths: [String] = []
                    var markedBuildPass: Bool = false
                    var requestedHandoff: Bool = false
                }

                struct ParsedDelegationSpec {
                    let target: String
                    let taskTitle: String?
                    let subTask: String
                    let lockPaths: [String]
                }

                func parseDelegationSpec(_ call: ParsedToolCall) -> ParsedDelegationSpec {
                    let parts = call.argument.components(separatedBy: "|||")
                    let targetName = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    let taskIdOrTitle: String?
                    let subTask: String
                    if call.name == "assign_task" {
                        taskIdOrTitle = parts.count >= 3 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "Ekip Görevi (\(targetName))"
                        subTask = parts.count >= 3 ? parts.dropFirst(2).joined(separator: "|||") : (parts.count == 2 ? parts[1] : call.argument)
                    } else {
                        taskIdOrTitle = nil
                        subTask = parts.count > 1 ? parts.dropFirst().joined(separator: "|||") : call.argument
                    }
                    let cPaths = FileLockRegistry.extractCandidatePaths(from: subTask, workspacePath: workspacePath)
                    return ParsedDelegationSpec(target: targetName, taskTitle: taskIdOrTitle, subTask: subTask, lockPaths: cPaths)
                }

                let stepProviderId = successfulProv.id
                let engineHandledReadOnly: Set<String> = ["list_agents", "list_connectors", "swarm_status"]
                let remoteParallelToolNames: Set<String> = [
                    "grounded_web_search", "fetch_url_context", "analyze_media",
                    "escalate_to_architect", "run_sandbox_code", "run_swarm", "swarm_status"
                ]

                func isParallelSafeTool(_ call: ParsedToolCall) -> Bool {
                    let cname = PowerShellTools.canonicalToolName(call.name).lowercased()
                    if PowerShellTools.isReadOnlyToolName(cname) && !engineHandledReadOnly.contains(cname) {
                        return true
                    }
                    if remoteParallelToolNames.contains(cname) {
                        return true
                    }
                    if (call.name == "delegate" || call.name == "assign_task") && handoffDepth < 3 {
                        return true
                    }
                    return false
                }

                @MainActor
                func runParallelSafeTool(_ call: ParsedToolCall) async -> ToolDispatchOutcome {
                    let cname = PowerShellTools.canonicalToolName(call.name).lowercased()
                    if PowerShellTools.isReadOnlyToolName(cname) && !engineHandledReadOnly.contains(cname) {
                        let res = await Self.executeLocalToolOffMain(
                            name: call.name,
                            argument: call.argument,
                            agentName: agentName,
                            workspacePath: workspacePath,
                            useRTK: enableRTKProxy,
                            allowWrites: allowFileWrites
                        )
                        log(.tool, source: agentName, "⚡️ \(call.name) → \(res.commandUsed.prefix(50))")
                        return ToolDispatchOutcome(
                            output: "[\(call.name) (`\(res.commandUsed)`)]:\n\(res.output)",
                            record: ToolCallRecord(name: call.name, argument: call.argument, output: res.output, succeeded: res.succeeded),
                            toolCallIncrement: 1
                        )
                    }

                    if call.name == "delegate" || call.name == "assign_task" {
                        let dSpec = parseDelegationSpec(call)
                        let resDel = await performDelegation(
                            fromAgentId: agentId,
                            callerName: agentName,
                            targetName: dSpec.target,
                            subTask: dSpec.subTask,
                            taskIdentifier: dSpec.taskTitle,
                            zone: zone,
                            handoffDepth: handoffDepth,
                            handoffChain: handoffChain
                        )
                        return ToolDispatchOutcome(
                            output: resDel.output,
                            record: resDel.record,
                            delegatedTarget: dSpec.target,
                            delegationSucceeded: resDel.succeeded,
                            didEditFiles: resDel.didEditFiles,
                            editedPaths: resDel.editedPaths
                        )
                    }

                    switch call.name {
                    case "grounded_web_search":
                        let res = await CapabilityBridgeService.groundedWebSearch(
                            query: call.argument,
                            providers: providers,
                            knownSecrets: knownSecretLiterals()
                        )
                        return ToolDispatchOutcome(
                            output: res.output,
                            record: ToolCallRecord(name: call.name, argument: call.argument, output: res.output, succeeded: res.succeeded),
                            toolCallIncrement: res.succeeded ? 1 : 0
                        )
                    case "fetch_url_context":
                        let res = await CapabilityBridgeService.fetchURLContext(
                            rawURL: call.argument,
                            providers: providers,
                            knownSecrets: knownSecretLiterals()
                        )
                        return ToolDispatchOutcome(
                            output: res.output,
                            record: ToolCallRecord(name: call.name, argument: call.argument, output: res.output, succeeded: res.succeeded),
                            toolCallIncrement: res.succeeded ? 1 : 0
                        )
                    case "analyze_media":
                        let parts = call.argument.components(separatedBy: "|||")
                        let fPath = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                        let q = parts.count > 1 ? parts.dropFirst().joined(separator: "|||") : "Görseli analiz et."
                        let res = await CapabilityBridgeService.analyzeMedia(
                            filePath: fPath,
                            question: q,
                            workspacePath: workspacePath,
                            providers: providers,
                            knownSecrets: knownSecretLiterals()
                        )
                        return ToolDispatchOutcome(
                            output: res.output,
                            record: ToolCallRecord(name: call.name, argument: fPath, output: res.output, succeeded: res.succeeded),
                            toolCallIncrement: res.succeeded ? 1 : 0
                        )
                    case "escalate_to_architect":
                        let parts = call.argument.components(separatedBy: "|||")
                        let q = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                        let ctx = parts.count > 1 ? parts.dropFirst().joined(separator: "|||") : ""
                        let res = await CapabilityBridgeService.escalateToArchitect(
                            question: q,
                            contextSummary: ctx,
                            bridgeDepth: handoffDepth,
                            callerProviderId: stepProviderId,
                            providers: providers,
                            knownSecrets: knownSecretLiterals()
                        )
                        return ToolDispatchOutcome(
                            output: res.output,
                            record: ToolCallRecord(name: call.name, argument: q, output: res.output, succeeded: res.succeeded),
                            toolCallIncrement: res.succeeded ? 1 : 0
                        )
                    case "run_sandbox_code":
                        guard allowFileWrites else {
                            return ToolDispatchOutcome(
                                output: "[run_sandbox_code]: Güvenlik ayarı: Dosya yazma izni kapalıyken kod çalıştırma devre dışı.",
                                record: ToolCallRecord(name: call.name, argument: call.argument, output: "Dosya yazma kapalı", succeeded: false)
                            )
                        }
                        let (lang, code): (String, String) = {
                            let trimmed = call.argument.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.hasPrefix("{"),
                               let data = trimmed.data(using: .utf8),
                               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                                let l = (obj["language"] as? String) ?? (obj["lang"] as? String) ?? "python"
                                let c = (obj["code"] as? String) ?? (obj["script"] as? String) ?? ""
                                return (l, c)
                            }
                            let parts = call.argument.components(separatedBy: "|||")
                            if parts.count >= 2 {
                                return (parts[0].trimmingCharacters(in: .whitespacesAndNewlines), parts.dropFirst().joined(separator: "|||"))
                            }
                            return ("python", call.argument)
                        }()
                        let res = await CapabilityBridgeService.runSandboxCode(language: lang, code: code)
                        return ToolDispatchOutcome(
                            output: res.output,
                            record: ToolCallRecord(name: call.name, argument: "\(lang) (\(code.count) kr)", output: res.output, succeeded: res.succeeded),
                            toolCallIncrement: res.succeeded ? 1 : 0
                        )
                    case "run_swarm", "swarm_status":
                        let ecoRes = await executeEcosystemOrBrowserTool(
                            name: call.name,
                            argument: call.argument,
                            agentId: agentId,
                            agentName: agentName
                        )
                        log(.tool, source: agentName, "🐝 \(call.name) → \(call.argument.prefix(60))")
                        return ToolDispatchOutcome(
                            output: "[\(call.name)]:\n\(ecoRes.output)",
                            record: ToolCallRecord(name: call.name, argument: call.argument, output: ecoRes.output, succeeded: ecoRes.succeeded),
                            toolCallIncrement: 1,
                            requestedHandoff: ecoRes.requestedHandoff
                        )
                    default:
                        return ToolDispatchOutcome(
                            output: "[\(call.name)]: Bilinmeyen paralel araç.",
                            record: ToolCallRecord(name: call.name, argument: call.argument, output: "Desteklenmiyor", succeeded: false)
                        )
                    }
                }

                // Filter duplicate loops in call order before partitioning into concurrent waves & serial barriers.
                var orderedOutcomes: [Int: ToolDispatchOutcome] = [:]
                enum ExecutionSegment {
                    case parallelBatch([(idx: Int, call: ParsedToolCall)])
                    case serialCall(idx: Int, call: ParsedToolCall)
                }
                var segments: [ExecutionSegment] = []
                var pendingParallel: [(idx: Int, call: ParsedToolCall)] = []

                for (idx, call) in calls.enumerated() {
                    if let loopMsg = checkDuplicateAndTrack(call) {
                        orderedOutcomes[idx] = ToolDispatchOutcome(
                            output: "[Tekrar Koruması]: \(loopMsg)",
                            record: ToolCallRecord(name: call.name, argument: call.argument, output: loopMsg, succeeded: false)
                        )
                        continue
                    }
                    if isParallelSafeTool(call) {
                        pendingParallel.append((idx, call))
                    } else {
                        if !pendingParallel.isEmpty {
                            segments.append(.parallelBatch(pendingParallel))
                            pendingParallel.removeAll()
                        }
                        segments.append(.serialCall(idx: idx, call: call))
                    }
                }
                if !pendingParallel.isEmpty {
                    segments.append(.parallelBatch(pendingParallel))
                }

                var shouldEarlyReturnContent: String? = nil

                for segment in segments {
                    if Task.isCancelled {
                        resetCancelled()
                        return nil
                    }
                    switch segment {
                    case .parallelBatch(let batch):
                        // Partition delegation calls with conflicting target agents or overlapping file paths across conflict-free waves.
                        var remaining = batch
                        while !remaining.isEmpty && !Task.isCancelled {
                            var wave: [(idx: Int, call: ParsedToolCall)] = []
                            var deferred: [(idx: Int, call: ParsedToolCall)] = []
                            var usedDelegationTargets: Set<String> = []
                            var usedPaths: Set<String> = []
                            var delegationCountInWave = 0

                            for item in remaining {
                                if item.call.name == "delegate" || item.call.name == "assign_task" {
                                    let dSpec = parseDelegationSpec(item.call)
                                    let agentKey = dSpec.target.lowercased()
                                    let hasPathConflict = !dSpec.lockPaths.isEmpty && dSpec.lockPaths.contains { usedPaths.contains($0) }
                                    if delegationCountInWave < 8 && !usedDelegationTargets.contains(agentKey) && !hasPathConflict {
                                        wave.append(item)
                                        usedDelegationTargets.insert(agentKey)
                                        usedPaths.formUnion(dSpec.lockPaths)
                                        delegationCountInWave += 1
                                    } else {
                                        deferred.append(item)
                                    }
                                } else {
                                    wave.append(item)
                                }
                            }
                            if wave.isEmpty, let first = remaining.first {
                                wave.append(first)
                                deferred = Array(remaining.dropFirst())
                            }
                            remaining = deferred

                            if let aIdx = agents.firstIndex(where: { $0.id == agentId }) {
                                let hasDelegation = wave.contains { $0.call.name == "delegate" || $0.call.name == "assign_task" || $0.call.name == "run_swarm" }
                                withAnimation(.spring(response: 0.7, dampingFraction: 0.8)) {
                                    agents[aIdx].status = hasDelegation ? .collaborating : .runningTool
                                    if !hasDelegation {
                                        agents[aIdx].currentPosition = Point2D(x: 0.80, y: 0.72)
                                        agents[aIdx].currentZone = .serverRack
                                    }
                                    agents[aIdx].statusBubble = wave.count > 1
                                        ? "⚡️ \(wave.count) eşzamanlı işlem..."
                                        : "⚡️ \(wave[0].call.name)..."
                                }
                            }

                            let waveOutcomes: [(Int, ToolDispatchOutcome)]
                            if wave.count == 1 {
                                let single = wave[0]
                                let outcome = await runParallelSafeTool(single.call)
                                waveOutcomes = [(single.idx, outcome)]
                            } else {
                                waveOutcomes = await withTaskGroup(of: (Int, ToolDispatchOutcome).self) { group in
                                    for item in wave {
                                        group.addTask { @MainActor in
                                            let outcome = await runParallelSafeTool(item.call)
                                            return (item.idx, outcome)
                                        }
                                    }
                                    var rows: [(Int, ToolDispatchOutcome)] = []
                                    for await row in group {
                                        rows.append(row)
                                    }
                                    return rows
                                }
                            }
                            if Task.isCancelled {
                                resetCancelled()
                                return nil
                            }

                            for (idx, res) in waveOutcomes {
                                orderedOutcomes[idx] = res
                                totalToolCallsExecuted += res.toolCallIncrement
                                if res.delegationSucceeded, let tgt = res.delegatedTarget {
                                    delegatedInTurn += 1
                                    blackboard.write(key: "delegate:\(tgt)", value: res.output, authorAgent: tgt)
                                }
                                if res.didEditFiles {
                                    didEditCodeInTurn = true
                                    didRunBuildOrTestInTurn = false
                                    editedPathsInTurn.append(contentsOf: res.editedPaths)
                                }
                                if res.requestedHandoff {
                                    didRequestHumanHandoff = true
                                }
                            }
                        }

                    case .serialCall(let idx, let call):
                        if call.name == "assign_task" || call.name == "delegate" {
                            let err = "Maksimum ekip devir derinliğine (3) ulaşıldı; başka ajana devretme, elindeki bulgularla görevi kendin tamamla."
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: "[Devir Derinliği Sınırı]: \(err)",
                                record: ToolCallRecord(name: call.name, argument: call.argument, output: err, succeeded: false)
                            )
                        } else if call.name == "create_plan" {
                            let parts = PowerShellTools.splitToolPipeArguments(call.argument)
                            let pGoal = parts.count > 1 ? parts[0] : prompt
                            let pTasks = parts.count > 1 ? parts.dropFirst().joined(separator: "|||") : call.argument
                            let summary = applyCreatePlan(goal: pGoal, rawTasks: pTasks, by: agentName)
                            if let loc = liveIndices() {
                                agents[loc.ai].statusBubble = "📋 Plan oluşturuldu (\(planTasks.count) görev)"
                            }
                            if let caller = agents.first(where: { $0.id == agentId }) {
                                recordDialogue(from: caller, toName: "Tüm Ofis", content: "📋 Yeni Plan (\(planTasks.count) görev): \(activePlanGoal)", kind: .handoff)
                            }
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: summary,
                                record: ToolCallRecord(name: call.name, argument: activePlanGoal, output: summary, succeeded: true)
                            )
                        } else if call.name == "update_task" {
                            let parts = PowerShellTools.splitToolPipeArguments(call.argument)
                            let tId = parts[0]
                            let tStatus = parts.count > 1 ? parts[1] : "done"
                            let tNote = parts.count > 2 ? parts[2] : ""
                            let tAssignee = parts.count > 3 ? parts[3] : nil
                            let msg = applyUpdateTask(identifier: tId, rawStatus: tStatus, note: tNote, assignee: tAssignee)
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: msg,
                                record: ToolCallRecord(name: call.name, argument: "\(tId) → \(tStatus)", output: msg, succeeded: true)
                            )
                        } else if call.name == "hire_agent" {
                            let parts = PowerShellTools.splitToolPipeArguments(call.argument)
                            let hName = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                            let matchingTemplate = roleTemplates.first(where: { $0.name.lowercased() == hName.lowercased() || $0.title.lowercased().contains(hName.lowercased()) })
                            let hTitle = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : (matchingTemplate?.title ?? "Uzman Yazılımcı")
                            let hEmoji = parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespacesAndNewlines) : (matchingTemplate?.emoji ?? "⚡️")
                            let hModel = parts.count > 3 ? parts[3].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                            let hPrompt = parts.count > 4 ? parts[4].trimmingCharacters(in: .whitespacesAndNewlines) : (matchingTemplate?.prompt ?? "")
                            let hTemp = parts.count > 5 ? (Double(parts[5].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0.25) : 0.25

                            let callerSnapshot = agents.first(where: { $0.id == agentId })
                            let hireResult = hireAgent(
                                name: hName,
                                title: hTitle,
                                emoji: hEmoji,
                                modelId: hModel,
                                systemPrompt: hPrompt,
                                temperature: hTemp,
                                hiredBy: callerSnapshot
                            )
                            if hireResult.success { hiredInTurn += 1 }
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: "[Ajan Kaynakları (AR)]:\n\(hireResult.message)",
                                record: ToolCallRecord(name: call.name, argument: "\(hName) (\(hTitle))", output: hireResult.message, succeeded: hireResult.success)
                            )
                        } else if call.name == "add_template" {
                            let parts = PowerShellTools.splitToolPipeArguments(call.argument)
                            if parts.count >= 3 {
                                let tName = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                                let tTitle = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                                let tPrompt = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
                                let tEmoji = parts.count > 3 ? parts[3].trimmingCharacters(in: .whitespacesAndNewlines) : "⚡️"
                                let inferredKw = ModelRouter.inferTemplateKeyword(name: tName, title: tTitle, prompt: tPrompt)
                                let t = AgentRoleTemplate(name: tName, title: tTitle, emoji: tEmoji, accentHex: "#38BDF8", prompt: tPrompt, defaultModelKeyword: inferredKw, isCustom: true)
                                addRoleTemplate(t)
                                let msg = "Yeni şablon kaydedildi: \(tName) (\(tTitle))"
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: "[Şablon Sistemi]: \(msg)",
                                    record: ToolCallRecord(name: call.name, argument: tName, output: msg, succeeded: true)
                                )
                            } else {
                                let err = "add_template format hatası. Beklenen: Ad|||Ünvan|||SistemPromptu[|||Emoji]"
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: "[Şablon Hatası]: \(err)",
                                    record: ToolCallRecord(name: call.name, argument: call.argument, output: err, succeeded: false)
                                )
                            }
                        } else if PowerShellTools.canonicalToolName(call.name).lowercased() == "list_agents"
                                    || (["ekip", "team", "manage_team", "manage_agents"].contains(call.name.lowercased()) && call.argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("list")) {
                            var listText = "MEVCUT OFİS EKİBİ (\(agents.count) Ajan):\n"
                            for a in agents {
                                let provName = provider(for: a.providerId)?.name ?? "API"
                                listText += "- \(a.emoji) \(a.name) (\(a.title)) · Model: \(a.modelId) (\(provName))\n"
                            }
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: "[Ekip Listesi]:\n\(listText)",
                                record: ToolCallRecord(name: "list_agents", argument: ".", output: listText, succeeded: true)
                            )
                        } else if PowerShellTools.canonicalToolName(call.name).lowercased() == "dismiss_agent"
                                    || (["ekip", "team", "manage_team", "manage_agents"].contains(call.name.lowercased())
                                        && ["fire|||", "dismiss|||", "remove|||", "delete|||", "kick|||", "archive|||"].contains(where: { call.argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix($0) })) {
                            let dismissRes = applyDismissAgentTool(
                                argument: call.argument,
                                callerId: agentId,
                                callerName: agentName,
                                handoffChain: handoffChain
                            )
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: dismissRes.output,
                                record: ToolCallRecord(name: "dismiss_agent", argument: dismissRes.recordArg, output: dismissRes.output, succeeded: dismissRes.succeeded)
                            )
                        } else if call.name == "create_artifact" || call.name == "update_artifact" {
                            let artRes = applyArtifactTool(
                                name: call.name,
                                argument: call.argument,
                                agentName: agentName,
                                replyId: replyId
                            )
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: artRes.output,
                                record: ToolCallRecord(name: call.name, argument: String(call.argument.prefix(80)), output: artRes.output, succeeded: artRes.succeeded),
                                toolCallIncrement: artRes.succeeded ? 1 : 0
                            )
                            totalToolCallsExecuted += artRes.succeeded ? 1 : 0
                        } else if call.name == "discover_capabilities" {
                            let resText = CapabilityBridgeService.discoverCapabilities(query: call.argument, skills: skills, connectors: connectors)
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: resText,
                                record: ToolCallRecord(name: call.name, argument: call.argument, output: resText, succeeded: true),
                                toolCallIncrement: 1
                            )
                            totalToolCallsExecuted += 1
                        } else if call.name == "activate_skill" {
                            let res = CapabilityBridgeService.activateSkill(slug: call.argument, skills: &skills)
                            if res.succeeded { saveConfig() }
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: res.output,
                                record: ToolCallRecord(name: call.name, argument: call.argument, output: res.output, succeeded: res.succeeded),
                                toolCallIncrement: res.succeeded ? 1 : 0
                            )
                            if res.succeeded { totalToolCallsExecuted += 1 }
                        } else if call.name == "scaffold_app_project" {
                            guard allowFileWrites else {
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: "[scaffold_app_project]: Dosya yazma izni kapalı olduğu için iskelet oluşturulamadı.",
                                    record: ToolCallRecord(name: call.name, argument: call.argument, output: "Dosya yazma kapalı", succeeded: false)
                                )
                                continue
                            }
                            let fmCheck = FileManager.default
                            let hasPopulatedProject = ["Package.swift", "project.yml", "package.json", "Sources", "ProjectSettings", "Assets"].contains {
                                fmCheck.fileExists(atPath: URL(fileURLWithPath: workspacePath).appendingPathComponent($0).path)
                            }
                            if hasPopulatedProject {
                                let blockMsg = "[scaffold_app_project]: Çalışma alanında zaten mevcut proje dosyaları (Sources/ veya Package.swift) bulunduğu için sıfırdan iskelet kurulmadı. Mevcut kodu silmeden `read_file` + `patch_file` ile geliştirin."
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: blockMsg,
                                    record: ToolCallRecord(name: call.name, argument: call.argument, output: blockMsg, succeeded: false)
                                )
                                continue
                            }
                            let parts = call.argument.components(separatedBy: "|||")
                            let appName = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                            let platRaw = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "ios_swiftui"
                            let platform = AppPlatformKind(rawValue: platRaw) ?? .iosSwiftUI
                            let scRes = AppProjectScaffold.scaffold(
                                appName: appName,
                                platform: platform,
                                at: URL(fileURLWithPath: workspacePath, isDirectory: true)
                            )
                            if scRes.succeeded {
                                didEditCodeInTurn = true
                                editedPathsInTurn.append(contentsOf: scRes.createdFiles)
                                syncActiveProjectToSQLite(forPath: workspacePath, explicitPlatform: platform)
                            }
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: scRes.message,
                                record: ToolCallRecord(name: call.name, argument: call.argument, output: scRes.message, succeeded: scRes.succeeded),
                                toolCallIncrement: scRes.succeeded ? 1 : 0
                            )
                            if scRes.succeeded { totalToolCallsExecuted += 1 }
                        } else if call.name == "generate_image" {
                            guard allowFileWrites else {
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: "[generate_image]: Dosya yazma izni kapalı.",
                                    record: ToolCallRecord(name: call.name, argument: call.argument, output: "Dosya yazma kapalı", succeeded: false)
                                )
                                continue
                            }
                            let parts = call.argument.components(separatedBy: "|||")
                            let gPrompt = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                            let gPath = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "assets/generated.png"
                            let gRes = await CapabilityBridgeService.generateImage(
                                prompt: gPrompt,
                                outputPath: gPath,
                                workspacePath: workspacePath,
                                providers: providers,
                                knownSecrets: knownSecretLiterals()
                            )
                            if gRes.succeeded, let saved = gRes.savedPath {
                                didEditCodeInTurn = true
                                editedPathsInTurn.append(saved)
                            }
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: gRes.output,
                                record: ToolCallRecord(name: call.name, argument: gPath, output: gRes.output, succeeded: gRes.succeeded),
                                toolCallIncrement: gRes.succeeded ? 1 : 0
                            )
                            if gRes.succeeded { totalToolCallsExecuted += 1 }
                        } else if call.name == "generate_app_icon" {
                            guard allowFileWrites else {
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: "[generate_app_icon]: Dosya yazma izni kapalı.",
                                    record: ToolCallRecord(name: call.name, argument: call.argument, output: "Dosya yazma kapalı", succeeded: false)
                                )
                                continue
                            }
                            let parts = call.argument.components(separatedBy: "|||")
                            let srcOrName = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                            let outRel = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "Assets.xcassets/AppIcon.appiconset"
                            let srcData: Data? = {
                                if let safeSrc = PowerShellTools.resolveSafeURL(srcOrName, workspacePath: workspacePath),
                                   let loaded = try? Data(contentsOf: safeSrc), !loaded.isEmpty {
                                    return loaded
                                }
                                return AppIconFactory.renderDeterministicBrandPNG(appName: srcOrName)
                            }()
                            if let srcData, let destURL = PowerShellTools.resolveSafeURL(outRel, workspacePath: workspacePath, forWrite: true) {
                                let iconRes = AppIconFactory.generateAppIconSet(fromSourceData: srcData, appIconSetURL: destURL)
                                if iconRes.succeeded {
                                    didEditCodeInTurn = true
                                    editedPathsInTurn.append(outRel)
                                    totalToolCallsExecuted += 1
                                }
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: iconRes.message,
                                    record: ToolCallRecord(name: call.name, argument: outRel, output: iconRes.message, succeeded: iconRes.succeeded),
                                    toolCallIncrement: iconRes.succeeded ? 1 : 0
                                )
                            } else {
                                orderedOutcomes[idx] = ToolDispatchOutcome(
                                    output: "[generate_app_icon]: Hedef klasör kapsam dışı veya kaynak üretilemedi.",
                                    record: ToolCallRecord(name: call.name, argument: call.argument, output: "Hata", succeeded: false)
                                )
                            }
                        } else if call.name == "run_runtime_qa" {
                            let report = await RuntimeVisionQAService.runRuntimeQA(
                                workspacePath: workspacePath,
                                browser: browser,
                                providers: providers,
                                knownSecrets: knownSecretLiterals(),
                                agentName: agentName
                            )
                            if shouldPersistMemory && !report.passed {
                                memoryService.recordLearningEpisode(
                                    projectId: currentProjectId,
                                    category: .qaFix,
                                    agentRole: initialSnapshot.title,
                                    triggerPattern: report.summary,
                                    failureContext: report.telemetryErrors.joined(separator: " | "),
                                    rootCause: report.blankScreenDetected ? "Boş/düşük entropili ekran renderı" : (report.layoutOverflowDetected ? "Yatay taşma (overflow)" : "Görsel/telemetri kalite eksiği"),
                                    avoidanceRule: "Ekran görüntüsü + console/log hatası kontrolü 8.0/10 üstüne çıkana kadar cila uygula.",
                                    verifiedFix: String(report.visionFeedback.prefix(300)),
                                    severity: report.blankScreenDetected ? 3 : 2,
                                    resolved: false,
                                    knownSecrets: knownSecretsForRedaction()
                                )
                            }
                            let qaOut = "\(report.summary)\nEkranlar: \(report.screenshotPaths.joined(separator: ", "))\n\(report.visionFeedback.prefix(1200))"
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: qaOut,
                                record: ToolCallRecord(name: call.name, argument: report.platform.rawValue, output: qaOut, succeeded: report.passed),
                                toolCallIncrement: 1
                            )
                            totalToolCallsExecuted += 1
                        } else if Self.isEcosystemOrBrowserTool(call.name) {
                            if let aIdx = agents.firstIndex(where: { $0.id == agentId }) {
                                withAnimation(.spring(response: 0.7, dampingFraction: 0.8)) {
                                    agents[aIdx].status = .runningTool
                                    agents[aIdx].currentPosition = Point2D(x: 0.80, y: 0.72)
                                    agents[aIdx].currentZone = .serverRack
                                    agents[aIdx].statusBubble = "🌐 \(call.name): \(call.argument.prefix(20))"
                                }
                            }
                            let ecoRes = await executeEcosystemOrBrowserTool(
                                name: call.name,
                                argument: call.argument,
                                agentId: agentId,
                                agentName: agentName
                            )
                            if ecoRes.requestedHandoff {
                                didRequestHumanHandoff = true
                            }
                            log(.tool, source: agentName, "\(call.name) → \(call.argument.prefix(60))")
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: "[\(call.name)]:\n\(ecoRes.output)",
                                record: ToolCallRecord(name: call.name, argument: call.argument, output: ecoRes.output, succeeded: ecoRes.succeeded),
                                toolCallIncrement: 1,
                                requestedHandoff: ecoRes.requestedHandoff
                            )
                            totalToolCallsExecuted += 1
                        } else {
                            if let aIdx = agents.firstIndex(where: { $0.id == agentId }) {
                                withAnimation(.spring(response: 0.7, dampingFraction: 0.8)) {
                                    agents[aIdx].status = .runningTool
                                    agents[aIdx].currentPosition = Point2D(x: 0.80, y: 0.72)
                                    agents[aIdx].currentZone = .serverRack
                                    agents[aIdx].statusBubble = "⚡️ \(call.name): \(call.argument.prefix(20))"
                                }
                            }
                            let toolRes = await Self.executeLocalToolOffMain(
                                name: call.name,
                                argument: call.argument,
                                agentName: agentName,
                                workspacePath: workspacePath,
                                useRTK: enableRTKProxy,
                                allowWrites: allowFileWrites
                            )
                            if var editRec = toolRes.editRecord {
                                editRec.editGroupId = turnEditGroupId
                                appendFileEditRecord(editRec)
                                didEditCodeInTurn = true
                                didRunBuildOrTestInTurn = false
                                editedPathsInTurn.append(editRec.relativePath)
                                saveConfig()
                            } else if Self.isBuildOrTestCommand("\(call.name) \(call.argument)") && toolRes.succeeded {
                                didRunBuildOrTestInTurn = true
                            }
                            log(.tool, source: agentName, "\(toolRes.usedRTK ? "[RTK] " : "")\(call.name) → \(toolRes.commandUsed.prefix(60))")
                            orderedOutcomes[idx] = ToolDispatchOutcome(
                                output: "[\(call.name) (`\(toolRes.commandUsed)`)]:\n\(toolRes.output)",
                                record: ToolCallRecord(name: call.name, argument: call.argument, output: toolRes.output, succeeded: toolRes.succeeded),
                                toolCallIncrement: 1
                            )
                            totalToolCallsExecuted += 1

                            if toolRes.succeeded && (call.name == "rebuild_and_restart" || call.name == "self_rebuild" || call.name == "restart_app") {
                                for i in 0..<calls.count {
                                    if let item = orderedOutcomes[i] {
                                        allRecordedToolCalls.append(item.record)
                                    }
                                }
                                if let loc = liveIndices() {
                                    agents[loc.ai].messages[loc.mi].toolCalls = allRecordedToolCalls
                                    if !agents[loc.ai].messages[loc.mi].content.contains(toolRes.output) {
                                        let sep = agents[loc.ai].messages[loc.mi].content.isEmpty ? "" : "\n\n"
                                        agents[loc.ai].messages[loc.mi].content += "\(sep)> 🔄 \(toolRes.output)"
                                    }
                                    agents[loc.ai].completedTasks += 1
                                    agents[loc.ai].status = .idle
                                    agents[loc.ai].statusBubble = "🔄 Yeniden başlatılıyor..."
                                }
                                let finalReply = agents.first(where: { $0.id == agentId })?.messages.first(where: { $0.id == replyId })?.content ?? toolRes.output
                                let finalResp = LLMFinalResponse(
                                    content: finalReply,
                                    reasoning: "",
                                    resolvedModel: activeModelName,
                                    latencyMs: totalLatencyMs,
                                    inputTokens: totalInputTokens,
                                    outputTokens: totalOutputTokens,
                                    cachedTokens: totalCachedTokens,
                                    reasoningTokens: totalReasoningTokens
                                )
                                recordTurnCostTelemetry(
                                    agentId: agentId,
                                    provider: successfulProv,
                                    modelId: activeModelName,
                                    response: finalResp,
                                    promptChars: prompt.count,
                                    toolCallsCount: allRecordedToolCalls.count
                                )
                                advanceTrackedRequest(reqId, to: .done, agentName: agentName, modelName: activeModelName)
                                saveConfig()
                                ConfigStore.shared.flush()
                                shouldEarlyReturnContent = finalReply
                                break
                            }
                        }
                    }
                    if shouldEarlyReturnContent != nil {
                        break
                    }
                }

                if let earlyReply = shouldEarlyReturnContent {
                    return earlyReply
                }

                for i in 0..<calls.count {
                    if let item = orderedOutcomes[i] {
                        iterationOutputs.append(item.output)
                        allRecordedToolCalls.append(item.record)
                        let toolKey = item.record.name.lowercased()
                        if !item.record.succeeded {
                            let newFailCount = (failedToolCounts[toolKey] ?? 0) + 1
                            failedToolCounts[toolKey] = newFailCount
                            lastToolFailureOutput[toolKey] = item.record.output
                            if shouldPersistMemory && newFailCount >= 2 {
                                memoryService.recordLearningEpisode(
                                    projectId: currentProjectId,
                                    category: .toolError,
                                    agentRole: initialSnapshot.title,
                                    triggerPattern: "\(item.record.name): \(String(item.record.argument.prefix(120)))",
                                    failureContext: String(item.record.output.prefix(400)),
                                    rootCause: "'\(item.record.name)' aracı aynı turda \(newFailCount) kez başarısız oldu.",
                                    avoidanceRule: "\(item.record.name) öncesi ön koşulları doğrula (dosya yolu, tam eşleşen blok veya yetki) ve aynı hatalı çağrıyı yineleme.",
                                    severity: newFailCount >= 3 ? 3 : 2,
                                    resolved: false,
                                    knownSecrets: knownSecretsForRedaction()
                                )
                            }
                        } else if let prevFailCount = failedToolCounts[toolKey], prevFailCount > 0 {
                            failedToolCounts[toolKey] = 0
                            if shouldPersistMemory {
                                memoryService.recordLearningEpisode(
                                    projectId: currentProjectId,
                                    category: .toolError,
                                    agentRole: initialSnapshot.title,
                                    triggerPattern: "\(item.record.name): \(String(item.record.argument.prefix(120)))",
                                    failureContext: String((lastToolFailureOutput[toolKey] ?? "").prefix(300)),
                                    rootCause: "\(prevFailCount) hata sonrası araç başarıyla toparlandı.",
                                    avoidanceRule: "\(item.record.name) için doğrulanan çalışan kalıbı koru.",
                                    verifiedFix: "\(item.record.name)(\(String(item.record.argument.prefix(140)))) başardı",
                                    severity: 1,
                                    resolved: true,
                                    knownSecrets: knownSecretsForRedaction()
                                )
                            }
                        }
                    }
                }
                if let loc = liveIndices() {
                    agents[loc.ai].messages[loc.mi].toolCalls = allRecordedToolCalls
                }

                guard !iterationOutputs.isEmpty else { break }

                if let aIdx = agents.firstIndex(where: { $0.id == agentId }) {
                    withAnimation(.spring(response: 0.7, dampingFraction: 0.8)) {
                        agents[aIdx].status = zone == .meetingRoom ? .collaborating : .thinking
                        if zone != .meetingRoom {
                            agents[aIdx].currentPosition = agents[aIdx].deskPosition
                        }
                        agents[aIdx].currentZone = zone
                        agents[aIdx].statusBubble = "🧠 İnceliyor (Adım \(iterationCount)/\(maxIterations))..."
                    }
                }

                let iterRecords = Array(allRecordedToolCalls.suffix(iterationOutputs.count))
                let iterToolNames = iterRecords.map(\.name)
                let didProgressInStep = iterRecords.contains { rec in
                    let cname = PowerShellTools.canonicalToolName(rec.name).lowercased()
                    return [
                        "write_file", "patch_file", "multi_patch", "delete_file",
                        "delegate_task", "delegate", "assign_task", "hire_agent", "dismiss_agent",
                        "scaffold_project", "update_plan", "create_plan", "update_task",
                        "create_artifact", "update_artifact", "run_swarm"
                    ].contains(cname)
                }
                let speedBrake = Self.evaluateExplorationLoopBrake(
                    iterationTools: iterToolNames,
                    didProgressInStep: didProgressInStep,
                    previousFamily: lastSingleToolFamily,
                    previousSingleStreak: consecutiveSingleToolFamilyTurns,
                    previousExplorationStreak: consecutiveExplorationTurns
                )
                lastSingleToolFamily = speedBrake.family
                consecutiveSingleToolFamilyTurns = speedBrake.singleStreak
                consecutiveExplorationTurns = speedBrake.explorationStreak
                if let strugglePattern = speedBrake.recordStrugglePattern {
                    let roleName = agents.first(where: { $0.id == agentId })?.name ?? "Agent"
                    memoryService.recordLearningEpisode(
                        projectId: currentProjectId,
                        category: .struggle,
                        agentRole: roleName,
                        triggerPattern: strugglePattern,
                        failureContext: "Ajan ardışık \(max(speedBrake.singleStreak, speedBrake.explorationStreak)) turdur ilerlemesiz keşif/araç döngüsünde (\(iterToolNames.joined(separator: ", "))).",
                        rootCause: "Paralel toplu `<tool>` çağrısı veya eyleme geçme yerine seri/alternatif keşif döngüsü.",
                        avoidanceRule: "Bağımsız okumaları TEK turda paralel çağır; yeterli bilgi veya eylem aracı varken ek arama yapma.",
                        verifiedFix: "Tekil/seri keşif adımlarını toplu paralel adıma indir veya doğrudan yanıtla.",
                        severity: 2,
                        resolved: false,
                        knownSecrets: knownSecretLiterals()
                    )
                }
                let brakeNote = speedBrake.warningDirective.map { "\n\n\($0)" } ?? ""
                let iterToolsLabel = speedBrake.forceStop
                    ? "🧠 Sonuç özetleniyor"
                    : "⚡ \(Self.compactIterationToolsLabel(iterToolNames)) değerlendiriliyor"
                let reachedFinalStep = iterationCount >= maxIterations || speedBrake.forceStop
                let planNote = planTasks.isEmpty ? "" : "\n\n\(planStatusBoardSummary())"
                let stepFeedback: String
                if reachedFinalStep {
                    stepFeedback = """
                    [ARAÇ VE İŞLEM ÇIKTILARI - ADIM \(iterationCount)/\(maxIterations) (NİHAİ ADIM SINIRI)]:
                    \(iterationOutputs.joined(separator: "\n\n"))\(planNote)

                    [NİHAİ RAPOR TALİMATI]:
                    - Maksimum araç yürütme adımına ulaştın. Artık YENİ `<tool>` ÇAĞIRMA!
                    - Şu ana kadarki gerçek araç çıktılarına dayanarak elde ettiğin tüm bulguları ve yapılanları aşağıdaki 4 aşamalı mühendislik formatında eksiksiz sun:
                      ### 🎯 Durum & Analiz
                      ### ⚡️ Yapılan İşlem & Araçlar
                      ### 🔍 Kod & Değişiklik İncelemesi
                      ### ✅ Sonuç & Sonraki Adım
                    """
                } else {
                    stepFeedback = """
                    [ARAÇ VE İŞLEM ÇIKTILARI - ADIM \(iterationCount)/\(maxIterations)]:
                    \(iterationOutputs.joined(separator: "\n\n"))\(planNote)\(brakeNote)

                    [HIZLI MÜHENDİSLİK & NİHAİ RAPOR TALİMATI]:
                    - Yukarıdaki gerçek araç çıktıları soruyu/görevi yanıtlamak için yeterliyse ek araç ÇAĞIRMA; hemen aşağıdaki 4 aşamalı mühendislik formatında nihai raporunu sun.
                    - Yalnızca kritik bir bilgi eksikse veya düzenleme gerekiyorsa, bağımsız tüm adımları TEK turda paralel `<tool name="...">parametre</tool>` bloklarıyla ya da `cmd1 && cmd2` tek `shell` içinde toplu çağır.
                    - Nihai rapor formatı:
                      ### 🎯 Durum & Analiz
                      ### ⚡️ Yapılan İşlem & Araçlar
                      ### 🔍 Kod & Değişiklik İncelemesi
                      ### ✅ Sonuç & Sonraki Adım
                    """
                }

                currentHistory.append(ChatMessage(role: "user", content: stepFeedback))
                let maskedReact = ContextCompactor.maskOlderObservations(
                    currentHistory,
                    keepLastRawObservations: 3,
                    maxInlineChars: 1200,
                    archiver: { [weak self] tool, raw in
                        guard let self else { return UUID().uuidString }
                        return self.memoryService.archiveObservation(toolName: tool, content: raw, knownSecrets: self.knownSecretLiterals())
                    }
                )
                let reactCompact = ContextCompactor.compactReActHistory(
                    maskedReact.messages,
                    originalUserPrompt: prompt,
                    charBudget: 28_000,
                    keepRecent: 8
                )
                if reactCompact.didCompact && !reactCompact.messages.isEmpty {
                    currentHistory = reactCompact.messages
                    compactionEventCount += 1
                    log(.info, source: agentName, "🗜️ ReAct Oto-Compact: \(reactCompact.compactedMessageCount) adım özetlendi (\(reactCompact.originalCharCount) → \(reactCompact.finalCharCount) kr).")
                }

                let snap = agents.first(where: { $0.id == agentId }) ?? initialSnapshot
                let stepOutcome = await runTurnStepWithFailover(
                    agentId: agentId,
                    replyId: replyId,
                    zone: zone,
                    agentSnapshot: snap,
                    primaryProvider: successfulProv,
                    primaryModel: activeModelName,
                    userPrompt: prompt,
                    messages: currentHistory,
                    maxAttempts: 6,
                    agyConversationId: successfulProv.kind == .antigravityCLI ? turnAgyConversationId : nil,
                    bannerPrefix: bannerPrefix,
                    reasoningStepLabel: "\(iterToolsLabel) (\(iterationCount)/\(maxIterations))...",
                    preserveExistingProseWhenEmpty: true,
                    handoffDepth: handoffDepth,
                    precomputedHybridMemory: .some(precomputedTurnHybrid)
                )

                if Task.isCancelled {
                    resetCancelled()
                    return nil
                }

                if !applyStepOutcome(stepOutcome, stepLabel: "ReAct Adım \(iterationCount)") { break }
                if reachedFinalStep { break }
            }
        }

        if Task.isCancelled {
            resetCancelled()
            return nil
        }

        if handoffDepth == 0 {
            searchedTopicsByAgent.removeValue(forKey: agentId)
        }

        if didStepFail {
            advanceTrackedRequest(reqId, to: .done, agentName: agentName, modelName: activeModelName, failed: true)
            if let aiErr = agents.firstIndex(where: { $0.id == agentId }) {
                agents[aiErr].status = .error
                agents[aiErr].statusBubble = "Adım Hatası"
                saveConfig()
            }
            return nil
        }

        guard let aiFinal = agents.firstIndex(where: { $0.id == agentId }) else {
            advanceTrackedRequest(reqId, to: .done, agentName: agentName, modelName: activeModelName, failed: true)
            return res.content
        }
        let finalMsg = agents[aiFinal].messages.first(where: { $0.id == replyId })
        let finalToolsCount = finalMsg?.toolCalls.count ?? res.toolCalls.count
        agents[aiFinal].completedTasks += 1
        agents[aiFinal].status = .idle
        agents[aiFinal].statusBubble = didRequestHumanHandoff
            ? "🧑💻 Browser onayı bekliyor"
            : "Tamamlandı (\(totalLatencyMs) ms)"
        let aggregatedResponse = LLMFinalResponse(
            content: finalMsg?.content ?? res.content,
            reasoning: finalMsg?.reasoning ?? res.reasoning,
            resolvedModel: activeModelName,
            latencyMs: totalLatencyMs,
            inputTokens: totalInputTokens,
            outputTokens: totalOutputTokens,
            cachedTokens: totalCachedTokens,
            reasoningTokens: totalReasoningTokens
        )
        recordTurnCostTelemetry(
            agentId: agentId,
            provider: successfulProv,
            modelId: activeModelName,
            response: aggregatedResponse,
            promptChars: prompt.count,
            toolCallsCount: finalToolsCount
        )
        advanceTrackedRequest(
            reqId,
            to: .done,
            agentName: agentName,
            modelName: activeModelName,
            inputTokens: max(0, totalInputTokens - res.inputTokens),
            outputTokens: max(0, totalOutputTokens - res.outputTokens),
            latencyMs: max(0, totalLatencyMs - res.latencyMs)
        )
        saveConfig()
        let replyContent = finalMsg?.content ?? res.content
        _ = registerArtifacts(from: replyContent, agentName: agentName, messageId: replyId)
        if shouldPersistMemory {
            memoryService.indexMessage(
                id: replyId,
                agentId: agentId,
                agentName: agentName,
                role: "assistant",
                content: replyContent,
                reasoning: finalMsg?.reasoning ?? res.reasoning,
                modelUsed: activeModelName,
                toolCalls: finalMsg?.toolCalls ?? res.toolCalls,
                knownSecrets: knownSecretsForRedaction(),
                projectId: currentProjectId
            )
            if didEditCodeInTurn && !editedPathsInTurn.isEmpty {
                memoryService.recordEditCheckpoint(
                    projectId: currentProjectId,
                    editGroupId: turnEditGroupId.uuidString,
                    gitRef: gitBranchSummary?.branch ?? "",
                    label: "\(agentName): \(String(prompt.replacingOccurrences(of: "\n", with: " ").prefix(80)))",
                    files: Array(Set(editedPathsInTurn))
                )
            }
        }
        if persistConfig && handoffDepth == 0 && didEditCodeInTurn {
            let targetWS = workspacePath
            Task { @MainActor [weak self] in
                await self?.scheduleGraphifyAutoIndexIfNeeded(for: targetWS, incremental: true)
            }
        }
        log(.success, source: agentName, "Tamamlandı (\(activeModelName) · \(totalLatencyMs) ms)")
        if telegramNotifyEnabled && handoffDepth == 0 && !telegramChatId.isEmpty {
            let preview = String(replyContent.replacingOccurrences(of: "\n", with: " ").prefix(280))
            Task { await sendTelegramNotification(text: "✅ Crims Office · \(agentName) (\(activeModelName)):\n\(preview)") }
        }
        return replyContent
    }

    func applyArtifactTool(
        name: String,
        argument: String,
        agentName: String,
        replyId: UUID?
    ) -> (output: String, succeeded: Bool) {
        let parts = argument.components(separatedBy: "|||")
        let cleanTitle: String
        let rawKind: String
        let cleanBody: String
        if parts.count >= 3 {
            cleanTitle = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            rawKind = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            cleanBody = parts.dropFirst(2).joined(separator: "|||").trimmingCharacters(in: .whitespacesAndNewlines)
        } else if parts.count == 2 {
            cleanTitle = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            rawKind = "markdown"
            cleanBody = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            cleanTitle = "Artifact"
            rawKind = "markdown"
            cleanBody = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleanBody.isEmpty else {
            return ("[Artifact Hatası]: İçerik boş olamaz.", false)
        }
        let titleFinal = cleanTitle.isEmpty ? "Artifact" : cleanTitle
        let resolvedKind: ArtifactKind
        switch rawKind {
        case "mermaid", "mmd": resolvedKind = .mermaid
        case "html", "web", "ui": resolvedKind = .html
        case "svg": resolvedKind = .svg
        case "chart", "chartjs", "graph": resolvedKind = .chart
        default: resolvedKind = .markdown
        }
        if name == "update_artifact",
           let idx = artifacts.firstIndex(where: { $0.title.caseInsensitiveCompare(titleFinal) == .orderedSame }) {
            artifacts[idx].kind = resolvedKind
            artifacts[idx].sourceCode = cleanBody
            artifacts[idx].agentName = agentName
            artifacts[idx].sourceMessageId = replyId
            artifacts[idx].createdAt = Date()
            artifacts[idx].metadataSummary = "\(cleanBody.count) kr"
            selectedArtifactId = artifacts[idx].id
            return ("[Artifact Güncellendi]: \(titleFinal) (\(resolvedKind.displayLabel))", true)
        }
        if !cleanBody.contains("</artifact>") {
            let safeTitle = titleFinal.replacingOccurrences(of: "\"", with: "'")
            let wrapped = "<artifact title=\"\(safeTitle)\" kind=\"\(resolvedKind.rawValue)\">\n\(cleanBody)\n</artifact>"
            let registered = registerArtifacts(from: wrapped, agentName: agentName, messageId: replyId)
            if !registered.isEmpty {
                return ("[Artifact Oluşturuldu]: \(titleFinal) (\(resolvedKind.displayLabel))", true)
            }
        }
        let direct = GeneratedArtifact(
            title: titleFinal,
            kind: resolvedKind,
            sourceCode: cleanBody,
            agentName: agentName,
            sourceMessageId: replyId,
            metadataSummary: "\(cleanBody.count) kr"
        )
        artifacts.insert(direct, at: 0)
        selectedArtifactId = direct.id
        return ("[Artifact Oluşturuldu]: \(titleFinal) (\(resolvedKind.displayLabel))", true)
    }

    private func runQuantumSuperpositionStep(
        agentId: UUID,
        agentSnapshot: OfficeAgent,
        zone: OfficeZone = .desk,
        provider prov: APIProviderConfig,
        model: String,
        userPrompt: String,
        messages: [ChatMessage]
    ) async -> (response: LLMFinalResponse, provider: APIProviderConfig, usedFallback: Bool, lastError: Error?)? {
        if let ai = agents.firstIndex(where: { $0.id == agentId }) {
            agents[ai].status = .thinking
            agents[ai].statusBubble = "⚛️ Quantum S* 3-dal süperpozisyon..."
        }
        let baseSys = assembleEffectiveSystemPrompt(
            for: agentSnapshot,
            providerOverride: prov,
            userPrompt: userPrompt,
            includePersonalMemory: zone == .desk
        )
        let ws = workspacePath
        log(.info, source: agentSnapshot.name, "⚛️ Quantum S* (3 paralel hipotez dalı) başlatılıyor: \(prov.name) / \(model)")

        let sup = await CognitiveOrchestrator.runSuperposition { spec in
            do {
                let res = try await LLMClient.shared.streamChat(
                    provider: prov,
                    model: model,
                    systemPrompt: baseSys + "\n\n" + spec.framingDirective,
                    messages: messages,
                    temperature: spec.temperature,
                    stream: false,
                    onDelta: { _ in }
                )
                let probe = CognitiveOrchestrator.verifyCandidateInSandbox(candidateText: res.content, workspacePath: ws)
                let score = CognitiveOrchestrator.scoreBranchCandidate(
                    content: res.content,
                    verification: probe,
                    toolCallCount: res.toolCalls.count,
                    latencyMs: res.latencyMs
                )
                return CognitiveBranchResult(
                    branchName: spec.name,
                    temperature: spec.temperature,
                    response: res,
                    provider: prov,
                    verification: probe,
                    score: score
                )
            } catch {
                return nil
            }
        }

        lastCognitiveSummary = sup.summary
        guard let win = sup.winner else {
            log(.warning, source: agentSnapshot.name, "⚛️ Quantum S* dalları başarısız oldu; standart failover akışına dönülüyor.")
            return nil
        }
        recordModelSuccess(providerId: prov.id, modelId: model, latencyMs: win.response.latencyMs)
        log(.success, source: agentSnapshot.name, "⚛️ Kazanan dal: \(sup.summary.winningBranch) (kısa devre: \(sup.summary.usedDeterministicShortCircuit ? "EVET" : "HAYIR"), \(sup.summary.durationMs) ms)")
        return (win.response, prov, false, nil)
    }

    nonisolated private static func executeLocalToolOffMain(
        name: String,
        argument: String,
        agentName: String,
        workspacePath: String,
        useRTK: Bool,
        allowWrites: Bool
    ) async -> LocalToolResult {
        await PowerShellTools.executeAgentTool(
            name: name,
            argument: argument,
            agentName: agentName,
            workspacePath: workspacePath,
            useRTK: useRTK,
            allowWrites: allowWrites
        )
    }
}
