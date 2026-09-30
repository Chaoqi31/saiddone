import Foundation
import Testing
@testable import SaidDoneCore

private final class JobIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var next = 0
    func make() -> JobID {
        lock.lock(); defer { lock.unlock() }
        next += 1
        return UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", next))!
    }
    static func id(_ n: Int) -> JobID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))! }
}

private let g1 = GestureID(raw: 1)
private let g2 = GestureID(raw: 2)
private let r1 = RecordingID(raw: 1)
private let r2 = RecordingID(raw: 2)
private let job1 = JobIDs.id(1)
private let job2 = JobIDs.id(2)

private func machine() -> SessionMachine {
    let ids = JobIDs()
    return SessionMachine(makeJobID: { ids.make() })
}

struct SessionMachineTests {
    @Test func tapStartsHandsFreeAndTheNextPressFinishes() {
        var m = machine()
        #expect(m.handle(.gesture(.pressed(.dictation, g1))) == [.beginRecording(r1, .dictation)])
        #expect(m.handle(.gesture(.released(.dictation, g1, held: .milliseconds(120))))
                == [.styleDecided(r1, .toggle)])
        #expect(m.handle(.gesture(.pressed(.dictation, g2))) == [.endRecording(r1, .dictation, job1)])
        #expect(m.recording == nil)
        #expect(m.jobs == [.init(id: job1, ready: false)])
    }

    @Test func holdEndsOnRelease() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        #expect(m.handle(.gesture(.released(.dictation, g1, held: .seconds(3))))
                == [.endRecording(r1, .dictation, job1)])
    }

    @Test func holdThresholdBoundary() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        #expect(m.handle(.gesture(.released(.dictation, g1, held: SessionMachine.holdThreshold)))
                == [.endRecording(r1, .dictation, job1)])
    }

    @Test func finishingHandsFreeWithAnotherShortcutPicksItsMode() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        _ = m.handle(.gesture(.released(.dictation, g1, held: .milliseconds(80))))
        #expect(m.handle(.gesture(.pressed(.translation, g2)))
                == [.changeMode(r1, .translation), .endRecording(r1, .translation, job1)])
    }

    @Test func chordGrowthWhileHoldingSwitchesMode() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        #expect(m.handle(.gesture(.retargeted(.translation, g1))) == [.changeMode(r1, .translation)])
        #expect(m.handle(.gesture(.released(.translation, g1, held: .seconds(2))))
                == [.endRecording(r1, .translation, job1)])
    }

    @Test func otherModeComboWhileHoldingSwitchesAndSameModeFinishes() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        #expect(m.handle(.gesture(.pressed(.ask, g2))) == [.changeMode(r1, .ask)])
        #expect(m.handle(.gesture(.pressed(.ask, GestureID(raw: 3)))) == [.endRecording(r1, .ask, job1)])
    }

    @Test func abortedPressDiscardsOnlyWhileUndecided() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        #expect(m.handle(.gesture(.aborted(g1))) == [.discardRecording(r1)])
        #expect(m.recording == nil)
        #expect(m.jobs.isEmpty)
    }

    @Test func escapeCancelsTheRecordingThenTheRunningJob() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        _ = m.handle(.gesture(.released(.dictation, g1, held: .seconds(1))))
        _ = m.handle(.jobReady(job1))
        _ = m.handle(.gesture(.pressed(.dictation, g2)))
        #expect(m.handle(.gesture(.escape)) == [.discardRecording(r2)])
        #expect(m.handle(.gesture(.escape)) == [.cancelJob(job1)])
        #expect(m.handle(.jobEnded(job1)) == [])
        #expect(m.handle(.gesture(.escape)) == [])
        #expect(!m.isBusy)
    }

    /// The host drops a job cancelled before it is ready once it has been saved.
    @Test func escapeRightAfterFinishingCancelsTheJobBeingSaved() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        _ = m.handle(.gesture(.released(.dictation, g1, held: .seconds(1))))
        #expect(m.handle(.gesture(.escape)) == [.cancelJob(job1)])
        #expect(m.handle(.jobDropped(job1)) == [])
        #expect(!m.isBusy)
    }

    @Test func pressDuringProcessingRecordsAndJobsRunInOrder() {
        var m = machine()
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        _ = m.handle(.gesture(.released(.dictation, g1, held: .seconds(1))))      // job1 queued
        #expect(m.handle(.gesture(.pressed(.translation, g2))) == [.beginRecording(r2, .translation)])
        _ = m.handle(.gesture(.released(.translation, g2, held: .seconds(1))))    // job2 queued
        // job2 becomes durable first: it must still wait for job1.
        #expect(m.handle(.jobReady(job2)) == [])
        #expect(m.handle(.jobReady(job1)) == [.runJob(job1)])
        #expect(m.handle(.jobEnded(job1)) == [.runJob(job2)])
        #expect(m.handle(.jobEnded(job2)) == [])
    }

    @Test func droppedHeadLetsTheNextReadyJobRun() {
        var m = machine()
        _ = m.handle(.start(.dictation))
        _ = m.handle(.finish)
        _ = m.handle(.start(.dictation))
        _ = m.handle(.finish)
        _ = m.handle(.jobReady(job2))
        #expect(m.handle(.jobDropped(job1)) == [.runJob(job2)])
    }

    @Test func menuStartIsHandsFree() {
        var m = machine()
        #expect(m.handle(.start(.ask)) == [.beginRecording(r1, .ask)])
        #expect(m.recording?.style == .toggle)
        #expect(m.handle(.finish) == [.endRecording(r1, .ask, job1)])
    }

    @Test func staleAndForeignEventsAreInert() {
        var m = machine()
        #expect(m.handle(.gesture(.released(.dictation, g1, held: .seconds(1)))) == [])
        #expect(m.handle(.gesture(.aborted(g1))) == [])
        #expect(m.handle(.finish) == [])
        #expect(m.handle(.jobEnded(job1)) == [])
        _ = m.handle(.gesture(.pressed(.dictation, g1)))
        #expect(m.handle(.gesture(.released(.dictation, g2, held: .seconds(1)))) == [])
        #expect(m.handle(.captureFailed(r2)) == [])
        #expect(m.recording != nil)
        #expect(m.handle(.captureFailed(r1)) == [])
        #expect(m.recording == nil)
    }

    @Test func retryQueuesBehindRunningWork() {
        var m = machine()
        let old = UUID()
        #expect(m.handle(.retry(old)) == [.runJob(old)])
        #expect(m.handle(.retry(old)) == [], "a job is queued once")
        _ = m.handle(.start(.dictation))
        _ = m.handle(.finish)
        _ = m.handle(.jobReady(job1))
        #expect(m.handle(.jobEnded(old)) == [.runJob(job1)])
    }
}

