//
//  AudioEnginePlayer.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/11.
//

import AVFoundation
import CoreAudio

public protocol AudioOutput: FrameOutput {
    var playbackRate: Float { get set }
    var volume: Float { get set }
    var isMuted: Bool { get set }
    init()
    func prepare(audioFormat: AVAudioFormat)
}

public protocol AudioDynamicsProcessor {
    var audioUnitForDynamicsProcessor: AudioUnit { get }
}

public extension AudioDynamicsProcessor {
    var attackTime: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var releaseTime: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var threshold: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var expansionRatio: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var overallGain: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }
}

public final class AudioEngineDynamicsPlayer: AudioEnginePlayer, AudioDynamicsProcessor {
    private let dynamicsProcessor = AVAudioUnitEffect(audioComponentDescription:
        AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                  componentSubType: kAudioUnitSubType_DynamicsProcessor,
                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                  componentFlags: 0,
                                  componentFlagsMask: 0))
    public var audioUnitForDynamicsProcessor: AudioUnit {
        dynamicsProcessor.audioUnit
    }

    override func audioNodes() -> [AVAudioNode] {
        var nodes: [AVAudioNode] = [dynamicsProcessor]
        nodes.append(contentsOf: super.audioNodes())
        return nodes
    }

    public required init() {
        super.init()
        engine.attach(dynamicsProcessor)
    }
}

public class AudioEnginePlayer: AudioOutput {
    public let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var sourceNodeAudioFormat: AVAudioFormat?

//    private let reverb = AVAudioUnitReverb()
//    private let nbandEQ = AVAudioUnitEQ()
//    private let distortion = AVAudioUnitDistortion()
//    private let delay = AVAudioUnitDelay()
    private let timePitch = AVAudioUnitTimePitch()
    private var sampleSize = UInt32(MemoryLayout<Float>.size)
    private var currentRenderReadOffset = UInt32(0)
    private var outputLatency = TimeInterval(0)
    public weak var renderSource: OutputRenderSourceDelegate?
    // LemmePlay: the engine outlives this object for a moment (see deinit), and its render
    // notify with it. The notify is given this box instead of the object itself: the box
    // holds the object weakly and is kept until the engine has stopped, so a callback that
    // arrives late finds nothing to call rather than memory that was let go.
    private final class RenderNotifyTarget {
        weak var player: AudioEnginePlayer?
    }

    private let renderNotifyTarget = RenderNotifyTarget()
    private var currentRender: AudioFrame? {
        didSet {
            if currentRender == nil {
                currentRenderReadOffset = 0
            }
        }
    }

    public var playbackRate: Float {
        get {
            timePitch.rate
        }
        set {
            timePitch.rate = min(32, max(1 / 32, newValue))
        }
    }

    public var volume: Float {
        get {
            sourceNode?.volume ?? 1
        }
        set {
            sourceNode?.volume = newValue
        }
    }

    public var isMuted: Bool {
        get {
            engine.mainMixerNode.outputVolume == 0.0
        }
        set {
            engine.mainMixerNode.outputVolume = newValue ? 0.0 : 1.0
        }
    }

    // LemmePlay: starting, pausing and rebuilding the engine wait on the audio system: 130 to
    // 470 ms to start it, as measured on a Mac, and far longer while the output is being
    // reconfigured. They are asked for on the main thread, where every start froze the
    // interface as a stream began. They are done on this queue instead, in the order they
    // were asked for. A queue for each engine: a call that never returns holds up no other's.
    private let engineQueue = DispatchQueue(label: "ksplayer.AudioEnginePlayer.engine", qos: .userInitiated)
    // LemmePlay: what was asked for last, play or pause. The queue's work reads it when it
    // runs, so a start that arrives late (after a rebuild) doesn't undo a pause asked for since.
    private let wishLock = NSLock()
    private var wishesToRun = false
    // LemmePlay: counts the flushes. A frame the engine was fetching while one happened is the
    // gone stream's whenever it arrives, with the engine paused, stopped or running on: it is
    // dropped where it arrives.
    private var flushCount = 0
    private var flushes: Int { wishLock.lock(); defer { wishLock.unlock() }; return flushCount }
    // LemmePlay: the format the engine was last asked to be built for, for the main thread.
    // What the engine's callback goes by changes on the engine's queue, once the node of the
    // format before is quiet: changed at once, that node went on taking frames of the new
    // format as its own until the rebuild reached it.
    private var requestedAudioFormat: AVAudioFormat?
    private var wantsToRun: Bool {
        get { wishLock.lock(); defer { wishLock.unlock() }; return wishesToRun }
        set { wishLock.lock(); wishesToRun = newValue; wishLock.unlock() }
    }

