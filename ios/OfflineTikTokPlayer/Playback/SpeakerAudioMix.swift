import AVFoundation
import MediaToolbox
import AudioToolbox
import os
import PlayerCore

/// Each tap owns a render-thread state. No blocking locks, I/O or allocation in process().
final class SpeakerTapState: @unchecked Sendable {
    // Heap-allocate os_unfair_lock behind an immutable pointer so taking its address
    // from CoreMedia and CoreAudio threads never triggers Swift exclusivity traps (`&var`)
    // and keeps a fixed memory address as required by Darwin's os_unfair_lock contract.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var processor: SpeakerAudioProcessor?
    private var channels = 0
    private var interleaved = false
    private let scratch: UnsafeMutablePointer<Float>
    private let normalizationGainDB: Double?

    init(normalizationGainDB: Double? = nil) {
        self.normalizationGainDB = normalizationGainDB
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
        self.scratch = UnsafeMutablePointer<Float>.allocate(capacity: 8)
        self.scratch.initialize(repeating: 0, count: 8)
    }

    deinit {
        scratch.deinitialize(count: 8)
        scratch.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func prepare(_ format: AudioStreamBasicDescription) {
        let count = Int(format.mChannelsPerFrame)
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let packed = format.mFormatFlags & kAudioFormatFlagIsPacked != 0
        let valid = format.mFormatID == kAudioFormatLinearPCM && isFloat && packed
            && format.mBitsPerChannel == 32 && (1...8).contains(count)
            && format.mSampleRate.isFinite && format.mSampleRate > 0
        let nextProcessor: SpeakerAudioProcessor?
        if valid {
            let created = SpeakerAudioProcessor(sampleRate: format.mSampleRate, channels: count, enabled: true)
            created.setNormalizationGainDB(normalizationGainDB)
            nextProcessor = created
        } else {
            nextProcessor = nil
        }
        os_unfair_lock_lock(lock)
        let previous = processor
        interleaved = valid && (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0)
        channels = valid ? count : 0
        processor = nextProcessor
        os_unfair_lock_unlock(lock)
        _ = previous
    }

    func unprepare() {
        os_unfair_lock_lock(lock)
        let previous = processor
        processor = nil
        channels = 0
        interleaved = false
        os_unfair_lock_unlock(lock)
        _ = previous
    }

    func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int, reset: Bool = false) {
        guard frames > 0, os_unfair_lock_trylock(lock) else { return }
        defer { os_unfair_lock_unlock(lock) }
        guard let processor, channels > 0 else { return }
        if reset { processor.reset() }
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        let channelCount = channels
        guard list.count == (interleaved ? 1 : channelCount) else { return }
        for buffer in list {
            let samples = frames * (interleaved ? channelCount : 1)
            guard buffer.mData != nil, Int(buffer.mDataByteSize) >= samples * MemoryLayout<Float>.size else { return }
        }
        let frame = UnsafeMutableBufferPointer(start: scratch, count: channelCount)
        for index in 0..<frames {
            for channel in 0..<channelCount {
                guard let raw = list[interleaved ? 0 : channel].mData else { return }
                let buffer = raw.assumingMemoryBound(to: Float.self)
                frame[channel] = buffer[interleaved ? index * channelCount + channel : index]
            }
            processor.process(frame)
            for channel in 0..<channelCount {
                guard let raw = list[interleaved ? 0 : channel].mData else { return }
                let buffer = raw.assumingMemoryBound(to: Float.self)
                buffer[interleaved ? index * channelCount + channel : index] = frame[channel]
            }
        }
    }
}

private final class SpeakerTapInitBox {
    let state: SpeakerTapState
    init(_ state: SpeakerTapState) { self.state = state }
}

enum SpeakerAudioMix {
    static func shouldEnhance(enabled: Bool, routes: [AVAudioSession.Port]) -> Bool {
        enabled && !routes.isEmpty && routes.allSatisfy { $0 == .builtInSpeaker }
    }

    static func make(tracks: [AVAssetTrack], normalizationGainDB: Double? = nil) -> AVAudioMix? {
        guard !tracks.isEmpty else { return nil }
        var parameters: [AVAudioMixInputParameters] = []
        for track in tracks {
            let box = SpeakerTapInitBox(SpeakerTapState(normalizationGainDB: normalizationGainDB))
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: Unmanaged.passUnretained(box).toOpaque(),
                init: { _, info, storage in
                    guard let info else { return }
                    let initBox = Unmanaged<SpeakerTapInitBox>.fromOpaque(info).takeUnretainedValue()
                    storage.pointee = Unmanaged.passRetained(initBox.state).toOpaque()
                },
                finalize: { tap in
                    Unmanaged<SpeakerTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
                },
                prepare: { tap, _, format in
                    Unmanaged<SpeakerTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee)
                },
                unprepare: { tap in
                    Unmanaged<SpeakerTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().unprepare()
                },
                process: { tap, frames, _, buffers, framesOut, flagsOut in
                    let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut)
                    guard status == noErr else { framesOut.pointee = 0; return }
                    let state = Unmanaged<SpeakerTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    let shouldReset = (flagsOut.pointee & kMTAudioProcessingTapFlag_StartOfStream) != 0
                    state.process(buffers, frames: framesOut.pointee, reset: shouldReset)
                })
            var tap: MTAudioProcessingTap?
            let status = withExtendedLifetime(box) {
                MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                           kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
            }
            guard status == noErr, let tap else { return nil }
            let input = AVMutableAudioMixInputParameters(track: track)
            input.audioTapProcessor = tap
            parameters.append(input)
        }
        let mix = AVMutableAudioMix(); mix.inputParameters = parameters
        return mix
    }
}

