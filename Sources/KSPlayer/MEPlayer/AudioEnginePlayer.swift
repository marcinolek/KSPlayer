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

    // LemmePlay: the rate, the volume and the mute are kept here, and given to the engine's
    // nodes on the engine's own queue. They were read from the nodes and written to them by
    // whichever thread asked, which is the main one when a player is stopped, and a node
    // answers only once it has the engine's lock. While the engine was stopping itself,
    // its output having been configured anew, that lock was not given: the main thread stood
    // in the stop and the app with it (seen on an Apple TV, for minutes, until it was ended).
    // What is asked for is answered from here at once; the nodes follow when the engine can.
    // A node is given what is wished for when its turn on the queue comes, not what was
    // wished for when the turn was asked: two askings from two threads can reach the queue
    // in the other order than their values were written, and the node would keep the older.
    private var wishedRate: Float = 1
    private var wishedVolume: Float = 1
    private var wishedMute = false

    public var playbackRate: Float {
        get { wishLock.lock(); defer { wishLock.unlock() }; return wishedRate }
        set {
            let rate = min(32, max(1 / 32, newValue))
            wishLock.lock(); wishedRate = rate; wishLock.unlock()
            engineQueue.async { [weak self] in
                guard let self else { return }
                self.timePitch.rate = self.playbackRate
            }
        }
    }

    public var volume: Float {
        get { wishLock.lock(); defer { wishLock.unlock() }; return wishedVolume }
        set {
            wishLock.lock(); wishedVolume = newValue; wishLock.unlock()
            // The node there is now; one made later is given the volume as it is attached.
            let node = sourceNode
            engineQueue.async { [weak self] in
                guard let self else { return }
                node?.volume = self.volume
            }
        }
    }

    public var isMuted: Bool {
        get { wishLock.lock(); defer { wishLock.unlock() }; return wishedMute }
        set {
            wishLock.lock(); wishedMute = newValue; wishLock.unlock()
            engineQueue.async { [weak self] in
                guard let self else { return }
                self.engine.mainMixerNode.outputVolume = self.isMuted ? 0.0 : 1.0
            }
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
    private func countAFlush() { wishLock.lock(); flushCount += 1; wishLock.unlock() }
    // LemmePlay: the count at which the frame in hand was taken. The frame and how far it has
    // been read are the engine's callback's alone: a flush only counts, from whatever thread,
    // and the callback lets go of a frame taken before the count it finds. Cleared from the
    // flushing thread instead, the frame went while the callback was copying from it, and
    // what the callback then added to the place it had read to was added to nothing: the
    // next, shorter frame was read from beyond its end.
    private var currentRenderFlushes = 0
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
        attachRenderNotify()
        // LemmePlay: the engine says so when its output has been configured anew (another
        // number of channels, another rate). The session does that a moment after it is
        // asked to, not at once: for a player whose stream has another number of channels
        // than the one before, about 150 ms after the engine started. The engine has stopped
        // itself by then, and starting it again is the app's to do. Nothing did; what
        // followed depended on how long the engine's build had taken.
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
        engineQueue.async { [weak self, engine] in
            guard let self else { return }
            // LemmePlay: the engine's own nodes are asked for here, not by the thread that
            // prepares: they too answer only with the engine's lock.
            var nodes: [AVAudioNode] = [sourceNode]
            nodes.append(contentsOf: audioNodes())
            if audioFormat.channelCount > 2 {
                nodes.append(engine.outputNode)
            }
            let isRunning = engine.isRunning
            engine.stop()
            engine.reset()
            // The node before is quiet: from here on the callback is the new node's.
            sourceNodeAudioFormat = audioFormat
            self.sampleSize = sampleSize
            // The volume asked for, which a new node doesn't have by itself.
            sourceNode.volume = volume
            engine.attach(sourceNode)
            // 一定要传入format，这样多音轨音响才不会有问题。
            engine.connect(nodes: nodes, format: audioFormat)
            engine.prepare()
            // Not when a pause was asked for while this ran.
            if isRunning, wantsToRun {
                try? engine.start()
                // As after every start: the notify put on before may no longer be called.
                attachRenderNotify()
                // 从多声道切换到2声道马上调用start会不生效。需要异步主线程才可以
                DispatchQueue.main.async { [weak self] in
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
                self?.attachRenderNotify()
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
        // The callback lets go of its frame when it finds the count changed: see above.
        countAFlush()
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
                // that is gone and keep it. It is quiet now, and the frame goes: counted
                // here, let go of by the callback when it next runs.
                self?.countAFlush()
            }
        }
        #if !os(macOS)
        // 这个要在主线程执行，如果在音频的线程，那就会有中断杂音
        outputLatency = AVAudioSession.sharedInstance().outputLatency
        #endif
    }

    // LemmePlay: the notify is what tells the player how far the sound has got, which is the
    // clock the picture and the shown time go by. It is put on the engine's output unit as
    // the player is made, and again each time the engine has started and each time its
    // output was configured anew: after the engine has stopped itself for that, the notify
    // put on before is no longer called (seen on an Apple TV: sound, and a clock that stood).
    // It is taken off first, so it is on once.
    private var notifiedUnit: AudioUnit?
    private var configurationObserver: NSObjectProtocol?

    /// The engine's output was configured anew: the notify is put on again, and the engine
    /// started again where it is wanted running.
    private func outputWasConfiguredAnew() {
        engineQueue.async { [weak self, engine] in
            guard let self else { return }
            attachRenderNotify()
            guard wantsToRun, !engine.isRunning else { return }
            do {
                try engine.start()
                attachRenderNotify()
            } catch {
                KSLog(error)
            }
        }
    }
    private func attachRenderNotify() {
        guard let audioUnit = engine.outputNode.audioUnit else { return }
        let target = Unmanaged.passUnretained(renderNotifyTarget).toOpaque()
        if let notifiedUnit {
            AudioUnitRemoveRenderNotify(notifiedUnit, Self.renderNotify, target)
        }
        AudioUnitAddRenderNotify(audioUnit, Self.renderNotify, target)
        notifiedUnit = audioUnit
    }

    private static let renderNotify: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, _, _, _ in
        let target = Unmanaged<RenderNotifyTarget>.fromOpaque(refCon).takeUnretainedValue()
        guard let player = target.player else { return noErr }
        autoreleasepool {
            if ioActionFlags.pointee.contains(.unitRenderAction_PostRender) {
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

    // Not private only so that it can be called without an engine running.
    func audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer, numberOfFrames: UInt32) {
        var ioDataWriteOffset = 0
        var numberOfSamples = numberOfFrames
        while numberOfSamples > 0 {
            let flushes = flushes
            // A flush since the frame in hand was taken: it is the stream's that is gone.
            if currentRender != nil, currentRenderFlushes != flushes {
                currentRender = nil
            }
            if currentRender == nil {
                let fetched = renderSource?.getAudioOutputRender()
                // A flush while it was fetched: likewise.
                let now = self.flushes
                currentRender = flushes == now ? fetched : nil
                currentRenderFlushes = now
            }
            guard let currentRender else {
                break
            }
            // Never read from beyond a frame's end, whatever went before.
            guard currentRender.numberOfSamples > currentRenderReadOffset else {
                self.currentRender = nil
                continue
            }
            let residueLinesize = currentRender.numberOfSamples - currentRenderReadOffset
            if sourceNodeAudioFormat != currentRender.audioFormat {
                // LemmePlay: asked for by this frame, and made only while it is still the
                // stream's: after a flush the frame is the stream's that is gone, and the
                // engine built for it would have to be built again for the one that plays.
                let taken = currentRenderFlushes
                runOnMainThread { [weak self] in
                    guard let self, self.flushes == taken else {
                        return
                    }
                    self.prepare(audioFormat: currentRender.audioFormat)
                }
                // Silence until the engine is built for it: left as they came, the buffers
                // would play whatever was in them.
                break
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
        // Not a frame from before a flush: it would set the clock back to where the sound was.
        if let currentRender, currentRenderFlushes == flushes {
            let currentPreparePosition = currentRender.timestamp + currentRender.duration * Int64(currentRenderReadOffset) / Int64(currentRender.numberOfSamples)
            if currentPreparePosition > 0 {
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