    public required init() {
        engine.attach(timePitch)
        // Made here, by the thread that sets the volume and the mute: after this it is only read.
        _ = engine.mainMixerNode
        renderNotifyTarget.player = self
        attachRenderNotify(at: "made")
        // LemmePlay: the engine says so when its output has been configured anew (another
        // number of channels, another rate), which the session does a moment after it is
        // asked to, not at once. The engine stops for it and lets go of what was set up on
        // its output unit; what follows is the app's to do.
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.outputWasConfiguredAnew()
        }
        #if !os(macOS)
        outputLatency = AVAudioSession.sharedInstance().outputLatency
        #endif
    }

    // LemmePlay: an engine that is let go stops itself, and stopping waits on its audio unit.
    // While the output is being reconfigured (the route or the channel count changed) that wait
    // can last many seconds, and this object is let go on the main thread, with the player's
    // view: on an Apple TV the app hung there until the system ended it. The engine is stopped
    // and let go off the main thread instead, and nothing waits for it. On the engine's own
    // queue, after whatever was asked of it before: a start still waiting there must not come
    // after the stop.
    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        let engine = engine, target = renderNotifyTarget
        engineQueue.async {
            engine.stop()
            // Until here the engine may still have called back: what it calls goes last.
            withExtendedLifetime(target) {}
        }
    }

    public func prepare(audioFormat: AVAudioFormat) {
        if requestedAudioFormat == audioFormat {
            return
        }
        requestedAudioFormat = audioFormat
        #if !os(macOS)
        try? AVAudioSession.sharedInstance().setPreferredOutputNumberOfChannels(Int(audioFormat.channelCount))
        KSLog("[audio] set preferredOutputNumberOfChannels: \(audioFormat.channelCount)")
        #endif
        KSLog("[audio] outputFormat AudioFormat: \(audioFormat)")
        if let channelLayout = audioFormat.channelLayout {
            KSLog("[audio] outputFormat channelLayout \(channelLayout.channelDescriptions)")
        }
        let sourceNode = AVAudioSourceNode(format: audioFormat) { [weak self] isSilence, timestamp, frameCount, audioBufferList in
            if timestamp.pointee.mSampleTime == 0 {
                return noErr
            }
            guard let self else {
                // LemmePlay: the engine outlives this object for a moment (see deinit). What it
                // plays then is silence: left alone, its buffers still hold the last sound,
                // which would go on repeating until the engine has stopped.
                for buffer in UnsafeMutableAudioBufferListPointer(audioBufferList) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                isSilence.pointee = true
                return noErr
            }
            self.audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer(audioBufferList), numberOfFrames: frameCount)
            return noErr
        }
        self.sourceNode = sourceNode
        KSLog("[audio] new sourceNode inputFormat: \(sourceNode.inputFormat(forBus: 0))")
        let sampleSize = audioFormat.sampleSize
        var nodes: [AVAudioNode] = [sourceNode]
        nodes.append(contentsOf: audioNodes())
        if audioFormat.channelCount > 2 {
            nodes.append(engine.outputNode)
        }
        engineQueue.async { [weak self, engine] in
            let isRunning = engine.isRunning
            engine.stop()
            engine.reset()
            // The node before is quiet: from here on the callback is the new node's.
            self?.sourceNodeAudioFormat = audioFormat
            self?.sampleSize = sampleSize
            engine.attach(sourceNode)
            // 一定要传入format，这样多音轨音响才不会有问题。
            engine.connect(nodes: nodes, format: audioFormat)
            engine.prepare()
            // Not when a pause was asked for while this ran.
            if isRunning, self?.wantsToRun == true {
                try? engine.start()
                // 从多声道切换到2声道马上调用start会不生效。需要异步主线程才可以
                DispatchQueue.main.async {
                    self?.startIfWanted()
                }
            }
        }
    }

    func audioNodes() -> [AVAudioNode] {
        [timePitch, engine.mainMixerNode]
    }

    public func play() {
        wantsToRun = true
        startIfWanted()
    }

    private func startIfWanted() {
        engineQueue.async { [weak self, engine] in
            guard self?.wantsToRun == true, !engine.isRunning else { return }
            do {
                try engine.start()
                self?.attachRenderNotify(at: "started")
                self?.reportRenderNotify()
            } catch {
                KSLog(error)
            }
        }
    }

    public func pause() {
        wantsToRun = false
        engineQueue.async { [weak self, engine] in
            // Not when play was asked for again since.
            guard self?.wantsToRun != true, engine.isRunning else { return }
            engine.pause()
        }
    }

    public func flush() {
        wishLock.lock()
        flushCount += 1
        wishLock.unlock()
        currentRender = nil
        // LemmePlay: what the engine still holds goes too. Paused between two streams, it kept
        // the last moment of the one before, and the next one's start began with it: a
        // channel's sound for an instant under a film. A paused engine is stopped, which
        // leaves nothing; one that runs (a seek) has its nodes cleared, which leaves a trace.
        engineQueue.async { [weak self, engine] in
            if engine.isRunning {
                engine.reset()
            } else {
                engine.stop()
                engine.reset()
                engine.prepare()
                // The pause before this is made on this queue, after the line above this
                // block: until it was, the engine could still fetch a frame of the stream
                // that is gone and keep it. It is quiet now, and the frame goes.
                self?.currentRender = nil
            }
        }
        #if !os(macOS)
        // 这个要在主线程执行，如果在音频的线程，那就会有中断杂音
        outputLatency = AVAudioSession.sharedInstance().outputLatency
        #endif
    }

    // LemmePlay: the output unit the notify is on. The notify is what tells the player how
    // far the sound has got, which is the clock the picture and the shown time go by. The
    // engine's output unit is not the same one for the engine's life: built again for another
    // number of output channels it can be another unit, which the notify put on the first
    // one never hears from. So it is put on the unit the engine has each time the engine is
    // built, and taken off the one before.
    private var notifiedUnit: AudioUnit?
    private var configurationObserver: NSObjectProtocol?

    /// The engine's output was configured anew: the notify is put on again, and the engine
    /// started again where it is wanted running.
    private func outputWasConfiguredAnew() {
        engineQueue.async { [weak self, engine] in
            guard let self else { return }
            KSLog("[audio] the engine's output was configured anew: engine running \(engine.isRunning), wanted \(wantsToRun)")
            attachRenderNotify(at: "configured anew")
            guard wantsToRun, !engine.isRunning else { return }
            do {
                try engine.start()
                attachRenderNotify(at: "started again")
            } catch {
                KSLog(error)
            }
        }
    }
    // LemmePlay, for finding out why the clock stands on the Apple TV: what the notify hears.
    // To be taken out once that is known.
    private var notifyCalls = 0, notifyAfterRender = 0, notifyWithFrame = 0, notifyClockSets = 0
    private var notifyReported = false

    private func attachRenderNotify(at stage: String) {
        guard let audioUnit = engine.outputNode.audioUnit else {
            KSLog("[audio] render notify when \(stage): the engine has no output unit")
            return
        }
        let target = Unmanaged.passUnretained(renderNotifyTarget).toOpaque()
        var removed: OSStatus = 1
        let isAnother = notifiedUnit.map { $0 != audioUnit } ?? false
        if let notifiedUnit {
            removed = AudioUnitRemoveRenderNotify(notifiedUnit, Self.renderNotify, target)
        }
        let added = AudioUnitAddRenderNotify(audioUnit, Self.renderNotify, target)
        notifiedUnit = audioUnit
        KSLog("[audio] render notify when \(stage): put on with status \(added), taken off before with \(removed)\(isAnother ? ", another unit" : "")")
    }

    /// Once for a player, a few seconds after its engine first started.
    private func reportRenderNotify() {
        guard !notifyReported else { return }
        notifyReported = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            KSLog("[audio] render notify after three seconds: heard \(notifyCalls), after a render \(notifyAfterRender), with a frame \(notifyWithFrame), clock set \(notifyClockSets), engine running \(engine.isRunning)")
        }
    }

    private static let renderNotify: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, _, _, _ in
        let target = Unmanaged<RenderNotifyTarget>.fromOpaque(refCon).takeUnretainedValue()
        guard let player = target.player else { return noErr }
        player.notifyCalls &+= 1
        autoreleasepool {
            if ioActionFlags.pointee.contains(.unitRenderAction_PostRender) {
                player.notifyAfterRender &+= 1
                player.audioPlayerDidRenderSample(sampleTimestamp: inTimeStamp.pointee)
            }
        }
        return noErr
    }