@MainActor
final class SpeakerAudioController {
    typealias TrackLoader = @MainActor (AVPlayerItem) async -> [AVAssetTrack]?
    private struct Entry {
        weak var item: AVPlayerItem?
        let enabled: Bool
        let token: UUID
        let task: Task<Void, Never>?
        var awaitingEnqueue = false
        var retryWhenReady = false
        var gainDB: Double? = nil
    }
    private struct Loudness { weak var item: AVPlayerItem?; let gainDB: Double?; let mastered: Bool }
    private var loudness: [ObjectIdentifier: Loudness] = [:]
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var enabled = false
    private let preparationBudget: Duration
    private let loadTracks: TrackLoader

    /// Bound once to the item created from this exact asset URL, not its post ID.
    func configureNormalization(_ gainDB: Double?, for item: AVPlayerItem, mastered: Bool = false) {
        let id = ObjectIdentifier(item)
        if loudness[id]?.item === item, loudness[id]?.gainDB == gainDB, loudness[id]?.mastered == mastered { return }
        loudness[id] = Loudness(item: item, gainDB: gainDB, mastered: mastered)
        entries[id]?.task?.cancel()
        entries.removeValue(forKey: id)
    }

    init(preparationBudget: Duration = .milliseconds(500),
         loadTracks: @escaping TrackLoader = { try? await $0.asset.loadTracks(withMediaType: .audio) }) {
        self.preparationBudget = preparationBudget
        self.loadTracks = loadTracks
    }

    func needsPreparation(for item: AVPlayerItem) -> Bool {
        let id = ObjectIdentifier(item)
        let useTap = enabled && !(loudness[id]?.item === item && loudness[id]?.mastered == true)
        return useTap && item.audioMix == nil
    }

    /// Configure before the item enters AVQueuePlayer, so play doesn't rebuild its audio path.
    func prepare(_ item: AVPlayerItem, within budget: Duration? = nil) async {
        let id = ObjectIdentifier(item)
        let gain = loudness[id]?.item === item ? loudness[id]?.gainDB : nil
        let useTap = enabled && !(loudness[id]?.item === item && loudness[id]?.mastered == true)
        if let existing = entries[id], existing.item === item, existing.enabled == useTap,
           existing.gainDB == gain, (!useTap || item.audioMix != nil) {
            return
        }
        let token = UUID()
        entries[id]?.task?.cancel()
        entries[id] = Entry(item: item, enabled: useTap, token: token, task: nil, awaitingEnqueue: true)
        let loader = loadTracks
        let tracks = useTap ? await PlaybackPreparation.value(within: budget ?? preparationBudget) { await loader(item) } : nil
        guard !Task.isCancelled, entries[id]?.token == token else {
            if entries[id]?.token == token { entries.removeValue(forKey: id) }
            return
        }
        // A route or Original-sound change can happen while metadata is loading.
        let latestGain = loudness[id]?.item === item ? loudness[id]?.gainDB : nil
        let stillUsesTap = enabled && !(loudness[id]?.item === item && loudness[id]?.mastered == true)
        let mix = stillUsesTap ? tracks.flatMap { SpeakerAudioMix.make(tracks: $0, normalizationGainDB: latestGain) } : nil
        if mix != nil || item.audioMix != nil { item.audioMix = mix }
        entries[id] = Entry(item: item, enabled: stillUsesTap, token: token, task: nil, awaitingEnqueue: true,
                            retryWhenReady: stillUsesTap && tracks == nil, gainDB: latestGain)
    }

    func update(items: [AVPlayerItem], enabled: Bool) {
        self.enabled = enabled
        loudness = loudness.filter { $0.value.item != nil }
        let ids = Set(items.map(ObjectIdentifier.init))
        for (id, entry) in entries where entry.item == nil || (!ids.contains(id) && !entry.awaitingEnqueue) {
            entry.task?.cancel(); entries.removeValue(forKey: id)
        }
        for item in items {
            let id = ObjectIdentifier(item)
            let gain = loudness[id]?.item === item ? loudness[id]?.gainDB : nil
            let useTap = enabled && !(loudness[id]?.item === item && loudness[id]?.mastered == true)
            entries[id]?.awaitingEnqueue = false
            if let entry = entries[id], entry.item === item, entry.enabled == useTap, entry.gainDB == gain,
               !(entry.retryWhenReady && item.status == .readyToPlay && item.audioMix == nil) { continue }
            entries[id]?.task?.cancel()
            let token = UUID()
            if !useTap {
                if item.audioMix != nil { item.audioMix = nil }
                entries[id] = Entry(item: item, enabled: false, token: token, task: nil, gainDB: gain)
                continue
            }
            let loader = loadTracks, budget = preparationBudget
            let task = Task { [weak self, weak item] in
                guard let item else { return }
                let tracks = await PlaybackPreparation.value(within: budget) { await loader(item) }
                guard let self, !Task.isCancelled,
                      self.entries[id]?.token == token else { return }
                let mix = tracks.flatMap { SpeakerAudioMix.make(tracks: $0, normalizationGainDB: gain) }
                if mix != nil || item.audioMix != nil { item.audioMix = mix }
            }
            entries[id] = Entry(item: item, enabled: true, token: token, task: task,
                                retryWhenReady: item.status != .readyToPlay, gainDB: gain)
        }
    }

    deinit { for entry in entries.values { entry.task?.cancel() } }
}
