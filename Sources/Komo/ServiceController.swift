import Darwin
import Foundation

enum ServiceController {
    static func stop(_ service: MonitoredService) throws {
        guard service.userID == UInt32(geteuid()),
              (service.isListening || service.javaIdentity != nil),
              let current = try ServiceScanner.scan(rootFilter: service.worktree).first(where: { $0.pid == service.pid }),
              service.matchesForStop(current) else {
            throw MonitorError.processChanged
        }

        guard kill(service.pid, SIGTERM) == 0 else {
            throw MonitorError.signalFailed(String(cString: strerror(errno)))
        }
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.5)
            if kill(service.pid, 0) != 0 && errno == ESRCH { return }
        }
        let stillListening = try? ServiceScanner.scan(rootFilter: service.worktree)
            .contains { $0.pid == service.pid && $0.isListening }
        throw stillListening == true ? MonitorError.stillListening : MonitorError.stillRunning
    }
}