//    private func addRenderCallback(audioUnit: AudioUnit, streamDescription: UnsafePointer<AudioStreamBasicDescription>) {
//        _ = AudioUnitSetProperty(audioUnit,
//                                 kAudioUnitProperty_StreamFormat,
//                                 kAudioUnitScope_Input,
//                                 0,
//                                 streamDescription,
//                                 UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
//        var inputCallbackStruct = AURenderCallbackStruct()
//        inputCallbackStruct.inputProcRefCon = Unmanaged.passUnretained(self).toOpaque()
//        inputCallbackStruct.inputProc = { refCon, _, _, _, inNumberFrames, ioData in
//            guard let ioData else {
//                return noErr
//            }
//            let `self` = Unmanaged<AudioEnginePlayer>.fromOpaque(refCon).takeUnretainedValue()
//            self.audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer(ioData), numberOfFrames: inNumberFrames)
//            return noErr
//        }
//        _ = AudioUnitSetProperty(audioUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &inputCallbackStruct, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
//    }

    private func audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer, numberOfFrames: UInt32) {
        var ioDataWriteOffset = 0
        var numberOfSamples = numberOfFrames
        while numberOfSamples > 0 {
            if currentRender == nil {
                let flushes = flushes
                let fetched = renderSource?.getAudioOutputRender()
                // A flush while it was fetched: it is the stream's that is gone.
                currentRender = flushes == self.flushes ? fetched : nil
            }
            guard let currentRender else {
                break
            }
            let residueLinesize = currentRender.numberOfSamples - currentRenderReadOffset
            guard residueLinesize > 0 else {
                self.currentRender = nil
                continue
            }
            if sourceNodeAudioFormat != currentRender.audioFormat {
                runOnMainThread { [weak self] in
                    guard let self else {
                        return
                    }
                    self.prepare(audioFormat: currentRender.audioFormat)
                }
                return
            }
            let framesToCopy = min(numberOfSamples, residueLinesize)
            let bytesToCopy = Int(framesToCopy * sampleSize)
            let offset = Int(currentRenderReadOffset * sampleSize)
            for i in 0 ..< min(ioData.count, currentRender.data.count) {
                if let source = currentRender.data[i], let destination = ioData[i].mData {
                    (destination + ioDataWriteOffset).copyMemory(from: source + offset, byteCount: bytesToCopy)
                }
            }
            numberOfSamples -= framesToCopy
            ioDataWriteOffset += bytesToCopy
            currentRenderReadOffset += framesToCopy
        }
        let sizeCopied = (numberOfFrames - numberOfSamples) * sampleSize
        for i in 0 ..< ioData.count {
            let sizeLeft = Int(ioData[i].mDataByteSize - sizeCopied)
            if sizeLeft > 0 {
                memset(ioData[i].mData! + Int(sizeCopied), 0, sizeLeft)
            }
        }
    }

    private func audioPlayerDidRenderSample(sampleTimestamp _: AudioTimeStamp) {
        if let currentRender {
            notifyWithFrame &+= 1
            let currentPreparePosition = currentRender.timestamp + currentRender.duration * Int64(currentRenderReadOffset) / Int64(currentRender.numberOfSamples)
            if currentPreparePosition > 0 {
                notifyClockSets &+= 1
                var time = currentRender.timebase.cmtime(for: currentPreparePosition)
                if outputLatency != 0 {
                    /// AVSampleBufferAudioRenderer不需要处理outputLatency。其他音频输出的都要处理。
                    /// 没有蓝牙的话，outputLatency为0.015，有蓝牙耳机的话为0.176
                    time = time - CMTime(seconds: outputLatency, preferredTimescale: time.timescale)
                }
                renderSource?.setAudio(time: time, position: currentRender.position)
            }
        }
    }
}

extension AVAudioEngine {
    func connect(nodes: [AVAudioNode], format: AVAudioFormat?) {
        if nodes.count < 2 {
            return
        }
        for i in 0 ..< nodes.count - 1 {
            connect(nodes[i], to: nodes[i + 1], format: format)
        }
    }
}