/// Random event streams against the machine's invariants: whatever happens, only the ready head of the queue
/// runs, a job is queued once, and recordings begin and end in matching pairs. Seeded, so a failure replays.
struct SessionMachinePropertyTests {
    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    @Test(arguments: Array(0..<40))
    func randomStreamsKeepTheInvariants(seed: UInt64) {
        var rng = LCG(seed: seed &+ 1)
        var m = machine()
        var knownJobs: [JobID] = []
        var gRaw: UInt64 = 0
        let modes: [Mode] = [.dictation, .translation, .ask]

        for step in 0..<200 {
            func pick<T>(_ list: [T]) -> T { list[Int(rng.next() % UInt64(list.count))] }
            func job() -> JobID { knownJobs.isEmpty ? JobIDs.id(Int(rng.next() % 3) + 900) : pick(knownJobs) }

            let event: SessionEvent
            switch rng.next() % 10 {
            case 0: gRaw += 1; event = .gesture(.pressed(pick(modes), GestureID(raw: gRaw)))
            case 1: event = .gesture(.released(pick(modes), GestureID(raw: max(1, rng.next() % (gRaw + 1))),
                                                 held: rng.next() % 2 == 0 ? .milliseconds(120) : .seconds(1)))
            case 2: event = .gesture(.escape)
            case 3: event = .finish
            case 4: event = .cancel
            case 5: event = .start(pick(modes))
            case 6: event = .jobReady(job())
            case 7: event = .jobDropped(job())
            case 8: event = .retry(job())
            default: event = .captureFailed(m.recording?.id ?? RecordingID(raw: 777))
            }

            let wasRecording = m.recording != nil
            let effects = m.handle(event)

            var violation: String?
            for effect in effects {
                if case let .endRecording(_, _, jobID) = effect { knownJobs.append(jobID) }
                if case let .runJob(id) = effect, m.jobs.first?.id != id || !(m.jobs.first?.ready ?? false) {
                    violation = "runJob(\(id)) but queue head is \(String(describing: m.jobs.first))"
                }
                if case let .runJob(id) = effect, effects.filter({ if case .runJob(id) = $0 { return true } else { return false } }).count > 1 {
                    violation = "runJob(\(id)) twice in one step"
                }
            }
            if case let .retry(id) = event, !knownJobs.contains(id) { knownJobs.append(id) }

            let begins = effects.filter { if case .beginRecording = $0 { return true } else { return false } }.count
            let ends = effects.filter { if case .endRecording = $0 { return true } else { return false } }.count
            if begins > (wasRecording ? 0 : 1) { violation = "began \(begins) recordings, was recording: \(wasRecording)" }
            if ends > (wasRecording ? 1 : 0) { violation = "ended \(ends) recordings, was recording: \(wasRecording)" }
            if Set(m.jobs.map(\.id)).count != m.jobs.count { violation = "duplicate job ids \(m.jobs)" }
            if let violation {
                #expect(Bool(false), "seed \(seed) step \(step): \(event) → \(violation)")
                return
            }
        }
        #expect(Bool(true))
    }
}
